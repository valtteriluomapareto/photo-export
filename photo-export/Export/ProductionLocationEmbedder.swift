import Foundation
import ImageIO

/// Adds locations to JPEGs. Other formats are only checked.
struct ProductionLocationEmbedder: LocationEmbedding {
  func embed(_ location: PhotoLocation, from source: URL, to destination: URL) throws
    -> LocationEmbeddingOutcome
  {
    guard try Self.isJPEG(source) else {
      return Self.location(at: source)?.isNear(location) == true ? .unchanged : .unsupported
    }
    let jpeg = try Data(contentsOf: source)
    if JPEGLocationEditor.location(in: jpeg)?.isNear(location) == true { return .unchanged }
    guard let edited = JPEGLocationEditor.setting(location, in: jpeg) else { return .unsupported }
    try edited.write(to: destination)
    return .embedded
  }

  /// Judged by the contents. Photos can name a file with another format's extension.
  private static func isJPEG(_ url: URL) throws -> Bool {
    let file = try FileHandle(forReadingFrom: url)
    defer { try? file.close() }
    return try file.read(upToCount: 2) == Data([0xFF, 0xD8])
  }

  private static func location(at url: URL) -> PhotoLocation? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let gps = properties[kCGImagePropertyGPSDictionary] as? [CFString: Any],
      let latitude = gps[kCGImagePropertyGPSLatitude] as? Double,
      let longitude = gps[kCGImagePropertyGPSLongitude] as? Double
    else { return nil }
    let south = gps[kCGImagePropertyGPSLatitudeRef] as? String == "S"
    let west = gps[kCGImagePropertyGPSLongitudeRef] as? String == "W"
    return PhotoLocation(
      latitude: south ? -latitude : latitude, longitude: west ? -longitude : longitude)
  }
}
