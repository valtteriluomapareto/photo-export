import Foundation

/// Reads and replaces the GPS location in a JPEG's EXIF block without touching anything else.
///
/// Nothing in the block moves: a new GPS directory is added at its end and the header is
/// pointed at it, so camera notes that store offsets from the start of the block stay valid.
/// Image data, color profile, orientation and every other block are copied as they are. A
/// file this can't edit with certainty is refused. The same input always gives the same
/// output, so exporting again after lost history finds identical files.
enum JPEGLocationEditor {
  /// An upper bound on how much larger an edit makes a file, for ruling files out by size.
  static let maximumGrowth: UInt64 = 4096

  static func location(in jpeg: Data) -> PhotoLocation? {
    guard let layout = Layout(jpeg), let exif = layout.exif else { return nil }
    return location(in: TIFF(layout.bytes[exif.tiff]))
  }

  /// The numbers of the GPS tags in the file, in order.
  static func locationTags(in jpeg: Data) -> [Int] {
    guard let layout = Layout(jpeg), let exif = layout.exif,
      let tiff = TIFF(layout.bytes[exif.tiff]), let gps = gpsDirectory(of: tiff)
    else { return [] }
    return gps.entries.map { Int($0.tag) }
  }

  /// A copy of `jpeg` with `location` as its only GPS information, or nil when the file can't
  /// be edited safely.
  static func setting(_ location: PhotoLocation, in jpeg: Data) -> Data? {
    guard let layout = Layout(jpeg), !layout.hasXMPLocation else { return nil }
    let tiff: [UInt8]
    let replaced: Range<Int>
    if let exif = layout.exif {
      guard let edited = setting(location, in: TIFF(layout.bytes[exif.tiff])) else { return nil }
      tiff = edited
      replaced = exif.segment
    } else {
      tiff = newTIFF(with: location)
      replaced = layout.exifInsertion..<layout.exifInsertion
    }
    let payload = Array("Exif\0\0".utf8) + tiff
    // A segment's length has two bytes and counts itself.
    guard payload.count + 2 <= Int(UInt16.max) else { return nil }
    let segment =
      [0xFF, 0xE1] + ByteOrder.big.bytes(UInt16(payload.count + 2)) + payload
    var output = layout.bytes
    if let index = layout.pictureIndex {
      // Offsets in the index count from the index itself, so only a block before it may grow.
      guard replaced.upperBound <= index.lowerBound,
        growPrimaryImage(by: segment.count - replaced.count, index: index, in: &output)
      else { return nil }
    }
    output.replaceSubrange(replaced, with: segment)
    let result = Data(output)
    guard let written = self.location(in: result), written.isNear(location) else { return nil }
    return result
  }

  /// Whether two JPEGs are the same picture and metadata apart from the EXIF block, where an
  /// export writes the location.
  static func differOnlyInLocation(_ first: Data, _ second: Data) -> Bool {
    guard let first = Layout(first), let second = Layout(second) else { return false }
    return first.bytesWithoutLocation == second.bytesWithoutLocation
  }

  // MARK: - JPEG

  /// Where the metadata blocks before the image data are.
  private struct Layout {
    let bytes: [UInt8]
    private(set) var exif: (segment: Range<Int>, tiff: Range<Int>)?
    /// The TIFF structure of the multi-picture index.
    private(set) var pictureIndex: Range<Int>?
    private(set) var hasXMPLocation = false
    /// Where to add an EXIF block when there is none: after JFIF headers, which come first.
    private(set) var exifInsertion = 2

    init?(_ data: Data) {
      bytes = [UInt8](data)
      guard bytes.count > 4, bytes[0] == 0xFF, bytes[1] == 0xD8 else { return nil }
      var at = 2
      while true {
        guard at + 4 <= bytes.count, bytes[at] == 0xFF else { return nil }
        let marker = bytes[at + 1]
        // The image data starts here. Later images belong to the multi-picture index.
        if marker == 0xDA { return }
        // Fill bytes and markers without a length don't belong between metadata blocks.
        guard marker >= 0xC0, marker != 0xFF, !(0xD0...0xD9).contains(marker) else { return nil }
        let end = at + 2 + Int(bytes[at + 2]) << 8 + Int(bytes[at + 3])
        guard end >= at + 4, end <= bytes.count else { return nil }
        let payload = (at + 4)..<end
        switch marker {
        case 0xE0 where at == exifInsertion:
          exifInsertion = end
        case 0xE1 where exif == nil && starts(payload, with: "Exif\0\0"):
          exif = (at..<end, (payload.lowerBound + 6)..<end)
        case 0xE1 where starts(payload, with: "http://ns.adobe.com/"):
          // GPSLatitude and GPSLongitude
          if Data(bytes[payload]).range(of: Data("GPSL".utf8)) != nil { hasXMPLocation = true }
        case 0xE2 where pictureIndex == nil && starts(payload, with: "MPF\0"):
          pictureIndex = (payload.lowerBound + 4)..<end
        default:
          break
        }
        at = end
      }
    }

    /// The bytes with the blocks an added location changes left out.
    var bytesWithoutLocation: [UInt8] {
      var result = bytes
      let blocks = [exif?.segment, pictureIndex].compactMap { $0 }
      for block in blocks.sorted(by: { $0.lowerBound > $1.lowerBound }) {
        result.removeSubrange(block)
      }
      return result
    }

    private func starts(_ payload: Range<Int>, with text: String) -> Bool {
      bytes[payload].starts(with: text.utf8)
    }
  }

  /// The multi-picture index of an HDR photo records how long the primary image is.
  private static func growPrimaryImage(
    by growth: Int, index: Range<Int>, in bytes: inout [UInt8]
  ) -> Bool {
    let pictureList: UInt16 = 0xB002
    guard let tiff = TIFF(bytes[index]), let directory = tiff.directory(at: tiff.firstDirectory),
      let list = directory.entries.first(where: { $0.tag == pictureList }), list.count >= 16,
      let start = tiff.offset(at: list.valueAt), let size = tiff.uint32(at: start + 4)
    else { return false }
    let grown = Int(size) + growth
    guard let newSize = UInt32(exactly: grown) else { return false }
    let at = index.lowerBound + start + 4
    bytes.replaceSubrange(at..<(at + 4), with: tiff.order.bytes(newSize))
    return true
  }

  // MARK: - EXIF

  private enum Tag {
    static let gpsDirectory: UInt16 = 0x8825
    static let latitudeRef: UInt16 = 1
    static let latitude: UInt16 = 2
    static let longitudeRef: UInt16 = 3
    static let longitude: UInt16 = 4
  }

  private enum ByteOrder {
    case big, little

    func bytes(_ value: UInt16) -> [UInt8] {
      let big = [UInt8(value >> 8), UInt8(value & 0xFF)]
      return self == .big ? big : big.reversed()
    }

    func bytes(_ value: UInt32) -> [UInt8] {
      let big = (0..<4).map { UInt8(truncatingIfNeeded: value >> (24 - 8 * $0)) }
      return self == .big ? big : big.reversed()
    }
  }

  private struct Directory {
    struct Entry {
      let tag: UInt16
      let type: UInt16
      let count: UInt32
      /// Where the value, or its offset when it is longer than four bytes, is stored.
      let valueAt: Int
      let bytes: ArraySlice<UInt8>
    }
    let entries: [Entry]
    /// The offset of the directory after this one, as stored.
    let next: ArraySlice<UInt8>
  }

  /// Bounds-checked reads from a TIFF structure, which EXIF and multi-picture blocks both use.
  private struct TIFF {
    let bytes: [UInt8]
    let order: ByteOrder
    private(set) var firstDirectory = 0

    init?(_ slice: ArraySlice<UInt8>) {
      bytes = Array(slice)
      if bytes.starts(with: [0x4D, 0x4D, 0, 42]) {
        order = .big
      } else if bytes.starts(with: [0x49, 0x49, 42, 0]) {
        order = .little
      } else {
        return nil
      }
      guard let first = offset(at: 4) else { return nil }
      firstDirectory = first
    }

    func uint16(at offset: Int) -> UInt16? {
      guard offset >= 0, offset + 2 <= bytes.count else { return nil }
      let pair = (UInt16(bytes[offset]), UInt16(bytes[offset + 1]))
      return order == .big ? pair.0 << 8 | pair.1 : pair.1 << 8 | pair.0
    }

    func uint32(at offset: Int) -> UInt32? {
      guard offset >= 0, offset + 4 <= bytes.count else { return nil }
      let four = bytes[offset..<(offset + 4)]
      let ordered = order == .big ? Array(four) : four.reversed()
      return ordered.reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// Reads a stored offset, which must point inside the structure.
    func offset(at position: Int) -> Int? {
      guard let value = uint32(at: position), Int(value) >= 8, Int(value) < bytes.count
      else { return nil }
      return Int(value)
    }

    func directory(at start: Int) -> Directory? {
      guard let count = uint16(at: start), count > 0 else { return nil }
      let end = start + 2 + Int(count) * 12
      guard end + 4 <= bytes.count else { return nil }
      var entries: [Directory.Entry] = []
      for at in stride(from: start + 2, to: end, by: 12) {
        guard let tag = uint16(at: at), let type = uint16(at: at + 2),
          let number = uint32(at: at + 4)
        else { return nil }
        entries.append(
          .init(tag: tag, type: type, count: number, valueAt: at + 8, bytes: bytes[at..<(at + 12)]))
      }
      return Directory(entries: entries, next: bytes[end..<(end + 4)])
    }
  }

  private static func gpsDirectory(of tiff: TIFF) -> Directory? {
    guard
      let pointer = tiff.directory(at: tiff.firstDirectory)?.entries
        .first(where: { $0.tag == Tag.gpsDirectory }),
      let start = tiff.offset(at: pointer.valueAt)
    else { return nil }
    return tiff.directory(at: start)
  }

  private static func location(in tiff: TIFF?) -> PhotoLocation? {
    guard let tiff, let gps = gpsDirectory(of: tiff),
      let latitude = degrees(Tag.latitude, ref: Tag.latitudeRef, negative: "S", in: gps, tiff),
      let longitude = degrees(Tag.longitude, ref: Tag.longitudeRef, negative: "W", in: gps, tiff)
    else { return nil }
    return PhotoLocation(latitude: latitude, longitude: longitude)
  }

  /// Where the three rational numbers of a coordinate are.
  private static func coordinate(_ tag: UInt16, in gps: Directory, _ tiff: TIFF) -> Range<Int>? {
    let rational: UInt16 = 5
    guard let entry = gps.entries.first(where: { $0.tag == tag }), entry.type == rational,
      entry.count == 3, let start = tiff.offset(at: entry.valueAt), start + 24 <= tiff.bytes.count
    else { return nil }
    return start..<(start + 24)
  }

  private static func degrees(
    _ tag: UInt16, ref: UInt16, negative: Character, in gps: Directory, _ tiff: TIFF
  ) -> Double? {
    guard let values = coordinate(tag, in: gps, tiff),
      let sign = gps.entries.first(where: { $0.tag == ref })
    else { return nil }
    var result = 0.0
    for (index, unit) in [1.0, 60, 3600].enumerated() {
      let at = values.lowerBound + index * 8
      guard let top = tiff.uint32(at: at), let bottom = tiff.uint32(at: at + 4) else { return nil }
      if bottom == 0 {
        // Some cameras write 0/0 for unused seconds, and for all three without a fix.
        guard top == 0, index > 0 else { return nil }
        continue
      }
      result += Double(top) / Double(bottom) / unit
    }
    let letter = Character(UnicodeScalar(tiff.bytes[sign.valueAt]))
    return letter == negative ? -result : result
  }

  private static func setting(_ location: PhotoLocation, in tiff: TIFF?) -> [UInt8]? {
    guard let tiff, let first = tiff.directory(at: tiff.firstDirectory) else { return nil }
    var bytes = tiff.bytes
    if let old = gpsDirectory(of: tiff) {
      // The replaced directory stays in the file unused, so its coordinates must go.
      for tag in [Tag.latitude, Tag.longitude] {
        if let range = coordinate(tag, in: old, tiff) {
          bytes.replaceSubrange(range, with: [UInt8](repeating: 0, count: range.count))
        }
      }
    }
    func alignToWord() { if bytes.count % 2 == 1 { bytes.append(0) } }
    alignToWord()
    let gpsStart = UInt32(bytes.count)
    bytes += gpsDirectory(for: location, at: bytes.count, order: tiff.order)
    if let pointer = first.entries.first(where: { $0.tag == Tag.gpsDirectory }) {
      bytes.replaceSubrange(
        pointer.valueAt..<(pointer.valueAt + 4), with: tiff.order.bytes(gpsStart))
      return bytes
    }
    // The first directory has no room for another entry, so a longer copy takes its place.
    guard first.entries.count < Int(UInt16.max) else { return nil }
    alignToWord()
    bytes.replaceSubrange(4..<8, with: tiff.order.bytes(UInt32(bytes.count)))
    let pointer = entry(
      Tag.gpsDirectory, type: 4, count: 1, value: tiff.order.bytes(gpsStart), tiff.order)
    bytes += tiff.order.bytes(UInt16(first.entries.count + 1))
    // Entries are sorted by tag.
    let before = first.entries.prefix { $0.tag < Tag.gpsDirectory }
    for item in before { bytes += item.bytes }
    bytes += pointer
    for item in first.entries.dropFirst(before.count) { bytes += item.bytes }
    return bytes + first.next
  }

  private static func newTIFF(with location: PhotoLocation) -> [UInt8] {
    let order = ByteOrder.big
    let gpsStart = 8 + 2 + 12 + 4
    return [0x4D, 0x4D, 0, 42] + order.bytes(UInt32(8)) + order.bytes(UInt16(1))
      + entry(
        Tag.gpsDirectory, type: 4, count: 1, value: order.bytes(UInt32(gpsStart)), order)
      + [0, 0, 0, 0] + gpsDirectory(for: location, at: gpsStart, order: order)
  }

  private static func gpsDirectory(for location: PhotoLocation, at start: Int, order: ByteOrder)
    -> [UInt8]
  {
    let values = start + 2 + 5 * 12 + 4
    return order.bytes(UInt16(5))
      + entry(0, type: 1, count: 4, value: [2, 3, 0, 0], order)
      + entry(
        Tag.latitudeRef, type: 2, count: 2,
        value: Array((location.latitude < 0 ? "S\0" : "N\0").utf8), order)
      + entry(
        Tag.latitude, type: 5, count: 3, value: order.bytes(UInt32(values)), order)
      + entry(
        Tag.longitudeRef, type: 2, count: 2,
        value: Array((location.longitude < 0 ? "W\0" : "E\0").utf8), order)
      + entry(
        Tag.longitude, type: 5, count: 3, value: order.bytes(UInt32(values + 24)), order)
      + [0, 0, 0, 0]
      + rationals(location.latitude, order) + rationals(location.longitude, order)
  }

  private static func entry(
    _ tag: UInt16, type: UInt16, count: UInt32, value: [UInt8], _ order: ByteOrder
  ) -> [UInt8] {
    order.bytes(tag) + order.bytes(type) + order.bytes(count) + value
      + [UInt8](repeating: 0, count: 4 - value.count)
  }

  /// Degrees, minutes and seconds, with the seconds in ten-thousandths: about 3 mm.
  private static func rationals(_ coordinate: Double, _ order: ByteOrder) -> [UInt8] {
    let total = UInt64((abs(coordinate) * 36_000_000).rounded())
    let parts: [(UInt32, UInt32)] = [
      (UInt32(total / 36_000_000), 1), (UInt32(total / 600_000 % 60), 1),
      (UInt32(total % 600_000), 10_000),
    ]
    return parts.flatMap { order.bytes($0.0) + order.bytes($0.1) }
  }
}
