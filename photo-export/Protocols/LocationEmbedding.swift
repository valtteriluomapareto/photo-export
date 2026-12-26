import Foundation

enum LocationEmbeddingOutcome: Equatable, Sendable {
  /// The file already has this location. Nothing was written.
  case unchanged
  /// A copy with the location is at the destination.
  case embedded
  /// The file needs the location, but its format or contents don't allow adding it. Nothing
  /// was written.
  case unsupported
}

/// Adds the location Photos has for a photo to a copy of its exported image.
protocol LocationEmbedding: Sendable {
  /// Reads `source` and, when its location differs, writes a copy at `destination`. Never
  /// changes `source`. Throws only when a file can't be read or written.
  func embed(_ location: PhotoLocation, from source: URL, to destination: URL) throws
    -> LocationEmbeddingOutcome
}
