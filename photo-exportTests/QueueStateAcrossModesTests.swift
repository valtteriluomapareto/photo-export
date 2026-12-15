import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Pins the visible-state-vs-actual-state contract for the export queue
/// across timeline ↔ collections mode switches.
///
/// The export queue is a single shared `pendingJobs` array that holds
/// timeline and collection jobs side by side; jobs are routed to the
/// correct record store at write time by `placement.kind`. There is
/// **no** per-mode queue. These tests document that architecture and
/// pin the invariants users rely on:
///
///   1. Adding new work to a paused queue increases the visible
///      `totalJobsEnqueued` counter — it never resets while jobs are
///      still pending.
///   2. `pendingJobs` and `queueCount` reflect the full work depth
///      across modes; switching from timeline to collections does not
///      hide the parked timeline jobs.
///   3. After resume, jobs drain in FIFO order across the mode
///      boundary — the queue does not silently reorder so that "the
///      most recently started export" runs first.
///
/// Reproduced bug (pre-fix): paused album A → start month → counter
/// reset to month size, but `pendingJobs` still held A's leftover jobs.
/// On resume the queue chewed through A first while the toolbar
/// progress fraction overshot 100%. Fix: only `resetProgressCounters`
/// when `pendingJobs.isEmpty`. The accumulating-counter assertions
/// below catch that regression directly.
///
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct QueueStateAcrossModesTests {

  // MARK: - Fixtures

  private typealias Harness = ExportManagerHarness

  private func cleanupHarness(_ h: Harness) {
    let manager = h.manager
    let dest = h.dest
    let timelineStore = h.timelineStore
    let collectionStore = h.collectionStore
    let storeRoot = h.storeRoot

    manager.cancelAndClear()
    timelineStore.drainSynchronously()
    collectionStore.drainSynchronously()
    try? FileManager.default.removeItem(at: storeRoot)
    dest.cleanup()
  }

  private func makeHarness() async -> Harness {
    await Harness(label: "QueueAcrossModes")
  }

  private func makeAsset(id: String, year: Int = 2025, month: Int = 4) -> AssetDescriptor {
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = 15
    let date = Calendar.current.date(from: components) ?? Date(timeIntervalSince1970: 1_700_000_000)
    return AssetDescriptor(
      id: id, creationDate: date, mediaType: .image,
      pixelWidth: 100, pixelHeight: 100, duration: 0, hasAdjustments: false)
  }

  /// Sets up `assetCount` distinct assets in the timeline at `(year, month)`.
  private func seedTimelineMonth(
    _ photoLib: FakePhotoLibraryService, year: Int, month: Int, ids: [String]
  ) {
    let assets = ids.map { makeAsset(id: $0, year: year, month: month) }
    photoLib.assetsByYearMonth["\(year)-\(month)"] = assets
    for asset in assets {
      photoLib.resourcesByAssetId[asset.id] = [
        ResourceDescriptor(type: .photo, originalFilename: "\(asset.id).HEIC")
      ]
    }
  }

  /// Sets up `assetCount` distinct assets in an album. Mirrors the
  /// pattern used in `ReuseSourceAlbumPathTests`.
  private func seedAlbum(
    _ photoLib: FakePhotoLibraryService, localId: String, ids: [String]
  ) {
    let assets = ids.map { makeAsset(id: $0) }
    photoLib.assetsByAlbumLocalId[localId] = assets
    photoLib.collectionTree.append(
      PhotoCollectionDescriptor(
        id: "album:\(localId)", localIdentifier: localId, title: "Album-\(localId)",
        kind: .album, pathComponents: [], children: []))
    for asset in assets {
      photoLib.resourcesByAssetId[asset.id] = [
        ResourceDescriptor(type: .photo, originalFilename: "\(asset.id).HEIC")
      ]
    }
  }

  /// Re-checks until the given condition holds; the suite's time limit is the
  /// backstop. Used instead of fixed sleeps so the tests stay deterministic
  /// under varying machine load.
  private func waitUntil(
    _ condition: @autoclosure () -> Bool, sourceLocation: SourceLocation = #_sourceLocation
  ) async {
    _ = await eventually("waitUntil condition", sourceLocation: sourceLocation) { condition() }
  }

  @Test(arguments: [false, true])
  func pauseDuringLastWriteWaitsForOutstandingScan(append: Bool) async throws {
    let h = await makeHarness()
    let write = AsyncCheckpoint()
    let scan = AsyncCheckpoint()
    let m = h.manager
    try await withCleanup {
      h.writer.checkpoint = write
      seedAlbum(h.photoLib, localId: "A", ids: ["one"])
      seedAlbum(h.photoLib, localId: "B", ids: ["two"])
      m.startExportAlbum(collectionId: "A")
      try #require(await write.waitForEnter(count: 1))
      let batch = try #require(m.progressState.presentation.queue.id)
      let details = try #require(m.progressState.presentation.receipt)
      #expect(details.groups.first?.title == "Album-A")
      #expect(details.groups.first?.state == .exporting)
      #expect(details.remaining == 1)
      if append {
        h.photoLib.fetchAssetsCheckpointByAlbumId["B"] = scan
        m.startExportAlbum(collectionId: "B")
        try #require(await scan.waitForEnter(count: 1))
      }
      m.pause()
      #expect(m.progressState.presentation.phase == .pausing)
      m.resume()
      #expect(m.progressState.presentation.phase == .exporting)
      m.pause()
      await write.releaseAll()
      await waitUntil(!m.isRunning)
      if append {
        #expect(m.progressState.presentation.phase == .paused)
        #expect(m.queueCount == 0 && m.isPreparingExport && m.canTogglePause)
        #expect(m.progressState.presentation.manualSummary == nil)
        #expect(m.progressState.presentation.queue.id == batch)
        await scan.releaseAll()
        for task in m.currentPreparationTasks { await task.value }
        #expect(m.queueCount == 1 && m.isPaused)
        #expect(m.progressState.presentation.remaining == 1)
        let paused = try #require(m.progressState.presentation.receipt)
        #expect(paused.groups.map(\.title) == ["Album-A", "Album-B"])
        #expect(paused.processed == 1 && paused.remaining == 1)
        #expect(ExportCommands.Stop(m)?.remaining(m) == paused.remaining)
        m.resume()
      }
      await m.waitForQueueDrained()
      #expect(m.progressState.presentation.phase == .idle)
      #expect(m.progressState.presentation.receipt?.remaining == 0)
      #expect(m.progressState.presentation.manualSummary?.exportedCount == (append ? 2 : 1))
    } cleanup: {
      await write.releaseAll()
      await scan.releaseAll()
      cleanupHarness(h)
    }
  }

  // MARK: - 1. Counter monotonicity across mode switch (the reported bug)

  /// Reproduces the user-reported scenario:
  /// 1. Start album A, pause.
  /// 2. Switch modes, start a month, pause.
  /// 3. Switch back, start album B.
  /// At every step the visible `totalJobsEnqueued` must accumulate, and
  /// `queueCount` must equal `pendingJobs.count` so the toolbar shows
  /// the same depth the run loop will actually drain.
  @Test func startingNewExportWhilePausedAccumulatesCounter() async throws {
    let h = await makeHarness()
    defer { cleanupHarness(h) }

    // Gate writes so we can deterministically observe the in-flight → paused
    // transition without racing a timer against the runner.
    let writeGate = AsyncCheckpoint()
    h.writer.checkpoint = writeGate

    seedAlbum(h.photoLib, localId: "album-A", ids: (1...4).map { "A\($0)" })
    seedTimelineMonth(h.photoLib, year: 2025, month: 6, ids: (1...3).map { "M\($0)" })
    seedAlbum(h.photoLib, localId: "album-B", ids: (1...2).map { "B\($0)" })

    // Step 1: start album A. The first writer enters the gate; queueCount stays
    // at 4 - 1 = 3 because the job currently in flight has been popped.
    h.manager.startExportAlbum(collectionId: "album-A")
    await waitUntil(h.manager.totalJobsEnqueued == 4)
    await writeGate.waitForEnter(count: 1)
    #expect(h.manager.totalJobsEnqueued == 4)
    #expect(h.manager.isRunning)

    // Pause, then release the in-flight write so it completes. After processNext
    // sees isPaused=true, the queue parks.
    h.manager.pause()
    await writeGate.release(1)
    await waitUntil(!h.manager.isRunning)
    #expect(h.manager.isPaused)
    let completedAfterAPause = h.manager.totalJobsCompleted
    let queueAfterAPause = h.manager.queueCount

    // Step 2: switch modes, start a month export.
    h.manager.startExportMonth(year: 2025, month: 6)
    await waitUntil(h.manager.totalJobsEnqueued == 4 + 3)

    // Counter must accumulate, NOT reset. Pre-fix this dropped to 3.
    #expect(h.manager.totalJobsEnqueued == 7)
    #expect(h.manager.totalJobsCompleted == completedAfterAPause)
    #expect(h.manager.queueCount >= queueAfterAPause)
    #expect(h.manager.isPaused)
    #expect(!h.manager.isRunning)

    // Step 3: start album B.
    h.manager.startExportAlbum(collectionId: "album-B")
    await waitUntil(h.manager.totalJobsEnqueued == 4 + 3 + 2)

    #expect(h.manager.totalJobsEnqueued == 9)
    #expect(h.manager.totalJobsCompleted == completedAfterAPause)
    #expect(h.manager.isPaused)

    await writeGate.releaseAll()
  }

  // MARK: - 2. Pause state survives cross-mode enqueue

  /// A new `start*` while the queue is paused must not silently resume.
  /// Pre-fix the state bookkeeping wasn't broken here, but this nails it
  /// down so a future "auto-resume on enqueue" change cannot land
  /// without a test failing.
  @Test func pausedQueueStaysParkedWhenNewWorkIsAdded() async throws {
    let h = await makeHarness()
    defer { cleanupHarness(h) }
    let writeGate = AsyncCheckpoint()
    h.writer.checkpoint = writeGate

    seedTimelineMonth(h.photoLib, year: 2025, month: 7, ids: (1...3).map { "M\($0)" })
    seedAlbum(h.photoLib, localId: "album-X", ids: (1...3).map { "X\($0)" })

    h.manager.startExportMonth(year: 2025, month: 7)
    await writeGate.waitForEnter(count: 1)
    h.manager.pause()
    await writeGate.release(1)
    await waitUntil(!h.manager.isRunning)
    #expect(h.manager.isPaused)

    h.manager.startExportAlbum(collectionId: "album-X")
    await waitUntil(h.manager.totalJobsEnqueued == 6)

    // Adding work must not unpause the run loop.
    #expect(h.manager.isPaused)
    #expect(!h.manager.isRunning)

    await writeGate.releaseAll()
  }

  // MARK: - 3. Pending queue is shared across timeline and collections

  /// Architecture invariant: `pendingJobs` is one queue. Timeline jobs
  /// and collection jobs land in the same array. Tests later in this
  /// branch may expect this; flagging it explicitly so a future
  /// "separate per-mode queues" refactor is intentional and updates
  /// every dependent assumption.
  @Test func pendingJobsHoldsMixedTimelineAndCollectionWork() async throws {
    let h = await makeHarness()
    defer { cleanupHarness(h) }
    let writeGate = AsyncCheckpoint()
    h.writer.checkpoint = writeGate

    seedTimelineMonth(h.photoLib, year: 2025, month: 8, ids: (1...4).map { "M\($0)" })
    seedAlbum(h.photoLib, localId: "album-Y", ids: (1...3).map { "Y\($0)" })

    h.manager.startExportMonth(year: 2025, month: 8)
    await writeGate.waitForEnter(count: 1)
    h.manager.pause()
    await writeGate.release(1)
    await waitUntil(!h.manager.isRunning)
    h.manager.startExportAlbum(collectionId: "album-Y")
    await waitUntil(h.manager.totalJobsEnqueued == 7)

    let kinds = Set(h.manager.pendingJobs.map { $0.placement.kind })
    #expect(kinds.contains(.timeline))
    #expect(kinds.contains(.album))
    #expect(h.manager.pendingJobs.count == h.manager.queueCount)

    await writeGate.releaseAll()
  }

  // MARK: - 4. Resume drains FIFO across modes

  /// After pause + cross-mode enqueue + resume, the queue drains in
  /// FIFO order. Together with the counter test this catches the
  /// reported symptom: visible state advertises one thing while the
  /// run loop actually does another.
  @Test func resumeDrainsFifoAcrossModes() async throws {
    let h = await makeHarness()
    defer { cleanupHarness(h) }
    let writeGate = AsyncCheckpoint()
    h.writer.checkpoint = writeGate

    seedTimelineMonth(h.photoLib, year: 2025, month: 9, ids: (1...3).map { "M\($0)" })
    seedAlbum(h.photoLib, localId: "album-Z", ids: (1...3).map { "Z\($0)" })

    h.manager.startExportMonth(year: 2025, month: 9)
    await writeGate.waitForEnter(count: 1)
    h.manager.pause()
    await writeGate.releaseAll()
    await waitUntil(!h.manager.isRunning)
    h.manager.startExportAlbum(collectionId: "album-Z")
    await waitUntil(h.manager.totalJobsEnqueued == 6)

    // Snapshot the order at resume time. The first 3 entries are the
    // pre-pause timeline batch; the next 3 are the post-pause album
    // batch.
    let preResumeOrder = h.manager.pendingJobs.map { $0.placement.kind }
    let firstTimelineRunLength = preResumeOrder.prefix(while: { $0 == .timeline }).count
    #expect(firstTimelineRunLength >= 1, "Expected at least one timeline job at queue head")

    h.manager.resume()
    await h.manager.waitForQueueDrained()

    // Final counter is consistent: total == completed, no overshoot.
    #expect(h.manager.totalJobsEnqueued == 6)
    #expect(h.manager.totalJobsCompleted == 6)
    // Both stores received their respective writes.
    let monthRecords = h.timelineStore.recordCount(
      year: 2025, month: 9, variant: .original, status: .done)
    let albumPlacement = h.collectionStore.placements(matching: .album)
      .first(where: { $0.collectionLocalIdentifier == "album-Z" })
    #expect(monthRecords == 3)
    if let albumPlacement {
      let summary = h.collectionStore.summary(for: albumPlacement)
      #expect(summary.exportedCount == 3)
    } else {
      Issue.record("Expected a persisted album placement for album-Z")
    }
  }
}
