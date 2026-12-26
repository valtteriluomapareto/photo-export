import Foundation
import Testing

@testable import Photo_Export

@Suite(.timeLimit(.minutes(1)))
struct JPEGLocationEditorTests {
  private static let turku = PhotoLocation(latitude: 60.4518, longitude: 22.2666)!

  /// Splits a JPEG at each marker segment, so a test can compare all but the location.
  private func segments(_ jpeg: Data) throws -> (blocks: [Data], rest: Data) {
    let bytes = [UInt8](jpeg)
    var blocks: [Data] = []
    var at = 2
    while bytes[at + 1] != 0xDA {
      try #require(bytes[at] == 0xFF)
      let end = at + 2 + Int(bytes[at + 2]) << 8 + Int(bytes[at + 3])
      blocks.append(Data(bytes[at..<end]))
      at = end
    }
    return (blocks, Data(bytes[at...]))
  }

  private func isExif(_ block: Data) -> Bool {
    Data(block.dropFirst(4).prefix(6)) == Data("Exif\0\0".utf8)
  }

  @Test func readsTheLocationACameraWrote() throws {
    for littleEndian in [false, true] {
      let location = try #require(
        JPEGLocationEditor.location(in: JPEGFixture(littleEndian: littleEndian).data()))
      #expect(abs(location.latitude - 60.169_95) < 0.000_001)
      #expect(abs(location.longitude - 24.937_533) < 0.000_001)
    }
  }

  @Test func readsSouthAndWestAsNegative() throws {
    var fixture = JPEGFixture()
    fixture.gps?.latitude.ref = "S"
    fixture.gps?.longitude.ref = "W"
    let location = try #require(JPEGLocationEditor.location(in: fixture.data()))
    #expect(location.latitude < 0 && location.longitude < 0)
  }

  @Test func noLocationWithoutUsableGPS() {
    #expect(JPEGLocationEditor.location(in: JPEGFixture(exif: false).data()) == nil)
    #expect(JPEGLocationEditor.location(in: JPEGFixture(gps: nil).data()) == nil)
    var empty = JPEGFixture()
    empty.gps?.latitude.degrees = [(0, 0), (0, 0), (0, 0)]
    #expect(JPEGLocationEditor.location(in: empty.data()) == nil)
  }

  @Test(arguments: [
    (60.1699, 24.9384), (-33.8568, 151.2153), (40.6892, -74.0445), (-22.9519, -43.2105),
    (0, 0), (90, 180), (-90, -180), (59.999_999_99, 9.999_999_999),
  ])
  func writesEveryPartOfTheWorld(latitude: Double, longitude: Double) throws {
    let wanted = try #require(PhotoLocation(latitude: latitude, longitude: longitude))
    for fixture in [
      JPEGFixture(), JPEGFixture(littleEndian: true), JPEGFixture(gps: nil),
      JPEGFixture(littleEndian: true, gps: nil), JPEGFixture(exif: false),
      JPEGFixture(jfif: true, exif: false), JPEGFixture(multiPicture: true),
    ] {
      let edited = try #require(JPEGLocationEditor.setting(wanted, in: fixture.data()))
      let read = try #require(JPEGLocationEditor.location(in: edited))
      #expect(abs(read.latitude - latitude) < 0.000_000_1)
      #expect(abs(read.longitude - longitude) < 0.000_000_1)
    }
  }

  @Test func changesNothingButTheLocationBlock() throws {
    let original = JPEGFixture(jfif: true, multiPicture: true, xmp: "<x/>").data()
    let edited = try #require(JPEGLocationEditor.setting(Self.turku, in: original))
    let before = try segments(original)
    let after = try segments(edited)
    #expect(after.rest == before.rest)
    try #require(after.blocks.count == before.blocks.count)
    for (old, new) in zip(before.blocks, after.blocks) where !isExif(old) {
      if Data(old.dropFirst(4).prefix(4)) == Data("MPF\0".utf8) {
        #expect(old.count == new.count)
      } else {
        #expect(old == new)
      }
    }
    // Camera notes keep their place, because they can hold offsets from the start of the block.
    let oldExif = try #require(before.blocks.first(where: isExif))
    let newExif = try #require(after.blocks.first(where: isExif))
    let note = JPEGFixture.makerNote
    #expect(oldExif.range(of: note) != nil)
    #expect(oldExif.range(of: note) == newExif.range(of: note))
    #expect(newExif.range(of: Data(JPEGFixture.maker.utf8)) != nil)
  }

  @Test func oldCoordinatesAltitudeDirectionAndTimeAreGone() throws {
    let original = JPEGFixture().data()
    let edited = try #require(JPEGLocationEditor.setting(Self.turku, in: original))
    // 60/1 10/1 1182/100, the old latitude.
    let old = Data([0, 0, 0, 60, 0, 0, 0, 1, 0, 0, 0, 10, 0, 0, 0, 1, 0, 0, 4, 158, 0, 0, 0, 100])
    #expect(original.range(of: old) != nil)
    #expect(edited.range(of: old) == nil)
    // The new block replaces the old one instead of adding to it, so it is the same as in a
    // file that never had an altitude, a direction or a time.
    var plain = JPEGFixture()
    plain.gps?.stale = false
    let plainEdited = try #require(JPEGLocationEditor.setting(Self.turku, in: plain.data()))
    let newBlock = Data([0, 5, 0, 0, 0, 1, 0, 0, 0, 4, 2, 3, 0, 0])
    let start = try #require(edited.range(of: newBlock)).lowerBound
    let plainStart = try #require(plainEdited.range(of: newBlock)).lowerBound
    // Up to the first absolute offset.
    #expect(edited[start..<(start + 34)] == plainEdited[plainStart..<(plainStart + 34)])
  }

  /// Its old coordinates can't be found, so they would stay in the file.
  @Test func unreadableOldLocationIsRefused() throws {
    var jpeg = JPEGFixture().data()
    // The GPS pointer: tag, type and count.
    let pointer = try #require(jpeg.range(of: Data([0x88, 0x25, 0, 4, 0, 0, 0, 1])))
    jpeg.replaceSubrange(pointer.upperBound..<(pointer.upperBound + 4), with: [0, 0, 0xFF, 0xF0])
    #expect(JPEGLocationEditor.setting(Self.turku, in: jpeg) == nil)
  }

  /// Growing a block after the index would move the second image without the index knowing.
  @Test func exifAfterTheMultiPictureIndexIsRefused() throws {
    let bytes = [UInt8](JPEGFixture(multiPicture: true).data())
    let exifEnd = 4 + Int(bytes[4]) << 8 + Int(bytes[5])
    let indexEnd = exifEnd + 2 + Int(bytes[exifEnd + 2]) << 8 + Int(bytes[exifEnd + 3])
    let swapped = Data(
      bytes[..<2] + bytes[exifEnd..<indexEnd] + bytes[2..<exifEnd] + bytes[indexEnd...])
    try #require(JPEGLocationEditor.location(in: swapped) != nil)
    #expect(JPEGLocationEditor.setting(Self.turku, in: swapped) == nil)
  }

  @Test(arguments: [false, true])
  func multiPictureIndexStillFindsBothImages(littleEndian: Bool) throws {
    let original = JPEGFixture(littleEndian: littleEndian, multiPicture: true).data()
    let edited = try #require(JPEGLocationEditor.setting(Self.turku, in: original))
    try #require(edited.count > original.count)
    for jpeg in [original, edited] {
      let pictures = try #require(JPEGFixture.pictures(in: jpeg))
      #expect(pictures.primarySize == pictures.secondStart)
      #expect(Array(jpeg[(pictures.primarySize - 2)..<pictures.primarySize]) == [0xFF, 0xD9])
      #expect(Array(jpeg[pictures.secondStart..<(pictures.secondStart + 2)]) == [0xFF, 0xD8])
    }
  }

  @Test func sameInputGivesTheSameOutputAndCanBeEditedAgain() throws {
    let original = JPEGFixture().data()
    let first = try #require(JPEGLocationEditor.setting(Self.turku, in: original))
    #expect(first == JPEGLocationEditor.setting(Self.turku, in: original))
    let helsinki = try #require(PhotoLocation(latitude: 60.1699, longitude: 24.9384))
    let second = try #require(JPEGLocationEditor.setting(helsinki, in: first))
    #expect(JPEGLocationEditor.location(in: second)?.isNear(helsinki) == true)
  }

  @Test func refusesFilesItCannotEditSafely() {
    let turku = Self.turku
    let valid = JPEGFixture().data()
    #expect(JPEGLocationEditor.setting(turku, in: Data()) == nil)
    #expect(JPEGLocationEditor.setting(turku, in: Data("not a photo".utf8)) == nil)
    #expect(JPEGLocationEditor.setting(turku, in: valid.prefix(40)) == nil)
    // No room left in the block.
    #expect(JPEGLocationEditor.setting(turku, in: JPEGFixture(padding: 65_200).data()) == nil)
    // A second copy of the old location, which would then disagree.
    let xmp = #"<rdf:Description exif:GPSLatitude="60,10.197N"/>"#
    #expect(JPEGLocationEditor.setting(turku, in: JPEGFixture(xmp: xmp).data()) == nil)
  }

  /// Damaged files must be refused or edited, never crash.
  @Test func damagedFilesNeverTrap() {
    let valid = JPEGFixture(jfif: true, multiPicture: true).data()
    let metadata = min(valid.count, 420)
    for at in 0..<metadata {
      for value: UInt8 in [0x00, 0x7F, 0xFF] {
        var damaged = valid
        damaged[at] = value
        _ = JPEGLocationEditor.location(in: damaged)
        _ = JPEGLocationEditor.setting(Self.turku, in: damaged)
        _ = JPEGLocationEditor.differOnlyInLocation(valid, damaged)
      }
      _ = JPEGLocationEditor.setting(Self.turku, in: valid.prefix(at))
    }
  }

  @Test func acceptsDataThatDoesNotStartAtIndexZero() {
    let slice = (Data([1, 2, 3]) + JPEGFixture().data()).dropFirst(3)
    #expect(JPEGLocationEditor.location(in: slice) != nil)
    #expect(JPEGLocationEditor.setting(Self.turku, in: slice) != nil)
  }

  @Test func tellsALocationChangeFromAnEdit() throws {
    for fixture in [
      JPEGFixture(), JPEGFixture(gps: nil), JPEGFixture(exif: false),
      JPEGFixture(multiPicture: true),
    ] {
      let original = fixture.data()
      let located = try #require(JPEGLocationEditor.setting(Self.turku, in: original))
      #expect(JPEGLocationEditor.differOnlyInLocation(original, located))
      #expect(JPEGLocationEditor.differOnlyInLocation(located, original))
      var edit = fixture
      edit.imageData[300] ^= 1
      #expect(!JPEGLocationEditor.differOnlyInLocation(edit.data(), located))
    }
    #expect(!JPEGLocationEditor.differOnlyInLocation(Data(), Data()))
  }

  @Test func nearbyMeansAboutAMeterAlsoAcrossTheDateLine() throws {
    let place = try #require(PhotoLocation(latitude: 60.1699, longitude: 24.9384))
    #expect(place.isNear(try #require(PhotoLocation(latitude: 60.169_905, longitude: 24.9384))))
    #expect(!place.isNear(try #require(PhotoLocation(latitude: 60.1701, longitude: 24.9384))))
    let east = try #require(PhotoLocation(latitude: 0, longitude: 180))
    #expect(east.isNear(try #require(PhotoLocation(latitude: 0, longitude: -180))))
    #expect(PhotoLocation(latitude: 91, longitude: 0) == nil)
    #expect(PhotoLocation(latitude: 0, longitude: .nan) == nil)
  }
}
