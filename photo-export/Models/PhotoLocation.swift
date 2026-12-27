import Foundation

/// Where Photos says a photo was taken.
struct PhotoLocation: Equatable, Sendable {
  /// About one meter. Photos and a file's own GPS store the same place with slightly
  /// different rounding.
  static let tolerance = 0.000_01

  let latitude: Double
  let longitude: Double

  init?(latitude: Double, longitude: Double) {
    guard latitude.isFinite, longitude.isFinite, abs(latitude) <= 90, abs(longitude) <= 180
    else { return nil }
    self.latitude = latitude
    self.longitude = longitude
  }

  func isNear(_ other: PhotoLocation) -> Bool {
    let turn = abs(longitude - other.longitude)
    return abs(latitude - other.latitude) <= Self.tolerance
      && min(turn, 360 - turn) <= Self.tolerance
  }
}

/// What an export did about the location Photos has for a photo. Absent when the file needed
/// no change, or the setting was off.
enum ExportedLocation: String, Codable, Sendable {
  /// The file was saved with the location from Photos, so it is not Photos' own bytes.
  case embedded
  /// As `embedded`, with Photos' own bytes saved next to it as `_orig`.
  case embeddedWithOriginal
  /// The file needed the location, but it could not be added. The file is unchanged.
  case missing

  var isEmbedded: Bool { self != .missing }
}
