import Foundation

@testable import Photo_Export

/// Adds the location as text at the end of the copy, so a test can tell the files apart.
final class FakeLocationEmbedder: LocationEmbedding, @unchecked Sendable {
  private let lock = NSLock()
  private var _calls: [PhotoLocation] = []
  private var _outcome = LocationEmbeddingOutcome.embedded
  private var _hook: (@Sendable () throws -> Void)?

  var calls: [PhotoLocation] { lock.withLock { _calls } }
  var outcome: LocationEmbeddingOutcome {
    get { lock.withLock { _outcome } }
    set { lock.withLock { _outcome = newValue } }
  }
  /// Runs before each embed, on the thread that does it.
  var hook: (@Sendable () throws -> Void)? {
    get { lock.withLock { _hook } }
    set { lock.withLock { _hook = newValue } }
  }

  static func marker(_ location: PhotoLocation) -> Data {
    Data("|\(location.latitude),\(location.longitude)".utf8)
  }

  func embed(_ location: PhotoLocation, from source: URL, to destination: URL) throws
    -> LocationEmbeddingOutcome
  {
    lock.withLock { _calls.append(location) }
    try hook?()
    guard outcome == .embedded else { return outcome }
    try (Data(contentsOf: source) + Self.marker(location)).write(to: destination)
    return .embedded
  }
}

/// The library reader, with a location for some of its photos.
@MainActor
final class LocatedPhotoReader: PhotoKitReading {
  let base: PhotoLibraryServiceReader
  var locations: [String: PhotoLocation] = [:]

  init(_ service: any PhotoLibraryService) { base = PhotoLibraryServiceReader(service: service) }

  func contains(id: String, in placement: ExportPlacement) async -> Bool {
    await base.contains(id: id, in: placement)
  }

  func readAsset(id: String, livePhotosPaired: Bool) async -> PhotoKitAssetSnapshot? {
    var snapshot = await base.readAsset(id: id, livePhotosPaired: livePhotosPaired)
    snapshot?.location = locations[id]
    return snapshot
  }
}
