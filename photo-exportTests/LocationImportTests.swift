import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Imports backups where a main file has a location added in Photos and Photos' own file is next
/// to it as `_orig`.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct LocationImportTests {
  enum Folder: CaseIterable { case timeline, album }

  private static let date = Calendar.current.date(
    from: DateComponents(year: 2025, month: 3, day: 15, hour: 12))!
  private static let original = JPEGFixture(gps: nil).data()
  private static let located = JPEGLocationEditor.setting(
    PhotoLocation(latitude: 60.1699, longitude: 24.9384)!, in: original)!

  private func plant(_ files: [String: Data], in directory: URL) throws {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for (name, data) in files {
      let url = directory.appendingPathComponent(name)
      try data.write(to: url)
      try FileManager.default.setAttributes(
        [.modificationDate: Self.date], ofItemAtPath: url.path)
    }
  }

  /// Imports `files` as the backup of one photo and returns the filename recorded for each of
  /// its variants.
  private func importing(
    _ files: [String: Data], into folder: Folder, edited: Bool, live: Bool = false
  ) async throws -> [ExportVariant: String] {
    let h = await CollectionImportHarness("LocationImport")
    var extra: [ResourceDescriptor] = []
    if edited {
      extra.append(
        TestAssetFactory.makeResource(
          type: .fullSizePhoto, originalFilename: "FullSizeRender.jpg"))
    }
    if live {
      extra.append(
        TestAssetFactory.makeResource(type: .pairedVideo, originalFilename: "Beach.MOV"))
    }
    if live, edited {
      extra.append(
        TestAssetFactory.makeResource(
          type: .fullSizePairedVideo, originalFilename: "FullSizeRender.MOV"))
    }
    let asset = h.addAsset(
      "beach", "Beach.jpg", date: Self.date, hasAdjustments: edited, originalUTI: "public.jpeg",
      isLivePhoto: live, extraResources: extra)
    h.library.assetsByYearMonth["2025-3"] = [asset]
    h.library.collectionTree = [CollectionBackupFixture.album("trip", "Trip")]
    h.library.assetsByAlbumLocalId["trip"] = [asset]
    let relative =
      folder == .album
      ? try h.exportDirectory(for: .album(collectionId: "trip"), asset: asset) : "2025/03/"
    try plant(files, in: h.root.appendingPathComponent(relative))
    await h.importBackup()
    let variants: [ExportVariant: ExportVariantRecord]? =
      if folder == .timeline {
        h.timeline.exportInfo(assetId: "beach")?.variants
      } else {
        h.collections.placements.values.first.flatMap {
          h.collections.exportInfo(assetId: "beach", placement: $0)?.variants
        }
      }
    await h.cleanup()
    return (variants ?? [:]).compactMapValues { $0.status == .done ? $0.filename : nil }
  }

  /// The photo was edited after its export. Taking the main file for that edit would mean the
  /// edit is never exported.
  @Test(arguments: Folder.allCases)
  func mainFileWithOnlyALocationAddedIsNotTheEdit(folder: Folder) async throws {
    let records = try await importing(
      ["Beach.jpg": Self.located, "Beach_orig.jpg": Self.original], into: folder, edited: true)
    #expect(records == [.original: "Beach.jpg"])
  }

  @Test(arguments: Folder.allCases)
  func laterEditNextToThePairIsFound(folder: Folder) async throws {
    var edit = JPEGFixture()
    edit.imageData = Data(repeating: 7, count: 900)
    let records = try await importing(
      [
        "Beach.jpg": Self.located, "Beach_orig.jpg": Self.original,
        "Beach (1).jpg": edit.data(),
      ], into: folder, edited: true)
    #expect(records == [.original: "Beach.jpg", .edited: "Beach (1).jpg"])
  }

  /// Same size, different picture.
  @Test(arguments: Folder.allCases)
  func editNextToItsOriginalIsStillTheEdit(folder: Folder) async throws {
    var edit = JPEGFixture()
    edit.imageData = Data(edit.imageData.reversed())
    let records = try await importing(
      ["Beach.jpg": edit.data(), "Beach_orig.jpg": Self.original], into: folder, edited: true)
    #expect(records == [.edited: "Beach.jpg", .original: "Beach_orig.jpg"])
  }

  @Test(arguments: Folder.allCases, [false, true])
  func videoOfAnUneditedLivePhotoStaysTheOriginals(folder: Folder, editedLater: Bool)
    async throws
  {
    let records = try await importing(
      [
        "Beach.jpg": Self.located, "Beach_orig.jpg": Self.original,
        "Beach.MOV": Data("motion".utf8),
      ], into: folder, edited: editedLater, live: true)
    #expect(records == [.original: "Beach.jpg", .originalPairedVideo: "Beach.MOV"])
  }

  /// The photo was exported with its edit and original, then reverted in Photos.
  @Test(arguments: Folder.allCases)
  func videoOfAnUneditedLivePhotoIsTheOneNamedAsItsOriginal(folder: Folder) async throws {
    let records = try await importing(
      [
        "Beach.jpg": Data("edit".utf8), "Beach_orig.jpg": Self.original,
        "Beach.MOV": Data("edited motion".utf8), "Beach_orig.MOV": Data("motion".utf8),
      ], into: folder, edited: false, live: true)
    #expect(records[.originalPairedVideo] == "Beach_orig.MOV")
  }

  @Test func pairStillShowsThatOriginalsWereIncluded() async throws {
    let h = await CollectionImportHarness("LocationImport")
    let asset = h.addAsset(
      "beach", "Beach.jpg", date: Self.date, hasAdjustments: true, originalUTI: "public.jpeg",
      extraResources: [
        TestAssetFactory.makeResource(
          type: .fullSizePhoto, originalFilename: "FullSizeRender.jpg")
      ])
    h.library.assetsByYearMonth["2025-3"] = [asset]
    try plant(
      ["Beach.jpg": Self.located, "Beach_orig.jpg": Self.original],
      in: h.root.appendingPathComponent("2025/03/"))
    await h.importBackup()
    #expect(
      h.manager.importResult?.detectedSettings == [
        DetectedExportSetting(setting: .originals, result: .on, onCount: 1, total: 1)
      ])
    await h.cleanup()
  }

  @Test(arguments: Folder.allCases)
  func uneditedPhotoIsFoundByItsMainFile(folder: Folder) async throws {
    let records = try await importing(
      ["Beach.jpg": Self.located, "Beach_orig.jpg": Self.original], into: folder, edited: false)
    #expect(records == [.original: "Beach.jpg"])
  }
}
