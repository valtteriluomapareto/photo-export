import Foundation
import Photos
import Testing
@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct PausedFinalJobTests {
  @MainActor private final class ActivityProbe: ExportRunActivity {
    var begins = 0
    var ends = 0
    func begin() { begins += 1 }
    func end() { ends += 1 }
  }
  @Test(arguments: [false, true]) func pauseLast(failingPreparation: Bool) async throws {
    let activity = ActivityProbe()
    let h = await ExportManagerHarness(label: "RegressionPause", runActivity: activity)
    let gate = AsyncCheckpoint()
    h.writer.checkpoint = gate
    let asset = TestAssetFactory.makeAsset(
      id: "a",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 1)))
    h.photoLib.assetsByYearMonth["2025-1"] = [asset]
    h.photoLib.resourcesByAssetId[asset.id] = [TestAssetFactory.makeResource()]
    h.manager.startExportMonth(year: 2025, month: 1)
    try #require(await gate.waitForEnter(count: 1))
    for prep in h.manager.currentPreparationTasks { await prep.value }
    let job = try #require(h.manager.currentTask)
    let delayed = AsyncThrowingStream<[AssetDescriptor], Error>.makeStream()
    if failingPreparation {
      h.photoLib.progressiveStreamOverride = { _ in delayed.stream }
      h.manager.startExportFavorites()
      try #require(h.manager.isPreparingExport)
    }
    h.manager.pause()
    await gate.releaseAll()
    await job.value
    if failingPreparation {
      #expect(h.manager.isPaused)
      delayed.continuation.finish(throwing: CocoaError(.fileReadUnknown))
      for prep in h.manager.currentPreparationTasks { await prep.value }
    }
    #expect(activity.begins == 1)
    #expect(activity.ends == 1)
    #expect(!h.manager.isPaused)
    h.manager.cancelAndClear()
    h.store.drainSynchronously()
    h.collectionStore.drainSynchronously()
    h.dest.cleanup()
  }
}
