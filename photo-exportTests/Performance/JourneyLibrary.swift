import AppKit
import Testing

@testable import Photo_Export

#if DEBUG
  /// A fixed 1,000-item foreground year. Scale only the older inventory.
  @MainActor
  final class JourneyLibrary {
    let service = FakePhotoLibraryService()
    let image: NSImage
    var previewID: String?
    var requests: [PhotoFetchScope] = []

    init(size: Int) throws {
      let bitmap = try #require(
        CGContext(
          data: nil, width: 256, height: 256, bitsPerComponent: 8,
          bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
      bitmap.setFillColor(red: 0.1, green: 0.6, blue: 0.65, alpha: 1)
      bitmap.fill(CGRect(x: 0, y: 0, width: 256, height: 256))
      let pixels = try #require(bitmap.makeImage())
      image = NSImage(cgImage: pixels, size: NSSize(width: 256, height: 256))
      let calendar = Calendar(identifier: .gregorian)
      var index: [String: AssetDescriptor] = [:]
      for year in (2005...2025).reversed() {
        let total = year == 2025 ? 1000 : (size - 1000) / 20
        guard total > 0 else { continue }
        service.yearCounts.append((year, total))
        for month in 1...12 {
          let count =
            year == 2025 ? (month == 6 ? 120 : 80) : total / 12 + (month <= total % 12 ? 1 : 0)
          let start = try #require(
            calendar.date(from: DateComponents(year: year, month: month, day: 10)))
          var bucket: [AssetDescriptor] = []
          for i in 0..<count {
            let id = "j-\(year)-\(month)-\(i)"
            let asset = TestAssetFactory.makeAsset(
              id: id, creationDate: start.addingTimeInterval(Double(i)))
            index[id] = asset
            bucket.append(asset)
            if year == 2025 {
              let name = id + ".JPG"
              let resource = TestAssetFactory.makeResource(originalFilename: name, fileSize: 12)
              service.resourcesByAssetId[id] = [resource]
              service.detailsByAssetId[id] = AssetDetails(
                originalFilename: name, fileSize: 12, resources: [resource])
            }
          }
          service.assetsByYearMonth["\(year)-\(month)"] = bucket
        }
      }
      try #require(index.count == size)
      service.indexedTimeline = index
      service.favoritesAssets = Array((service.assetsByYearMonth["2025-6"] ?? []).prefix(40))
      service.decodedThumbnailOverride = { _, _, _ in pixels }
      service.fullImageRequestOverride = { [weak self] id in
        guard let self else { throw CancellationError() }
        previewID = id
        return image
      }
      service.cachedCountOverride = { [weak self] scope, adjusted in
        guard let self else { throw CancellationError() }
        requests.append(scope)
        if adjusted { return 0 }
        return try await self.service.countAssets(in: scope)
      }
    }
  }

  @MainActor
  @Test func journeyInventoryUsesBoundedImagesAndIndexedScopes() async throws {
    let fixture = try JourneyLibrary(size: 1000)
    let service = fixture.service
    #expect(service.yearCounts.reduce(0) { $0 + $1.count } == 1000)
    #expect(service.assetsByYearMonth.values.reduce(0) { $0 + $1.count } == 1000)
    let assets = try await service.fetchAssets(year: 2025, month: 6, mediaType: nil)
    #expect(assets.count == 120)
    let id = try #require(assets.first?.id)
    #expect(service.fetchAssetDescriptor(for: id)?.id == id)
    #expect(service.fetchAssetDescriptor(for: "not-an-id") == nil)
    #expect(service.thumbnailsByAssetId.isEmpty)
    let loaded = try await service.requestFullImage(for: id)
    #expect(loaded === fixture.image)
    #expect(try await service.cachedCountAssets(in: .timeline(year: 2025, month: 7)) == 80)
    service.missingAssetIds.insert(id)
    #expect(service.fetchAssetDescriptor(for: id) == nil)
  }
#endif
