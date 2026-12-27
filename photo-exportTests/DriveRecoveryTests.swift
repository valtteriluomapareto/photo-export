import Foundation
import Testing

@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct DriveRecoveryTests {
  typealias Fixture = DestinationFailureStopTests.Fixture
  let folder = RecoveryFolder(volume: "volume-A", file: 14, bytes: 900_000_000)

  @Test(arguments: [false, true])
  func expandedOutputsStayUnfinishedWhenDriveFills(motion: Bool) async throws {
    let f = await Fixture()
    f.destination.recoveryFolder = folder
    f.manager.versionSelection = .editedWithOriginals
    f.manager.livePhotosPairedExport = true
    let id = f.ids[1]
    f.photos.assetsByYearMonth["2026-9"] = Array(
      try #require(f.photos.assetsByYearMonth["2026-9"]).prefix(2))
    let gate = AsyncCheckpoint()
    f.writer.checkpoint = gate
    f.start()
    await gate.waitForEnter(count: 1)
    let changed = TestAssetFactory.makeAsset(id: id, hasAdjustments: !motion, isLivePhoto: motion)
    f.photos.assetsByYearMonth["2026-9"]?[1] = changed
    f.photos.favoritesAssets[1] = changed
    f.photos.resourcesByAssetId[id] = [
      .init(type: .photo, originalFilename: "IMG.JPG"),
      .init(
        type: motion ? .pairedVideo : .fullSizePhoto,
        originalFilename: motion ? "IMG.MOV" : "IMG.JPG"),
    ]
    let writer = f.writer
    writer.checkpoint = nil
    writer.writeHook = { [weak writer] _ in
      if writer?.writeCalls.count == 3 { throw CocoaError(.fileWriteOutOfSpace) }
    }
    await gate.releaseAll()
    _ = await eventually("expanded output interrupted") {
      f.manager.recovery.isHolding || !f.manager.hasActiveExportWork
    }
    await f.manager.recovery.settlement?.value
    writer.writeHook = nil
    #expect(writer.writeCalls.count == 3)
    #expect(f.variants(id)[.original]?.status == .done)
    #expect(f.variants(id)[motion ? .originalPairedVideo : .edited]?.status != .done)
    #expect(f.manager.recovery.reason == .full)
    #expect(f.manager.queueCount == 1)
    #expect(f.manager.exportRequests.first?.writtenCount == 1)
    #expect(f.manager.lastExport.current("A") == nil)
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    if !f.manager.recovery.isHolding { await f.manager.waitForQueueDrained() }
    #expect(f.manager.lastExport.current("A")?.unfinished == 1)
    #expect(f.manager.progressState.manualSummary?.failureMessage != nil)
    #expect(writer.writeCalls.count == 3)
    await f.close()
  }

  @Test(arguments: [false, true])
  func resumeIgnoresUnrelatedDamagedHistory(collection: Bool) async throws {
    let f = await Fixture(collection: collection)
    try await withCleanup {
      let snapshot =
        collection
        ? ExportRecordStore.Constants.snapshotFileName
        : CollectionExportRecordStore.Constants.snapshotFileName
      if collection {
        await f.timeline.configureAndWait(for: nil)
      } else {
        await f.collections.configureAndWait(for: nil)
      }
      let file = f.root.appendingPathComponent("A").appendingPathComponent(snapshot)
      try Data("damaged".utf8).write(to: file)
      if collection {
        await f.timeline.configureAndWait(for: "A")
        try #require(f.timeline.state == .failed)
      } else {
        await f.collections.configureAndWait(for: "A")
        try #require(f.collections.state == .failed)
      }
      let failedStore: ExportRequest.Store = collection ? .timeline : .collection
      #expect(
        ExportCommands.unavailableReason(f.manager, store: failedStore)
          == ManualExportAvailability.historyUnavailable.unavailableHelp(destinationHelp: ""))
      #expect(ExportCommands.canStart(f.manager, store: collection ? .collection : .timeline))
      f.destination.recoveryFolder = folder
      f.writer.writeError = CocoaError(.fileWriteOutOfSpace)
      f.start()
      for task in f.manager.currentPreparationTasks { await task.value }
      await f.manager.currentTask?.value
      await f.manager.recovery.settlement?.value
      try #require(f.manager.recovery.reason == .full)
      f.writer.writeError = nil
      await f.manager.checkRecovery(resume: false)
      try #require(f.manager.recovery.reason == .ready)
      #expect(f.writer.writeCalls.count == 1)
      await f.manager.checkRecovery(resume: true)
      try #require(!f.manager.recovery.isHolding)
      await f.manager.waitForQueueDrained()
      let directory = f.destination.rootURL.appendingPathComponent(f.placement.relativePath)
      let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
      #expect(names.sorted() == f.ids.map { $0 + ".JPG" })
      if collection {
        try await f.collections.flush()
        let fresh = CollectionExportRecordStore(baseDirectoryURL: f.root)
        await fresh.configureAndWait(for: "A")
        for id in f.ids {
          #expect(
            fresh.exportInfo(assetId: id, placement: f.placement)?.variants[.original]?.status
              == .done)
        }
      } else {
        try await f.timeline.flush()
        let fresh = ExportRecordStore(baseDirectoryURL: f.root)
        await fresh.configureAndWait(for: "A")
        for id in f.ids {
          #expect(fresh.exportInfo(assetId: id)?.variants[.original]?.status == .done)
        }
      }
    } cleanup: {
      await f.close()
    }
  }

  @Test(arguments: [false, true])
  func resumeChecksOnlyUnfinishedPlacements(timelineFinished: Bool) async throws {
    let f = await Fixture()
    let gate = AsyncCheckpoint()
    try await withCleanup {
      let photos = f.photos.favoritesAssets
      f.photos.assetsByYearMonth["2026-9"] = [photos[0]]
      f.photos.favoritesAssets = [photos[1]]
      f.destination.recoveryFolder = folder
      let writer = f.writer
      writer.checkpoint = gate
      writer.writeHook = { [weak writer] _ in
        if writer?.writeCalls.count == (timelineFinished ? 2 : 1) {
          throw CocoaError(.fileWriteOutOfSpace)
        }
      }
      f.start()
      await gate.waitForEnter(count: 1)
      f.manager.startExportFavorites()
      for task in f.manager.currentPreparationTasks { await task.value }
      writer.checkpoint = nil
      await gate.releaseAll()
      _ = await eventually("mixed queue interrupted") {
        f.manager.recovery.isHolding || !f.manager.hasActiveExportWork
      }
      await f.manager.recovery.settlement?.value
      try #require(f.manager.recovery.reason == .full)
      let remaining = timelineFinished ? 1 : 2
      try #require(f.manager.queueCount == remaining)
      writer.writeHook = nil
      await f.manager.checkRecovery(resume: false)
      try #require(f.manager.recovery.reason == .ready)
      // A different destination's history must never supply the bytes for Favorites.
      await f.timeline.configureAndWait(for: "B")
      f.timeline.markVariantExported(
        assetId: f.ids[1], variant: .original, year: 2026, month: 9,
        relPath: "2026/09/", filename: "asset-0.JPG", exportedAt: Date())
      let attempts = writer.writeCalls.count
      await f.manager.checkRecovery(resume: true)
      if timelineFinished {
        try #require(!f.manager.recovery.isHolding)
        await f.manager.waitForQueueDrained()
        #expect(f.files.copyCalls.isEmpty)
        #expect(writer.writeCalls.count == attempts + 1)
        #expect(
          f.collections.exportInfo(assetId: f.ids[1], placement: .favorites())?
            .variants[.original]?.status == .done)
      } else {
        #expect(f.manager.recovery.reason == .history)
        #expect(f.manager.queueCount == remaining)
        #expect(writer.writeCalls.count == attempts)
      }
    } cleanup: {
      await gate.releaseAll()
      await f.close()
    }
  }

  @Test func recoveryActionsDescribeWhatHappensNext() {
    #expect(DriveRecovery.Reason.full.action == "Check Again")
    #expect(DriveRecovery.Reason.ready.action == "Resume")
    #expect(DriveRecovery.Reason.denied.action == "Restore Access…")
    #expect(DriveRecovery.Reason.busy.action == "Try Ejecting Again")
    #expect(DriveRecovery.Reason.ejecting.action == nil)
    #expect(DriveRecovery.Reason.ejected.message.contains("disconnect"))
    #expect(!DriveRecovery.Reason.busy.message.contains("safe"))
  }

  @Test func devicePolicyExcludesInternalAndRemoteStorage() {
    let local = DriveDevice(
      root: URL(fileURLWithPath: "/"), local: true, internalDisk: false,
      removable: true, ejectable: true)
    #expect(!local.eligible)
    let removable = URL(fileURLWithPath: "/Volumes/Fixture")
    for remote in [false, true] {
      for fixed in [false, true] {
        let volume = DriveDevice(
          root: removable, local: !remote, internalDisk: fixed,
          removable: true, ejectable: true)
        #expect(volume.eligible == (!remote && !fixed))
      }
    }
    #expect(
      !DriveDevice(
        root: removable, local: true, internalDisk: false, removable: false,
        ejectable: false
      ).eligible)
  }

  @Test func ejectWaitsForOutstandingReadersAndRejectsLateAccess() async {
    let access = DriveAccess()
    #expect(access.enter())
    #expect(access.close())
    #expect(!access.enter())
    #expect(!access.close())
    let waiter = Task { await access.waitUntilIdle() }
    #expect(await eventually("eject waits on a scoped reader") { access.isWaiting })
    access.leave()
    await waiter.value
    #expect(!access.enter())
    access.reopen()
    #expect(access.enter())
    access.leave()
  }

  @Test func failedEjectLeavesAnExplicitDecision() async throws {
    let f = await Fixture()
    let volume = DriveDevice(
      root: f.destination.rootURL, local: true, internalDisk: false,
      removable: true, ejectable: true)
    var evidence = folder
    evidence.device = volume
    f.destination.recoveryFolder = evidence
    f.manager.recovery.eject = { _ in throw CocoaError(.fileWriteUnknown) }
    f.start()
    let gate = AsyncCheckpoint()
    f.writer.checkpoint = gate
    await gate.waitForEnter(count: 1)
    f.manager.pause()
    #expect(!f.manager.canEject)
    await gate.releaseAll()
    await f.manager.currentTask?.value
    try #require(f.manager.canEject)
    await f.manager.ejectDrive()
    #expect(f.manager.recovery.reason == .busy)
    #expect(f.manager.hasActiveExportWork && f.manager.isPaused)
    #expect(f.writer.writeCalls.count == 1)
    var ejections = 0
    f.manager.recovery.eject = { _ in ejections += 1 }
    await f.manager.ejectDrive()
    #expect(ejections == 1)
    #expect(f.manager.recovery.reason == .ejected)
    #expect(f.manager.queueCount == 4)
    f.manager.resume()
    #expect(f.writer.writeCalls.count == 1)
    await f.close()
  }

  @Test(arguments: [false, true])
  func onlyAnExplicitStopHoldsAutoExportAfterInterruptedScan(stop: Bool) async throws {
    let f = await Fixture()
    let builder = FakeAutoSyncEnvironmentBuilder()
    var auto = AutoSyncManager()
    builder.userDefaults.set(true, forKey: AutoSyncManager.enabledDefaultsKey)
    builder.destination.subject.send(
      .init(stableId: "A", fingerprint: nil, isAvailable: true, safety: .safe))
    builder.scopes.subject.send(.init(timeline: true))
    auto.attach(to: builder.environment)
    f.manager.retryScheduler = auto
    let scan = AsyncCheckpoint()
    f.photos.progressiveCheckpointByScopeKey["timeline:2026-9"] = scan
    f.destination.recoveryFolder = folder
    f.start()
    await scan.waitForEnter(count: 1)
    builder.exportRunner.subject.send(
      .init(activeContext: nil, isManualActive: true, isAutoSyncActive: false))
    builder.destination.subject.send(.none)
    f.manager.interruptForDestinationUnavailable()
    let stoppedAt = builder.clock.now()
    if stop {
      ExportCommands.Stop(f.manager)?.confirm(f.manager, autoSync: auto)
      builder.clock.advance(by: 5)
    }
    await scan.releaseAll()
    await f.manager.recovery.settlement?.value
    #expect(!f.manager.hasActiveExportWork)
    #expect(f.manager.progressState.notice?.message.contains("Scan incomplete") == true)
    let held = builder.userDefaults.dictionary(forKey: "AutoSync.manualStops")?["A"] as? Date
    #expect(held == (stop ? stoppedAt : nil))
    builder.exportRunner.subject.send(.idle)
    auto = AutoSyncManager()
    auto.attach(to: builder.environment)
    builder.destination.subject.send(
      .init(stableId: "A", fingerprint: nil, isAvailable: true, safety: .safe))
    builder.clock.advance(by: 120)
    await auto.activeRunFanOutTask?.value
    #expect(builder.exportRunner.receivedContexts.count == (stop ? 0 : 1))
    #expect(f.writer.writeCalls.isEmpty)
    await f.close()
  }

  @Test func firstScanLostBeforeAdmissionExplainsHowToRestart() async {
    let f = await Fixture()
    let scan = AsyncCheckpoint()
    f.photos.progressiveCheckpointByScopeKey["timeline:2026-9"] = scan
    f.destination.recoveryFolder = folder
    f.start()
    await scan.waitForEnter(count: 1)
    f.manager.interruptForDestinationUnavailable()
    await scan.releaseAll()
    await f.manager.recovery.settlement?.value
    #expect(!f.manager.recovery.isHolding)
    #expect(f.manager.progressState.notice?.message.contains("Scan incomplete") == true)
    #expect(f.writer.writeCalls.isEmpty)
    await f.close()
  }

  @Test func resumedSelectionDoesNotExpandIntoAnEditedPhotoOrUnfinishedScan() async throws {
    let f = await Fixture()
    f.destination.recoveryFolder = folder
    let write = AsyncCheckpoint()
    let scan = AsyncCheckpoint()
    f.writer.checkpoint = write
    f.start()
    await write.waitForEnter(count: 1)
    f.photos.progressiveCheckpointByScopeKey["favorites"] = scan
    f.manager.startExportFavorites()
    await scan.waitForEnter(count: 1)
    f.manager.interruptForDestinationUnavailable()
    await scan.releaseAll()
    await write.releaseAll()
    await f.manager.recovery.settlement?.value
    f.useAssets(hasAdjustments: true)
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    try #require(!f.manager.recovery.isHolding)
    await f.manager.waitForQueueDrained()
    #expect(f.manager.progressState.manualSummary?.failureMessage != nil)
    #expect(f.manager.lastExport.current("A")?.incomplete == true)
    #expect(f.manager.exportRequests.first?.deferredCount == 5)
    #expect(f.writer.writeCalls.count == 1)
    await f.close()
  }

  @Test func lowSpaceIsAdvisoryAndUnknownIsNotZero() {
    #expect(DestinationVolume(name: "Disk", bytes: nil).spaceWarning == nil)
    #expect(DestinationVolume(name: "Disk", bytes: -1).spaceWarning == nil)
    #expect(DestinationVolume(name: "Disk", bytes: 12_000_000).spaceWarning != nil)
    #expect(DestinationVolume(name: "Disk", bytes: 1_000_000_000).spaceWarning == nil)
    #expect(DestinationVolume(name: "Disk", bytes: 0).spaceWarning != nil)
  }

  @Test(arguments: [false, true])
  func fullDriveParksFailedJobAndResumesOnlyOriginalWork(collection: Bool) async throws {
    let f = await Fixture(collection: collection)
    f.destination.recoveryFolder = folder
    f.writer.writeError = NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    #expect(f.manager.recovery.reason == .full)
    #expect(f.manager.queueCount == 5)
    #expect(f.manager.exportRequests.first?.remainingCount == 5)
    #expect(f.manager.progressState.manualSummary == nil)
    #expect(!ExportCommands.canStart(f.manager, store: .timeline))
    f.writer.writeError = nil
    f.manager.resume()
    f.start()
    #expect(f.writer.writeCalls.count == 1)
    f.destination.recoveryFolder = RecoveryFolder(volume: "volume-A", file: 15, bytes: 900_000_000)
    await f.manager.checkRecovery(resume: false)
    #expect(f.manager.recovery.reason == .wrongFolder)
    f.destination.recoveryFolder = folder
    f.photos.favoritesAssets.append(TestAssetFactory.makeAsset(id: "late"))
    f.photos.assetsByYearMonth["2026-9"]?.append(TestAssetFactory.makeAsset(id: "late"))
    await f.manager.checkRecovery(resume: false)
    #expect(f.manager.recovery.reason == .ready)
    #expect(f.writer.writeCalls.count == 1)
    f.destination.recoveryFolder = RecoveryFolder(volume: "other", file: 14, bytes: 900_000_000)
    await f.manager.checkRecovery(resume: true)
    #expect(f.manager.recovery.reason == .wrongFolder)
    #expect(f.writer.writeCalls.count == 1)
    f.destination.recoveryFolder = folder
    f.manager.versionSelection = .editedWithOriginals
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    await f.manager.checkRecovery(resume: true)
    #expect(f.manager.exportRequests.first?.settings.selection == .edited)
    if !f.manager.recovery.isHolding { await f.manager.waitForQueueDrained() }
    #expect(f.writer.writeCalls.map(\.assetId) == [f.ids[0]] + f.ids)
    #expect(f.manager.exportRequests.first?.writtenCount == 5)
    #expect(f.manager.exportRequests.first?.failedCount == 0)
    #expect(try await f.reloadVariants(f.ids[0])[.original]?.status == .done)
    await f.close()
  }

  @Test(arguments: [false, true])
  func replacedRootAfterResumeRetainsStagedItemWithoutNewFailure(afterWrite: Bool) async throws {
    let f = await Fixture()
    let root = f.destination.rootURL
    let original = root.appendingPathComponent("Original")
    try FileManager.default.createDirectory(at: original, withIntermediateDirectories: false)
    f.destination.selectedFolderURL = original
    f.destination.verifiesPhysicalFolder = true
    f.destination.recoveryFolder = RecoveryFolder.inspect(original)
    f.writer.writeError = CocoaError(.fileWriteOutOfSpace)
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    try #require(f.manager.recovery.reason == .full)
    f.writer.writeError = nil
    let gate = AsyncCheckpoint()
    if afterWrite { f.writer.afterWriteCheckpoint = gate } else { f.writer.checkpoint = gate }
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    try #require(!f.manager.recovery.isHolding)
    await gate.waitForEnter(count: 1)
    let moved = root.appendingPathComponent("Moved")
    let replacement = original.appendingPathComponent(f.placement.relativePath)
    let sentinel = replacement.appendingPathComponent("unrelated.JPG")
    try await withCleanup {
      try FileManager.default.moveItem(at: original, to: moved)
      try FileManager.default.createDirectory(at: replacement, withIntermediateDirectories: true)
      try Data("keep".utf8).write(to: sentinel)
    } cleanup: {
      await gate.releaseAll()
      await f.manager.currentTask?.value
      await f.manager.recovery.settlement?.value
    }
    #expect(f.manager.recovery.isHolding)
    #expect(f.manager.queueCount == 5)
    #expect(f.manager.exportRequests.first?.failedCount == 0)
    #expect(f.writer.writeCalls.count == 2)
    let fm = FileManager.default
    #expect(try fm.contentsOfDirectory(atPath: replacement.path) == ["unrelated.JPG"])
    #expect(try Data(contentsOf: sentinel) == Data("keep".utf8))
    #expect(
      try fm.contentsOfDirectory(
        atPath: moved.appendingPathComponent(f.placement.relativePath).path
      ).isEmpty)
    let stage = try #require(f.writer.writeCalls.last).url
    #expect(!fm.fileExists(atPath: stage.path))
    await f.close()
  }

  @Test(arguments: [false, true])
  func recoveredBytesReachOnlyTheVerifiedDirectory(localFull: Bool) async throws {
    let f = await Fixture()
    let root = f.destination.rootURL
    f.destination.verifiesPhysicalFolder = true
    f.destination.recoveryFolder = RecoveryFolder.inspect(root)
    f.photos.assetsByYearMonth["2026-9"] = Array(
      try #require(f.photos.assetsByYearMonth["2026-9"]).prefix(1))
    f.writer.writeError = CocoaError(.fileWriteOutOfSpace)
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    try #require(f.manager.recovery.reason == .full)
    if !localFull { f.writer.writeError = nil }
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    let write = try #require(f.writer.writeCalls.last)
    let folder = root.appendingPathComponent(f.placement.relativePath)
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    #expect(!FileManager.default.fileExists(atPath: write.url.path))
    if localFull {
      #expect(f.manager.recovery.reason?.message.contains("Mac") == true)
      #expect(names.isEmpty)
      #expect(f.manager.queueCount == 1)
    } else {
      #expect(names == ["asset-0.JPG"])
      let data = try Data(contentsOf: folder.appendingPathComponent("asset-0.JPG"))
      #expect(data == FakeAssetResourceWriter.content(for: write.resource, assetId: write.assetId))
      #expect(f.variants(write.assetId)[.original]?.status == .done)
    }
    await f.close()
  }

  @Test(arguments: [0, 1])
  func everyStagedFileIsCheckedBeforeTheCommit(replaced: Int) throws {
    let stages = (0..<2).map { index in
      RecoveryStage(
        url: URL(fileURLWithPath: "/stage-\(index)"),
        validate: { if index == replaced { throw RecoveryScope.ChangedFolder() } }, remove: {})
    }
    let context = ExportDestinationContext(
      root: URL(fileURLWithPath: "/"), destinationId: "A", generation: 0, io: DestinationIO(),
      directories: try FakeExportDestination().captureDirectoryAccess(generation: 0),
      recoveryStages: stages)
    #expect(throws: RecoveryScope.ChangedFolder.self) { try context.verifyRecoveryTarget() }
  }

  /// Both files of a photo with an added location go through the verified folder.
  @Test func recoveredPhotoKeepsItsLocationAndItsOriginal() async throws {
    let embedder = FakeLocationEmbedder()
    let f = await Fixture(locationEmbedder: embedder)
    let location = try #require(PhotoLocation(latitude: 60.1699, longitude: 24.9384))
    f.reader.locations = ["asset-0": location]
    f.manager.embedLocation = true
    f.manager.includeOriginals = true
    let root = f.destination.rootURL
    f.destination.verifiesPhysicalFolder = true
    f.destination.recoveryFolder = RecoveryFolder.inspect(root)
    f.photos.assetsByYearMonth["2026-9"] = Array(
      try #require(f.photos.assetsByYearMonth["2026-9"]).prefix(1))
    f.writer.writeError = CocoaError(.fileWriteOutOfSpace)
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    try #require(f.manager.recovery.reason == .full)
    f.writer.writeError = nil
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    let write = try #require(f.writer.writeCalls.last)
    let folder = root.appendingPathComponent(f.placement.relativePath)
    let original = FakeAssetResourceWriter.content(for: write.resource, assetId: write.assetId)
    #expect(
      Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)) == [
        "asset-0.JPG", "asset-0_orig.JPG",
      ])
    #expect(
      try Data(contentsOf: folder.appendingPathComponent("asset-0.JPG"))
        == original + FakeLocationEmbedder.marker(location))
    #expect(
      try Data(contentsOf: folder.appendingPathComponent("asset-0_orig.JPG")) == original)
    #expect(!FileManager.default.fileExists(atPath: write.url.path))
    await f.close()
  }

  @Test(arguments: [false, true])
  func recoveredConversionAndRenderCleanUpAfterFolderSwap(render: Bool) async throws {
    let f = await Fixture()
    let fm = FileManager.default
    let original = f.destination.rootURL.appendingPathComponent("Original")
    try fm.createDirectory(at: original, withIntermediateDirectories: false)
    f.destination.selectedFolderURL = original
    f.destination.verifiesPhysicalFolder = true
    f.destination.recoveryFolder = RecoveryFolder.inspect(original)
    if render {
      f.useAssets(mediaType: .video, hasAdjustments: true, resourceType: .video, ext: "MOV")
      f.renderer.renderError = CocoaError(.fileWriteOutOfSpace)
    } else {
      f.manager.convertHEICToJPEG = true
      f.useAssets(originalUTI: "public.heic", ext: "HEIC")
      f.converter.convertError = CocoaError(.fileWriteOutOfSpace)
    }
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    try #require(f.manager.recovery.reason == .full)
    let gate = AsyncCheckpoint()
    f.renderer.renderError = nil
    f.converter.convertError = nil
    f.renderer.beforeRenderCheckpoint = gate
    f.converter.beforeConvertCheckpoint = gate
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    await gate.waitForEnter(count: 1)
    let moved = f.destination.rootURL.appendingPathComponent("Moved")
    try await withCleanup {
      try fm.moveItem(at: original, to: moved)
      try fm.createDirectory(
        at: original.appendingPathComponent(f.placement.relativePath),
        withIntermediateDirectories: true)
    } cleanup: {
      await gate.releaseAll()
      await f.manager.currentTask?.value
      await f.manager.recovery.settlement?.value
    }
    #expect(f.manager.recovery.isHolding)
    let urls =
      render
      ? f.renderer.renderCalls.suffix(1).map(\.url)
      : f.converter.convertCalls.suffix(1).flatMap { [$0.sourceURL, $0.destURL] }
    #expect(urls.count == (render ? 1 : 2))
    for url in urls { #expect(!fm.fileExists(atPath: url.path)) }
    for root in [original, moved] {
      let paths = try fm.subpathsOfDirectory(atPath: root.path)
      #expect(!paths.contains { $0.contains(".photo-export-") })
    }
    await f.close()
  }

  private func livePhotoFixture(
    locationEmbedder: any LocationEmbedding = ProductionLocationEmbedder()
  ) async -> Fixture {
    let f = await Fixture(collection: true, locationEmbedder: locationEmbedder)
    f.destination.recoveryFolder = folder
    f.manager.livePhotosPairedExport = true
    let id = f.ids[0]
    f.photos.assetsByYearMonth = [:]
    f.photos.favoritesAssets = [
      TestAssetFactory.makeAsset(id: id, hasAdjustments: true, isLivePhoto: true)
    ]
    f.photos.resourcesByAssetId[id] = [
      .init(type: .photo, originalFilename: "IMG.JPG"),
      .init(type: .pairedVideo, originalFilename: "IMG.MOV"),
      .init(type: .fullSizePhoto, originalFilename: "IMG.JPG"),
      .init(type: .fullSizePairedVideo, originalFilename: "IMG.MOV"),
    ]
    return f
  }

  @Test func resumedOriginalMotionKeepsItsSuffixSeparateFromEditedPair() async throws {
    let f = await livePhotoFixture()
    f.manager.versionSelection = .editedWithOriginals
    let id = f.ids[0]
    let writer = f.writer
    writer.writeHook = { [weak writer] _ in
      if writer?.writeCalls.count == 2 { throw CocoaError(.fileWriteOutOfSpace) }
    }
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    try #require(f.manager.recovery.reason == .full)
    writer.writeHook = nil
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    await f.manager.currentTask?.value
    let files = f.variants(id)
    #expect(files[.original]?.filename == "IMG_orig.JPG")
    #expect(files[.originalPairedVideo]?.filename == "IMG_orig.MOV")
    #expect(files[.edited]?.filename == "IMG.JPG")
    #expect(files[.editedPairedVideo]?.filename == "IMG.MOV")
    #expect(f.manager.lastExport.current("A")?.written == 1)
    await f.close()
  }

  /// The video saved before the edit has the name of the still that is already there.
  @Test func resumedOriginalOfAnEditGetsItsOwnName() async throws {
    let f = await livePhotoFixture(locationEmbedder: FakeLocationEmbedder())
    let id = f.ids[0]
    let location = try #require(PhotoLocation(latitude: 60.1699, longitude: 24.9384))
    f.reader.locations = [id: location]
    f.manager.embedLocation = true
    let edited = f.photos.favoritesAssets
    f.photos.favoritesAssets = [TestAssetFactory.makeAsset(id: id, isLivePhoto: true)]
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    try #require(f.variants(id)[.originalPairedVideo]?.filename == "IMG.MOV")
    f.photos.favoritesAssets = edited
    f.manager.includeOriginals = true
    f.writer.writeError = CocoaError(.fileWriteOutOfSpace)
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    try #require(f.manager.recovery.reason == .full)
    f.writer.writeError = nil
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    await f.manager.currentTask?.value
    #expect(f.variants(id)[.original]?.status == .done)
    let folder = f.destination.rootURL.appendingPathComponent(f.placement.relativePath)
    let original = FakeAssetResourceWriter.content(
      for: .init(type: .photo, originalFilename: "IMG.JPG"), assetId: id)
    #expect(
      try Data(contentsOf: folder.appendingPathComponent("IMG.JPG"))
        == original + FakeLocationEmbedder.marker(location))
    #expect(try Data(contentsOf: folder.appendingPathComponent("IMG (1)_orig.JPG")) == original)
    await f.close()
  }

  enum Occupant: CaseIterable { case free, beforeResume, beforeMove }

  @Test(arguments: Occupant.allCases, [false, true])
  func resumePreservesLiveCompanionName(occupant: Occupant, motionFirst: Bool) async throws {
    let f = await livePhotoFixture()
    let id = f.ids[0]
    let dir = f.destination.rootURL.appendingPathComponent(f.placement.relativePath)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let prior = Data("saved".utf8)
    let saved = dir.appendingPathComponent(motionFirst ? "IMG (2).MOV" : "IMG.JPG")
    let target = dir.appendingPathComponent(motionFirst ? "IMG (2).JPG" : "IMG.MOV")
    if motionFirst {
      try prior.write(to: saved)
      f.collections.upsertPlacement(f.placement)
      f.collections.markVariantExported(
        assetId: id, placement: f.placement, variant: .editedPairedVideo,
        filename: saved.lastPathComponent, exportedAt: Date())
    }
    let writer = f.writer
    writer.writeHook = { [weak writer] _ in
      if writer?.writeCalls.count == (motionFirst ? 1 : 2) {
        throw CocoaError(.fileWriteOutOfSpace)
      }
    }
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    try #require(f.manager.recovery.reason == .full)
    writer.writeHook = nil
    let before = try Data(contentsOf: saved)
    let unrelated = Data("other".utf8)
    if occupant == .beforeResume { try unrelated.write(to: target, options: .withoutOverwriting) }
    if occupant == .beforeMove {
      f.files.beforeMoveHook = { _, _ in
        try unrelated.write(to: target, options: .withoutOverwriting)
      }
    }
    await f.manager.checkRecovery(resume: false)
    await f.manager.checkRecovery(resume: true)
    await f.manager.currentTask?.value
    let record = f.variants(id)[motionFirst ? .edited : .editedPairedVideo]
    #expect(try Data(contentsOf: saved) == before)
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 2)
    if occupant == .free {
      #expect(record?.status == .done)
      #expect(record?.filename == target.lastPathComponent)
    } else {
      #expect(try Data(contentsOf: target) == unrelated)
      #expect(record?.status == .failed)
      #expect(f.manager.lastExport.current("A")?.failed == 1)
    }
    await f.close()
  }

  @Test func replacementDuringWritingCannotReceiveACommit() async throws {
    let f = await Fixture()
    f.destination.recoveryFolder = folder
    let write = AsyncCheckpoint()
    f.writer.checkpoint = write
    f.start()
    await write.waitForEnter(count: 1)
    f.destination.recoveryFolder = RecoveryFolder(volume: "other", file: 14, bytes: 42)
    await write.releaseAll()
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    #expect(f.manager.recovery.isHolding)
    #expect(f.manager.queueCount == 5)
    #expect(f.writer.writeCalls.count == 1)
    #expect(try await f.reloadVariants(f.ids[0])[.original]?.status != .done)
    await f.close()
  }

  @Test func deniedScopeOffersRestoreWithoutDroppingTheQueue() async {
    let f = await Fixture()
    f.destination.recoveryFolder = folder
    f.destination.scopedAccessAvailable = false
    f.start()
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    #expect(f.manager.recovery.reason == .denied)
    #expect(f.manager.queueCount == 5)
    #expect(f.writer.writeCalls.isEmpty)
    await f.close()
  }

  @Test func samePathReplacementCannotClaimTheQueue() throws {
    let root = TestScratch.directory("same-name")
    let backup = root.appendingPathComponent("Backup")
    let fm = FileManager.default
    defer { try? fm.removeItem(at: root) }
    try fm.createDirectory(at: backup, withIntermediateDirectories: true)
    let evidence = RecoveryFolder.inspect(backup)
    #expect(evidence.matches(RecoveryFolder.inspect(backup)))
    let moved = root.appendingPathComponent("Previous")
    try fm.moveItem(at: backup, to: moved)
    try fm.createDirectory(at: backup, withIntermediateDirectories: false)
    #expect(!evidence.matches(RecoveryFolder.inspect(backup)))
    #expect(evidence.matches(RecoveryFolder.inspect(moved)))
    #expect(!RecoveryFolder(volume: nil, file: nil, bytes: nil).matches(nil))
  }

  @Test func disconnectDuringSoleWriteHoldsUntilSettlementAndAllowsOfflineStop() async {
    let f = await Fixture(collection: true)
    f.photos.favoritesAssets = Array(f.photos.favoritesAssets.prefix(1))
    f.destination.recoveryFolder = folder
    let gate = AsyncCheckpoint()
    f.writer.checkpoint = gate
    f.start()
    await gate.waitForEnter(count: 1)
    f.destination.canExportNow = false
    f.manager.interruptForDestinationUnavailable()
    f.manager.interruptForDestinationUnavailable()
    #expect(f.manager.hasActiveExportWork)
    #expect(f.manager.queueCount == 1)
    #expect(f.manager.recovery.reason == .settling)
    await gate.releaseAll()
    await f.manager.recovery.settlement?.value
    #expect(f.manager.recovery.reason == .offline)
    #expect(ExportCommands.Stop(f.manager)?.remaining(f.manager) == 1)
    f.manager.stopQueue { f.manager.cancelAndClear(destinationChanged: false) }
    #expect(!f.manager.hasActiveExportWork)
    #expect(!f.manager.recovery.isHolding)
    #expect(f.manager.progressState.notice?.message.contains("1 unfinished") == true)
    #expect(f.writer.writeCalls.count == 1)
    await f.close()
  }
}
