import Photos
import Testing

@testable import Photo_Export

/// Phase 6 regression gate. Pins that every `PhotoLibraryService` method on
/// `ScreenshotPhotoLibraryService` returns curated synthetic data — not the empty /
/// nil values a production-PhotoKit call without authorisation would return.
///
/// Since issue #67 item 1 (May 2026), `ScreenshotPhotoLibraryService` is a peer
/// type — it no longer inherits from `PhotoLibraryManager`, so a newly-added
/// `PhotoLibraryService` method now fails to compile until it has a real
/// implementation here. That closes the structural hole this gate's previous
/// docstring called out as a "known limitation". The behavioral assertions
/// below still run as a safety net against a future regression that swaps the
/// curated content back to PhotoKit-shaped empties.
@MainActor
struct ScreenshotPhotoLibraryServiceOverridesTests {

  // MARK: - Auth

  @Test func authorizationOverrideReturnsAuthorized() async {
    let svc = ScreenshotPhotoLibraryService()
    let ok = await svc.requestAuthorization()
    #expect(ok)
    #expect(svc.isAuthorized)
    #expect(svc.authorizationStatus == .authorized)
  }

  // MARK: - Timeline reads

  @Test func fetchAssetsForYearMonthReturnsCuratedData() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let years = try svc.availableYears()
    #expect(
      !years.isEmpty,
      "screenshot mode must surface curated years; an empty list means the override didn't take")
    let firstYear = try #require(years.first)
    var yearAssets: [AssetDescriptor] = []
    for try await batch in svc.fetchAssetsProgressive(
      in: .timeline(year: firstYear, month: nil), mediaType: nil, batchSize: 200)
    {
      yearAssets += batch
    }
    #expect(
      !yearAssets.isEmpty,
      "the timeline scope must return curated synthetic assets, not an empty production result"
    )
  }

  @Test func availableYearsWithCountsReturnsCuratedData() throws {
    let svc = ScreenshotPhotoLibraryService()
    let counts = try svc.availableYearsWithCounts()
    #expect(!counts.isEmpty)
    #expect(
      counts.allSatisfy { $0.count > 0 },
      "every screenshot year must surface a non-zero curated count")
  }

  @Test func countAssetsForYearMonthReturnsCuratedData() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let years = try svc.availableYears()
    let firstYear = try #require(years.first)
    let total = try await svc.cachedCountAssets(in: .timeline(year: firstYear, month: nil))
    #expect(total > 0)
  }

  @Test func countAdjustedAssetsForYearMonthReturnsCuratedData() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let years = try svc.availableYears()
    let firstYear = try #require(years.first)
    let year = PhotoFetchScope.timeline(year: firstYear, month: nil)
    let total = try await svc.cachedCountAssets(in: year)
    let adjusted = try await svc.cachedCountAdjustedAssets(in: year)
    // Curated shape, as for scopes below; per-asset flags vary between processes.
    try #require(adjusted > 0)
    #expect(adjusted == total / 4)
  }

  @Test func everyTimelineMonthShowsDistinctPhotosDatedInThatMonth() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let calendar = Calendar(identifier: .gregorian)
    let now = Date()
    let currentYear = calendar.component(.year, from: now)
    #expect(
      try svc.availableYears().contains(currentYear - 2),
      "the timeline-multi-select surface highlights the two previous years")
    for year in try svc.availableYears() {
      for month in 1...12 {
        var assets: [AssetDescriptor] = []
        for try await batch in svc.fetchAssetsProgressive(
          in: .timeline(year: year, month: month), mediaType: nil, batchSize: 200)
        {
          assets += batch
        }
        let photos = assets.map { ScreenshotPhotoLibraryService.bundledImageName(for: $0.id) }
        #expect(Set(photos).count == photos.count, "\(year)-\(month) repeats a photo: \(photos)")
        for asset in assets {
          let date = try #require(asset.creationDate)
          #expect(calendar.component(.year, from: date) == year)
          #expect(calendar.component(.month, from: date) == month)
          // The service clamps to its own clock at fetch time, which is later than `now`.
          #expect(date <= Date())
        }
      }
    }
    let current = try await svc.countAssets(
      in: .timeline(year: currentYear, month: calendar.component(.month, from: now)))
    #expect(current == 12, "the current month is the grid the timeline surfaces capture")
  }

  // MARK: - Collections

  @Test func albumDescriptorIdsMatchTheShapeFolderTotalsLookUp() async throws {
    let svc = ScreenshotPhotoLibraryService()
    func albums(in descriptors: [PhotoCollectionDescriptor]) -> [PhotoCollectionDescriptor] {
      descriptors.flatMap { $0.kind == .album ? [$0] : albums(in: $0.children) }
    }
    for album in albums(in: try await svc.loadCollectionTree()) {
      #expect(album.id == "album:\(album.localIdentifier ?? "")")
    }
  }

  @Test func fetchCollectionTreeReturnsCuratedTree() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let tree = try await svc.loadCollectionTree()
    #expect(!tree.isEmpty)
    let kinds = Set(tree.map(\.kind))
    #expect(kinds.contains(.favorites))
    #expect(kinds.contains(.album))
    #expect(
      kinds.contains(.folder),
      "tree must include the Trips folder so folder-export surfaces in marketing captures")
    #expect(
      kinds.contains(.sharedAlbum),
      "tree must include the shared-album entry (issue #48) so the Shared Albums section renders")
  }

  @Test func fetchAssetsInFavoritesScopeReturnsCuratedFavorites() async throws {
    let svc = ScreenshotPhotoLibraryService()
    var favs: [AssetDescriptor] = []
    for try await batch in svc.fetchAssetsProgressive(
      in: .favorites, mediaType: nil, batchSize: 200)
    {
      favs += batch
    }
    #expect(
      !favs.isEmpty,
      "favorites scope must surface curated synthetic favorites, not empty production result")
  }

  @Test func fetchAssetsInAlbumScopeReturnsCuratedAlbumAssets() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let tree = try await svc.loadCollectionTree()
    let firstAlbum = tree.first { $0.kind == .album }
    let albumId = try #require(
      firstAlbum?.localIdentifier, "Curated tree must contain at least one album")
    var assets: [AssetDescriptor] = []
    for try await batch in svc.fetchAssetsProgressive(
      in: .album(collectionId: albumId), mediaType: nil, batchSize: 200)
    {
      assets += batch
    }
    #expect(!assets.isEmpty)
  }

  @Test func countAssetsInScopeReturnsCuratedCount() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let count = try await svc.countAssets(in: .favorites)
    #expect(count > 0)
  }

  @Test func countAdjustedAssetsInScopeReturnsCuratedCount() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let total = try await svc.countAssets(in: .favorites)
    let adjusted = try await svc.countAdjustedAssets(in: .favorites)
    #expect(
      adjusted == max(0, total / 4),
      "screenshot adjusted count must follow the curated max(0, total / 4) shape; any other value means the production path ran (which would throw `authorizationDenied` in unit tests)"
    )
  }

  @Test func cachedCountAssetsInScopeReturnsCuratedCount() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let count = try await svc.cachedCountAssets(in: .favorites)
    #expect(count > 0)
  }

  @Test func cachedCountAdjustedAssetsInScopeReturnsCuratedCount() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let total = try await svc.countAssets(in: .favorites)
    let adjusted = try await svc.cachedCountAdjustedAssets(in: .favorites)
    #expect(
      adjusted == max(0, total / 4),
      "cached adjusted count must follow the curated max(0, total / 4) shape; production would throw `authorizationDenied` from `collectionCountCache.count(_:_:)`'s producer"
    )
  }

  // MARK: - Asset details

  @Test func fetchAssetDescriptorReturnsCuratedDescriptor() {
    let svc = ScreenshotPhotoLibraryService()
    let descriptor = svc.fetchAssetDescriptor(for: "family-1")
    #expect(
      descriptor != nil,
      "screenshot service must surface a curated descriptor for any curated id, not nil")
  }

  @Test func resourcesReturnsCuratedResource() {
    let svc = ScreenshotPhotoLibraryService()
    let resources = svc.resources(for: "family-1")
    #expect(!resources.isEmpty)
    #expect(resources.first?.originalFilename == "family-1.HEIC")
  }

  @Test func assetDetailsReturnsCuratedDetails() {
    let svc = ScreenshotPhotoLibraryService()
    let details = svc.assetDetails(for: "family-1")
    #expect(details?.originalFilename == "family-1.HEIC")
  }

  // MARK: - Thumbnails

  @Test(arguments: [ThumbnailDeliveryMode.fast, .highQuality])
  func thumbnailReaderReturnsCuratedImage(delivery: ThumbnailDeliveryMode) async throws {
    let service: any PhotoLibraryService = ScreenshotPhotoLibraryService()
    let assets = await service.resolveThumbnailAssets(ids: ["family-1"])
    let asset = try #require(assets.first)
    #expect(assets.count == 1)
    #expect(asset.descriptor.id == "family-1")
    let size = delivery == .fast ? ThumbnailRequestSpec.gridSize : CGSize(width: 1024, height: 1024)
    let image = try #require(
      await service.thumbnailReader.image(
        for: asset, spec: ThumbnailRequestSpec(size: size, delivery: delivery)))
    #expect(image.width > 0 && image.height > 0)
  }

  @Test func requestPreviewReturnsImage() async throws {
    let svc = ScreenshotPhotoLibraryService()
    let img = try await svc.requestPreview(
      for: "family-1", pixelSize: CGSize(width: 2048, height: 2048), onDegraded: { _ in })
    #expect(img.size.width > 0 && img.size.height > 0)
  }

  // MARK: - Wiring

  /// Mirrors the `photo_exportApp` injection: in screenshot mode the wrapping
  /// `PhotoLibraryManager` holds an injected `ScreenshotPhotoLibraryService`
  /// as its `overrideService`, and forwards every `PhotoLibraryService`
  /// method to it. Without the wrapper, the UI's
  /// `@EnvironmentObject var photoLibraryManager: PhotoLibraryManager` would
  /// not reach the curated content.
  ///
  /// The load-bearing assertion is that the wrapper's auth state mirrors the
  /// override's. The peer-types property (`PhotoLibraryManager` is `final`,
  /// `ScreenshotPhotoLibraryService` does not inherit) is enforced at compile
  /// time — there's no runtime check that adds value.
  @Test func appWiringMirrorsOverrideServiceAuthState() {
    let screenshotService = ScreenshotPhotoLibraryService()
    let wrapped = PhotoLibraryManager(overrideService: screenshotService)

    #expect(
      wrapped.isAuthorized == true,
      "wrapped manager mirrors the override's auth state")
    #expect(
      wrapped.authorizationStatus == .authorized,
      "wrapped manager mirrors the override's auth status")
  }

  @Test(arguments: ["family-1", "synthetic-unlisted"])
  func exportReaderReturnsOnlyCuratedValues(id: String) async throws {
    let reader = ScreenshotPhotoKitReader(service: ScreenshotPhotoLibraryService())
    let value = try #require(await reader.readAsset(id: id, livePhotosPaired: true))
    #expect(value.descriptor.id == id)
    #expect(value.descriptor.originalUTI == "public.jpeg")
    #expect(value.descriptor.mediaType == .image)
    #expect(!value.descriptor.isLivePhoto)
    #expect(value.resources.count == 1)
    #expect(value.resources.first?.originalFilename == "\(id).HEIC")
    #expect(value.resources.first?.fileSize == 2_400_000)
  }

  @Test func screenshotCompositionSelectsSyntheticExportReader() async throws {
    // test-scratch: allow inspects shipping composition without building a core or starting IO
    let composition = AppComposition.screenshot(windowSize: nil)
    #expect(composition.photoKitReader is ScreenshotPhotoKitReader)
    let value = try #require(
      await composition.photoKitReader.readAsset(id: "family-1", livePhotosPaired: false))
    #expect(value.descriptor.id == "family-1")
    #expect(value.resources.first?.originalFilename == "family-1.HEIC")
  }
}
