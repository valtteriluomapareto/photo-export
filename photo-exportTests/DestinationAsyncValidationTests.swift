import AppKit
import Combine
import Foundation
import Testing

@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct DestinationAsyncValidationTests {
  private final class Probe: DestinationValidationProbing, @unchecked Sendable {
    let entered = AsyncCheckpoint()
    let calls = LockedBox<[Bool]>([])
    private let gate = DispatchSemaphore(value: 0)
    let heldPath: String
    init(heldPath: String) { self.heldPath = heldPath }
    func inspect(_ url: URL) -> DestinationValidationResult {
      calls.mutate { $0.append(pthread_main_np() == 0) }
      if url.lastPathComponent == heldPath {
        Task { await entered.enter() }
        gate.wait()
      }
      let fingerprint = DestinationFingerprint.makeLow(
        volumeRootPath: nil, relativePathFromVolumeRoot: url.path, standardizedPath: url.path)
      return DestinationValidationResult(
        isAvailable: true, isWritable: true, status: .ready, fingerprint: fingerprint)
    }
    func release() { gate.signal() }
  }

  @Test func sameFolderRevalidationPublishesCheckingBeforeProbeCompletes() async throws {
    let a = TestScratch.directory("Recheck")
    let probe = Probe(heldPath: a.lastPathComponent)
    let manager = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("Recheck"),
      bookmarkSaver: { _ in true }, volumeNotificationCenter: NotificationCenter(),
      validationScopeAcquirer: { _ in true }, validationScopeReleaser: { _ in },
      validationProbe: probe)
    defer {
      probe.release()
      manager.clearSelection()
    }
    probe.release()
    #expect(manager.applyFolderSelection(a, decision: .newDestination))
    await manager.waitForValidation()
    try #require(manager.canExportNow)
    var changes = 0
    let token = manager.objectWillChange.sink { changes += 1 }
    defer { token.cancel() }
    manager.revalidate()
    try #require(await probe.entered.waitForEnter(count: 2))
    #expect(changes > 0)
    #expect(manager.destinationWarning?.contains("Checking") == true)
    #expect(!manager.destinationHelp.contains("ready"))
    #expect(!manager.canImportNow)
    probe.release()
    await manager.waitForValidation()
    #expect(manager.destinationWarning == nil)
    #expect(manager.canExportNow)
  }

  @Test func newerRootClosesAdmissionAndSupersedesHeldValidation() async throws {
    let root = TestScratch.directory("AsyncValidation")
    let a = root.appendingPathComponent("A")
    let b = root.appendingPathComponent("B")
    try FileManager.default.createDirectory(at: a, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
    let probe = Probe(heldPath: "A")
    let opened = LockedBox<[URL]>([])
    let closed = LockedBox<[URL]>([])
    let manager = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("AsyncValidation"),
      bookmarkSaver: { _ in true }, volumeNotificationCenter: NotificationCenter(),
      validationScopeAcquirer: { url in
        opened.mutate { $0.append(url) }
        return true
      },
      validationScopeReleaser: { url in closed.mutate { $0.append(url) } }, validationProbe: probe)
    defer {
      probe.release()
      manager.clearSelection()
    }
    var publishedPaths: [String] = []
    let sink = manager.identityPublisher.sink {
      if let path = $0.fingerprint?.standardizedPath { publishedPaths.append(path) }
    }
    defer { sink.cancel() }
    #expect(manager.applyFolderSelection(a, decision: .newDestination))
    try #require(await probe.entered.waitForEnter(count: 1))
    #expect(!manager.canExportNow)
    #expect(!manager.canImportNow)
    #expect(manager.applyFolderSelection(b, decision: .newDestination))
    #expect(manager.selectedFolderURL == b)
    #expect(manager.identity == .unavailable)
    #expect(!manager.canExportNow)
    probe.release()
    await manager.waitForValidation()
    #expect(manager.selectedFolderURL == b)
    #expect(manager.canExportNow)
    #expect(manager.identity.fingerprint?.standardizedPath == b.path)
    #expect(publishedPaths == [b.path])
    #expect(probe.calls.value == [true, true])
    try #require(
      await eventually("both probes release their scopes") { closed.value.count == 2 })
    #expect(opened.value.map(\.path).sorted() == closed.value.map(\.path).sorted())
  }

  @Test
  func aHungProbeDoesNotBlockAReplacementFolder() async throws {
    let root = TestScratch.directory("IndependentValidation")
    let a = root.appendingPathComponent("A")
    let b = root.appendingPathComponent("B")
    for folder in [a, b] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let probe = Probe(heldPath: "A")
    let closed = LockedBox<[URL]>([])
    let manager = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("IndependentValidation"),
      bookmarkSaver: { _ in true }, volumeNotificationCenter: NotificationCenter(),
      validationScopeAcquirer: { _ in true },
      validationScopeReleaser: { url in closed.mutate { $0.append(url) } }, validationProbe: probe)
    var publishedPaths: [String] = []
    let sink = manager.identityPublisher.sink {
      if let path = $0.fingerprint?.standardizedPath { publishedPaths.append(path) }
    }
    var replacement: Task<Void, Never>?
    try await withCleanup {
      #expect(manager.applyFolderSelection(a, decision: .newDestination))
      try #require(await probe.entered.waitForEnter(count: 1))
      #expect(manager.applyFolderSelection(b, decision: .newDestination))
      let pending = Task { await manager.waitForValidation() }
      replacement = pending
      try #require(
        await eventually("replacement folder validates while the first probe remains held") {
          manager.canExportNow && manager.identity.fingerprint?.standardizedPath == b.path
        })
      await pending.value
      #expect(closed.value == [b])
      #expect(publishedPaths == [b.path])
      probe.release()
      try #require(
        await eventually("superseded probe releases its scope") { closed.value.contains(a) })
      #expect(manager.selectedFolderURL == b)
      #expect(manager.identity.fingerprint?.standardizedPath == b.path)
      #expect(publishedPaths == [b.path])
      #expect(probe.calls.value == [true, true])
    } cleanup: {
      probe.release()
      await probe.entered.releaseAll()
      if let replacement { await replacement.value }
      manager.clearSelection()
      sink.cancel()
      try? FileManager.default.removeItem(at: root)
    }
  }

  /// Real selection/validation and directory access, with scratch paths requiring no sandbox grant.
  private final class ScratchDestination: ExportDestination {
    let manager: ExportDestinationManager
    init(_ manager: ExportDestinationManager) { self.manager = manager }
    var selectedFolderURL: URL? { manager.selectedFolderURL }
    var canExportNow: Bool { manager.canExportNow }
    var canImportNow: Bool { manager.canImportNow }
    func beginScopedAccess() -> URL? { selectedFolderURL }
    func endScopedAccess(for url: URL) {}
    func waitForValidation() async { await manager.waitForValidation() }
    func urlForRelativeDirectory(_ path: String, createIfNeeded: Bool) throws -> URL {
      try manager.urlForRelativeDirectory(path, createIfNeeded: createIfNeeded)
    }
    func urlForMonth(year: Int, month: Int, createIfNeeded: Bool) throws -> URL {
      try manager.urlForMonth(year: year, month: month, createIfNeeded: createIfNeeded)
    }
  }

  @Test(arguments: [false, true], [false, true])
  func asyncFolderSelectionDuringExportPreservesOnlyTheSameDestination(
    differentFolder: Bool, writeFirst: Bool
  )
    async throws
  {
    let root = TestScratch.directory("SelectionDuringExport")
    let a = root.appendingPathComponent("A")
    let b = root.appendingPathComponent("B")
    for folder in [a, b] {
      try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }
    let validation = Probe(heldPath: writeFirst && differentFolder ? "B" : "never")
    let destination = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("SelectionDuringExport"),
      bookmarkSaver: { _ in true }, volumeNotificationCenter: NotificationCenter(),
      validationScopeAcquirer: { _ in true }, validationScopeReleaser: { _ in },
      validationProbe: validation)
    #expect(destination.applyFolderSelection(a, decision: .newDestination))
    await destination.waitForValidation()
    let initialId = try #require(destination.destinationId)
    let storeRoot = TestScratch.directory("SelectionDuringExportHistory")
    let timeline = ExportRecordStore(baseDirectoryURL: storeRoot)
    let collections = CollectionExportRecordStore(baseDirectoryURL: storeRoot)
    let library = FakePhotoLibraryService()
    let asset = TestAssetFactory.makeAsset(
      id: "held",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 1)))
    library.yearCounts = [(2025, 1)]
    library.assetsByYearMonth["2025-1"] = [asset]
    library.resourcesByAssetId[asset.id] = [
      TestAssetFactory.makeResource(originalFilename: "held.JPG")
    ]
    let writer = FakeAssetResourceWriter()
    let gate = AsyncCheckpoint()
    writer.checkpoint = gate
    let manager = ExportManager(
      photoLibraryService: library, exportDestination: ScratchDestination(destination),
      exportRecordStore: timeline, collectionExportRecordStore: collections,
      assetResourceWriter: writer, fileSystem: FakeFileSystem(),
      userDefaults: TestScratch.defaults("SelectionDuringExportManager"))
    var configurations: [String?] = []
    let lifecycle = AppLifecycleCoordinator(
      cancelActiveWork: { manager.cancelAndClear() },
      interruptForDestinationUnavailable: { manager.interruptForDestinationUnavailable() },
      configureRecordStores: { id in
        configurations.append(id)
        timeline.beginConfigure(for: id)
        collections.beginConfigure(for: id)
        return .success
      })
    lifecycle.attach(
      initial: DestinationIdentitySnapshot(identity: destination.identity),
      identityPublisher: destination.identityPublisher)
    await timeline.waitUntilSettled()
    await collections.waitUntilSettled()
    let context = ExportRunContext(
      source: .manual, visibility: .userVisible, scope: .timelineFullLibrary, selection: .edited)
    var completions: [ExportRunSummary] = []
    let subscription = manager.completedRunsPublisher.sink { completions.append($0) }
    let run = Task { await manager.runExport(context: context) }
    var admittedWorker: Task<Void, Never>?
    try await withCleanup {
      try #require(await gate.waitForEnter(count: 1))
      admittedWorker = try #require(manager.currentTask)
      #expect(manager.activeRunContext == context)
      configurations.removeAll()
      let generation = manager.generation

      #expect(
        destination.applyFolderSelection(
          differentFolder ? b : a, decision: differentFolder ? .newDestination : .sameDestination))
      #expect(!destination.canExportNow)
      #expect(!destination.canImportNow)
      if writeFirst && differentFolder {
        try #require(await validation.entered.waitForEnter(count: 1))
        await gate.releaseAll()
        if let admittedWorker { try #require(await finished(admittedWorker)) }
        validation.release()
      }
      await destination.waitForValidation()

      if differentFolder {
        #expect(destination.destinationId != initialId)
        #expect(configurations == [destination.destinationId])
        #expect(manager.activeRunContext == nil)
      } else {
        #expect(destination.destinationId == initialId)
        #expect(configurations.isEmpty)
        #expect(manager.activeRunContext == context)
        #expect(manager.generation == generation)
        #expect(completions.isEmpty)
      }
      await gate.releaseAll()
      if let admittedWorker { try #require(await finished(admittedWorker)) }
      try #require(await finished(run))
      let summary = await run.value
      #expect(summary.context == context)
      if differentFolder && writeFirst {
        #expect(summary.result == .interrupted)
        #expect(summary.cancelReason == .destinationUnavailable)
        #expect(try CollectionBackupFixture.listing(of: root).isEmpty)
      } else {
        #expect(summary.result == (differentFolder ? .cancelled : .completed))
        #expect(summary.cancelReason == (differentFolder ? .userCancelled : nil))
      }
      #expect(summary.completedCount == (differentFolder ? 0 : 1))
    } cleanup: {
      validation.release()
      await validation.entered.releaseAll()
      subscription.cancel()
      await gate.releaseAll()
      let worker = admittedWorker ?? manager.currentTask
      manager.cancelAndClear()
      _ = await finished(run)
      if let worker { _ = await finished(worker) }
      try? await timeline.flush()
      try? await collections.flush()
      destination.clearSelection()
    }
  }

}
