import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Exports with "Convert HEIC to JPEG", forgets the history and imports the folder: the import
/// restores the exported variants, so exporting again converts and writes nothing.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct ConvertedHEICRoundTripTests {
  typealias Fixture = CollectionBackupFixture

  enum Destination: CaseIterable, Sendable { case timeline, album }

  struct Settings: Sendable, CustomTestStringConvertible {
    let selection: ExportVersionSelection
    let livePhotosPaired: Bool
    var testDescription: String { "\(selection), Live Photos paired: \(livePhotosPaired)" }
  }

  private static let settings = [
    Settings(selection: .edited, livePhotosPaired: false),
    Settings(selection: .edited, livePhotosPaired: true),
    Settings(selection: .editedWithOriginals, livePhotosPaired: true),
  ]

  /// An unedited Live Photo, an edit Photos serves as HEIC, and a JPEG that is never converted.
  private func makeHarness(_ settings: Settings) async -> CollectionImportHarness {
    let h = await CollectionImportHarness("ConvertedHEICRoundTrip")
    h.manager.convertHEICToJPEG = true
    h.manager.versionSelection = settings.selection
    h.manager.livePhotosPairedExport = settings.livePhotosPaired
    let assets = [
      h.addAsset(
        "live", "IMG_0001.HEIC", date: Fixture.date(1), originalUTI: "public.heic",
        isLivePhoto: true,
        extraResources: [
          TestAssetFactory.makeResource(type: .pairedVideo, originalFilename: "IMG_0001.MOV")
        ]),
      h.addAsset(
        "edit", "IMG_0002.HEIC", date: Fixture.date(2), hasAdjustments: true,
        originalUTI: "public.heic",
        extraResources: [
          TestAssetFactory.makeResource(
            type: .fullSizePhoto, originalFilename: "FullSizeRender.HEIC")
        ]),
      h.addAsset("jpeg", "IMG_0003.JPG", date: Fixture.date(3), originalUTI: "public.jpeg"),
    ]
    h.library.assetsByYearMonth["2023-11"] = assets
    h.library.assetsByAlbumLocalId["trip"] = assets
    h.library.collectionTree = [Fixture.album("trip", "Trip")]
    return h
  }

  private func export(_ destination: Destination, in h: CollectionImportHarness) async {
    switch destination {
    case .timeline: h.manager.startExportMonth(year: 2023, month: 11)
    case .album: h.manager.startExportAlbum(collectionId: "trip")
    }
    await h.manager.waitForQueueDrained()
  }

  /// Every completed variant as `asset variant filename`.
  private func completed(_ destination: Destination, in h: CollectionImportHarness)
    -> Set<String>
  {
    var result = Set<String>()
    for id in ["live", "edit", "jpeg"] {
      let variants: [ExportVariant: ExportVariantRecord]
      switch destination {
      case .timeline:
        variants = h.timeline.exportInfo(assetId: id)?.variants ?? [:]
      case .album:
        variants =
          h.collections.placements.values.first.flatMap {
            h.collections.exportInfo(assetId: id, placement: $0)?.variants
          } ?? [:]
      }
      for (variant, record) in variants where record.status == .done {
        result.insert("\(id) \(variant.rawValue) \(record.filename ?? "-")")
      }
    }
    return result
  }

  private func expectedVariants(_ settings: Settings) -> Set<String> {
    var expected: Set<String> = [
      "live edited IMG_0001.JPG", "edit edited IMG_0002.JPG", "jpeg original IMG_0003.JPG",
    ]
    if settings.livePhotosPaired { expected.insert("live editedPairedVideo IMG_0001.MOV") }
    if settings.selection == .editedWithOriginals {
      expected.formUnion([
        "live original IMG_0001_orig.HEIC", "edit original IMG_0002_orig.HEIC",
        "live originalPairedVideo IMG_0001_orig.MOV",
      ])
    }
    return expected
  }

  @Test(arguments: Destination.allCases, settings)
  func importedConversionsAreNotExportedAgain(_ destination: Destination, _ settings: Settings)
    async throws
  {
    let h = await makeHarness(settings)
    await export(destination, in: h)
    let expected = expectedVariants(settings)
    try #require(completed(destination, in: h) == expected)
    try #require(h.imageConverter.convertCalls.count == 2)
    let listing = try Fixture.listing(of: h.root)
    try #require(listing.count == expected.count, "\(listing.keys.sorted())")
    let writes = h.writer.writeCalls.count
    let copies = h.fileSystem.copyCalls.count
    let moves = h.fileSystem.moveCalls.count

    await h.wipeHistory()
    try #require(completed(destination, in: h).isEmpty)
    await h.importBackup()
    #expect(h.manager.importError == nil)
    #expect(completed(destination, in: h) == expected)

    await export(destination, in: h)
    #expect(h.imageConverter.convertCalls.count == 2)
    #expect(h.writer.writeCalls.count == writes)
    #expect(h.fileSystem.copyCalls.count == copies)
    #expect(h.fileSystem.moveCalls.count == moves)
    #expect(try Fixture.listing(of: h.root) == listing)
    await h.cleanup()
  }

  /// Control: without the import, the second export converts both photos again.
  @Test(arguments: Destination.allCases)
  func withoutTheImportConversionsRunAgain(_ destination: Destination) async throws {
    let h = await makeHarness(Settings(selection: .edited, livePhotosPaired: false))
    await export(destination, in: h)
    try #require(h.imageConverter.convertCalls.count == 2)
    await h.wipeHistory()
    await export(destination, in: h)
    #expect(h.imageConverter.convertCalls.count == 4)
    await h.cleanup()
  }
}
