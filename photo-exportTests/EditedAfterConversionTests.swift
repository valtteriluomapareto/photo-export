import Foundation
import Photos
import Testing

@testable import Photo_Export

/// "Convert HEIC to JPEG" records the JPEG made from an unedited HEIC as `.edited`. When the
/// photo is edited in Photos afterwards, that file can't contain the edit, so the next export
/// writes the edit next to it.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct EditedAfterConversionTests {
  typealias Fixture = CollectionBackupFixture

  enum Destination: CaseIterable, Sendable {
    case timeline, album

    var folder: String { self == .timeline ? "2023/11/" : "Collections/Albums/Trip/" }
  }

  private static let edit = TestAssetFactory.makeResource(
    type: .fullSizePhoto, originalFilename: "FullSizeRender.JPG")
  private static let motion = TestAssetFactory.makeResource(
    type: .pairedVideo, originalFilename: "IMG_0001.MOV")
  private static let editedMotion = TestAssetFactory.makeResource(
    type: .fullSizePairedVideo, originalFilename: "FullSizeRender.MOV")

  private func makeHarness(
    selection: ExportVersionSelection = .edited, live: Bool = false
  ) async -> CollectionImportHarness {
    let h = await CollectionImportHarness("EditedAfterConversion")
    h.manager.convertHEICToJPEG = true
    h.manager.versionSelection = selection
    h.manager.livePhotosPairedExport = live
    h.library.collectionTree = [Fixture.album("trip", "Trip")]
    setPhoto(edited: false, live: live, in: h)
    return h
  }

  /// Puts the photo into the library as Photos reports it before or after an edit.
  private func setPhoto(edited: Bool, live: Bool = false, in h: CollectionImportHarness) {
    var extra = live ? [Self.motion] : []
    if edited { extra += live ? [Self.edit, Self.editedMotion] : [Self.edit] }
    let photo = h.addAsset(
      "photo", "IMG_0001.HEIC", date: Fixture.date(1), hasAdjustments: edited,
      originalUTI: "public.heic", isLivePhoto: live, extraResources: extra)
    h.library.assetsByYearMonth["2023-11"] = [photo]
    h.library.assetsByAlbumLocalId["trip"] = [photo]
  }

  private func export(_ destination: Destination, in h: CollectionImportHarness) async {
    switch destination {
    case .timeline: h.manager.startExportMonth(year: 2023, month: 11)
    case .album: h.manager.startExportAlbum(collectionId: "trip")
    }
    await h.manager.waitForQueueDrained()
  }

  private func files(_ destination: Destination, in h: CollectionImportHarness) throws -> Set<
    String
  > {
    Set(
      try FileManager.default.contentsOfDirectory(
        atPath: h.root.appendingPathComponent(destination.folder).path))
  }

  private func bytes(_ name: String, _ destination: Destination, in h: CollectionImportHarness)
    throws -> Data
  {
    try Data(contentsOf: h.root.appendingPathComponent(destination.folder + name))
  }

  private func bytes(of resource: ResourceDescriptor) -> Data {
    FakeAssetResourceWriter.content(for: resource, assetId: "photo")
  }

  // MARK: - The edit is exported

  @Test(arguments: Destination.allCases, ExportVersionSelection.allCases)
  func laterEditIsExportedNextToTheConvertedFile(
    _ destination: Destination, _ selection: ExportVersionSelection
  ) async throws {
    let h = await makeHarness(selection: selection)
    let originals: Set<String> = selection == .edited ? [] : ["IMG_0001_orig.HEIC"]
    await export(destination, in: h)
    try #require(try files(destination, in: h) == originals.union(["IMG_0001.JPG"]))
    let converted = try bytes("IMG_0001.JPG", destination, in: h)

    setPhoto(edited: true, in: h)
    await export(destination, in: h)
    #expect(
      try files(destination, in: h) == originals.union(["IMG_0001.JPG", "IMG_0001 (1).JPG"]))
    #expect(try bytes("IMG_0001 (1).JPG", destination, in: h) == bytes(of: Self.edit))
    #expect(try bytes("IMG_0001.JPG", destination, in: h) == converted)

    let listing = try Fixture.listing(of: h.root)
    let writes = h.writer.writeCalls.count
    await export(destination, in: h)
    #expect(try Fixture.listing(of: h.root) == listing)
    #expect(h.writer.writeCalls.count == writes)
    await h.cleanup()
  }
}
