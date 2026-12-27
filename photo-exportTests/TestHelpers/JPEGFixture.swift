import Foundation

@testable import Photo_Export

/// Builds JPEG files byte by byte, so a test controls every metadata block. The image data is
/// arbitrary: no decoder has to accept it.
struct JPEGFixture {
  struct GPS {
    var latitude: (ref: String, degrees: [(UInt32, UInt32)])
    var longitude: (ref: String, degrees: [(UInt32, UInt32)])
    /// Also writes an altitude, a direction and a time.
    var stale = true

    /// Helsinki, written the way an iPhone does.
    static let helsinki = GPS(
      latitude: ("N", [(60, 1), (10, 1), (1182, 100)]),
      longitude: ("E", [(24, 1), (56, 1), (1512, 100)]))
  }

  var littleEndian = false
  var jfif = false
  var exif = true
  var gps: GPS? = .helsinki
  /// Adds a multi-picture index and a second image, as HDR photos have.
  var multiPicture = false
  var xmp: String?
  /// Pads the EXIF block, to reach the size limit of a segment.
  var padding = 0
  var imageData = Data((0..<600).map { UInt8($0 % 251) })

  static let maker = "Test Camera"
  static let makerNote = Data("Apple iOS\0maker-note-bytes".utf8)

  func data() -> Data {
    var primary = Data([0xFF, 0xD8])
    if jfif { primary += segment(0xE0, Data("JFIF\0".utf8) + Data([1, 1, 0, 0, 1, 0, 1, 0, 0])) }
    if exif { primary += segment(0xE1, Data("Exif\0\0".utf8) + tiff()) }
    if let xmp { primary += segment(0xE1, Data("http://ns.adobe.com/xap/1.0/\0\(xmp)".utf8)) }
    let rest =
      segment(0xDB, Data(repeating: 7, count: 65)) + segment(0xDA, Data([1, 1, 0, 0, 63, 0]))
      + imageData + Data([0xFF, 0xD9])
    guard multiPicture else { return primary + rest }
    let second = Data([0xFF, 0xD8]) + segment(0xFE, Data("gain map".utf8)) + Data([0xFF, 0xD9])
    let indexLength = 4 + 4 + 8 + 2 + 3 * 12 + 4 + 32
    let primarySize = primary.count + indexLength + rest.count
    // Offsets in the index count from its own header, which follows the marker, length and tag.
    let secondOffset = primarySize - (primary.count + 8)
    var index = u16(littleEndian ? 0x4949 : 0x4D4D, big: true) + u16(42) + u32(8)
    index += u16(3)
    index += entry(0xB000, type: 7, count: 4, value: Data("0100".utf8))
    index += entry(0xB001, type: 4, count: 1, value: u32(2))
    index += entry(0xB002, type: 7, count: 32, value: u32(50))
    index += u32(0)
    index += u32(0x0003_0000) + u32(UInt32(primarySize)) + u32(0) + u32(0)
    index += u32(0) + u32(UInt32(second.count)) + u32(UInt32(secondOffset)) + u32(0)
    return primary + segment(0xE2, Data("MPF\0".utf8) + index) + rest + second
  }

  /// The multi-picture index of `jpeg`: the primary image's size, and where the second starts.
  static func pictures(in jpeg: Data) -> (primarySize: Int, secondStart: Int)? {
    let jpeg = Data(jpeg)
    guard let tag = jpeg.range(of: Data("MPF\0".utf8)) else { return nil }
    let header = tag.upperBound
    let little = jpeg[header] == 0x49
    func value(_ offset: Int) -> Int {
      let bytes = jpeg[(header + offset)..<(header + offset + 4)]
      return (little ? Array(bytes.reversed()) : Array(bytes)).reduce(0) { $0 << 8 | Int($1) }
    }
    return (value(54), header + value(74))
  }

  private func tiff() -> Data {
    // Header, IFD0, then every value area in order. Offsets are fixed by the counts below.
    let hasGPS = gps != nil
    let ifd0Count = hasGPS ? 3 : 2
    let ifd0End = 8 + 2 + ifd0Count * 12 + 4
    let maker = Data((Self.maker + "\0").utf8)
    let exifIFD = ifd0End + maker.count
    let noteOffset = exifIFD + 2 + 12 + 4
    let gpsIFD = noteOffset + Self.makerNote.count + (Self.makerNote.count % 2)
    var out = u16(littleEndian ? 0x4949 : 0x4D4D, big: true) + u16(42) + u32(8)
    out += u16(UInt16(ifd0Count))
    out += entry(0x010F, type: 2, count: UInt32(maker.count), value: u32(UInt32(ifd0End)))
    out += entry(0x8769, type: 4, count: 1, value: u32(UInt32(exifIFD)))
    if hasGPS { out += entry(0x8825, type: 4, count: 1, value: u32(UInt32(gpsIFD))) }
    out += u32(0) + maker
    out += u16(1)
    out += entry(
      0x927C, type: 7, count: UInt32(Self.makerNote.count), value: u32(UInt32(noteOffset)))
    out += u32(0) + Self.makerNote
    if out.count % 2 == 1 { out.append(0) }
    if let gps { out += gpsBlock(gps, at: gpsIFD) }
    return out + Data(count: padding)
  }

  private func gpsBlock(_ gps: GPS, at start: Int) -> Data {
    let count = gps.stale ? 8 : 4
    var values = Data()
    let area = start + 2 + count * 12 + 4
    func rationals(_ list: [(UInt32, UInt32)]) -> Data {
      let offset = UInt32(area + values.count)
      for (top, bottom) in list { values += u32(top) + u32(bottom) }
      return u32(offset)
    }
    var out = u16(UInt16(count))
    out += entry(1, type: 2, count: 2, value: Data(gps.latitude.ref.utf8))
    out += entry(2, type: 5, count: 3, value: rationals(gps.latitude.degrees))
    out += entry(3, type: 2, count: 2, value: Data(gps.longitude.ref.utf8))
    out += entry(4, type: 5, count: 3, value: rationals(gps.longitude.degrees))
    if gps.stale {
      out += entry(5, type: 1, count: 1, value: Data([0]))
      out += entry(6, type: 5, count: 1, value: rationals([(263, 10)]))
      out += entry(7, type: 5, count: 3, value: rationals([(12, 1), (30, 1), (0, 1)]))
      out += entry(17, type: 5, count: 1, value: rationals([(180, 1)]))
    }
    return out + u32(0) + values
  }

  private func segment(_ marker: UInt8, _ payload: Data) -> Data {
    Data([0xFF, marker]) + u16(UInt16(payload.count + 2), big: true) + payload
  }

  private func entry(_ tag: UInt16, type: UInt16, count: UInt32, value: Data) -> Data {
    u16(tag) + u16(type) + u32(count) + value + Data(count: 4 - value.count)
  }

  private func u16(_ value: UInt16, big: Bool = false) -> Data {
    let bytes = [UInt8(value >> 8), UInt8(value & 0xFF)]
    return Data(big || !littleEndian ? bytes : bytes.reversed())
  }

  private func u32(_ value: UInt32) -> Data {
    let bytes = (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) }
    return Data(littleEndian ? bytes.reversed() : bytes)
  }
}
