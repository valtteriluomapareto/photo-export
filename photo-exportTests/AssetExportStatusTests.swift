import Combine
import Foundation
import Testing

@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct AssetExportStatusTests {
  private func record(_ status: ExportStatus, _ reason: ExportVariantReason? = nil)
    -> ExportVariantRecord
  {
    .init(filename: "file.jpg", status: status, exportDate: nil, lastError: nil, reason: reason)
  }

  @Test(arguments: [false, true], [false, true])
  func requirementsFollowConversionAndOriginals(convert: Bool, originals: Bool) {
    for edited in [false, true] {
      let asset = TestAssetFactory.makeAsset(
        hasAdjustments: edited, originalUTI: "public.heic", isLivePhoto: true)
      let settings = ExportSettingsSnapshot(
        selection: originals ? .editedWithOriginals : .edited, livePhotosPaired: true,
        convertHEICToJPEG: convert)
      let bytes: [ExportVariant: ExportVariantRecord] = [
        .edited: record(.done), .editedPairedVideo: record(.failed, .pairedVideoUnavailable),
      ]
      let status = AssetExportStatus(
        asset: asset, kind: .album, variants: bytes, settings: settings)
      let needsOriginal = originals || (!edited && !convert)
      #expect(status.required.contains(.original) == needsOriginal)
      #expect(status.required.contains(.originalPairedVideo) == needsOriginal)
      #expect(status.required.contains(.edited) == (edited || convert))
      #expect((status.state == .complete) == !needsOriginal)
      let shared = AssetExportStatus(
        asset: asset, kind: .sharedAlbum, variants: [.original: record(.done)], settings: settings)
      #expect(shared.required == [.original])
      #expect(shared.state == .complete)
    }
  }

  @Test func activeAndQueuedOutputsDoNotCoverOtherRequirements() {
    let asset = TestAssetFactory.makeAsset(hasAdjustments: true, isLivePhoto: true)
    func status(
      _ records: [ExportVariant: ExportVariantRecord], queued: Set<ExportVariant> = [],
      active: Set<ExportVariant> = []
    ) -> AssetExportStatus {
      AssetExportStatus(
        asset: asset, kind: .timeline, variants: records,
        settings: .init(selection: .edited, livePhotosPaired: true),
        activity: .init(queued: queued, active: active))
    }
    #expect(status([:]).state == .missing)
    #expect(status([.edited: record(.done)]).state == .partial)
    #expect(status([.edited: record(.done), .editedPairedVideo: record(.failed)]).state == .failed)
    #expect(
      status([.edited: record(.done), .editedPairedVideo: record(.failed, .pairedVideoUnavailable)])
        .state == .complete)
    #expect(
      status([
        .original: record(.done), .edited: record(.failed, .editedUnavailableOriginalBackedUp),
      ]).state == .complete)
    #expect(status([.edited: record(.inProgress), .original: record(.failed)]).state == .missing)
    #expect(status([:], queued: [.original]).state == .missing)
    let queued = status([:], queued: [.edited])
    #expect(queued.state == .queued)
    #expect(queued.outstanding == [.editedPairedVideo])
    #expect(status([:], queued: [.editedPairedVideo], active: [.edited]).state == .active)
    #expect(status([:], active: [.edited]).outstanding == [.editedPairedVideo])
  }

  @Test func queueRefreshesOnlyAffectedKeysAndRetainsOtherVariants() async throws {
    let h = await ExportManagerHarness(label: "AssetActivity")
    defer {
      h.manager.cancelAndClear()
      h.store.drainSynchronously()
      h.collectionStore.drainSynchronously()
      h.dest.cleanup()
      try? FileManager.default.removeItem(at: h.storeRoot)
    }
    let queue = try #require(h.manager.queueCoordinator)
    var job = h.manager.queuedTestJob("photo", placement: .favorites())
    job.outputs = [.edited]
    var next = job
    next.outputs = [.original]
    let other = h.manager.queuedTestJob("photo", placement: .timeline(year: 2025, month: 1))
    let unrelated = ObservationProbe { _ = queue.assetActivity.value(for: other.reservationKey) }
    defer { unrelated.stop() }
    queue.enqueue([job, next])
    #expect(queue.assetActivity.value(for: job.reservationKey).queued == [.edited, .original])
    queue.processQueueIfNeeded()
    #expect(queue.assetActivity.value(for: job.reservationKey).active == [.edited])
    #expect(queue.assetActivity.value(for: job.reservationKey).queued == [.original])
    h.manager.cancelAndClear()
    #expect(queue.assetActivity.value(for: job.reservationKey) == .init())
    #expect(unrelated.changeCount == 0)
    queue.enqueue([job])
    let cancellation = ObservationProbe(
      { _ = queue.assetActivity.value(for: job.reservationKey) },
      onChange: { h.manager.cancelAndClear() })
    queue.processQueueIfNeeded()
    cancellation.stop()
    #expect(queue.currentTask == nil)
    #expect(queue.assetActivity.value(for: job.reservationKey) == .init())
    #expect(h.manager.currentJobAssetId == nil)
  }

  @Test func cancellingAtQueueCountPublicationNeverRestoresActivity() async throws {
    let h = await ExportManagerHarness(label: "CancelActivity")
    defer {
      h.manager.cancelAndClear()
      h.store.drainSynchronously()
      h.collectionStore.drainSynchronously()
      h.dest.cleanup()
      try? FileManager.default.removeItem(at: h.storeRoot)
    }
    let queue = try #require(h.manager.queueCoordinator)
    var job = h.manager.queuedTestJob("photo", placement: .favorites())
    job.outputs = [.original]
    let sink = queue.$queueCount.filter { $0 > 0 }.prefix(1).sink { _ in h.manager.cancelAndClear()
    }
    queue.enqueue([job])
    sink.cancel()
    #expect(queue.pendingJobs.isEmpty)
    #expect(queue.assetActivity.value(for: job.reservationKey) == .init())
  }
}
