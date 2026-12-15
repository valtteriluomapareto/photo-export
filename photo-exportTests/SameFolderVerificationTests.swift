import Foundation
import Photos
import Testing
@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct SameFolderVerificationTests {
  typealias Fixture = CollectionBackupFixture
  @Test func migrationConflictDefersTheHoldUntilRebuildSucceeds() async throws {
    let h = await CollectionImportHarness("ConflictCheck")
    let selection = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("ConflictCheck"),
      fingerprintProvider: { url in
        .makeLow(
          volumeRootPath: nil, relativePathFromVolumeRoot: url.path, standardizedPath: url.path)
      },
      bookmarkSaver: { _ in true }, validationScopeAcquirer: { _ in true },
      validationScopeReleaser: { _ in })
    AppCore.connectAmbiguousSameFolderImport(
      destinationManager: selection, exportManager: h.manager, hasMigrationConflict: { true })
    await selection.persistSelectionAndWait(h.root)
    try #require(await selection.selectFolderKeepingHistory(at: h.root))
    var held = false
    let token = h.manager.isImportingPublisher.sink { held = $0 }
    defer { token.cancel() }
    #expect(held)
    let status = DestinationMenuStatus(selection, h.manager, conflict: true)
    #expect(status.warning?.contains("Auto Export settings") == true)
    #expect(!status.canBrowse)
    #expect(!h.manager.isImporting)
    #expect(!selection.canExportNow)
    h.manager.startImport()
    await h.manager.waitForImportCompletion()
    try #require(h.manager.importResult != nil)
    #expect(selection.canExportNow)
    #expect(!held)
    await h.cleanup()
  }

  @Test func explicitReplacementReleasesFailedCheck() async throws {
    let h = await CollectionImportHarness("SupersededCheck")
    let selection = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("SupersededCheck"),
      bookmarkSaver: { _ in true }, validationScopeAcquirer: { _ in true },
      validationScopeReleaser: { _ in })
    AppCore.connectAmbiguousSameFolderImport(
      destinationManager: selection, exportManager: h.manager, hasMigrationConflict: { false })
    h.destination.scopedAccessAvailable = false
    h.manager.startImportForConfirmedSameFolder()
    await h.manager.waitForImportCompletion()
    var held = false
    let token = h.manager.isImportingPublisher.sink { held = $0 }
    defer { token.cancel() }
    h.manager.interruptForDestinationUnavailable()
    #expect(held)
    try #require(selection.applyFolderSelection(h.root, decision: .newDestination))
    await selection.waitForValidation()
    #expect(!held)
    await h.cleanup()
  }

  @Test(arguments: [false, true]) func guardedSelectionStopsPreparedWork(conflict: Bool)
    async throws
  {
    let h = await CollectionImportHarness("PausedVerification")
    let selection = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("PausedVerification"))
    AppCore.connectAmbiguousSameFolderImport(
      destinationManager: selection, exportManager: h.manager, hasMigrationConflict: { conflict })
    let gate = AsyncCheckpoint()
    h.writer.checkpoint = gate
    h.library.collectionTree = [Fixture.favorites]
    h.library.favoritesAssets = [
      h.addAsset("a", "A.JPG", date: Fixture.date(1)),
      h.addAsset("b", "B.JPG", date: Fixture.date(2)),
    ]
    h.manager.startExportFavorites()
    try #require(await gate.waitForEnter(count: 1))
    h.manager.pause()
    let job = try #require(h.manager.currentTask)
    await gate.releaseAll()
    await job.value
    try #require(h.manager.queueCount == 1)
    selection.onAmbiguousSameFolderChosen?()
    #expect(h.manager.queueCount == 0)
    #expect(h.manager.isImporting == !conflict)
    #expect(h.manager.importCoordinator.requiresHistoryCheck)
    await h.manager.waitForImportCompletion()
    #expect(h.writer.writeCalls.count == 1)
    await h.cleanup()
  }

  @Test func revalidateDuringSameFolder() async throws {
    let dir = TestScratch.directory("RegressionUnclear")
    let b = dir.appendingPathComponent("B")
    try FileManager.default.createDirectory(at: b, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let m = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("RegressionUnclear"),
      fingerprintProvider: { url in
        .makeLow(
          volumeRootPath: nil, relativePathFromVolumeRoot: url.path, standardizedPath: url.path)
      },
      sameFolderEvidenceProvider: { _ in .ambiguous }, ambiguityResolver: { _ in .sameDestination },
      bookmarkSaver: { _ in true }, validationScopeAcquirer: { _ in true },
      validationScopeReleaser: { _ in })
    await m.persistSelectionAndWait(dir)
    let id = try #require(m.destinationId)
    var checks = 0
    m.onAmbiguousSameFolderChosen = { checks += 1 }
    m.processSelectedFolder(b)
    // The same revalidation is triggered by unrelated volume mount events.
    m.revalidate()
    await m.waitForValidation()
    try #require(m.destinationId == id)
    try #require(m.selectedFolderURL == b)
    try #require(m.isAvailable)
    #expect(checks == 1)
    #expect(!m.canExportNow)
    #expect(m.canImportNow)
    m.historyCheckCompleted()
    #expect(m.canExportNow)
  }
}

extension SameFolderVerificationTests {
  @Test(arguments: [false, true])
  func retryAfterTemporaryFailure(usingGuard: Bool) async throws {
    let h = await CollectionImportHarness("RegressionRetry")
    h.timeline.markVariantExported(
      assetId: "old", variant: .original, year: 2020, month: 1, relPath: "2020/01/",
      filename: "OLD.JPG", exportedAt: Fixture.date(1))
    var held = false
    let token = h.manager.isImportingPublisher.sink { held = $0 }
    defer { token.cancel() }
    h.destination.scopedAccessAvailable = false
    h.manager.startImportForConfirmedSameFolder()
    await h.manager.waitForImportCompletion()
    try #require(h.manager.importError != nil)
    try #require(h.timeline.exportInfo(assetId: "old") != nil)
    h.manager.cancelAndClear(destinationChanged: false)
    #expect(held)
    let run = Task {
      await h.manager.runExport(
        context: ExportRunContext(
          source: .autoSync, visibility: .background, scope: .favoritesFull, selection: .edited))
    }
    let returned = await finished(run)
    #expect(returned)
    if !returned { h.manager.cancelAndClear() }
    let result = await run.value
    #expect(result.result == .failed)
    #expect(h.manager.activeRunContext == nil)
    h.destination.scopedAccessAvailable = true
    // The true case is the control. The false case calls the method used by ImportView Retry.
    if usingGuard { h.manager.startImportForConfirmedSameFolder() } else { h.manager.startImport() }
    await h.manager.waitForImportCompletion()
    #expect(h.manager.previousBackupMissing)
    #expect(h.timeline.exportInfo(assetId: "old") != nil)
    await h.cleanup()
  }
}
