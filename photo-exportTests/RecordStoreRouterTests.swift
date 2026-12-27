import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Phase 1 unit tests for `RecordStoreRouter`. The router is the only place that
/// switches on `ExportPlacement.Kind` for record-store dispatch — these tests pin the
/// dispatch table so a future placement kind cannot be quietly added without updating
/// the router (and a corresponding test below).
///
/// Uses real `ExportRecordStore` and `CollectionExportRecordStore` instances against
/// temp-dir roots. The router's logic is dispatch only; observed-effect testing through
/// real stores is cheaper than mocking and closer to integration behavior.
@MainActor
struct RecordStoreRouterTests {

  // MARK: - Harness

  @MainActor
  private struct Harness {
    let router: RecordStoreRouter
    let timeline: ExportRecordStore
    let collection: CollectionExportRecordStore
    let root: URL

    func cleanup() {
      timeline.drainSynchronously()
      collection.drainSynchronously()
      try? FileManager.default.removeItem(at: root)
    }
  }

  private func makeHarness() async -> Harness {
    let root = TestScratch.directory("RecordStoreRouter")
    let timeline = ExportRecordStore(baseDirectoryURL: root)
    await timeline.configureAndWait(for: "test")
    let collection = CollectionExportRecordStore(baseDirectoryURL: root)
    await collection.configureAndWait(for: "test")
    let router = RecordStoreRouter(timelineStore: timeline, collectionStore: collection)
    return Harness(router: router, timeline: timeline, collection: collection, root: root)
  }

  // MARK: - Placement fixtures

  private func favorites() -> ExportPlacement { .favorites() }
  private func album(_ id: String) -> ExportPlacement {
    ExportPlacement(
      kind: .album,
      id: "collections:album:\(id)",
      displayName: "Album \(id)",
      collectionLocalIdentifier: id,
      relativePath: "Collections/Albums/Album-\(id)/",
      createdAt: Date(timeIntervalSince1970: 1_700_000_000))
  }
  private func sharedAlbum(_ id: String) -> ExportPlacement {
    ExportPlacement(
      kind: .sharedAlbum,
      id: "collections:shared-album:\(id)",
      displayName: "Shared \(id)",
      collectionLocalIdentifier: id,
      relativePath: "Collections/Shared Albums/Shared-\(id)/",
      createdAt: Date(timeIntervalSince1970: 1_700_000_001))
  }
  private func timeline(year: Int = 2025, month: Int = 7) -> ExportPlacement {
    .timeline(year: year, month: month)
  }

  // MARK: - Reads

  @Test func variants_timelinePlacement_readsFromTimelineStore() async {
    let h = await makeHarness()
    defer { h.cleanup() }

    h.timeline.markVariantExported(
      assetId: "a1", variant: .original,
      year: 2025, month: 7, relPath: "2025/07/",
      filename: "IMG_0001.HEIC", exportedAt: Date())

    let variants = h.router.variants(forAssetId: "a1", placement: timeline())
    #expect(variants[.original]?.status == .done)
    #expect(variants[.original]?.filename == "IMG_0001.HEIC")
  }

  @Test func variants_collectionPlacement_readsFromCollectionStore() async {
    let h = await makeHarness()
    defer { h.cleanup() }

    let placement = favorites()
    h.collection.upsertPlacement(placement)
    h.collection.markVariantExported(
      assetId: "a1", placement: placement, variant: .original,
      filename: "IMG_0001.HEIC", exportedAt: Date())

    let variants = h.router.variants(forAssetId: "a1", placement: placement)
    #expect(variants[.original]?.status == .done)
  }

  @Test func variants_missingRecord_returnsEmptyDict() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    #expect(h.router.variants(forAssetId: "missing", placement: timeline()).isEmpty)
    #expect(h.router.variants(forAssetId: "missing", placement: favorites()).isEmpty)
  }

  /// A timeline placement without a year and month has no claim folder, so every name reads
  /// as claimed, by either query, rather than free. Exports refuse such a placement before
  /// asking; that assertion is not tested.
  @Test func isFilenameClaimed_timelineWithoutYearMonth_failsClosed() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    let malformed = ExportPlacement(
      kind: .timeline, id: "timeline:unknown", displayName: "Unknown",
      collectionLocalIdentifier: nil, relativePath: "unknown/", createdAt: Date())
    #expect(malformed.timelineYearMonth == nil)

    #expect(
      h.router.isFilenameClaimed(
        "IMG_0001.JPG", placement: malformed, subfolder: nil, exceptVariant: .original,
        of: "a1"))
    #expect(
      h.router.isFilenameClaimed(
        "IMG_0001.JPG", placement: malformed, subfolder: nil, exceptAsset: "a1"))
    #expect(
      !h.router.isFilenameClaimed(
        "IMG_0001.JPG", placement: timeline(), subfolder: nil, exceptAsset: "a1"))
  }

  // Timeline year/month plumb-through: a non-2025/7 placement must persist its year and
  // month onto the stored record, not the `(0,0)` fallback the router uses when
  // `timelineYearMonth` returns nil.
  @Test func captureFinalCommit_timelinePreservesYearMonthFromPlacement() async throws {
    let h = await makeHarness()
    defer { h.cleanup() }
    let placement = timeline(year: 2019, month: 12)
    let commit = try h.router.captureFinalCommit(
      assetId: "a", placement: placement, variant: .original,
      relPath: "2019/12/", subfolder: "videos", acceptsEditedFallback: false,
      precedesEdits: nil)
    await commit("X.HEIC")

    for reload in [false, true] {
      if reload { await h.timeline.configureAndWait(for: "test") }
      let record = h.timeline.exportInfo(assetId: "a")
      #expect(record?.year == 2019)
      #expect(record?.month == 12)
      #expect(record?.relPath == "2019/12/")
      #expect(record?.variants[.original]?.status == .done)
      #expect(record?.variants[.original]?.filename == "X.HEIC")
      #expect(record?.variants[.original]?.subfolder == "videos")
    }
  }

  @Test func retryCompletionIsSpecificToScopeAndVariant() async throws {
    let h = await makeHarness()
    defer { h.cleanup() }
    let placements = [timeline(), favorites(), album("one"), sharedAlbum("two")]
    for placement in placements {
      if placement.kind != .timeline { h.collection.upsertPlacement(placement) }
      let commit = try h.router.captureFinalCommit(
        assetId: "asset", placement: placement, variant: .original,
        relPath: "2025/07/", subfolder: nil, acceptsEditedFallback: false,
        precedesEdits: nil)
      await commit("saved.jpg")
    }
    try await h.timeline.flush()
    try await h.collection.flush()
    for placement in placements {
      let scope = AutoSyncManager.retryScopeKey(for: placement)
      #expect(h.router.isRetryVariantDone(scope: scope, assetId: "asset", variant: .original))
      #expect(!h.router.isRetryVariantDone(scope: scope, assetId: "asset", variant: .edited))
      #expect(!h.router.isRetryVariantDone(scope: scope, assetId: "other", variant: .original))
    }
    #expect(
      !h.router.isRetryVariantDone(
        scope: .album(placementId: "another"), assetId: "asset", variant: .original))
  }

  // MARK: - Writes — dispatch coverage

  @Test func markVariantInProgress_dispatchesByPlacementKind() async {
    let h = await makeHarness()
    defer { h.cleanup() }

    // Timeline → timeline store.
    h.router.markVariantInProgress(
      assetId: "tl", placement: timeline(), variant: .original,
      relPath: "2025/07/", filename: "IMG_TL.HEIC")
    #expect(h.timeline.exportInfo(assetId: "tl")?.variants[.original]?.status == .inProgress)

    // Favorites → collection store, not timeline.
    let fav = favorites()
    h.collection.upsertPlacement(fav)
    h.router.markVariantInProgress(
      assetId: "fav", placement: fav, variant: .original,
      relPath: fav.relativePath, filename: "FAV.HEIC")
    #expect(
      h.collection.exportInfo(assetId: "fav", placement: fav)?.variants[.original]?.status
        == .inProgress)
    #expect(h.timeline.exportInfo(assetId: "fav") == nil)
  }

  @Test func captureFinalCommit_dispatchesByPlacementKind() async throws {
    let h = await makeHarness()
    defer { h.cleanup() }

    let alb = album("vacation")
    h.collection.upsertPlacement(alb)
    let commit = try h.router.captureFinalCommit(
      assetId: "a1", placement: alb, variant: .edited,
      relPath: alb.relativePath, subfolder: "videos",
      acceptsEditedFallback: false,
      precedesEdits: nil)
    await commit("v.HEIC")

    for reload in [false, true] {
      if reload { await h.collection.configureAndWait(for: "test") }
      let body = h.collection.exportInfo(assetId: "a1", placement: alb)
      #expect(body?.variants[.edited]?.status == .done)
      #expect(body?.variants[.edited]?.filename == "v.HEIC")
      #expect(body?.variants[.edited]?.subfolder == "videos")
      #expect(h.collection.placements[alb.id]?.relativePath == alb.relativePath)
      #expect(h.collection.placements[alb.id]?.createdAt == alb.createdAt)
      #expect(h.collection.placements[alb.id]?.displayName == alb.displayName)
      #expect(h.timeline.exportInfo(assetId: "a1") == nil)
    }
  }

  @Test func markVariantFailed_dispatchesByPlacementKind() async {
    let h = await makeHarness()
    defer { h.cleanup() }

    let shared = sharedAlbum("vac-shared")
    h.collection.upsertPlacement(shared)
    h.router.markVariantFailed(
      assetId: "a1", placement: shared, variant: .original,
      error: "disk full", at: Date())

    let body = h.collection.exportInfo(assetId: "a1", placement: shared)
    #expect(body?.variants[.original]?.status == .failed)
    #expect(body?.variants[.original]?.lastError == "disk full")
    #expect(h.timeline.exportInfo(assetId: "a1") == nil)
  }

  // MARK: - Cancellation cleanup

  @Test func removeInProgressVariant_removesOnlyInProgressVariants() async throws {
    let h = await makeHarness()
    defer { h.cleanup() }

    // Timeline path: in-progress → removed.
    h.router.markVariantInProgress(
      assetId: "tl", placement: timeline(), variant: .original,
      relPath: "2025/07/", filename: nil)
    h.router.removeInProgressVariant(
      assetId: "tl", placement: timeline(), variant: .original)
    #expect(h.timeline.exportInfo(assetId: "tl")?.variants[.original] == nil)

    // Timeline path: .done is NOT removed (only .inProgress is).
    let commit = try h.router.captureFinalCommit(
      assetId: "done", placement: timeline(), variant: .original,
      relPath: "2025/07/", subfolder: nil, acceptsEditedFallback: false,
      precedesEdits: nil)
    await commit("D.HEIC")
    h.router.removeInProgressVariant(
      assetId: "done", placement: timeline(), variant: .original)
    #expect(h.timeline.exportInfo(assetId: "done")?.variants[.original]?.status == .done)
  }

  @Test func removeInProgressVariant_collectionStore_sameContract() async throws {
    let h = await makeHarness()
    defer { h.cleanup() }
    let alb = album("a")
    h.collection.upsertPlacement(alb)

    h.router.markVariantInProgress(
      assetId: "in", placement: alb, variant: .original,
      relPath: alb.relativePath, filename: nil)
    h.router.removeInProgressVariant(
      assetId: "in", placement: alb, variant: .original)
    #expect(h.collection.exportInfo(assetId: "in", placement: alb) == nil)

    let commit = try h.router.captureFinalCommit(
      assetId: "kept", placement: alb, variant: .original,
      relPath: alb.relativePath, subfolder: nil, acceptsEditedFallback: false,
      precedesEdits: nil)
    await commit("K.HEIC")
    h.router.removeInProgressVariant(
      assetId: "kept", placement: alb, variant: .original)
    #expect(
      h.collection.exportInfo(assetId: "kept", placement: alb)?
        .variants[.original]?.status == .done)
  }

  @Test func removeInProgressVariant_missingRecord_isNoOp() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    h.router.removeInProgressVariant(
      assetId: "ghost", placement: timeline(), variant: .original)
    // Just expect no crash; no record to assert on.
  }

  /// `.failed` variants must be preserved across cancellation cleanup. Only `.inProgress`
  /// gets removed — `.done` and `.failed` survive (existing failures carry retry context
  /// AutoSync needs and the variant-recovery UI renders).
  @Test func removeInProgressVariant_preservesFailedVariants() async {
    let h = await makeHarness()
    defer { h.cleanup() }

    // Timeline path
    h.router.markVariantFailed(
      assetId: "tlf", placement: timeline(), variant: .original,
      error: "disk full", at: Date())
    h.router.removeInProgressVariant(
      assetId: "tlf", placement: timeline(), variant: .original)
    #expect(h.timeline.exportInfo(assetId: "tlf")?.variants[.original]?.status == .failed)

    // Collection path
    let alb = album("alb")
    h.collection.upsertPlacement(alb)
    h.router.markVariantFailed(
      assetId: "cf", placement: alb, variant: .original,
      error: "asset missing", at: Date())
    h.router.removeInProgressVariant(
      assetId: "cf", placement: alb, variant: .original)
    #expect(
      h.collection.exportInfo(assetId: "cf", placement: alb)?
        .variants[.original]?.status == .failed)
  }

  // MARK: - Reuse-source lookup

  @Test func findReuseSource_findsTimelineDoneFromCollectionPlacement() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    let now = Date()
    h.timeline.markVariantExported(
      assetId: "shared", variant: .original,
      year: 2025, month: 7, relPath: "2025/07/",
      filename: "X.HEIC", exportedAt: now)

    let alb = album("ALB")
    h.collection.upsertPlacement(alb)
    let reuse = h.router.findReuseSource(
      assetId: "shared", variant: .original, currentPlacement: alb)
    #expect(reuse?.filename == "X.HEIC")
    if case .timeline = reuse?.placement.kind {
    } else {
      Issue.record("Expected timeline placement; got \(String(describing: reuse?.placement))")
    }
  }

  @Test func findReuseSource_skipsTimelineWhenCurrentIsTimeline() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    h.timeline.markVariantExported(
      assetId: "x", variant: .original,
      year: 2025, month: 7, relPath: "2025/07/",
      filename: "X.HEIC", exportedAt: Date())
    let reuse = h.router.findReuseSource(
      assetId: "x", variant: .original, currentPlacement: timeline())
    #expect(reuse == nil, "timeline placement must not reuse from itself")
  }

  @Test func findReuseSource_findsCollectionDoneFromTimelinePlacement() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    let alb = album("from-album")
    h.collection.upsertPlacement(alb)
    h.collection.markVariantExported(
      assetId: "z", placement: alb, variant: .original,
      filename: "Z.HEIC", exportedAt: Date())
    let reuse = h.router.findReuseSource(
      assetId: "z", variant: .original, currentPlacement: timeline())
    #expect(reuse?.filename == "Z.HEIC")
    #expect(reuse?.placement.kind == .album)
  }

  @Test func findReuseSource_excludesCurrentCollectionPlacement() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    let alb = album("self")
    h.collection.upsertPlacement(alb)
    h.collection.markVariantExported(
      assetId: "z", placement: alb, variant: .original,
      filename: "Z.HEIC", exportedAt: Date())
    let reuse = h.router.findReuseSource(
      assetId: "z", variant: .original, currentPlacement: alb)
    #expect(reuse == nil, "current placement must be excluded from reuse search")
  }

  @Test func findReuseSource_returnsNilWhenNoDoneRecord() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    #expect(
      h.router.findReuseSource(
        assetId: "nothing", variant: .original, currentPlacement: timeline()) == nil)
  }

  @Test func findReuseSource_prefersTimelineOverCollection() async {
    // Plan: "Order: timeline first, then collection placements sorted by id."
    let h = await makeHarness()
    defer { h.cleanup() }
    h.timeline.markVariantExported(
      assetId: "z", variant: .original,
      year: 2025, month: 7, relPath: "2025/07/",
      filename: "TL.HEIC", exportedAt: Date())
    let alb = album("alb")
    h.collection.upsertPlacement(alb)
    h.collection.markVariantExported(
      assetId: "z", placement: alb, variant: .original,
      filename: "COLL.HEIC", exportedAt: Date())

    // Current placement is shared album → not a timeline, so timeline IS searched first.
    let shared = sharedAlbum("share")
    h.collection.upsertPlacement(shared)
    let reuse = h.router.findReuseSource(
      assetId: "z", variant: .original, currentPlacement: shared)
    #expect(reuse?.filename == "TL.HEIC", "timeline must be preferred over collection")
  }

  @Test func reuseSearchContinuesPastIncompatibleEdits() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    h.timeline.markVariantExported(
      assetId: "edit", variant: .edited, year: 2025, month: 7, relPath: "2025/07/",
      filename: "TL.heif", exportedAt: Date())
    let source = album("source")
    h.collection.upsertPlacement(source)
    h.collection.markVariantExported(
      assetId: "edit", placement: source, variant: .edited,
      filename: "EDIT.jpeg", exportedAt: Date())
    func sourceName(for output: String) -> String? {
      h.router.findReuseSource(
        assetId: "edit", variant: .edited, currentPlacement: .favorites(),
        accepts: { name, _ in ResourceSelection.sameImageFormat(name, output) })?.filename
    }
    #expect(sourceName(for: "PHOTO.JPG") == "EDIT.jpeg")
    #expect(sourceName(for: "PHOTO.HEIC") == "TL.heif")
    #expect(sourceName(for: "PHOTO.PNG") == nil)
  }

  // MARK: - ReuseSource per-variant subfolder (issue #38)

  /// `findReuseSource` reads `subfolder` from the *specific variant* it returns —
  /// not "the asset's first variant." Under mid-life toggle an asset can carry
  /// different `subfolder` values on its `.original` and `.edited` variants;
  /// asking for one must yield that one's true on-disk location, or VariantExporter
  /// would build the wrong source URL when copying. Pins the per-variant read
  /// against a future refactor that mistakenly reads `variants.first?.subfolder`.
  @Test func findReuseSource_returnsPerVariantSubfolder() async {
    let h = await makeHarness()
    defer { h.cleanup() }
    // Same asset, both variants written into the timeline store with different
    // `subfolder` values — the kind of split a mid-life toggle of `videoLayout`
    // produces on a standalone video.
    h.timeline.markVariantExported(
      assetId: "split-asset", variant: .original,
      year: 2025, month: 7, relPath: "2025/07/",
      filename: "X.MOV", exportedAt: Date(), subfolder: nil)
    h.timeline.markVariantExported(
      assetId: "split-asset", variant: .edited,
      year: 2025, month: 7, relPath: "2025/07/videos/",
      filename: "X.MOV", exportedAt: Date(), subfolder: "videos")

    let alb = album("ALB")
    h.collection.upsertPlacement(alb)

    let originalReuse = h.router.findReuseSource(
      assetId: "split-asset", variant: .original, currentPlacement: alb)
    #expect(originalReuse?.subfolder == nil)

    let editedReuse = h.router.findReuseSource(
      assetId: "split-asset", variant: .edited, currentPlacement: alb)
    #expect(editedReuse?.subfolder == "videos")
  }
}
