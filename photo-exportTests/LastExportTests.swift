import Foundation
import Testing

@testable import Photo_Export

@MainActor @Suite(.timeLimit(.minutes(2)))
struct LastExportTests {
  private func request(_ id: String, _ source: ExportRunSource = .manual) -> ExportRequest {
    let request = ExportRequest(
      batchID: UUID(), source: source, generation: 1, store: .timeline,
      destinationID: id, root: URL(fileURLWithPath: "/Volumes/\(id)"),
      settings: .init(selection: .edited))
    request.admit(jobs: 2, alreadyComplete: 1, deferred: 0, shared: 3)
    let written = ExportJobEffects()
    written.wrote = true
    request.settle(written)
    request.finishScan(failed: false)
    return request
  }

  @Test func terminalAfterSwitchStaysWithSubmittedDriveAndSurvivesRelaunch() async throws {
    let root = TestScratch.directory("LastExport")
    let history = LastExportHistory(root: root)
    let a = request("A")
    let b = request("B")
    b.interrupt()
    history.finish([b])
    let partial = ExportJobEffects()
    partial.wrote = true
    partial.failures.insert(.edited)
    a.settle(partial)
    history.finish([a])
    let first = try #require(await history.load("A"))
    #expect(first.written == 1 && first.failed == 1 && first.unfinished == 0)
    #expect(first.alreadyPresent == 1)
    #expect(first.groups.first?.partial == 1)
    let other = try #require(await history.load("B"))
    #expect(other.id == b.batchID && other.stopped && other.unfinished == 1)
    let latest = request("A")
    latest.interrupt()
    history.finish([latest])
    await history.flush()
    let fresh = LastExportHistory(root: root)
    #expect(await fresh.load("A")?.id == latest.batchID)
    #expect(await fresh.load("B") == other)
    #expect(await fresh.load("C") == nil)
    #expect(await fresh.load("../A") == nil)
  }

  @Test func preservesEarlierAutomaticScopeAndSkipsIdleChecks() async throws {
    let history = LastExportHistory()
    let first = request("A", .autoSync)
    let failed = ExportJobEffects()
    failed.failures.insert(.original)
    first.settle(failed)
    let second = request("A", .autoSync)
    let written = ExportJobEffects()
    written.wrote = true
    second.settle(written)
    let batch = UUID()
    history.beginScope(run: first.batchID, batch: batch)
    history.finish([first])
    history.beginScope(run: second.batchID, batch: batch)
    history.finish([second])
    let idle = ExportRequest(
      batchID: UUID(), source: .autoSync, generation: 2,
      store: .timeline, destinationID: "A", root: nil, settings: first.settings)
    idle.finishScan(failed: false)
    history.finish([idle])
    let result = try #require(await history.load("A"))
    #expect(result.groups.count == 2 && result.source == .autoSync)
    #expect(result.written == 3 && result.failed == 1)
    #expect(result.alreadyPresent == 2 && result.unfinished == 0)
  }

  @Test(arguments: [false, true])
  func orderOfIdleAndActiveScopesDoesNotChangeTheTotals(coveredFirst: Bool) async throws {
    let history = LastExportHistory()
    let batch = UUID()
    let covered = ExportRequest(
      batchID: UUID(), source: .autoSync, generation: 1,
      store: .timeline, destinationID: "A", root: URL(fileURLWithPath: "/Volumes/A"),
      settings: .init(selection: .edited))
    covered.admit(jobs: 0, alreadyComplete: 80, deferred: 1)
    covered.finishScan(failed: false)
    let active = request("A", .autoSync)
    active.settle(ExportJobEffects())
    for item in (coveredFirst ? [covered, active] : [active, covered]) {
      history.beginScope(run: item.batchID, batch: batch)
      history.finish([item])
    }
    let report = try #require(await history.load("A"))
    #expect(report.groups.count == 2)
    #expect(report.alreadyPresent == 82 && report.written == 1 && report.unfinished == 1)
  }

  @Test func legacyReadDoesNotInventWritesOrChangeAutomaticState() async throws {
    let root = TestScratch.directory("LegacyExport")
    let legacy = FileBackedAutoSyncRunSummaryStore(
      baseDirectoryURL: root.appending(path: "AutoSync/destinations"))
    let context = ExportRunContext(
      source: .autoSync, visibility: .background,
      scope: .favoritesFull, selection: .edited)
    let summary = ExportRunSummary(
      context: context, endedAt: Date(), enqueuedCount: 6,
      completedCount: 5, failedCount: 2, skippedCount: 1, cancelReason: nil, result: .failed)
    let skipped = ExportRunSummary(
      context: context, endedAt: Date(), enqueuedCount: 0,
      completedCount: 0, failedCount: 0, skippedCount: 1, cancelReason: nil, result: .completed)
    #expect(LastExport.previous(skipped, destination: "A").title.contains("skipped"))
    try legacy.save(summary, destinationId: "A")
    let history = LastExportHistory(root: root)
    for _ in 0..<2 {
      let result = try #require(await history.load("A"))
      #expect(result.legacy?.failedCount == 2)
      #expect(result.groups.isEmpty && result.written == nil)
    }
    let manual = request("A")
    manual.interrupt()
    history.finish([manual])
    await history.flush()
    #expect(legacy.load(destinationId: "A") == summary)
    #expect(await history.load("A")?.source == .manual)
  }

  @Test func offlineHistoryIsReadOnlyAndNeverFollowsAnAmbiguousPick() async throws {
    let root = TestScratch.directory("OfflineReceipt")
    let drive = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("OfflineReceipt"),
      bookmarkSaver: { _ in true }, volumeNotificationCenter: NotificationCenter(),
      validationScopeAcquirer: { _ in true }, validationScopeReleaser: { _ in })
    defer { drive.clearSelection() }
    let folder = root.appending(path: "Backup")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(drive.applyFolderSelection(folder, decision: .newDestination))
    await drive.waitForValidation()
    let id = try #require(drive.destinationId)
    let h = await ExportManagerHarness(label: "Offline", destinationId: id)
    defer { h.dest.cleanup() }
    let request = ExportRequest(
      batchID: UUID(), source: .manual, generation: 1, store: .timeline,
      destinationID: id, root: folder, settings: .init(selection: .edited))
    request.interrupt()
    h.manager.lastExport.finish([request])
    let report = try #require(await h.manager.lastExport.load(id))
    #expect(report.canOpen(drive, manager: h.manager))
    let open = DestinationMenuToken(drive)
    try FileManager.default.removeItem(at: folder)
    drive.revalidate()
    #expect(drive.lastExportID == nil)
    await drive.waitForValidation()
    #expect(open != DestinationMenuToken(drive))
    #expect(drive.destinationId == nil && drive.lastExportID == id)
    #expect(!report.canOpen(drive, manager: h.manager))
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try #require(drive.applyFolderSelection(folder, decision: .sameDestination, checkHistory: true))
    await drive.waitForValidation()
    #expect(drive.lastExportID == nil)
    #expect(!report.canOpen(drive, manager: h.manager))
  }

  @Test func damagedReceiptIsNotReplacedByAnUnrelatedAutomaticResult() async throws {
    let root = TestScratch.directory("DamagedReceipt")
    let history = LastExportHistory(root: root)
    let item = request("A")
    item.interrupt()
    history.finish([item])
    await history.flush()
    let file = root.appending(path: "LastExport/A.json")
    let valid = try String(contentsOf: file, encoding: .utf8)
    let corrupt = valid.replacingOccurrences(
      of: "\"history\":1", with: "\"history\":9223372036854775807")
    try Data(corrupt.utf8).write(to: file)
    #expect(await LastExportHistory(root: root).load("A") == nil)
    try Data("invalid".utf8).write(to: file)
    #expect(await LastExportHistory(root: root).load("A") == nil)
  }

  @Test func manualScanFailureAndStopRemainAfterClearingFeedback() async throws {
    let h = await ExportManagerHarness(label: "LastExport", destinationId: "A")
    defer {
      h.manager.cancelAndClear()
      h.dest.cleanup()
    }
    h.photoLib.fetchAssetsError = CocoaError(.fileReadUnknown)
    h.manager.startExportMonth(year: 2025, month: 8)
    for task in h.manager.preparationTasks.values.map(\.task) { await task.value }
    let failure = try #require(await h.manager.lastExport.load("A"))
    #expect(failure.groups.first?.scanIncomplete == true)
    if let summary = h.manager.progressState.manualSummary {
      h.manager.progressState.dismissManualSummary(id: summary.id)
    }
    #expect(await h.manager.lastExport.load("A") == failure)
    h.photoLib.fetchAssetsError = nil
    h.manager.startExportYear(year: 2025)
    h.manager.stopQueue { h.manager.cancelAndClear() }
    let stopped = try #require(await h.manager.lastExport.load("A"))
    #expect(stopped.id != failure.id && stopped.stopped)
    h.manager.cancelAndClear()
    #expect(await h.manager.lastExport.load("A") == stopped)
  }

  @Test(arguments: [false, true])
  func mixedQueueCanStopOrRetryOnlyItsFailedTimelineFiles(stop: Bool) async throws {
    let h = await ExportManagerHarness(label: "MixedLastExport", destinationId: "A")
    let manager = h.manager
    defer {
      manager.cancelAndClear()
      h.store.drainSynchronously()
      h.collectionStore.drainSynchronously()
      h.dest.cleanup()
      try? FileManager.default.removeItem(at: h.storeRoot)
    }

    let date = Calendar.current.date(from: DateComponents(year: 2024, month: 8, day: 12))
    h.photoLib.assetsByYearMonth["2024-08"] = ["a", "b"].map {
      TestAssetFactory.makeAsset(id: $0, creationDate: date)
    }
    h.photoLib.favoritesAssets = [TestAssetFactory.makeAsset(id: "favorite")]
    for id in ["a", "b", "favorite"] {
      h.photoLib.resourcesByAssetId[id] = [.init(type: .photo, originalFilename: "\(id).JPG")]
    }
    h.writer.writeHook = { url in
      if url.path.contains("/2024/08/") { throw URLError(.notConnectedToInternet) }
    }
    manager.queueCoordinator.pause()
    manager.startExportMonth(year: 2024, month: 8)
    manager.startExportFavorites()
    for task in manager.currentPreparationTasks { await task.value }
    let prompt = try #require(ExportCommands.Stop(manager))
    #expect(prompt.remaining(manager) == 3)
    #expect(h.writer.writeCalls.isEmpty)
    let scheduler = AutoSyncManager()
    if stop {
      prompt.confirm(manager, autoSync: scheduler)
      let report = try #require(await manager.lastExport.load("A"))
      #expect(report.stopped && report.unfinished == 3)
      #expect(report.written == 0 && report.failed == 0)
      #expect(h.writer.writeCalls.isEmpty)
      return
    }

    manager.resume()
    try #require(await eventually("Mixed export finishes") { !manager.hasActiveExportWork })
    let report = try #require(await manager.lastExport.load("A"))
    #expect(report.groups.map(\.admitted) == [2, 1])
    #expect(report.written == 1 && report.failed == 2 && report.unfinished == 0)
    #expect(h.writer.writeCalls.count == 3)
    let attempts = report.groups.flatMap { $0.attempts ?? [] }
    let targets = attempts.compactMap { $0.target(for: manager, destination: report.destination) }
    try #require(targets.count == 2)
    h.writer.writeHook = nil
    manager.queueCoordinator.pause()
    try #require(manager.retryFailures(targets))
    prompt.confirm(manager, autoSync: scheduler)
    for task in manager.currentPreparationTasks { await task.value }
    #expect(manager.progressState.currentReceipt?.remaining == 2)
    manager.resume()
    try #require(await eventually("Selected failures finish") { !manager.hasActiveExportWork })
    let retry = try #require(await manager.lastExport.load("A"))
    #expect(retry.id != report.id && retry.failed == 0 && retry.written == 2)
    #expect(h.writer.writeCalls.count == 5)
    #expect(Set(h.writer.writeCalls.suffix(2).map(\.assetId)) == ["a", "b"])
    #expect(attempts.allSatisfy { $0.target(for: manager, destination: "A") == nil })
    #expect(await manager.lastExport.load("B") == nil)
  }
}
