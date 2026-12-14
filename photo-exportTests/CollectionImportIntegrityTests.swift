import Foundation
import Photos
import Testing
import ImageIO
@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct CollectionImportIntegrityTests {
  typealias Fixture = CollectionBackupFixture
  @Test(arguments: [false, true]) func sameExtensionEdit(wipeHistory: Bool) async throws {
    let h = await CollectionImportHarness("RegressionEdit")
    h.manager.versionSelection = .edited
    h.library.collectionTree = [Fixture.favorites]
    let render = TestAssetFactory.makeResource(
      type: .fullSizePhoto, originalFilename: "FullSizeRender.JPG")
    let asset = h.addAsset(
      "a", "IMG_0001.JPG", date: Fixture.date(1), hasAdjustments: true, extraResources: [render])
    h.library.favoritesAssets = [asset]
    h.manager.startExportFavorites()
    await h.manager.waitForQueueDrained()
    let place = try #require(h.collections.placements.values.first)
    let before = try #require(h.collections.exportInfo(assetId: "a", placement: place))
    try #require(before.variants[.edited]?.status == .done)
    try #require(before.variants[.original] == nil)
    if wipeHistory { await h.wipeHistory() }
    await h.importBackup()
    try #require(h.manager.importError == nil)
    let after = h.collections.exportInfo(assetId: "a", placement: place)
    #expect(after?.variants[.original]?.status != .done)
    h.manager.versionSelection = .editedWithOriginals
    h.manager.startExportFavorites()
    await h.manager.waitForQueueDrained()
    let listing = try Fixture.listing(of: h.root)
    #expect(listing.count >= 2)
    let restored = try #require(h.collections.exportInfo(assetId: "a", placement: place))
    #expect(restored.variants[.original]?.filename != restored.variants[.edited]?.filename)
    #expect(restored.variants[.original]?.status == .done)
    await h.cleanup()
  }

  @Test(arguments: [false, true]) func emptyImportedFile(alreadyRecorded: Bool) async throws {
    let h = await CollectionImportHarness("RegressionEmpty")
    h.library.collectionTree = [Fixture.favorites]
    let date = Fixture.date(1)
    let asset = h.addAsset("a", "IMG_0001.JPG", date: date)
    h.library.favoritesAssets = [asset]
    let month = Calendar.current.dateComponents([.year, .month], from: date)
    h.library.assetsByYearMonth["\(month.year!)-\(month.month!)"] = [asset]
    if alreadyRecorded {
      h.manager.startExportFavorites()
      await h.manager.waitForQueueDrained()
    }
    let before = h.writer.writeCalls.count
    try Fixture.plant(
      at: h.root, "Collections/Favorites/", "IMG_0001.JPG", date: date, contents: "")
    if !alreadyRecorded {
      await h.importBackup()
      try #require(h.manager.importError == nil)
      #expect(h.manager.importResult?.collectionMatchedCount == 0)
    }
    h.manager.startExportMonth(year: month.year!, month: month.month!)
    await h.manager.waitForQueueDrained()
    #expect(h.writer.writeCalls.count == before + 1)
    await h.cleanup()
  }

  @Test func editedMotionAfterHistoryLoss() async throws {
    let h = await CollectionImportHarness("EditedMotion")
    h.manager.livePhotosPairedExport = true
    h.manager.versionSelection = .edited
    h.library.collectionTree = [Fixture.favorites]
    h.library.favoritesAssets = [
      h.addAsset(
        "a", "IMG.JPG", date: Fixture.date(1), hasAdjustments: true, isLivePhoto: true,
        extraResources: [
          TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "Render.JPG"),
          TestAssetFactory.makeResource(type: .pairedVideo, originalFilename: "IMG.MOV"),
          TestAssetFactory.makeResource(type: .fullSizePairedVideo, originalFilename: "Render.MOV"),
        ])
    ]
    h.manager.startExportFavorites()
    await h.manager.waitForQueueDrained()
    let place = try #require(h.collections.placements.values.first)
    try #require(
      h.collections.exportInfo(assetId: "a", placement: place)?.variants[.editedPairedVideo]?.status
        == .done)
    await h.wipeHistory()
    await h.importBackup()
    try #require(h.manager.importError == nil)
    #expect(
      h.collections.exportInfo(assetId: "a", placement: place)?.variants[.originalPairedVideo]?
        .status != .done)
    await h.cleanup()
  }

  @Test(arguments: [false, true]) func switchedMember(existingOwner: Bool) async throws {
    let h = await CollectionImportHarness("RegressionSwitched")
    h.library.collectionTree = [Fixture.favorites]
    let a = h.addAsset("a", "IMG_0001.JPG", date: Fixture.date(1))
    let b = h.addAsset("b", "IMG_0001.JPG", date: Fixture.date(existingOwner ? 1 : 2))
    h.library.favoritesAssets = [a]
    h.manager.startExportFavorites()
    await h.manager.waitForQueueDrained()
    let place = try #require(h.collections.placements.values.first)
    try #require(
      h.collections.exportInfo(assetId: "a", placement: place)?.variants[.original]?.status == .done
    )
    // Give the fake writer’s output valid JPEG dimensions for the metadata fallback.
    let file = h.root.appendingPathComponent("Collections/Favorites/IMG_0001.JPG")
    let context = CGContext(
      data: nil, width: 100, height: 100, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    let dst = CGImageDestinationCreateWithURL(file as CFURL, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, context.makeImage()!, nil)
    try #require(CGImageDestinationFinalize(dst))
    try FileManager.default.setAttributes(
      [.modificationDate: Fixture.date(1)], ofItemAtPath: file.path)
    if !existingOwner { await h.wipeHistory() }
    h.library.favoritesAssets = [b]
    await h.importBackup()
    try #require(h.manager.importError == nil)
    #expect(
      h.collections.exportInfo(assetId: "b", placement: place)?.variants[.original]?.status != .done
    )
    h.manager.startExportFavorites()
    await h.manager.waitForQueueDrained()
    #expect(h.writer.writeCalls.contains { $0.assetId == "b" })
    await h.cleanup()
  }

  @Test func ambiguousIncomingNamesAreRejectedOnlyInTheSameFolder() async throws {
    let h = await CollectionImportHarness("IncomingClaims")
    let place = try ExportPlacementResolver().placement(
      for: .favorites, collections: [Fixture.favorites], existingPlacements: [])
    func file(_ name: String, _ folder: String? = nil) -> ExportVariantRecord {
      ExportVariantRecord(
        filename: name, status: .done, exportDate: Fixture.date(1), lastError: nil,
        subfolder: folder)
    }
    let batch = CollectionExportRecordStore.ImportBatch(
      placement: place,
      records: [
        "one": [.original: file("Clip.mov")], "two": [.edited: file("CLIP.MOV")],
        "three": [.original: file("Clip.mov", "videos")],
      ])
    h.collections.bulkImportRecords([batch])
    #expect(h.collections.recordedVariantCount(of: [batch]) == 1)
    #expect(
      h.collections.exportInfo(assetId: "three", placement: place)?.variants[.original]?.status
        == .done)
    await h.cleanup()
  }
}
