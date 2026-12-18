import Foundation
import Testing

@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct CollectionSidebarBadgeTests {
  private func album(_ id: String) -> PhotoCollectionDescriptor {
    .init(
      id: "album:\(id)", localIdentifier: id, title: id, kind: .album, pathComponents: [],
      children: [])
  }

  @Test func onlyCurrentFailedVariantsRaiseAnAlert() async throws {
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service)
    let root = TestScratch.directory("SidebarFailures")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CollectionExportRecordStore(baseDirectoryURL: root)
    await store.configureAndWait(for: "A")
    let item = album("a")
    service.assetsByAlbumLocalId = [
      "a": [TestAssetFactory.makeAsset(id: "x", hasAdjustments: true)]
    ]
    let placement = try ExportPlacementResolver().placement(
      for: .album(collectionId: "a"), collections: [item], existingPlacements: [])
    store.upsertPlacement(placement)
    store.markVariantFailed(
      assetId: "x", placement: placement, variant: .edited, error: "failed", at: Date())
    store.flushPendingNotifications()
    let group = CoverageGroup.collection(item, counts: [item.id: 1], store: store, library: library)
    await group.load()
    #expect(group.result().hasFailure)
    store.markVariantExported(
      assetId: "x", placement: placement, variant: .edited, filename: "x.jpg", exportedAt: Date())
    store.flushPendingNotifications()
    #expect(!group.result().hasFailure)
    #expect(group.result().complete)
    try await store.flush()
  }

  @Test func equalCountsAndExcessHistoryDoNotProveCoverage() async throws {
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service)
    let root = TestScratch.directory("SidebarCoverage")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CollectionExportRecordStore(baseDirectoryURL: root)
    await store.configureAndWait(for: "A")
    let a = album("a")
    let b = album("b")
    let folder = PhotoCollectionDescriptor(
      id: "folder:f", localIdentifier: "f", title: "Folder", kind: .folder, pathComponents: [],
      children: [a, b])
    let outer = PhotoCollectionDescriptor(
      id: "folder:o", localIdentifier: "o", title: "Outer", kind: .folder, pathComponents: [],
      children: [folder])
    let counts = ["album:a": 1, "album:b": 1, "folder:f": 2, "folder:o": 2]
    func group(_ item: PhotoCollectionDescriptor, _ totals: [String: Int]? = nil) -> CoverageGroup {
      .collection(item, counts: totals ?? counts, store: store, library: library)
    }
    let photo = TestAssetFactory.makeAsset(id: "same", hasAdjustments: true)
    service.assetsByAlbumLocalId = ["a": [photo], "b": [photo]]
    var reads = 0
    service.progressiveStreamOverride = { _ in
      reads += 1
      return nil
    }
    await group(outer).load()
    #expect(reads == 0)
    #expect(group(outer).result().exported == 0)
    for id in ["a", "b"] {
      let placement = try ExportPlacementResolver().placement(
        for: .album(collectionId: id), collections: [outer], existingPlacements: [])
      store.upsertPlacement(placement)
      for asset in id == "a" ? ["same"] : ["old", "older"] {
        store.markVariantExported(
          assetId: asset, placement: placement, variant: .edited, filename: "\(asset).jpg",
          exportedAt: Date())
      }
    }
    store.flushPendingNotifications()
    let parentGroup = group(outer)
    let childGroup = group(a)
    async let parent: Void = parentGroup.load()
    async let child: Void = childGroup.load()
    _ = await (parent, child)
    for values in [[:], counts] {
      let failed = CoverageGroup.collection(
        a, counts: values, store: store, library: library, failed: [a.id]
      ).result()
      #expect(failed.unavailable)
      #expect(!failed.complete)
    }
    #expect(group(a).result().complete)
    #expect(group(a).result(selection: .editedWithOriginals).exported == 0)
    #expect(group(b).result().exported == 0)
    #expect(group(outer).result().exported == 1)
    #expect(!group(outer).result().complete)
    #expect(group(outer, ["album:a": 1, "folder:o": 1]).result().exported == nil)
    #expect(reads == 2)
    service.assetsByAlbumLocalId["a"] = [TestAssetFactory.makeAsset(id: "new")]
    library.invalidateCache()
    #expect(!group(a).result().complete)
    await group(a).load()
    #expect(group(a).result().exported == 0)
    #expect(reads == 3)
    try await store.flush()
  }

  @Test func timelineAggregatesOnlyKnownCurrentMembers() async throws {
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service)
    let root = TestScratch.directory("TimelineCoverage")
    defer { try? FileManager.default.removeItem(at: root) }
    let store = ExportRecordStore(baseDirectoryURL: root)
    await store.configureAndWait(for: "A")
    func year() -> CoverageGroup {
      .timeline(
        year: 2026,
        months: [
          1: .init(total: 40, revision: library.libraryRevision),
          2: .init(total: 42, revision: library.libraryRevision),
        ], total: 82, store: store, library: library)
    }
    var reads = 0
    service.progressiveStreamOverride = { _ in
      reads += 1
      return nil
    }
    await year().load()
    #expect(reads == 0)
    for month in 1...2 {
      let date = Calendar.current.date(from: DateComponents(year: 2026, month: month, day: 10))!
      let photos = (0..<(month == 1 ? 40 : 42)).map {
        TestAssetFactory.makeAsset(
          id: "\(month)-\($0)", creationDate: date, originalUTI: "public.heic", isLivePhoto: true)
      }
      service.assetsByYearMonth["2026-\(month)"] = photos
      for photo in photos.prefix(39) {
        store.markVariantExported(
          assetId: photo.id, variant: .original, year: 2026, month: month, relPath: "x",
          filename: "\(photo.id).HEIC", exportedAt: date)
      }
    }
    store.flushPendingNotifications()
    await year().load()
    #expect(year().result().exported == 78)
    #expect(year().result(livePhotosPaired: true).exported == 0)
    store.convertHEICToJPEG = true
    #expect(year().result().exported == 0)
    store.convertHEICToJPEG = false
    store.markVariantExported(
      assetId: "other", variant: .original, year: 2025, month: 3, relPath: "x",
      filename: "elsewhere.jpg", exportedAt: Date())
    store.flushPendingNotifications()
    await year().load()
    #expect(year().result().exported == 78)
    #expect(reads == 2)
    try await store.flush()
    await store.configureAndWait(for: "B")
    #expect(year().result().exported == 0)
    await store.configureAndWait(for: "A")
    #expect(year().result().exported == 78)
    #expect(reads == 2)
    library.invalidateCache()
    let march = Calendar.current.date(from: DateComponents(year: 2026, month: 3, day: 15))!
    service.assetsByYearMonth["2026-3"] = [
      TestAssetFactory.makeAsset(id: "1-0", creationDate: march)
    ]
    let moved = CoverageGroup.timeline(
      year: 2026, months: [3: .init(total: 1, revision: library.libraryRevision)], total: 1,
      store: store, library: library)
    await moved.load()
    #expect(moved.result().complete)
    store.markVariantExported(
      assetId: "stale", variant: .original, year: 2026, month: 3, relPath: "x",
      filename: "stale.jpg", exportedAt: march)
    store.flushPendingNotifications()
    #expect(moved.result().complete)
    service.assetsByYearMonth["2026-2"]?.removeLast()
    await year().load()
    #expect(year().result().exported == nil)
    library.isAuthorized = false
    #expect(year().result().exported == nil)
  }

  @Test func boundedReadsRejectLateFailuresAndCancelledSuccesses() async throws {
    let source = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: source)
    typealias Stream = AsyncThrowingStream<[AssetDescriptor], any Error>
    var held: [Stream.Continuation] = []
    var scopes: [PhotoFetchScope] = []
    source.progressiveStreamOverride = { scope in
      scopes.append(scope)
      let pair = Stream.makeStream()
      held.append(pair.continuation)
      return pair.stream
    }
    let inventory = library.coverageInventory
    let entries = (1...4).map { inventory.entry(for: .timeline(year: 2026, month: $0)) }
    let jobs = Task { await inventory.load(entries, library: library) }
    defer { for stream in held { stream.finish() } }
    try #require(await observe { held.count >= 2 })
    #expect(held.count == 2)
    held[0].finish()
    try #require(await observe { held.count >= 3 })
    #expect(held.count == 3)
    library.invalidateCache()
    let new = inventory.entry(for: entries[1].scope)
    let fresh = Task { await inventory.load([new], library: library) }
    try #require(await observe { held.count >= 4 })
    let asset = TestAssetFactory.makeAsset(id: "current")
    held.last?.yield([asset])
    held.last?.finish()
    await fresh.value
    held[1].yield([TestAssetFactory.makeAsset(id: "stale")])
    held[1].finish()
    held[2].finish(throwing: CocoaError(.fileReadUnknown))
    await jobs.value
    #expect(held.count == 4)
    #expect(new.members == ["current": asset])
    #expect(!new.failed)
    #expect(entries[1].members == nil)
    #expect(entries[2].members == nil)
    let duplicate = inventory.entry(for: .favorites)
    let duplicateJob = Task { await inventory.load([duplicate], library: library) }
    try #require(await observe { held.count == 5 })
    held[4].yield([asset, asset])
    held[4].finish()
    await duplicateJob.value
    #expect(duplicate.failed)
    #expect(duplicate.members == nil)
    let offscreen = (1...10).map { inventory.entry(for: .album(collectionId: "\($0)")) }
    let folder = Task { await inventory.load(offscreen, library: library) }
    try #require(await observe { held.count >= 7 })
    let shared = inventory.entry(for: scopes[5])
    let sibling = Task { await inventory.load([shared], library: library) }
    try #require(await observe { shared.readerCount == 2 })
    folder.cancel()
    let visible = Task { await inventory.load([duplicate], library: library) }
    try #require(await observe { held.count >= 8 })
    held[7].yield([asset])
    held[7].finish()
    held[5].yield([asset])
    held[5].finish()
    await visible.value
    await sibling.value
    await folder.value
    #expect(held.count == 8)
    #expect(duplicate.members == ["current": asset])
    #expect(!duplicate.failed)
    #expect(shared.members == ["current": asset])
  }
}
