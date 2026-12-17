import Foundation
import Testing

@testable import Photo_Export

@MainActor
struct QueueReceiptTests {
  @Test func firstFailureDoesNotHideActiveGroup() throws {
    let request = ExportRequest(
      batchID: UUID(), source: .manual, generation: 1, store: .timeline,
      destinationID: "A", root: nil, settings: .init(selection: .edited))
    request.admit(jobs: 5, alreadyComplete: 0, deferred: 0)
    request.finishScan(failed: false)
    let effects = ExportJobEffects()
    effects.failures.insert(.original)
    request.settle(effects)
    for paused in [true, false] {
      let receipt = try #require(
        QueueReceipt(requests: [request], active: request.id, paused: paused))
      let group = try #require(receipt.current)
      #expect(group.status.contains(paused ? "Paused" : "Exporting"))
      #expect(group.status.contains("1 failed"))
    }
  }

  @Test func settingsAreNotACertificateOfSharedAlbumOutput() throws {
    let request = ExportRequest(
      batchID: UUID(), source: .manual, generation: 1, store: .collection,
      destinationID: "A", root: nil,
      settings: .init(selection: .editedWithOriginals, livePhotosPaired: true))
    request.admit(jobs: 2, alreadyComplete: 0, deferred: 0, shared: 0)
    let receipt = try #require(QueueReceipt(requests: [request], active: request.id))
    let group = try #require(receipt.groups.first)
    #expect(group.options.hasPrefix("Requested"))
    #expect(group.options.contains("Live Photo videos"))
    let saved = try JSONDecoder().decode(QueueReceipt.Group.self, from: JSONEncoder().encode(group))
    #expect(saved.options == group.options)
  }

  @Test func processedAndUnfinishedReconcileEvenWithHistoryAndOverlap() throws {
    let request = ExportRequest(
      batchID: UUID(), source: .manual, generation: 1,
      store: .timeline, destinationID: "A", root: URL(fileURLWithPath: "/Volumes/A"),
      settings: .init(selection: .editedWithOriginals))
    request.admit(jobs: 1240, alreadyComplete: 8, deferred: 3, shared: 5)
    request.finishScan(failed: false)
    for _ in 0..<122 {
      let written = ExportJobEffects()
      written.wrote = true
      request.settle(written)
    }
    let adopted = ExportJobEffects()
    adopted.adopted = true
    request.settle(adopted)
    for partial in [true, false] {
      let failed = ExportJobEffects()
      failed.failures.insert(.original)
      failed.wrote = partial
      request.settle(failed)
    }
    let receipt = try #require(QueueReceipt(requests: [request], active: request.id))
    #expect(receipt.processed == 125 && receipt.remaining == 1115)
    let group = try #require(receipt.groups.first)
    #expect(group.written == 122 && group.adopted == 1 && group.failed == 2)
    #expect(group.history == 8 && group.shared == 5 && group.partial == 1)
    #expect(group.skipped == 3 && group.deferred == 0)
    #expect(group.settings.selection == .editedWithOriginals)
    #expect(group.state == .exporting)
    request.interrupt()
    let stopped = try #require(QueueReceipt(requests: [request], active: nil))
    #expect(stopped.remaining == 1115 && stopped.groups.first?.state == .stopped)
    #expect(receipt.groups.first?.state == .exporting)
  }

  @Test(arguments: [false, true])
  func sharedWorkIsOnlyAttributedToItsOwner(stopped: Bool) throws {
    let batch = UUID()
    func group() -> ExportRequest {
      ExportRequest(
        batchID: batch, source: .manual, generation: 1, store: .timeline, destinationID: "A",
        root: nil, settings: .init(selection: .edited))
    }
    let owner = group()
    let duplicate = group()
    owner.admit(jobs: 1, alreadyComplete: 0, deferred: 0)
    duplicate.admit(jobs: 0, alreadyComplete: 0, deferred: 0, shared: 1)
    owner.finishScan(failed: false)
    duplicate.finishScan(failed: false)
    if stopped {
      owner.interrupt()
      duplicate.interrupt()
    } else {
      let failure = ExportJobEffects()
      failure.failures.insert(.original)
      owner.settle(failure)
    }
    let receipt = try #require(QueueReceipt(requests: [owner, duplicate], active: nil))
    #expect(receipt.remaining == (stopped ? 1 : 0))
    #expect(receipt.failed == (stopped ? 0 : 1))
    #expect(receipt.groups.last?.state.rawValue == "Shared with earlier requests")
  }

  @Test func lateDeferralAndNoOpRemainProcessed() throws {
    let request = ExportRequest(
      batchID: UUID(), source: .manual, generation: 1,
      store: .collection, destinationID: "B", root: nil, settings: .init(selection: .edited))
    request.admit(jobs: 2, alreadyComplete: 4, deferred: 2)
    request.settle(ExportJobEffects())
    let deferred = ExportJobEffects()
    deferred.deferred = true
    request.settle(deferred)
    request.finishScan(failed: true)
    let receipt = try #require(QueueReceipt(requests: [request], active: nil))
    let group = try #require(receipt.groups.first)
    #expect(receipt.processed == 2 && receipt.remaining == 0)
    #expect(group.history == 4 && group.unchanged == 1)
    #expect(group.skipped == 2 && group.deferred == 1)
    #expect(group.state == .incomplete)
    #expect(group.scanIncomplete)
  }
}
