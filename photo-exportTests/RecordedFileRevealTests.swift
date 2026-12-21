import Foundation
import Testing

@testable import Photo_Export

@MainActor @Suite(.timeLimit(.minutes(2)))
struct RecordedFileRevealTests {
  @Test(arguments: [false, true])
  func reportsOnlyVerifiedCompanions(linked: Bool) async throws {
    let h = await ExportManagerHarness(label: "PartialFinder")
    defer { close(h) }
    let folder = h.dest.rootURL.appending(path: "2025/06")
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    for (variant, name) in [
      (ExportVariant.original, "photo.jpg"), (.originalPairedVideo, "movie.mov"),
    ] {
      h.store.markVariantExported(
        assetId: "id", variant: variant, year: 2025, month: 6, relPath: "2025/06/",
        filename: name, exportedAt: Date())
    }
    let photo = folder.appending(path: "photo.jpg")
    try Data([1]).write(to: photo)
    if linked {
      try fm.createSymbolicLink(at: folder.appending(path: "movie.mov"), withDestinationURL: photo)
    }
    var opened = [URL]()
    let result = await RecordedFileReveal.show(
      assetId: "id", placement: .timeline(year: 2025, month: 6), manager: h.manager,
      open: { opened = $0 })
    #expect(opened.map(\.path) == [photo.path])
    #expect(h.dest.openedScopeURLs == h.dest.closedScopeURLs)
    #expect(result == .partial(found: 1, recorded: 2))
  }

  @Test func revealsRecordedMonthAndSubfolderRejectsMissingOrLinkedFiles() async throws {
    let h = await ExportManagerHarness(label: "Finder")
    defer { close(h) }
    let root = h.dest.rootURL
    let folder = root.appending(path: "2024/03/videos")
    let target = folder.appending(path: "actual.mov")
    let fm = FileManager.default
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    let placement = ExportPlacement.timeline(year: 2026, month: 7)
    func mark(_ name: String) {
      h.store.markVariantExported(
        assetId: "id", variant: .original, year: 2024, month: 3,
        relPath: "2024/03/videos/", filename: name, exportedAt: Date(), subfolder: "videos")
    }
    var opened: [URL] = []
    func reveal() async -> RecordedFileReveal.Result {
      await RecordedFileReveal.show(
        assetId: "id", placement: placement, manager: h.manager, open: { opened += $0 })
    }
    mark("actual.mov")
    #expect(await reveal() == .unavailable)
    try Data([1]).write(to: target)
    #expect(await reveal() == .complete)
    let history = h.store.tileHistory(assetId: "id")
    #expect(history.savedMonth == "March 2024")
    let partial = AssetExportStatus(
      asset: TestAssetFactory.makeAsset(hasAdjustments: true), kind: .timeline,
      variants: history.variants, settings: .init(selection: .editedWithOriginals))
    #expect(
      partial.headline("July 2026", savedMonth: history.savedMonth)
        == "Partially exported to March 2024")
    mark("../actual.mov")
    #expect(await reveal() == .unavailable)
    mark("actual.mov")
    let outside = h.storeRoot.appending(path: "other.mov")
    try Data([2]).write(to: outside)
    try fm.removeItem(at: target)
    try fm.createSymbolicLink(at: target, withDestinationURL: outside)
    #expect(await reveal() == .unavailable)
    try fm.removeItem(at: folder)
    try fm.createSymbolicLink(at: folder, withDestinationURL: h.storeRoot)
    mark("other.mov")
    #expect(await reveal() == .unavailable)
    #expect(opened.map(\.path) == [target.path])
    #expect(h.dest.openedScopeURLs == h.dest.closedScopeURLs)
  }

  @Test(arguments: [false, true])
  func returningToSameHistoryOrChangingRecordDuringLookupFails(switchHistory: Bool) async throws {
    let h = await ExportManagerHarness(label: "DelayedFinder", destinationId: "A")
    defer { close(h) }
    let place = ExportPlacement.favorites()
    h.collectionStore.upsertPlacement(place)
    func write(_ name: String) {
      h.collectionStore.markVariantExported(
        assetId: "id", placement: place, variant: .original, filename: name, exportedAt: Date())
    }
    write("first.jpg")
    try await h.collectionStore.flush()
    var opened = false
    let gate = AsyncCheckpoint()
    let lookup = Task {
      await RecordedFileReveal.show(
        assetId: "id", placement: place, manager: h.manager,
        validate: { root, _ in
          await gate.enter()
          return [root.appending(path: "first.jpg")]
        },
        open: { _ in opened = true })
    }
    await gate.waitForEnter(count: 1)
    if switchHistory {
      await h.collectionStore.configureAndWait(for: "B")
      await h.collectionStore.configureAndWait(for: "A")
    } else {
      write("second.jpg")
    }
    await gate.releaseAll()
    let success = await lookup.value
    #expect(success == .unavailable)
    #expect(!opened)
    #expect(h.dest.openedScopeURLs == h.dest.closedScopeURLs)
  }

  @Test func cancelledFinderLookupDoesNotOpenWhenEligibleAgain() async throws {
    let h = await ExportManagerHarness(label: "FinderRevalidation")
    defer { close(h) }
    h.store.markVariantExported(
      assetId: "id", variant: .original, year: 2025, month: 7, relPath: "2025/07/",
      filename: "file.jpg", exportedAt: Date())
    let gate = AsyncCheckpoint()
    var opened = false
    let task = Task {
      await RecordedFileReveal.show(
        assetId: "id", placement: .timeline(year: 2025, month: 7), manager: h.manager,
        validate: { root, _ in
          await gate.enter()
          return [root.appending(path: "file.jpg")]
        },
        open: { _ in opened = true })
    }
    await gate.waitForEnter(count: 1)
    h.dest.canImportNow = false
    task.cancel()
    h.dest.canImportNow = true
    await gate.releaseAll()
    let shown = await task.value
    #expect(shown == .unavailable && !opened)
    #expect(h.dest.openedScopeURLs == h.dest.closedScopeURLs)
  }

  private func close(_ h: ExportManagerHarness) {
    h.store.drainSynchronously()
    h.collectionStore.drainSynchronously()
    h.dest.cleanup()
    try? FileManager.default.removeItem(at: h.storeRoot)
  }
}
