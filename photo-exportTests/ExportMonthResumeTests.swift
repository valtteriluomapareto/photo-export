import Foundation
import Testing

@testable import Photo_Export

@MainActor
struct ExportMonthResumeTests {
  @MainActor
  private final class Fixture {
    let root = TestScratch.directory("ExportMonthResume")
    let suite = TestScratch.suiteName("ExportMonthResume")
    let library = FakePhotoLibraryService()
    let destination = FakeExportDestination()
    let writer = FakeAssetResourceWriter()
    let fileSystem = FakeFileSystem()
    let gate = AsyncCheckpoint()
    let store: ExportRecordStore
    let collections: CollectionExportRecordStore
    let manager: ExportManager
    var tasks: [Task<Void, Never>] = []

    init() async {
      store = ExportRecordStore(baseDirectoryURL: root)
      collections = CollectionExportRecordStore(baseDirectoryURL: root)
      await store.configureAndWait(for: "test")
      await collections.configureAndWait(for: "test")
      writer.checkpoint = gate
      manager = ExportManager(
        photoLibraryService: library, exportDestination: destination,
        exportRecordStore: store, collectionExportRecordStore: collections,
        assetResourceWriter: writer, fileSystem: fileSystem,
        userDefaults: TestScratch.defaults(suiteName: suite))
    }

    func add(_ id: String, month: Int = 1, edited: Bool = false) {
      let date = Calendar.current.date(from: DateComponents(year: 2025, month: month, day: 15))!
      library.assetsByYearMonth["2025-\(month)", default: []].append(
        TestAssetFactory.makeAsset(id: id, creationDate: date, hasAdjustments: edited))
      var resources = [TestAssetFactory.makeResource(type: .photo, originalFilename: "\(id).JPG")]
      if edited {
        resources.append(
          TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "\(id).JPG"))
      }
      library.resourcesByAssetId[id] = resources
    }

    func prepared() async {
      let preparations = manager.currentPreparationTasks
      tasks += preparations
      for task in preparations { await task.value }
    }

    func captureCurrentTask() throws -> Task<Void, Never> {
      let task = try #require(manager.currentTask)
      tasks.append(task)
      return task
    }

    func cleanup() async {
      tasks += manager.currentPreparationTasks
      if let task = manager.currentTask { tasks.append(task) }
      if let task = manager.importTask { tasks.append(task) }
      manager.cancelImport()
      manager.cancelAndClear()
      await gate.releaseAll()
      for task in tasks { await task.value }
      try? await store.flush()
      try? await collections.flush()
      destination.cleanup()
      try? FileManager.default.removeItem(at: root)
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func addingParkedMonthPreservesMixedQueueUntilExplicitResume() async throws {
    let f = await Fixture()
    do {
      f.add("done")
      f.add("first")
      f.add("second", edited: true)
      f.add("other", month: 2)
      f.store.markVariantExported(
        assetId: "done", variant: .original, year: 2025, month: 1,
        relPath: "2025/01/", filename: "done.JPG", exportedAt: Date())
      let history = f.store.exportInfo(assetId: "done")
      f.manager.versionSelection = .editedWithOriginals
      f.manager.livePhotosPairedExport = true
      f.manager.videoLayout = .subfolder
      let originalSettings = ExportSettingsSnapshot(manager: f.manager)
      f.manager.startExportMonth(year: 2025, month: 1)
      await f.prepared()
      let firstStarted = await f.gate.waitForEnter(count: 1)
      try #require(firstStarted)
      let first = try f.captureCurrentTask()
      f.manager.queueCoordinator.enqueue([
        f.manager.queuedTestJob(
          "other", placement: .timeline(year: 2025, month: 2), settings: originalSettings)
      ])
      f.manager.pause()
      await f.gate.release()
      await first.value
      let parked = f.manager.isPaused && !f.manager.isProcessing && !f.manager.isRunning
      try #require(parked)
      #expect(f.manager.totalJobsCompleted == 1)
      #expect(f.manager.pendingJobs.map(\.assetLocalIdentifier) == ["second", "other"])
      let completed = f.store.exportInfo(assetId: "first")
      let file = try f.destination.urlForMonth(year: 2025, month: 1, createIfNeeded: false)
        .appendingPathComponent("first.JPG")
      let bytes = try Data(contentsOf: file)
      let generation = f.manager.generation
      let scans = f.library.fetchAssetsCalls.count
      let enqueued = f.manager.totalJobsEnqueued
      f.manager.versionSelection = .edited
      f.manager.livePhotosPairedExport = false
      f.manager.videoLayout = .flat
      f.manager.progressState.queueWarningMessage = "Keep the warning for this queue"

      f.manager.startExportMonth(year: 2025, month: 1)

      await f.prepared()
      #expect(f.manager.isPaused)
      #expect(f.manager.currentPreparationTasks.isEmpty)
      #expect(f.manager.generation == generation)
      #expect(f.manager.totalJobsEnqueued == enqueued)
      #expect(f.manager.totalJobsCompleted == 1)
      #expect(f.manager.progressState.queueWarningMessage == "Keep the warning for this queue")
      #expect(f.manager.pendingJobs.allSatisfy { $0.settings == originalSettings })
      f.manager.resume()
      let secondStarted = await f.gate.waitForEnter(count: 2)
      try #require(secondStarted)
      _ = try f.captureCurrentTask()
      #expect(f.library.fetchAssetsCalls.count == scans + 1)
      await f.gate.releaseAll()
      await f.manager.waitForQueueDrained()
      #expect(f.writer.writeCalls.map(\.assetId) == ["first", "second", "second", "other"])
      #expect(f.fileSystem.moveCalls.count == 4)
      #expect(Set(f.fileSystem.moveCalls.map { $0.to.path }).count == 4)
      #expect(f.store.exportInfo(assetId: "done") == history)
      #expect(f.store.exportInfo(assetId: "first") == completed)
      #expect(try Data(contentsOf: file) == bytes)
      #expect(f.store.exportInfo(assetId: "second")?.variants[.original]?.status == .done)
      #expect(f.store.exportInfo(assetId: "second")?.variants[.edited]?.status == .done)
      #expect(f.store.exportInfo(assetId: "other")?.month == 2)
      #expect(f.manager.totalJobsEnqueued == 3 && f.manager.totalJobsCompleted == 3)
      #expect(!f.manager.isRunning && !f.manager.isPaused && f.manager.queueCount == 0)
    } catch {
      await f.cleanup()
      throw error
    }
    await f.cleanup()
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func addingWhileMatchingWriterIsHeldDoesNotResume(hasMatchingPendingJob: Bool) async throws {
    let f = await Fixture()
    do {
      f.add("first")
      if hasMatchingPendingJob { f.add("second") }
      f.manager.startExportMonth(year: 2025, month: 1)
      await f.prepared()
      let started = await f.gate.waitForEnter(count: 1)
      try #require(started)
      _ = try f.captureCurrentTask()
      f.manager.pause()
      let generation = f.manager.generation
      let scans = f.library.fetchAssetsCalls.count
      let enqueued = f.manager.totalJobsEnqueued
      #expect(f.manager.queuedCount(year: 2025, month: 1) == (hasMatchingPendingJob ? 1 : 0))

      f.manager.startExportMonth(year: 2025, month: 1)

      await f.prepared()
      #expect(f.manager.isPaused)
      #expect(f.manager.currentPreparationTasks.isEmpty)
      #expect(f.manager.generation == generation)
      #expect(f.manager.totalJobsEnqueued == enqueued)
      #expect(f.manager.totalJobsCompleted == 0)
      #expect(f.writer.writeCalls.count == 1 && f.fileSystem.moveCalls.isEmpty)
      f.manager.resume()
      await f.gate.releaseAll()
      await f.manager.waitForQueueDrained()
      #expect(f.library.fetchAssetsCalls.count == scans + 1)
      #expect(
        f.writer.writeCalls.map(\.assetId)
          == (hasMatchingPendingJob ? ["first", "second"] : ["first"]))
      #expect(f.fileSystem.moveCalls.count == enqueued)
      #expect(f.manager.totalJobsCompleted == enqueued && f.manager.totalJobsEnqueued == enqueued)
      #expect(!f.manager.isPaused && !f.manager.isRunning)
    } catch {
      await f.cleanup()
      throw error
    }
    await f.cleanup()
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func overlappingYearMonthAndTwoAlbums(extendedFirst: Bool) async throws {
    let f = await Fixture()
    let scan = AsyncCheckpoint()
    do {
      f.add("edit", edited: true)
      let assets = try #require(f.library.assetsByYearMonth["2025-1"])
      f.library.collectionTree = ["A", "B"].map { id in
        PhotoCollectionDescriptor(
          id: "album:\(id)", localIdentifier: id, title: id, kind: .album, pathComponents: [],
          children: [])
      }
      f.library.assetsByAlbumLocalId = ["A": assets, "B": assets]
      f.library.fetchAssetsCheckpointByYear[2025] = scan
      f.manager.queueCoordinator.pause()
      f.manager.includeOriginals = extendedFirst
      f.manager.startExportYear(year: 2025)
      try #require(await scan.waitForEnter(count: 1))
      f.manager.startExportMonth(year: 2025, month: 1)
      f.manager.includeOriginals = !extendedFirst
      f.manager.startExportMonth(year: 2025, month: 1)
      f.manager.startExportAlbums(collectionIds: ["A", "B"])
      #expect(f.manager.currentPreparationTasks.count == 4)
      await scan.releaseAll()
      await f.prepared()
      try #require(f.manager.isPaused)
      let counts = f.manager.exportRequests.map(\.admittedCount)
      #expect(counts == [1, 0, extendedFirst ? 0 : 1, 2])
      #expect(
        f.manager.pendingJobs.suffix(2).map(\.placement.relativePath).map { $0.contains("Albums") }
          == [true, true])
      #expect(f.writer.writeCalls.isEmpty)
      await f.gate.releaseAll()
      f.manager.resume()
      await f.manager.waitForQueueDrained()
      #expect(f.store.exportInfo(assetId: "edit")?.variants[.original]?.status == .done)
      #expect(f.store.exportInfo(assetId: "edit")?.variants[.edited]?.status == .done)
      let paths = f.fileSystem.moveCalls.map(\.to.path)
      #expect(Set(paths).count == (extendedFirst ? 4 : 6))
      for id in ["A", "B"] {
        #expect(paths.contains { $0.contains("/Albums/\(id)/") })
      }
      #expect(paths.allSatisfy { FileManager.default.fileExists(atPath: $0) })
    } catch {
      await scan.releaseAll()
      await f.cleanup()
      throw error
    }
    await f.cleanup()
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true], [false, true])
  func writerSettlesDuringOverlappingScan(fails: Bool, stronger: Bool) async throws {
    let f = await Fixture()
    let scan = AsyncCheckpoint()
    do {
      f.add("edit", edited: true)
      f.manager.includeOriginals = false
      if fails { f.writer.writeError = CocoaError(.fileReadUnknown) }
      f.manager.startExportYear(year: 2025)
      try #require(await f.gate.waitForEnter(count: 1))
      let active = try f.captureCurrentTask()
      f.library.fetchAssetsCheckpointByYear[2025] = scan
      f.manager.includeOriginals = stronger
      f.manager.startExportMonth(year: 2025, month: 1)
      try #require(await scan.waitForEnter(count: 1))
      await f.gate.releaseAll()
      await active.value
      f.writer.writeError = nil
      await scan.releaseAll()
      await f.prepared()
      await f.manager.waitForQueueDrained()
      let requests = f.manager.exportRequests
      #expect(requests.map(\.admittedCount) == [1, stronger ? 1 : 0])
      #expect(requests.map(\.sharedCount) == [0, stronger ? 0 : 1])
      #expect(f.writer.writeCalls.count == (stronger ? 2 : 1))
      #expect(requests.first?.failedCount == (fails ? 1 : 0))
      if fails {
        #expect(f.store.exportInfo(assetId: "edit")?.variants[.edited]?.status == .failed)
        f.manager.startExportMonth(year: 2025, month: 1)
        await f.manager.waitForQueueDrained()
        #expect(f.store.exportInfo(assetId: "edit")?.variants[.edited]?.status == .done)
        #expect(f.writer.writeCalls.count == (stronger ? 3 : 2))
      }
    } catch {
      await scan.releaseAll()
      await f.cleanup()
      throw error
    }
    await f.cleanup()
  }

  enum EditChange: CaseIterable { case history, late, lateWithHistory, settled }
  @Test(.timeLimit(.minutes(2)), arguments: EditChange.allCases)
  func earlierEditHistoryAndLateEditsCannotHideTheOriginal(change: EditChange) async throws {
    let f = await Fixture()
    let scan = AsyncCheckpoint()
    let preexistingEdit = change == .history
    let hasHistory = preexistingEdit || change == .lateWithHistory
    do {
      f.add("changing", edited: preexistingEdit)
      if hasHistory {
        f.store.markVariantExported(
          assetId: "changing", variant: .edited, year: 2025, month: 1,
          relPath: "2025/01/", filename: "changing.JPG", exportedAt: Date())
      }
      f.manager.queueCoordinator.pause()
      f.manager.includeOriginals = preexistingEdit
      f.manager.startExportYear(year: 2025)
      await f.prepared()
      f.library.assetsByYearMonth["2025-1"] = []
      f.add("changing", edited: true)
      f.manager.includeOriginals = !preexistingEdit
      if change == .settled { f.library.fetchAssetsCheckpointByYear[2025] = scan }
      f.manager.startExportMonth(year: 2025, month: 1)
      if change == .settled {
        try #require(await scan.waitForEnter(count: 1))
        await f.gate.releaseAll()
        f.manager.resume()
        let writer = try f.captureCurrentTask()
        await writer.value
        await scan.releaseAll()
      }
      await f.prepared()
      if preexistingEdit {
        #expect(f.manager.exportRequests.last?.alreadyCompleteCount == 1)
        #expect(f.manager.exportRequests.last?.sharedCount == 0)
      }
      await f.gate.releaseAll()
      f.manager.resume()
      await f.manager.waitForQueueDrained()
      let variants = try #require(f.store.exportInfo(assetId: "changing")?.variants)
      #expect(variants[.original]?.status == .done)
      #expect(variants[.edited]?.status == .done)
      // The file seen before the edit doesn't stand in for the edit made later.
      #expect(f.fileSystem.moveCalls.count == (preexistingEdit ? 1 : 2))
    } catch {
      await scan.releaseAll()
      await f.cleanup()
      throw error
    }
    await f.cleanup()
  }

  enum Rejection: CaseIterable { case photos, failedStore, importing }

  @Test(.timeLimit(.minutes(2)), arguments: Rejection.allCases)
  func matchingQueueStillRespectsAdmission(rejection: Rejection) async throws {
    let f = await Fixture()
    do {
      f.add("pending")
      switch rejection {
      case .photos: f.library.isAuthorized = false
      case .failedStore:
        let directory = f.root.appendingPathComponent("broken")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("invalid json".utf8).write(
          to: directory.appendingPathComponent("export-records.json"))
        await f.store.configureAndWait(for: "broken")
        let failed = f.store.state == .failed
        try #require(failed)
      case .importing:
        f.manager.startImport()
        let importing = f.manager.isImporting
        try #require(importing)
      }
      f.manager.queueCoordinator.pause()
      let jobs = [
        ExportManager.ExportJob(
          assetLocalIdentifier: "pending", placement: .timeline(year: 2025, month: 1),
          selection: .edited)
      ]
      f.manager.queueCoordinator.enqueue(jobs)
      let generation = f.manager.generation
      f.manager.startExportMonth(year: 2025, month: 1)
      await f.prepared()
      #expect(f.manager.isPaused)
      #expect(Array(f.manager.pendingJobs) == jobs)
      #expect(f.manager.totalJobsEnqueued == 1 && f.manager.totalJobsCompleted == 0)
      #expect(f.manager.generation == generation)
      #expect(f.writer.writeCalls.isEmpty && f.library.fetchAssetsCalls.isEmpty)
    } catch {
      await f.cleanup()
      throw error
    }
    await f.cleanup()
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func absentMonthUsesNormalEnqueueAndDoesNotResumeUnrelatedQueue(stalePlacement: Bool) async throws
  {
    let f = await Fixture()
    do {
      f.add("finished")
      f.add("other", month: 2)
      f.add("new", month: 3)
      f.manager.startExportMonth(year: 2025, month: 1)
      await f.prepared()
      let started = await f.gate.waitForEnter(count: 1)
      try #require(started)
      let first = try f.captureCurrentTask()
      // Park a real successor. Pausing an empty queue now ends the run.
      f.manager.queueCoordinator.enqueue([
        f.manager.queuedTestJob("other", placement: .timeline(year: 2025, month: 2))
      ])
      f.manager.pause()
      await f.gate.releaseAll()
      await first.value
      // The coordinator retains its resolved task handle after parking.
      let parked = !f.manager.isProcessing && f.manager.currentTask != nil && f.manager.isPaused
      try #require(parked)
      if stalePlacement {
        // Exercise the host seam with stale UI identifiers but no processing owner.
        f.manager.setCurrentJob(
          .init(
            assetLocalIdentifier: "finished", placement: .timeline(year: 2025, month: 3),
            selection: .edited))
      }
      f.manager.startExportMonth(year: 2025, month: 3)
      await f.prepared()
      #expect(f.manager.isPaused && !f.manager.isProcessing)
      #expect(f.manager.pendingJobs.map(\.assetLocalIdentifier) == ["other", "new"])
      #expect(f.manager.totalJobsEnqueued == 3 && f.manager.totalJobsCompleted == 1)
      #expect(f.writer.writeCalls.map(\.assetId) == ["finished"])
      #expect(f.library.fetchAssetsCalls.map { $0.month } == [1, 3])
    } catch {
      await f.cleanup()
      throw error
    }
    await f.cleanup()
  }
}
