import Foundation
import Testing

@testable import Photo_Export

@MainActor
struct FinalCommitCancellationTests {
  enum Phase: CaseIterable { case move, timestamps }

  private final class Gate: @unchecked Sendable {
    let entered = AsyncCheckpoint()
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var used = false

    func holdOnce() {
      guard
        lock.withLock({
          if used { return false }
          used = true
          return true
        })
      else { return }
      Task { await entered.enter() }
      // Teardown always releases; the bound only keeps a broken test from stranding the worker.
      if semaphore.wait(timeout: .now() + 150) != .success {
        Issue.record("Final commit gate timed out")
      }
    }

    func release() { semaphore.signal() }
  }

  private final class LogGate: JSONLRecordLogIO, @unchecked Sendable {
    let gate = Gate()
    private let lock = NSLock()
    private var armed = false
    private let real = ProductionJSONLRecordLogIO()
    func arm() { lock.withLock { armed = true } }
    func readIfPresent(at url: URL) throws -> Data? { try real.readIfPresent(at: url) }
    func openForAppending(at url: URL) throws -> FileHandle {
      if url.deletingLastPathComponent().lastPathComponent == "A", lock.withLock({ armed }) {
        gate.holdOnce()
      }
      return try real.openForAppending(at: url)
    }
    func write(_ data: Data, to handle: FileHandle) throws { try real.write(data, to: handle) }
    func synchronize(_ handle: FileHandle) throws { try real.synchronize(handle) }
  }

  private final class Destination: ExportDestination {
    let root = TestScratch.directory("FinalCommitCancellation")
    var selectedFolderURL: URL?
    var canExportNow: Bool { true }
    var canImportNow: Bool { true }
    var recoveryFolder: RecoveryFolder?
    var closed: [URL] = []

    init() { selectedFolderURL = root.appendingPathComponent("A") }
    func beginScopedAccess() -> URL? { selectedFolderURL }
    func endScopedAccess(for url: URL) { closed.append(url) }
    func urlForRelativeDirectory(_ path: String, createIfNeeded: Bool) throws -> URL {
      let url = try #require(selectedFolderURL).appendingPathComponent(path)
      if createIfNeeded {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
      }
      return url
    }
    func urlForMonth(year: Int, month: Int, createIfNeeded: Bool) throws -> URL {
      try urlForRelativeDirectory(
        "\(year)/\(String(format: "%02d", month))/", createIfNeeded: createIfNeeded)
    }
  }

  @MainActor
  private final class Fixture {
    let destination = Destination()
    let photos = FakePhotoLibraryService()
    let writer = FakeAssetResourceWriter()
    let files = FakeFileSystem()
    let timeline: ExportRecordStore
    let collections: CollectionExportRecordStore
    let manager: ExportManager
    let defaultsName = TestScratch.suiteName("FinalCommit")
    let defaults: UserDefaults
    let placement: ExportPlacement
    let asset: AssetDescriptor
    let gate = Gate()
    let root = TestScratch.directory("FinalCommitCancellation")

    init(
      collection: Bool, phase: Phase, fallback: Bool = false,
      logIO: any JSONLRecordLogIO = ProductionJSONLRecordLogIO()
    ) async throws {
      defaults = TestScratch.defaults(suiteName: defaultsName)
      placement = collection ? .favorites() : .timeline(year: 2025, month: 1)
      asset = TestAssetFactory.makeAsset(
        id: "asset",
        creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 15))!,
        hasAdjustments: fallback)
      timeline = ExportRecordStore(baseDirectoryURL: root, recordLogIO: logIO)
      collections = CollectionExportRecordStore(baseDirectoryURL: root, recordLogIO: logIO)
      await timeline.configureAndWait(for: "A")
      await collections.configureAndWait(for: "A")
      manager = ExportManager(
        photoLibraryService: photos, exportDestination: destination,
        exportRecordStore: timeline, collectionExportRecordStore: collections,
        assetResourceWriter: writer, fileSystem: files, userDefaults: defaults)
      photos.assetsByYearMonth["2025-1"] = [asset]
      photos.favoritesAssets = [asset]
      photos.resourcesByAssetId[asset.id] = [.init(type: .photo, originalFilename: "FILE.JPG")]
      if phase == .move {
        files.afterMoveHook = { [gate] _, _ in gate.holdOnce() }
      } else {
        files.afterTimestampsHook = { [gate] _ in gate.holdOnce() }
      }
    }

    func start() {
      if placement.kind == .favorites {
        manager.startExportFavorites()
      } else {
        manager.startExportMonth(year: 2025, month: 1)
      }
    }

    func variants(_ id: String = "asset") -> [ExportVariant: ExportVariantRecord] {
      if placement.kind == .favorites {
        return collections.exportInfo(assetId: id, placement: placement)?.variants ?? [:]
      }
      return timeline.exportInfo(assetId: id)?.variants ?? [:]
    }

    func sentinel(_ id: String) async throws {
      try await timeline.withMutationAdmission {
        timeline.markVariantExported(
          assetId: id, variant: .original, year: 2025, month: 1, relPath: placement.relativePath,
          filename: "\(id).JPG", exportedAt: Date())
      }
      try await collections.withMutationAdmission {
        collections.upsertPlacement(.favorites())
        collections.markVariantExported(
          assetId: id, placement: .favorites(), variant: .original,
          filename: "\(id).JPG", exportedAt: Date())
      }
    }

    func select(_ id: String) async {
      destination.selectedFolderURL = destination.root.appendingPathComponent(id)
      timeline.beginConfigure(for: id)
      collections.beginConfigure(for: id)
      await timeline.waitUntilSettled()
      await collections.waitUntilSettled()
    }

    func flush() async throws {
      try await timeline.flush()
      try await collections.flush()
    }

    func filesInA() throws -> [String] {
      try FileManager.default.contentsOfDirectory(
        atPath: destination.root.appendingPathComponent("A").appendingPathComponent(
          placement.relativePath
        ).path
      )
      .sorted()
    }

    /// Releases the held commit, cancels, and waits for that work to stop before the
    /// folders it writes to are removed.
    func cleanup() async {
      var running = manager.currentPreparationTasks + [manager.currentTask].compactMap { $0 }
      gate.release()
      await gate.entered.releaseAll()
      manager.cancelAndClear()
      running += manager.currentPreparationTasks + [manager.currentTask].compactMap { $0 }
      for task in running { _ = await finished(task) }
      try? await timeline.checkpointHistory()
      try? await collections.checkpointHistory()
      timeline.drainSynchronously()
      collections.drainSynchronously()
      try? FileManager.default.removeItem(at: destination.root)
      try? FileManager.default.removeItem(at: root)
      defaults.removePersistentDomain(forName: defaultsName)
    }
  }

  private final class FailingSync: JSONLRecordLogIO, @unchecked Sendable {
    private let real = ProductionJSONLRecordLogIO()
    let fail = LockedBox(false)
    func readIfPresent(at url: URL) throws -> Data? { try real.readIfPresent(at: url) }
    func openForAppending(at url: URL) throws -> FileHandle { try real.openForAppending(at: url) }
    func write(_ data: Data, to handle: FileHandle) throws { try real.write(data, to: handle) }
    func synchronize(_ handle: FileHandle) throws {
      if fail.value { throw CocoaError(.fileWriteOutOfSpace) }
      try real.synchronize(handle)
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func failedLateAcknowledgementCannotFinishTheQueue(collection: Bool) async throws {
    let io = FailingSync()
    let f = try await Fixture(collection: collection, phase: .move, logIO: io)
    f.destination.recoveryFolder = RecoveryFolder(volume: "test", file: 42, bytes: nil)
    try await withCleanup {
      f.start()
      try #require(await f.gate.entered.waitForEnter(count: 1))
      io.fail.mutate { $0 = true }
      f.manager.interruptForDestinationUnavailable()
      f.gate.release()
      await f.manager.recovery.settlement?.value
      #expect(f.manager.recovery.isHolding)
      #expect(f.manager.progressState.manualSummary == nil)
      #expect(f.manager.queueCount == 1)
      #expect(f.manager.exportRequests.first?.writtenCount == 0)
      #expect(try f.filesInA() == ["FILE.JPG"])
      io.fail.mutate { $0 = false }
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: Phase.allCases, [false, true])
  func recoveryWaitsForFinalMoveAndKeepsTheCommittedFile(phase: Phase, collection: Bool)
    async throws
  {
    let f = try await Fixture(collection: collection, phase: phase)
    f.destination.recoveryFolder = RecoveryFolder(volume: "test", file: 42, bytes: nil)
    try await withCleanup {
      f.start()
      try #require(await f.gate.entered.waitForEnter(count: 1))
      f.manager.interruptForDestinationUnavailable()
      await f.manager.checkRecovery(resume: false)
      #expect(f.manager.recovery.reason == .settling)
      #expect(f.manager.queueCount == 1)
      f.gate.release()
      await f.manager.recovery.settlement?.value
      try #require(f.variants()[.original]?.status == .done)
      #expect(f.manager.queueCount == 0)
      try #require(!f.manager.recovery.isHolding)
      await f.manager.waitForQueueDrained()
      #expect(f.writer.writeCalls.count == 1)
      #expect(try f.filesInA() == ["FILE.JPG"])
      #expect(f.manager.exportRequests.first?.writtenCount == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func offlineStopAccountsForLateWrite(beforeSettlement: Bool) async throws {
    let f = try await Fixture(collection: false, phase: .move)
    f.destination.recoveryFolder = RecoveryFolder(volume: "test", file: 42, bytes: nil)
    try await withCleanup {
      f.start()
      try #require(await f.gate.entered.waitForEnter(count: 1))
      f.manager.interruptForDestinationUnavailable()
      if beforeSettlement {
        f.manager.stopQueue { f.manager.cancelAndClear(destinationChanged: false) }
        #expect(f.manager.hasActiveExportWork)
        #expect(f.manager.lastExport.current("A") == nil)
      }
      f.gate.release()
      await f.manager.recovery.settlement?.value
      if f.manager.hasActiveExportWork {
        f.manager.stopQueue { f.manager.cancelAndClear(destinationChanged: false) }
      }
      #expect(f.manager.lastExport.current("A")?.written == 1)
      #expect(f.manager.lastExport.current("A")?.unfinished == 0)
      #expect(try f.filesInA() == ["FILE.JPG"])
    } cleanup: {
      await f.cleanup()
    }
  }

  #if DEBUG
    @Test(.timeLimit(.minutes(2)))
    func controlIdleWaitsForCancelledFinalCommitAndHistory() async throws {
      let f = try await Fixture(collection: false, phase: .move)
      f.manager.controlSettlingWork = ControlSettlingWork()
      try await withCleanup {
        f.start()
        try #require(await f.gate.entered.waitForEnter(count: 1))
        let old = try #require(f.manager.currentTask)
        f.manager.cancelAndClear()

        #expect(!f.manager.hasActiveExportWork)
        #expect(!f.manager.controlExportIdle)
        let idle = ObservedValues { f.manager.controlExportIdle }

        f.gate.release()
        _ = await finished(old)
        #expect(
          await eventually("control observed the cancelled export finishing") {
            f.manager.controlExportIdle
          })
        #expect(idle.values == [true])
        #expect(f.variants()[.original]?.status == .done)
        #expect(f.timeline.hasDurableRecords)
      } cleanup: {
        await f.cleanup()
      }
    }
  #endif

  @Test(.timeLimit(.minutes(2)), arguments: Phase.allCases, [false, true])
  func cancelThenRetryRecognizesCommittedOutput(phase: Phase, collection: Bool) async throws {
    let f = try await Fixture(collection: collection, phase: phase)
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      #expect(try f.filesInA() == ["FILE.JPG"])
      f.manager.cancelAndClear()
      #expect(f.destination.closed.isEmpty)
      f.gate.release()
      await old.value
      #expect(f.variants()[.original]?.status == .done)
      #expect(
        f.destination.closed.map(\.path) == [f.destination.root.appendingPathComponent("A").path])
      let final = f.destination.root.appendingPathComponent("A")
        .appendingPathComponent(f.placement.relativePath).appendingPathComponent("FILE.JPG")
      let resource = try #require(f.photos.resourcesByAssetId[f.asset.id]?.first)
      #expect(
        try Data(contentsOf: final)
          == FakeAssetResourceWriter.content(for: resource, assetId: f.asset.id))
      #expect(f.files.timestampCalls.count == 1)
      #expect(f.files.timestampCalls.first?.url.path == final.path)
      #expect(f.files.timestampCalls.first?.date == f.asset.creationDate)
      f.start()
      await f.manager.waitForQueueDrained()
      try await f.flush()
      #expect(try f.filesInA() == ["FILE.JPG"])
      #expect(f.writer.writeCalls.count == 1)
      await f.select("B")
      await f.select("A")
      #expect(f.variants()[.original]?.filename == "FILE.JPG")
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: Phase.allCases, [false, true])
  func switchedDestinationGetsNoLateRecord(phase: Phase, collection: Bool) async throws {
    let f = try await Fixture(collection: collection, phase: phase)
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      try await f.sentinel("B-only")
      f.manager.progressState.renderActivity = .rendering
      f.gate.release()
      await old.value
      #expect(f.variants().isEmpty)
      #expect(f.variants("B-only")[.original]?.status == .done)
      let request = try #require(f.manager.exportRequests.first)
      #expect(request.interrupted && request.remainingCount == 1)
      #expect(request.writtenCount == 0)
      #expect(f.manager.renderActivity == .rendering)
      #expect(try f.filesInA() == ["FILE.JPG"])
      try await f.flush()
      await f.select("A")
      #expect(f.variants()[.original]?.status == .done)
      f.start()
      await f.manager.waitForQueueDrained()
      #expect(f.writer.writeCalls.count == 1)
      #expect(try f.filesInA() == ["FILE.JPG"])
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: Phase.allCases, [false, true])
  func returningToOriginalOwnerPreservesNewerRecords(phase: Phase, collection: Bool) async throws {
    let f = try await Fixture(collection: collection, phase: phase)
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      try await f.sentinel("B-only")
      await f.select("A")
      try await f.sentinel("newer-A")
      f.gate.release()
      await old.value
      try await f.flush()
      await f.select("B")
      #expect(f.variants().isEmpty)
      #expect(f.variants("B-only")[.original]?.status == .done)
      await f.select("A")
      #expect(f.variants()[.original]?.status == .done)
      #expect(f.variants("newer-A")[.original]?.status == .done)
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: Phase.allCases, [false, true])
  func immediateRetryWaitsBeforeAllocatingAnotherOutput(phase: Phase, collection: Bool) async throws
  {
    let f = try await Fixture(collection: collection, phase: phase)
    let admitted = AsyncCheckpoint()
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      f.writer.checkpoint = admitted
      f.manager.finalCommitWaitObserver = { Task { await admitted.enter() } }
      f.start()
      // Old implementation reaches writer 2; fixed implementation reaches the IO fence.
      await admitted.waitForEnter(count: 1)
      #expect(f.writer.writeCalls.count == 1)
      #expect(try f.filesInA() == ["FILE.JPG"])
      f.manager.progressState.renderActivity = .rendering
      f.gate.release()
      await old.value
      await admitted.releaseAll()
      await f.manager.waitForQueueDrained()
      try await f.flush()
      #expect(f.writer.writeCalls.count == 1)
      #expect(try f.filesInA() == ["FILE.JPG"])
      #expect(f.variants()[.original]?.status == .done)
    } cleanup: {
      await admitted.releaseAll()
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func switchedAcknowledgementFailureRemainsRecoverable(collection: Bool) async throws {
    let f = try await Fixture(collection: collection, phase: .move)
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      try await f.sentinel("B-only")
      let name =
        collection
        ? CollectionExportRecordStore.Constants.logFileName
        : ExportRecordStore.Constants.logFileName
      let log = f.root.appendingPathComponent("A").appendingPathComponent(name)
      try FileManager.default.removeItem(at: log)
      try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
      f.gate.release()
      await old.value
      #expect(f.variants("B-only")[.original]?.status == .done)
      try FileManager.default.removeItem(at: log)
      await f.select("A")
      #expect(f.variants()[.original]?.filename == "FILE.JPG")
      if collection {
        #expect(f.collections.state == .persistenceFailed)
        await f.collections.retryHistoryPersistence()
        #expect(f.collections.state == .ready)
      } else {
        #expect(f.timeline.state == .persistenceFailed)
        await f.timeline.retryHistoryPersistence()
        #expect(f.timeline.state == .ready)
      }
      await f.select("B")
      await f.select("A")
      #expect(f.variants()[.original]?.status == .done)
      f.start()
      await f.manager.waitForQueueDrained()
      #expect(f.writer.writeCalls.count == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func returningToUnreadableOwnerRetainsCompletion(collection: Bool) async throws {
    let f = try await Fixture(collection: collection, phase: .move)
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      let name =
        collection
        ? CollectionExportRecordStore.Constants.logFileName
        : ExportRecordStore.Constants.logFileName
      let log = f.root.appendingPathComponent("A").appendingPathComponent(name)
      let originalLog = try Data(contentsOf: log)
      try FileManager.default.removeItem(at: log)
      try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
      await f.select("A")
      f.gate.release()
      await old.value
      #expect(f.variants()[.original]?.status == .done)
      try FileManager.default.removeItem(at: log)
      try originalLog.write(to: log)
      await f.timeline.retryHistoryPersistence()
      await f.collections.retryHistoryPersistence()
      await f.select("B")
      await f.select("A")
      #expect(f.variants()[.original]?.status == .done)
      f.start()
      await f.manager.waitForQueueDrained()
      #expect(f.writer.writeCalls.count == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true], [false, true])
  func unreadableCompletionSurvivesFailedReloadOrFolderRoundTrip(collection: Bool, switchAway: Bool)
    async throws
  {
    let f = try await Fixture(collection: collection, phase: .move)
    try await withCleanup {
      try await f.sentinel("seed")
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      let name =
        collection
        ? CollectionExportRecordStore.Constants.logFileName
        : ExportRecordStore.Constants.logFileName
      let log = f.root.appendingPathComponent("A").appendingPathComponent(name)
      let originalLog = try Data(contentsOf: log)
      try FileManager.default.removeItem(at: log)
      try FileManager.default.createDirectory(at: log, withIntermediateDirectories: false)
      await f.select("A")
      #expect((collection ? f.collections.state : f.timeline.state) == .persistenceFailed)
      f.gate.release()
      await old.value
      #expect(f.variants()[.original]?.filename == "FILE.JPG")
      if switchAway { await f.select("B") }
      await f.select("A")
      #expect((collection ? f.collections.state : f.timeline.state) == .persistenceFailed)
      #expect(f.variants("seed")[.original]?.status == .done)
      #expect(f.variants()[.original]?.status == .done)
      try FileManager.default.removeItem(at: log)
      try originalLog.write(to: log)
      await f.timeline.retryHistoryPersistence()
      await f.collections.retryHistoryPersistence()
      #expect((collection ? f.collections.state : f.timeline.state) == .ready)
      await f.select("B")
      await f.select("A")
      #expect(f.variants("seed")[.original]?.status == .done)
      #expect(f.variants()[.original]?.filename == "FILE.JPG")
      f.start()
      await f.manager.waitForQueueDrained()
      #expect(f.writer.writeCalls.count == 1)
      #expect(try f.filesInA() == ["FILE.JPG"])
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func lateMoveFailureCannotWriteIntoReplacementDestination() async throws {
    let f = try await Fixture(collection: true, phase: .move)
    try await withCleanup {
      f.files.afterMoveHook = nil
      f.files.beforeMoveHook = { [gate = f.gate] _, _ in
        gate.holdOnce()
        throw CocoaError(.fileWriteOutOfSpace)
      }
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      try await f.sentinel("B-only")
      f.manager.progressState.renderActivity = .rendering
      f.gate.release()
      await old.value
      #expect(f.variants().isEmpty)
      #expect(f.variants("B-only")[.original]?.status == .done)
      #expect(f.manager.renderActivity == .rendering)
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func cancelledFirstVariantDoesNotStartFurtherVariants() async throws {
    let f = try await Fixture(collection: false, phase: .move, fallback: true)
    try await withCleanup {
      f.photos.resourcesByAssetId[f.asset.id]?.append(
        .init(type: .fullSizePhoto, originalFilename: "EDITED.JPG"))
      f.manager.versionSelection = .editedWithOriginals
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      f.gate.release()
      await old.value
      #expect(f.variants()[.original]?.status == .done)
      #expect(f.variants()[.edited] == nil)
      #expect(f.writer.writeCalls.count == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func oldCommitCannotClearReplacementJobOrStage() async throws {
    let f = try await Fixture(collection: true, phase: .move)
    let admitted = AsyncCheckpoint()
    let replacementWritten = AsyncCheckpoint()
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      let replacement = TestAssetFactory.makeAsset(id: "replacement")
      f.photos.favoritesAssets = [replacement]
      f.photos.resourcesByAssetId[replacement.id] = [.init(type: .photo, originalFilename: "B.JPG")]
      f.writer.afterWriteCheckpoint = replacementWritten
      f.manager.finalCommitWaitObserver = { Task { await admitted.enter() } }
      f.start()
      await admitted.waitForEnter(count: 1)
      #expect(f.manager.currentJobAssetId == replacement.id)
      f.gate.release()
      await replacementWritten.waitForEnter(count: 1)
      f.manager.progressState.renderActivity = .rendering
      let stage = try #require(f.writer.writeCalls.last?.url)
      let bytes = try Data(contentsOf: stage)
      await old.value
      #expect(try Data(contentsOf: stage) == bytes)
      #expect(f.manager.currentJobAssetId == replacement.id)
      #expect(f.manager.currentJobVariant == .original)
      #expect(f.manager.currentAssetFilename == "B.JPG")
      #expect(f.manager.renderActivity == .rendering)
      await replacementWritten.releaseAll()
      await f.manager.waitForQueueDrained()
      #expect(f.variants(replacement.id)[.original]?.status == .done)
      #expect(f.writer.writeCalls.count == 2)
    } cleanup: {
      await admitted.releaseAll()
      await replacementWritten.releaseAll()
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true], [false, true])
  func corruptOwnerKeepsAlertAndReplaysOnlyCommittedDeltaAfterReset(
    collection: Bool, switchAway: Bool
  ) async throws {
    let f = try await Fixture(collection: collection, phase: .move)
    try await withCleanup {
      try await f.sentinel("old-history")
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      let name =
        collection
        ? CollectionExportRecordStore.Constants.snapshotFileName
        : ExportRecordStore.Constants.snapshotFileName
      let snapshot = f.root.appendingPathComponent("A").appendingPathComponent(name)
      let corrupt = Data("corrupt snapshot".utf8)
      try corrupt.write(to: snapshot)
      await f.select("A")
      if switchAway { await f.select("B") }
      f.gate.release()
      await old.value
      if switchAway { await f.select("A") }
      #expect(try Data(contentsOf: snapshot) == corrupt)
      #expect(collection ? f.collections.state == .failed : f.timeline.state == .failed)
      // Switching away/back must not let retained progress hide corruption.
      await f.select("B")
      await f.select("A")
      #expect(collection ? f.collections.state == .failed : f.timeline.state == .failed)
      if collection { await f.collections.resetHistory() } else { await f.timeline.resetHistory() }
      #expect(f.variants()[.original]?.status == .done)
      #expect(f.variants("old-history").isEmpty)
      let broken = try FileManager.default.contentsOfDirectory(
        at: snapshot.deletingLastPathComponent(), includingPropertiesForKeys: nil
      )
      .filter { $0.lastPathComponent.contains("broken-") }
      #expect(broken.count == 1)
      #expect(try Data(contentsOf: #require(broken.first)) == corrupt)
      try await f.flush()
      await f.select("B")
      await f.select("A")
      #expect(f.variants()[.original]?.status == .done)
      f.start()
      await f.manager.waitForQueueDrained()
      #expect(f.writer.writeCalls.count == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func failedOldMoveCannotRemoveReplacementStage() async throws {
    let f = try await Fixture(collection: false, phase: .move)
    let admitted = AsyncCheckpoint()
    let replacementWritten = AsyncCheckpoint()
    try await withCleanup {
      f.files.afterMoveHook = nil
      f.files.beforeMoveHook = { [gate = f.gate] _, _ in
        gate.holdOnce()
        throw CocoaError(.fileWriteOutOfSpace)
      }
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      f.writer.afterWriteCheckpoint = replacementWritten
      f.manager.finalCommitWaitObserver = { Task { await admitted.enter() } }
      f.start()
      await admitted.waitForEnter(count: 1)
      f.files.beforeMoveHook = nil
      f.gate.release()
      await replacementWritten.waitForEnter(count: 1)
      let stage = try #require(f.writer.writeCalls.last?.url)
      let bytes = try Data(contentsOf: stage)
      f.manager.progressState.renderActivity = .rendering
      await old.value
      #expect(try Data(contentsOf: stage) == bytes)
      #expect(f.manager.currentJobAssetId == f.asset.id)
      #expect(f.manager.currentJobVariant == .original)
      #expect(f.manager.renderActivity == .rendering)
      await replacementWritten.releaseAll()
      await f.manager.waitForQueueDrained()
      #expect(f.variants()[.original]?.filename == "FILE.JPG")
      #expect(try f.filesInA() == ["FILE.JPG"])
    } cleanup: {
      await admitted.releaseAll()
      await replacementWritten.releaseAll()
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func destinationRoundTripDuringAcknowledgementPreservesLatestHistory(collection: Bool)
    async throws
  {
    let io = LogGate()
    let f = try await Fixture(collection: collection, phase: .move, logIO: io)
    try await withCleanup {
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      await f.select("B")
      try await f.sentinel("B-only")
      io.arm()
      f.gate.release()
      await io.gate.entered.waitForEnter(count: 1)
      // The parked append entered before this round trip; the owner-level test
      // separately holds acknowledgement until the newer history has been installed.
      io.gate.release()
      await f.select("A")
      try await f.sentinel("newer-A")
      await f.select("B")
      await old.value
      await f.select("A")
      #expect(f.variants()[.original]?.status == .done)
      #expect(f.variants("newer-A")[.original]?.status == .done)
      await f.select("B")
      #expect(f.variants("B-only")[.original]?.status == .done)
      #expect(f.variants().isEmpty)
    } cleanup: {
      io.gate.release()
      await io.gate.entered.releaseAll()
      await f.cleanup()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: Phase.allCases)
  func cancelledFallbackAcknowledgesAcceptance(phase: Phase) async throws {
    let f = try await Fixture(collection: false, phase: phase, fallback: true)
    try await withCleanup {
      f.manager.versionSelection = .edited
      f.start()
      await f.gate.entered.waitForEnter(count: 1)
      let old = try #require(f.manager.currentTask)
      f.manager.cancelAndClear()
      f.gate.release()
      await old.value
      #expect(f.variants()[.edited]?.reason == .editedUnavailableOriginalBackedUp)
      f.start()
      await f.manager.waitForQueueDrained()
      #expect(try f.filesInA() == ["FILE_orig.JPG"])
      #expect(f.writer.writeCalls.count == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  // MARK: - Quit

  /// Quitting during an export the user started asks first, also while it is paused, unless
  /// the system is logging out. Declining leaves the export running. Accepting stops it, and
  /// the quit replies only after the final commit that was already admitted has recorded its
  /// file and the history is flushed, exactly once.
  @Test(.timeLimit(.minutes(2)))
  func quitWaitsForTheAdmittedFinalCommitThenRepliesOnce() async throws {
    let f = try await Fixture(collection: false, phase: .move)
    let clock = TestClock()
    var replies = 0
    var recordedAtReply = false
    try await withCleanup {
      f.start()
      try #require(await f.gate.entered.waitForEnter(count: 1))
      #expect(!AppCore.asksBeforeQuitting(exportManager: f.manager, isSystemQuit: true))
      f.manager.pause()
      #expect(AppCore.asksBeforeQuitting(exportManager: f.manager, isSystemQuit: false))
      f.manager.resume()

      var asked = 0
      var stops = 0
      let declined = AppCore.terminateReply(
        exportManager: f.manager, isSystemQuit: false,
        confirm: {
          asked += 1
          return false
        }, stop: { stops += 1 })
      #expect(declined == .terminateCancel)
      #expect(asked == 1 && stops == 0)
      #expect(f.manager.hasActiveExportWork)

      let accepted = AppCore.terminateReply(
        exportManager: f.manager, isSystemQuit: false, confirm: { true },
        stop: {
          AppCore.stopExportsForQuit(
            exportManager: f.manager, timelineStore: f.timeline,
            collectionStore: f.collections, clock: clock
          ) {
            replies += 1
            recordedAtReply =
              f.variants()[.original]?.status == .done && f.timeline.hasDurableRecords
          }
        })
      #expect(accepted == .terminateLater)
      #expect(!f.manager.hasActiveExportWork)
      clock.advance(by: AppCore.quitTimeout - 1)
      for _ in 0..<20 { await Task.yield() }
      #expect(replies == 0)

      f.gate.release()
      #expect(await eventually("the quit replied") { replies == 1 })
      #expect(recordedAtReply)
      clock.advance(by: AppCore.quitTimeout)
      #expect(replies == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  /// A final commit that doesn't finish can't hold the quit past `quitTimeout`, and its late
  /// completion doesn't reply again.
  @Test(.timeLimit(.minutes(2)))
  func quitRepliesOnceAtTheTimeoutWhenTheCommitHangs() async throws {
    let f = try await Fixture(collection: false, phase: .timestamps)
    let clock = TestClock()
    var replies = 0
    try await withCleanup {
      f.start()
      try #require(await f.gate.entered.waitForEnter(count: 1))
      AppCore.stopExportsForQuit(
        exportManager: f.manager, timelineStore: f.timeline, collectionStore: f.collections,
        clock: clock
      ) { replies += 1 }
      clock.advance(by: AppCore.quitTimeout)
      #expect(replies == 1)

      f.gate.release()
      await f.manager.waitForAdmittedFinalCommit()
      try await f.flush()
      #expect(f.variants()[.original]?.status == .done)
      #expect(replies == 1)
    } cleanup: {
      await f.cleanup()
    }
  }

  /// An Auto Export run stops without asking.
  @Test(.timeLimit(.minutes(2)))
  func quitDuringAutoExportDoesNotAsk() async throws {
    let f = try await Fixture(collection: false, phase: .move)
    var run: Task<ExportRunSummary, Never>?
    try await withCleanup {
      f.photos.yearCounts = [(2025, 1)]
      let context = ExportRunContext(
        source: .autoSync, visibility: .background, scope: .timelineFullLibrary,
        selection: .edited)
      run = Task { await f.manager.runExport(context: context) }
      try #require(await f.gate.entered.waitForEnter(count: 1))
      #expect(f.manager.hasActiveExportWork)
      var asked = false
      var stopped = false
      let reply = AppCore.terminateReply(
        exportManager: f.manager, isSystemQuit: false,
        confirm: {
          asked = true
          return false
        }, stop: { stopped = true })
      #expect(reply == .terminateLater)
      #expect(!asked && stopped)
    } cleanup: {
      await f.cleanup()
      _ = await run?.value
    }
  }

  /// With nothing exporting, a quit neither asks nor waits for the timeout.
  @Test(.timeLimit(.minutes(2)))
  func idleQuitRepliesWithoutWaitingForTheTimeout() async throws {
    let f = try await Fixture(collection: false, phase: .move)
    let clock = TestClock()
    var replies = 0
    try await withCleanup {
      #expect(!AppCore.asksBeforeQuitting(exportManager: f.manager, isSystemQuit: false))
      AppCore.stopExportsForQuit(
        exportManager: f.manager, timelineStore: f.timeline, collectionStore: f.collections,
        clock: clock
      ) { replies += 1 }
      #expect(await eventually("the quit replied") { replies == 1 })
    } cleanup: {
      await f.cleanup()
    }
  }
}
