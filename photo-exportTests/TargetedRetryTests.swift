import Foundation
import Testing

@testable import Photo_Export

@MainActor @Suite(.timeLimit(.minutes(2)))
struct TargetedRetryTests {
  private func fixture() async -> ExportManagerHarness {
    let h = await ExportManagerHarness(label: "RetryOne", destinationId: "A")
    h.manager.livePhotosPairedExport = true
    let asset = TestAssetFactory.makeAsset(id: "live", isLivePhoto: true)
    h.photoLib.favoritesAssets = [asset]
    h.photoLib.resourcesByAssetId["live"] = [
      .init(type: .photo, originalFilename: "NEW.JPG"),
      .init(type: .pairedVideo, originalFilename: "NEW.MOV"),
    ]
    let place = ExportPlacement.favorites()
    h.collectionStore.upsertPlacement(place)
    h.collectionStore.markVariantExported(
      assetId: "live", placement: place, variant: .original,
      filename: "IMG_1234.JPG", exportedAt: Date())
    for id in ["live", "other"] {
      h.collectionStore.markVariantFailed(
        assetId: id, placement: place,
        variant: .originalPairedVideo, error: "Network", at: Date())
    }
    return h
  }

  private func close(_ h: ExportManagerHarness) {
    h.manager.cancelAndClear()
    h.store.drainSynchronously()
    h.collectionStore.drainSynchronously()
    h.dest.cleanup()
    try? FileManager.default.removeItem(at: h.storeRoot)
  }

  private func target(_ h: ExportManagerHarness) throws -> RetryTarget {
    let rows = ExportIssuesProjection.snapshot(
      destinationId: "A", timeline: h.store, collections: h.collectionStore,
      retryState: h.manager.retryScheduler?.currentRetryState ?? .empty,
      retryDestinationId: h.manager.retryScheduler?.currentRetryDestinationId
    ).rows
    let row = try #require(rows.first { $0.assetId == "live" })
    return try #require(RetryTarget(row, manager: h.manager))
  }

  @Test func metadataRefreshPreservesTargetUntilAttemptOrDestinationChanges() async throws {
    let h = await fixture()
    defer { close(h) }
    let initial = try target(h)
    let enriched = initial.issue.enriched(
      with: .init(creationDate: Date(), originalFilename: "IMG.JPG"))
    let current = try #require(RetryTarget(enriched, manager: h.manager))
    #expect(current.isCurrent())
    h.collectionStore.markVariantFailed(
      assetId: "live", placement: .favorites(), variant: .originalPairedVideo,
      error: "Different failure", at: Date().addingTimeInterval(10))
    #expect(!current.isCurrent())
    #expect(RetryTarget(enriched, manager: h.manager) == nil)
    let newer = try target(h)
    #expect(newer.isCurrent())
    await h.collectionStore.configureAndWait(for: "B")
    #expect(!newer.isCurrent())
  }

  private func saved(_ h: ExportManagerHarness, _ id: String = "live") -> [ExportVariant:
    ExportVariantRecord]
  {
    h.manager.recordStoreRouter.variants(forAssetId: id, placement: .favorites())
  }

  private func retryPair(_ h: ExportManagerHarness) throws -> [RetryTarget] {
    h.collectionStore.markVariantFailed(
      assetId: "live", placement: .favorites(), variant: .original, error: "Network", at: Date())
    let rows = ExportIssuesProjection.snapshot(
      destinationId: "A", timeline: h.store, collections: h.collectionStore,
      retryState: .empty, retryDestinationId: nil
    ).rows
    let pair = rows.filter { $0.assetId == "live" && $0.id.source != .timeline }
      .compactMap { RetryTarget($0, manager: h.manager) }
    try #require(pair.count == 2)
    return pair.sorted { $0.variant == .original && $1.variant != .original }
  }

  @Test(arguments: ["appendFails", "appendStopped", "retryFails"])
  func retryFeedbackBelongsOnlyToSelectedFiles(_ outcome: String) async throws {
    let h = await fixture()
    let gate = AsyncCheckpoint()
    try await withCleanup {
      let manager = h.manager
      let writer = h.writer
      let retryFails = outcome == "retryFails"
      let expected: ExportManager.RetryFeedback = retryFails ? .failed : .complete
      let choice = try target(h)
      manager.queueCoordinator.pause()
      try #require(manager.retryFailures([choice]))
      for task in manager.currentPreparationTasks { await task.value }
      h.photoLib.favoritesAssets.append(TestAssetFactory.makeAsset(id: "other", isLivePhoto: true))
      h.photoLib.resourcesByAssetId["other"] = h.photoLib.resourcesByAssetId["live"]
      writer.checkpoint = gate
      writer.writeHook = { [weak writer] _ in
        if let id = writer?.writeCalls.last?.assetId, id == (retryFails ? "live" : "other") {
          throw CocoaError(.fileWriteUnknown)
        }
      }
      manager.startExportFavorites()
      for task in manager.currentPreparationTasks { await task.value }
      manager.resume()
      try #require(await gate.waitForEnter(count: 1))
      #expect(writer.writeCalls.first?.assetId == "live")
      #expect(manager.retryFeedback == .running)
      await gate.release()
      try #require(await gate.waitForEnter(count: 2))
      #expect(writer.writeCalls.last?.assetId == "other")
      #expect(manager.retryFeedback(for: "A") == expected)
      #expect(manager.retryFeedback(for: "B") == nil)
      let task = manager.currentTask
      if outcome == "appendStopped" {
        manager.stopQueue { manager.cancelAndClear(destinationChanged: false) }
      }
      await gate.releaseAll()
      await task?.value
      try #require(await eventually("append settled") { !manager.hasActiveExportWork })
      #expect(manager.retryFeedback == expected)
      let last = try #require(manager.lastExport.current("A"))
      if outcome == "appendStopped" {
        #expect(last.stopped)
      } else {
        #expect(last.failed == 1)
        #expect(manager.progressState.manualSummary?.failedCount == 1)
      }
    } cleanup: {
      await gate.releaseAll()
      await h.manager.currentTask?.value
      close(h)
    }
  }

  @Test func skippedTargetWaitsForOutstandingRetry() async throws {
    let h = await fixture()
    let gate = AsyncCheckpoint()
    try await withCleanup {
      let rows = ExportIssuesProjection.snapshot(
        destinationId: "A", timeline: h.store, collections: h.collectionStore,
        retryState: .empty, retryDestinationId: nil
      ).rows
      let missing = try #require(rows.first { $0.assetId == "other" })
      let skipped = try #require(RetryTarget(missing, manager: h.manager))
      let live = try target(h)
      h.photoLib.missingAssetIds.insert("other")
      h.writer.checkpoint = gate
      try #require(h.manager.retryFailures([skipped, live]))
      try #require(await gate.waitForEnter(count: 1))
      #expect(h.manager.retryFeedback == .running)
      await gate.releaseAll()
      try #require(await eventually("skip and retry settled") { !h.manager.hasActiveExportWork })
      #expect(h.manager.retryFeedback == .skipped)
    } cleanup: {
      await gate.releaseAll()
      await h.manager.currentTask?.value
      close(h)
    }
  }

  @Test func unavailableRetryPairSkipsOneItemWithoutProcessingIt() async throws {
    let h = await fixture()
    defer { close(h) }
    let pair = try retryPair(h)
    h.photoLib.missingAssetIds.insert("live")
    try #require(h.manager.retryFailures(pair))
    try #require(await eventually("unavailable pair skipped") { !h.manager.hasActiveExportWork })
    #expect(h.writer.writeCalls.isEmpty)
    let last = try #require(h.manager.lastExport.current("A"))
    #expect(last.isValid(for: "A"))
    #expect(last.unfinished == 1)
    #expect(last.groups.first?.state == .deferred)
    #expect(last.groups.first?.skipped == 1)
    #expect(last.groups.first?.processed == 0)
    #expect(last.groups.first?.admitted == 0)
    #expect(h.manager.progressState.manualSummary?.completedCount == 0)
  }

  @Test func retryPairKeepsOtherPlacementsAndRegularAppendsSeparate() async throws {
    let h = await fixture()
    defer { close(h) }
    let pair = try retryPair(h)
    h.store.markVariantFailed(
      assetId: "live", variant: .original, error: "Network", at: Date(),
      placement: .timeline(year: 2026, month: 9))
    let rows = ExportIssuesProjection.snapshot(
      destinationId: "A", timeline: h.store, collections: h.collectionStore,
      retryState: .empty, retryDestinationId: nil
    ).rows
    let timeline = try #require(rows.first { $0.id.source == .timeline })
    let batch = UUID()
    func request(_ issue: ExportIssue?) -> ExportRequest {
      let request = ExportRequest(
        batchID: batch, source: .manual, generation: 1,
        store: issue?.id.source == .timeline ? .timeline : .collection,
        destinationID: "A", root: h.dest.rootURL, settings: pair[0].settings)
      request.retryIssue = issue
      return request
    }
    let still = request(pair[0].issue)
    let other = request(timeline)
    let movie = request(pair[1].issue)
    let regular = request(nil)
    for item in [still, other, regular] {
      item.admit(jobs: 1, alreadyComplete: 0, deferred: 0)
      item.finishScan(failed: false)
      let effects = ExportJobEffects()
      effects.wrote = true
      item.settle(effects)
    }
    movie.admit(jobs: 0, alreadyComplete: 0, deferred: 1)
    movie.finishScan(failed: false)
    let receipt = try #require(QueueReceipt(requests: [still, other, movie, regular], active: nil))
    #expect(receipt.groups.map(\.id) == [still.id, other.id, regular.id])
    #expect(receipt.groups.first?.state == .deferred)
    #expect(receipt.groups.first?.written == 0)
    #expect(receipt.groups.first?.deferred == 1)
    #expect(receipt.groups.dropFirst().allSatisfy { $0.written == 1 })
  }

  @Test(arguments: [0, 1, 2])
  func retryPairCountsOneItemAndKeepsEachFailure(failures: Int) async throws {
    let h = await fixture()
    defer { close(h) }
    let writer = h.writer
    writer.writeHook = { [weak writer] _ in
      if let count = writer?.writeCalls.count, count > 2 - failures {
        throw CocoaError(.fileWriteUnknown)
      }
    }
    let pair = try retryPair(h)
    try #require(h.manager.retryFailures(pair))
    try #require(await eventually("pair finished") { !h.manager.hasActiveExportWork })
    #expect(writer.writeCalls.count == 2)
    #expect(saved(h).values.filter { $0.status == .done }.count == 2 - failures)
    let summary = try #require(h.manager.progressState.manualSummary)
    #expect(summary.completedCount == 1)
    #expect(summary.failedCount == min(1, failures))
    #expect(summary.exportedCount == (failures == 0 ? 1 : 0))
    let last = try #require(h.manager.lastExport.current("A"))
    #expect(last.isValid(for: "A"))
    #expect(last.groups.count == 1)
    #expect(last.failed == min(1, failures))
    #expect(last.written == (failures == 0 ? 1 : 0))
    #expect(last.groups.first?.partial == (failures == 1 ? 1 : 0))
    #expect((last.groups.first?.attempts ?? []).count == failures)
    let history = LastExportHistory(root: h.storeRoot)
    history.finish(h.manager.exportRequests)
    await history.flush()
    let reloaded = await LastExportHistory(root: h.storeRoot).load("A")
    #expect(reloaded?.groups == last.groups)
  }

  @Test func retryPairRemainsOnePendingItemUntilBothVersionsFinish() async throws {
    let h = await fixture()
    let gate = AsyncCheckpoint()
    try await withCleanup {
      let pair = try retryPair(h)
      h.writer.checkpoint = gate
      let manager = h.manager
      try #require(manager.retryFailures(pair))
      let first = try #require(manager.exportRequests.first?.id)
      #expect(manager.progressState.currentReceipt?.groups.count == 1)
      try #require(await gate.waitForEnter(count: 1))
      await gate.release()
      try #require(await gate.waitForEnter(count: 2))
      manager.progressState.flushPresentation()
      let display = manager.progressState.presentation
      #expect(display.totalJobsEnqueued == 1)
      #expect(display.totalJobsCompleted == 0)
      #expect(display.receipt?.current?.id == first)
      #expect(display.receipt?.remaining == 1)
      #expect(display.receipt?.processed == 0)
      #expect(manager.retryFeedback == .running)
      let task = manager.currentTask
      manager.stopQueue { manager.cancelAndClear(destinationChanged: false) }
      await gate.releaseAll()
      await task?.value
      let last = try #require(manager.lastExport.current("A"))
      #expect(last.isValid(for: "A"))
      #expect(last.stopped)
      #expect(last.unfinished == 1)
      #expect(manager.retryFeedback == .stopped)
      #expect(last.written == 0)
    } cleanup: {
      await gate.releaseAll()
      await h.manager.currentTask?.value
      close(h)
    }
  }

  @Test(arguments: [false, true])
  func onlyMotionUsesRecordedStemAndLeavesOtherFailuresAlone(fails: Bool) async throws {
    let h = await fixture()
    defer { close(h) }
    let prior = saved(h)
    let other = saved(h, "other")
    let settings = ExportSettingsSnapshot(manager: h.manager)
    if fails { h.writer.writeError = CocoaError(.fileWriteUnknown) }
    let selection = try target(h)
    #expect(h.manager.retryFailures([selection]))
    try #require(await eventually("Retry finishes") { !h.manager.hasActiveExportWork })
    #expect(h.writer.writeCalls.map(\.assetId) == ["live"])
    #expect(h.writer.writeCalls.first?.resource.type == .pairedVideo)
    #expect(h.photoLib.fetchAssetsCalls.isEmpty)
    #expect(saved(h, "other") == other)
    #expect(saved(h)[.original] == prior[.original])
    let output = try #require(saved(h)[.originalPairedVideo])
    #expect(output.status == (fails ? .failed : .done))
    if !fails { #expect(output.filename?.lowercased() == "img_1234.mov") }
    #expect(ExportSettingsSnapshot(manager: h.manager) == settings)
    #expect(!h.manager.retryFailures([selection]))
    #expect(h.writer.writeCalls.count == 1)
  }

  @Test(arguments: [false, true])
  func retryOriginalRetainsEditedCompanionNaming(interrupt: Bool) async throws {
    let h = await ExportManagerHarness(label: "RetryOriginal", destinationId: "A")
    defer { close(h) }
    h.manager.versionSelection = .editedWithOriginals
    h.photoLib.favoritesAssets = [TestAssetFactory.makeAsset(id: "live", hasAdjustments: true)]
    h.photoLib.resourcesByAssetId["live"] = [
      .init(type: .photo, originalFilename: "IMG.JPG"),
      .init(type: .fullSizePhoto, originalFilename: "IMG.JPG"),
    ]
    let place = ExportPlacement.favorites()
    h.collectionStore.upsertPlacement(place)
    h.collectionStore.markVariantExported(
      assetId: "live", placement: place, variant: .edited, filename: "IMG.JPG", exportedAt: Date())
    h.collectionStore.markVariantFailed(
      assetId: "live", placement: place, variant: .original, error: "Network", at: Date())
    h.dest.recoveryFolder = RecoveryFolder(volume: "test", file: 42, bytes: nil)
    if interrupt { h.writer.writeError = CocoaError(.fileWriteOutOfSpace) }
    let selected = try target(h)
    try #require(h.manager.retryFailures([selected]))
    if interrupt {
      for task in h.manager.currentPreparationTasks { await task.value }
      await h.manager.currentTask?.value
      await h.manager.recovery.settlement?.value
      try #require(h.manager.recovery.reason == .full)
      h.writer.writeError = nil
      await h.manager.checkRecovery(resume: false)
      await h.manager.checkRecovery(resume: true)
      try #require(!h.manager.recovery.isHolding)
    }
    await h.manager.waitForQueueDrained()
    #expect(saved(h)[.edited]?.filename == "IMG.JPG")
    #expect(saved(h)[.original]?.filename?.lowercased() == "img_orig.jpg")
    #expect(h.writer.writeCalls.allSatisfy { $0.resource.type == .photo })
  }

  @Test func interruptedRetrySurvivesHistoryReloadWithoutWidening() async throws {
    let h = await fixture()
    defer { close(h) }
    h.dest.recoveryFolder = RecoveryFolder(volume: "test", file: 42, bytes: nil)
    h.writer.writeError = CocoaError(.fileWriteOutOfSpace)
    let selected = try target(h)
    try #require(h.manager.retryFailures([selected]))
    for task in h.manager.currentPreparationTasks { await task.value }
    await h.manager.currentTask?.value
    await h.manager.recovery.settlement?.value
    try #require(h.manager.recovery.reason == .full)
    await h.collectionStore.configureAndWait(for: nil)
    await h.collectionStore.configureAndWait(for: "A")
    h.writer.writeError = nil
    await h.manager.checkRecovery(resume: false)
    await h.manager.checkRecovery(resume: true)
    try #require(!h.manager.recovery.isHolding)
    await h.manager.waitForQueueDrained()
    #expect(saved(h)[.original]?.filename == "IMG_1234.JPG")
    #expect(saved(h)[.originalPairedVideo]?.filename?.lowercased() == "img_1234.mov")
    #expect(h.writer.writeCalls.map(\.resource.type) == [.pairedVideo, .pairedVideo])
  }

  @Test func stopDuringStagingKeepsOriginalFailedAttempt() async throws {
    let h = await fixture()
    defer { close(h) }
    let prior = saved(h)
    let gate = AsyncCheckpoint()
    h.writer.checkpoint = gate
    let selection = try target(h)
    #expect(h.manager.retryFailures([selection]))
    let entered = await gate.waitForEnter(count: 1)
    let task = h.manager.currentTask
    h.manager.cancelAndClear()
    await gate.releaseAll()
    await task?.value
    #expect(entered)
    #expect(saved(h) == prior)
  }

  @Test(arguments: ["resolved", "newer", "gone", "settings", "removed"])
  func staleOrUnavailableSelectionDoesNotWrite(change: String) async throws {
    let h = await fixture()
    defer { close(h) }
    let selection = try target(h)
    let place = ExportPlacement.favorites()
    h.manager.queueCoordinator.pause()
    #expect(h.manager.retryFailures([selection]))
    for task in h.manager.currentPreparationTasks { await task.value }
    switch change {
    case "resolved":
      h.collectionStore.markVariantExported(
        assetId: "live", placement: place, variant: .originalPairedVideo, filename: "now.mov",
        exportedAt: Date())
    case "newer":
      h.collectionStore.markVariantFailed(
        assetId: "live", placement: place, variant: .originalPairedVideo, error: "New", at: Date())
    case "gone": h.photoLib.missingAssetIds.insert("live")
    case "removed":
      h.photoLib.assetsByAlbumLocalId["other"] = h.photoLib.favoritesAssets
      h.photoLib.favoritesAssets = []
    default: h.manager.livePhotosPairedExport = false
    }
    let before = saved(h)
    h.manager.resume()
    try #require(await eventually("Stale retry finishes") { !h.manager.hasActiveExportWork })
    #expect(h.writer.writeCalls.isEmpty)
    #expect(saved(h) == before)
    #expect(h.manager.retryFeedback != nil)
  }

  @Test(arguments: [false, true])
  func retryStillUsesSavedMotionWithoutSplittingOrReplacing(conflict: Bool) async throws {
    let h = await fixture()
    defer { close(h) }
    let place = ExportPlacement.favorites()
    let dir = h.dest.rootURL.appendingPathComponent(place.relativePath)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let still = dir.appendingPathComponent("IMG_1234.JPG")
    let movie = dir.appendingPathComponent("IMG_1234.MOV")
    try Data([1]).write(to: movie)
    if conflict { try Data([2]).write(to: still) }
    h.collectionStore.markVariantExported(
      assetId: "live", placement: place, variant: .originalPairedVideo,
      filename: movie.lastPathComponent, exportedAt: Date())
    h.collectionStore.markVariantFailed(
      assetId: "live", placement: place, variant: .original, error: "Missing", at: Date())
    let selection = try target(h)
    #expect(h.manager.retryFailures([selection]))
    try #require(await eventually("Still retry finishes") { !h.manager.hasActiveExportWork })
    #expect(try Data(contentsOf: movie) == Data([1]))
    #expect(h.writer.writeCalls.count == (conflict ? 0 : 1))
    #expect(saved(h)[.original]?.status == (conflict ? .failed : .done))
    if conflict {
      #expect(try Data(contentsOf: still) == Data([2]))
    } else {
      #expect(saved(h)[.original]?.filename == still.lastPathComponent)
    }
  }

  @Test func restoredSummaryMatchesOnlyItsPersistedAttempt() async throws {
    let h = await fixture()
    defer { close(h) }
    let prior = try target(h)
    let record = try #require(saved(h)[.originalPairedVideo])
    let attempt = FailedAttempt(
      assetID: "live", placement: .favorites(), variant: .originalPairedVideo, record: record)
    try await h.collectionStore.flush()
    await h.collectionStore.configureAndWait(for: "B")
    await h.collectionStore.configureAndWait(for: "A")
    #expect(!prior.isCurrent())
    #expect(attempt.target(for: h.manager, destination: "A") != nil)
    h.collectionStore.markVariantFailed(
      assetId: "live", placement: .favorites(), variant: .originalPairedVideo,
      error: "Network", at: try #require(record.failureDate).addingTimeInterval(0.001))
    #expect(attempt.target(for: h.manager, destination: "A") == nil)
  }

  @Test(arguments: ["same", "rename", "move", "removed"])
  func checkAlbumPlacementBeforeWriting(change: String) async throws {
    let h = await fixture()
    defer { close(h) }
    var album = PhotoCollectionDescriptor(
      id: "album", localIdentifier: "album", title: "Summer",
      kind: .album, pathComponents: [], children: [])
    let place = try ExportPlacementResolver().placement(
      for: .album(collectionId: "album"),
      collections: [album], existingPlacements: [])
    h.photoLib.assetsByAlbumLocalId["album"] = h.photoLib.favoritesAssets
    h.collectionStore.upsertPlacement(place)
    h.collectionStore.markVariantFailed(
      assetId: "live", placement: place, variant: .original, error: "Network", at: Date())
    let record = try #require(
      h.collectionStore.exportInfo(assetId: "live", placement: place)?.variants[.original])
    let attempt = FailedAttempt(
      assetID: "live", placement: place, variant: .original, record: record)
    let selection = try #require(attempt.target(for: h.manager, destination: "A"))
    album = PhotoCollectionDescriptor(
      id: "album", localIdentifier: "album",
      title: change == "rename" ? "Fall" : "Summer", kind: .album,
      pathComponents: change == "move" ? ["Moved"] : [], children: [])
    h.photoLib.collectionTree = change == "removed" ? [] : [album]
    #expect(h.manager.retryFailures([selection]))
    try #require(await eventually("Album retry finishes") { !h.manager.hasActiveExportWork })
    #expect(h.writer.writeCalls.count == (change == "same" ? 1 : 0))
  }

  @Test(arguments: [ExportVariant.originalPairedVideo, .editedPairedVideo])
  func disabledPairingRejectsWholeSelectionBeforeScanning(_ variant: ExportVariant) async throws {
    let h = await fixture()
    defer { close(h) }
    h.manager.livePhotosPairedExport = false
    h.manager.versionSelection = .edited
    for version in [ExportVariant.original, variant] {
      h.collectionStore.markVariantFailed(
        assetId: "live", placement: .favorites(), variant: version, error: "Network", at: Date())
    }
    let prior = saved(h)
    func attempt(_ version: ExportVariant) throws -> FailedAttempt {
      FailedAttempt(
        assetID: "live", placement: .favorites(), variant: version,
        record: try #require(prior[version]))
    }
    let still = try #require(try attempt(.original).target(for: h.manager, destination: "A"))
    let motion = try attempt(variant)
    let blocked = try #require(motion.target(for: h.manager, destination: "A"))
    #expect(still.isCurrent())
    #expect(!blocked.isCurrent())
    #expect(blocked.unavailableReason?.contains("Settings → Advanced") == true)
    #expect(!h.manager.retryFailures([still, blocked]))
    #expect(!h.manager.retryFailures([blocked, still]))
    if h.manager.hasActiveExportWork { await h.manager.waitForQueueDrained() }
    #expect(h.manager.exportRequests.isEmpty)
    #expect(h.writer.writeCalls.isEmpty)
    #expect(saved(h) == prior)
    h.manager.livePhotosPairedExport = true
    let enabled = try #require(motion.target(for: h.manager, destination: "A"))
    #expect(enabled.isCurrent())
    h.manager.livePhotosPairedExport = false
    let restored = try #require(enabled.refreshed(for: h.manager))
    #expect(restored.isCurrent())
  }

  @Test func sharedAlbumsCannotRetryAnotherVersion() async throws {
    let h = await fixture()
    defer { close(h) }
    let place = ExportPlacement(
      kind: .sharedAlbum, id: "shared", displayName: "Shared",
      collectionLocalIdentifier: "shared", relativePath: "Collections/Shared Albums/Shared/",
      createdAt: Date())
    h.collectionStore.upsertPlacement(place)
    for variant in ExportVariant.allCases {
      h.collectionStore.markVariantFailed(
        assetId: "live", placement: place, variant: variant, error: "Network", at: Date())
      let record = try #require(
        h.collectionStore.exportInfo(assetId: "live", placement: place)?.variants[variant])
      let attempt = FailedAttempt(
        assetID: "live", placement: place, variant: variant, record: record)
      let choice = try #require(attempt.target(for: h.manager, destination: "A"))
      #expect(choice.isCurrent() == (variant == .original))
      if variant != .original {
        #expect(choice.unavailableReason?.contains("Shared Albums") == true)
      }
    }
  }

  @Test func firstTimelineFailureKeepsTheMonthBeforeWriting() async throws {
    let h = await fixture()
    defer { close(h) }
    let month = ExportPlacement.timeline(year: 2024, month: 8)
    h.manager.recordStoreRouter.markVariantFailed(
      assetId: "live", placement: month, variant: .original,
      error: "No access", at: Date())
    let info = try #require(h.store.exportInfo(assetId: "live"))
    #expect(info.year == 2024)
    #expect(info.month == 8)
    let attempt = FailedAttempt(
      assetID: "live", placement: month, variant: .original,
      record: try #require(info.variants[.original]))
    #expect(attempt.target(for: h.manager, destination: "A") != nil)
  }

  @Test(arguments: ["off", "disabledScope", "failed", "newer", "stop"])
  func manualRetryHonorsOtherDeadlinesAndNewerAttempts(mode: String) async throws {
    let h = await fixture()
    defer { close(h) }
    let builder = FakeAutoSyncEnvironmentBuilder()
    let scheduler = AutoSyncManager()
    var state = AutoSyncRetryState.empty
    for id in ["live", "other"] {
      let date = try #require(saved(h, id)[.originalPairedVideo]?.failureDate)
      state.recordFailure(
        scope: .favorites, assetId: id, variant: .originalPairedVideo,
        category: .iCloudTransient, errorSignature: "network", at: date,
        nextEligibleAt: date.addingTimeInterval(3600))
    }
    try builder.retryStore.save(state, destinationId: "A")
    builder.userDefaults.set(mode != "off", forKey: AutoSyncManager.enabledDefaultsKey)
    builder.destination.subject.send(
      .init(stableId: "A", fingerprint: nil, isAvailable: true, safety: .safe))
    builder.scopes.subject.send(.init(timeline: true))
    scheduler.attach(to: builder.environment)
    h.manager.retryScheduler = scheduler
    let choice = try target(h)
    try #require(choice.issue.retry != nil)
    let gate = AsyncCheckpoint()
    h.writer.checkpoint = gate
    if mode == "failed" { h.writer.writeError = CocoaError(.fileWriteUnknown) }
    #expect(h.manager.retryFailures([choice]))
    let entered = await gate.waitForEnter(count: 1)
    #expect(builder.retryStore.load(destinationId: "A") == state)
    if mode == "newer" {
      state.recordFailure(
        scope: .favorites, assetId: "live", variant: .originalPairedVideo,
        category: .iCloudTransient, errorSignature: "later", at: Date(), nextEligibleAt: nil)
      try builder.retryStore.save(state, destinationId: "A")
    }
    let task = h.manager.currentTask
    if mode == "stop" { h.manager.cancelAndClear() }
    await gate.releaseAll()
    await task?.value
    try #require(entered)
    try #require(await eventually("Manual retry finished") { !h.manager.hasActiveExportWork })
    if mode == "off" || mode == "disabledScope" {
      state.removeEntry(scope: .favorites, assetId: "live", variant: .originalPairedVideo)
    }
    #expect(builder.retryStore.load(destinationId: "A") == state)
    #expect(scheduler.isEnabled == (mode != "off"))
    #expect(builder.exportRunner.receivedContexts.isEmpty)
  }

  @Test(arguments: ["success", "reload", "newer", "replaced"])
  func repeatedManualRetryClearsOnlyAnOlderUnchangedDeadline(_ mode: String) async throws {
    let h = await fixture()
    defer { close(h) }
    let builder = FakeAutoSyncEnvironmentBuilder()
    let scheduler = AutoSyncManager()
    let original = Date().addingTimeInterval(-60)
    var state = AutoSyncRetryState.empty
    for id in ["live", "other"] {
      h.collectionStore.markVariantFailed(
        assetId: id, placement: .favorites(), variant: .originalPairedVideo,
        error: "Network", at: original)
      state.recordFailure(
        scope: .favorites, assetId: id, variant: .originalPairedVideo,
        category: .iCloudTransient, errorSignature: "network", at: original,
        nextEligibleAt: original.addingTimeInterval(3600))
    }
    try builder.retryStore.save(state, destinationId: "A")
    builder.userDefaults.set(true, forKey: AutoSyncManager.enabledDefaultsKey)
    builder.destination.subject.send(
      .init(stableId: "A", fingerprint: nil, isAvailable: true, safety: .safe))
    builder.scopes.subject.send(.init(timeline: true, favorites: true))
    scheduler.attach(to: builder.environment)
    h.manager.retryScheduler = scheduler
    let first = try target(h)
    try #require(first.issue.retry != nil)
    h.writer.writeError = CocoaError(.fileWriteUnknown)
    try #require(h.manager.retryFailures([first]))
    try #require(await eventually("first retry failed") { !h.manager.hasActiveExportWork })
    #expect(builder.retryStore.load(destinationId: "A") == state)
    if mode == "reload" {
      try await h.collectionStore.flush()
      await h.collectionStore.configureAndWait(for: nil)
      await h.collectionStore.configureAndWait(for: "A")
    } else if mode == "newer" {
      // This failed record predates the scheduler entry already present at selection.
      h.collectionStore.markVariantFailed(
        assetId: "live", placement: .favorites(), variant: .originalPairedVideo,
        error: "Earlier failure", at: original.addingTimeInterval(-10))
    }
    h.writer.writeError = nil
    let second = try target(h)
    #expect(second.issue.retry == nil)
    let gate = AsyncCheckpoint()
    h.writer.checkpoint = gate
    try await withCleanup {
      try #require(h.manager.retryFailures([second]))
      try #require(await gate.waitForEnter(count: 1))
      #expect(builder.retryStore.load(destinationId: "A") == state)
      if mode == "replaced" {
        state.recordFailure(
          scope: .favorites, assetId: "live", variant: .originalPairedVideo,
          category: .iCloudTransient, errorSignature: "replacement",
          at: original.addingTimeInterval(1), nextEligibleAt: nil)
        try builder.retryStore.save(state, destinationId: "A")
      }
    } cleanup: {
      await gate.releaseAll()
      await h.manager.currentTask?.value
    }
    try #require(await eventually("second retry finished") { !h.manager.hasActiveExportWork })
    #expect(saved(h)[.originalPairedVideo]?.status == .done)
    if mode == "success" || mode == "reload" {
      state.removeEntry(scope: .favorites, assetId: "live", variant: .originalPairedVideo)
      #expect(scheduler.currentRetryState == state)
    }
    #expect(builder.retryStore.load(destinationId: "A") == state)
    #expect(builder.exportRunner.receivedContexts.isEmpty)
  }

  @Test func normalAppendStillPrunesItsOwnResolvedFailure() async throws {
    let h = await fixture()
    defer { close(h) }
    let other = TestAssetFactory.makeAsset(id: "other", isLivePhoto: true)
    h.photoLib.favoritesAssets.append(other)
    h.photoLib.resourcesByAssetId["other"] = h.photoLib.resourcesByAssetId["live"]
    let choice = try target(h)
    h.manager.queueCoordinator.pause()
    #expect(h.manager.retryFailures([choice]))
    h.manager.startExportFavorites()
    for task in h.manager.currentPreparationTasks { await task.value }
    h.manager.resume()
    try #require(await eventually("Appended scope finishes") { !h.manager.hasActiveExportWork })
    #expect(saved(h, "other")[.originalPairedVideo]?.status == .done)
    #expect(
      h.manager.isRetryVariantDone(
        scope: .favorites, assetId: "other", variant: .originalPairedVideo))
    #expect(
      !h.manager.isRetryVariantDone(
        scope: .favorites, assetId: "live", variant: .originalPairedVideo))
  }
}
