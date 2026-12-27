import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

@testable import Photo_Export

/// Checks files the embedder writes with ImageIO, which Photos, Preview and Finder read them with.
struct ProductionLocationEmbedderTests {
  private static let helsinki = PhotoLocation(latitude: 60.1699, longitude: 24.9384)!
  private static let santiago = PhotoLocation(latitude: -33.4489, longitude: -70.6693)!

  private let directory = TestScratch.directory("LocationEmbedder")

  init() throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
  }

  /// A small picture in `type`, with camera metadata and optionally a location.
  private func image(_ type: UTType, location: PhotoLocation?) throws -> URL {
    let space = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let context = try #require(
      CGContext(
        data: nil, width: 64, height: 48, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
    context.setFillColor(red: 0.9, green: 0.2, blue: 0.1, alpha: 1)
    context.fill(CGRect(x: 8, y: 4, width: 30, height: 20))
    var properties: [CFString: Any] = [
      kCGImagePropertyOrientation: 6,
      kCGImagePropertyExifDictionary: [
        kCGImagePropertyExifDateTimeOriginal: "2024:05:06 07:08:09"
      ],
      kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: "Camera"],
    ]
    if let location {
      properties[kCGImagePropertyGPSDictionary] = [
        kCGImagePropertyGPSLatitude: abs(location.latitude),
        kCGImagePropertyGPSLatitudeRef: location.latitude < 0 ? "S" : "N",
        kCGImagePropertyGPSLongitude: abs(location.longitude),
        kCGImagePropertyGPSLongitudeRef: location.longitude < 0 ? "W" : "E",
        kCGImagePropertyGPSAltitude: 12.5,
      ]
    }
    let url = directory.appendingPathComponent("source-\(UUID().uuidString)")
    let picture = try #require(context.makeImage())
    let destination = try #require(
      CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, picture, properties as CFDictionary)
    try #require(CGImageDestinationFinalize(destination))
    return url
  }

  private func read(_ url: URL) throws -> (properties: [String: Any], pixels: Data) {
    let source = try #require(CGImageSourceCreateWithURL(url as CFURL, nil))
    let properties = try #require(
      CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [String: Any])
    let picture = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    let pixels = try #require(picture.dataProvider?.data)
    return (properties, pixels as Data)
  }

  @Test(arguments: [nil, helsinki])
  func imageIOReadsTheNewLocationAndEverythingElseAsBefore(old: PhotoLocation?) throws {
    let source = try image(.jpeg, location: old)
    let output = directory.appendingPathComponent("output-\(UUID().uuidString)")
    #expect(
      try ProductionLocationEmbedder().embed(Self.santiago, from: source, to: output) == .embedded)

    var before = try read(source)
    var after = try read(output)
    let key = kCGImagePropertyGPSDictionary as String
    let gps = try #require(after.properties.removeValue(forKey: key) as? [CFString: Any])
    before.properties[key] = nil
    let latitude = try #require(gps[kCGImagePropertyGPSLatitude] as? Double)
    let longitude = try #require(gps[kCGImagePropertyGPSLongitude] as? Double)
    #expect(abs(latitude - 33.4489) < 0.000001)
    #expect(abs(longitude - 70.6693) < 0.000001)
    #expect(gps[kCGImagePropertyGPSLatitudeRef] as? String == "S")
    #expect(gps[kCGImagePropertyGPSLongitudeRef] as? String == "W")
    #expect(gps[kCGImagePropertyGPSAltitude] == nil)
    #expect(after.properties as NSDictionary == before.properties as NSDictionary)
    #expect(after.pixels == before.pixels)
    #expect(
      try ProductionLocationEmbedder().embed(Self.santiago, from: output, to: source)
        == .unchanged)
  }

  @Test(arguments: [UTType.heic, .tiff])
  func otherFormatsAreOnlyCompared(type: UTType) throws {
    let source = try image(type, location: Self.santiago)
    let written = try read(source).properties[kCGImagePropertyGPSDictionary as String]
    try #require(written != nil, "ImageIO didn’t write the location to compare with")
    let output = directory.appendingPathComponent("output-\(UUID().uuidString)")
    let embedder = ProductionLocationEmbedder()
    #expect(try embedder.embed(Self.santiago, from: source, to: output) == .unchanged)
    #expect(try embedder.embed(Self.helsinki, from: source, to: output) == .unsupported)
    let plain = try image(type, location: nil)
    #expect(try embedder.embed(Self.helsinki, from: plain, to: output) == .unsupported)
    #expect(!FileManager.default.fileExists(atPath: output.path))
  }

  @Test func anUnreadableFileIsAnErrorNotAMissingLocation() {
    let missing = directory.appendingPathComponent("gone.jpg")
    #expect(throws: (any Error).self) {
      try ProductionLocationEmbedder().embed(Self.helsinki, from: missing, to: missing)
    }
  }
}
