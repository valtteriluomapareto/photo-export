import Foundation

/// Refreshes one export job's metadata without sharing PhotoKit objects with its caller.
protocol PhotoKitReading: Sendable {
  func contains(id: String, in placement: ExportPlacement) async -> Bool
  func readAsset(id: String, livePhotosPaired: Bool) async -> PhotoKitAssetSnapshot?
}

extension PhotoKitReading {
  func contains(id: String, in placement: ExportPlacement) async -> Bool {
    placement.kind == .timeline
  }
}

struct PhotoKitAssetSnapshot: Sendable {
  let descriptor: AssetDescriptor
  let resources: [ResourceDescriptor]
  /// Where Photos says the photo was taken.
  var location: PhotoLocation?

  static func mapping(
    _ asset: AssetDescriptor, resources: [ResourceDescriptor], livePhotosPaired: Bool,
    location: PhotoLocation? = nil
  ) -> Self {
    let original = ResourceSelection.selectOriginalResource(
      from: resources, mediaType: asset.mediaType)
    let live =
      asset.mediaType == .image
      && (asset.isLivePhoto
        || (livePhotosPaired
          && resources.contains { $0.type == .pairedVideo || $0.type == .fullSizePairedVideo }))
    return Self(
      descriptor: AssetDescriptor(
        id: asset.id, creationDate: asset.creationDate, mediaType: asset.mediaType,
        pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, duration: asset.duration,
        hasAdjustments: asset.hasAdjustments, originalUTI: original?.uniformTypeIdentifier,
        isLivePhoto: live),
      resources: resources, location: location)
  }
}

/// Preserves source compatibility for callers that already supply a synthetic library service.
/// Shipping composition supplies its export reader explicitly.
@MainActor
struct PhotoLibraryServiceReader: PhotoKitReading {
  let service: any PhotoLibraryService
  func contains(id: String, in placement: ExportPlacement) async -> Bool {
    let scope: PhotoFetchScope
    switch placement.kind {
    case .timeline: return true
    case .favorites: scope = .favorites
    case .album, .sharedAlbum:
      guard let collection = placement.collectionLocalIdentifier else { return false }
      scope =
        placement.kind == .album
        ? .album(collectionId: collection) : .sharedAlbum(collectionId: collection)
    }
    do {
      for try await batch in service.fetchAssetsProgressive(
        in: scope, mediaType: nil, batchSize: 200) where batch.contains(where: { $0.id == id })
      {
        return true
      }
    } catch { return false }
    return false
  }

  func readAsset(id: String, livePhotosPaired: Bool) async -> PhotoKitAssetSnapshot? {
    guard let descriptor = service.fetchAssetDescriptor(for: id) else { return nil }
    return PhotoKitAssetSnapshot(descriptor: descriptor, resources: service.resources(for: id))
  }
}
