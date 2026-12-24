import AppKit
import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Import Existing Backup recognizes what "Convert HEIC to JPEG" writes: the JPEG at the
/// natural stem is the asset's `.edited` variant, and with originals included the HEIC next to
/// it at `_orig` is `.original`.
@MainActor
struct ConvertedHEICImportTests {
  typealias Fixture = CollectionBackupFixture

  /// A file as `matchFiles` reports it, for comparing whole groups at once.
  private struct Match: Hashable {
    let filename: String
    let assetId: String
    let variant: ExportVariant

    init(_ filename: String, _ assetId: String, _ variant: ExportVariant) {
      self.filename = filename
      self.assetId = assetId
      self.variant = variant
    }
  }

  private let library = FakePhotoLibraryService()

  @discardableResult
  private func asset(
    _ id: String, _ filename: String, index: Int = 1, adjusted: Bool = false,
    extra: [ResourceDescriptor] = []
  ) -> AssetDescriptor {
    let asset = TestAssetFactory.makeAsset(
      id: id, creationDate: Fixture.date(index), pixelWidth: 40, pixelHeight: 30,
      hasAdjustments: adjusted)
    library.assetsByYearMonth["2023-11", default: []].append(asset)
    library.resourcesByAssetId[id] =
      [TestAssetFactory.makeResource(type: .photo, originalFilename: filename)] + extra
    return asset
  }

  /// A file in `2023/11/`, the month `Fixture.date` falls in. Without a `url` it was never on
  /// disk, so only its name and date can identify it.
  private func file(_ name: String, index: Int = 1, url: URL? = nil) -> BackupScanner.ScannedFile {
    let file = Fixture.file(name, date: Fixture.date(index), size: 4)
    return BackupScanner.ScannedFile(
      url: url ?? file.url, year: 2023, month: 11, filename: file.filename,
      baseFilename: file.baseFilename, hasCollisionSuffix: file.hasCollisionSuffix,
      fileExtension: file.fileExtension, modificationDate: file.modificationDate,
      fileSize: file.fileSize)
  }

  /// Runs `body` with a file on disk that has every `asset`'s dimensions, so the matcher can
  /// read them and only the date tells files apart. ImageIO reads dimensions from the content,
  /// so PNG bytes serve under any name.
  private func withImage<T>(_ body: (URL) async throws -> T) async throws -> T {
    let url = TestScratch.directory("ConvertedHEICImport").appendingPathExtension("JPG")
    let image = try #require(
      NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 40, pixelsHigh: 30, bitsPerSample: 8,
        samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0))
    try #require(image.representation(using: .png, properties: [:])).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    return try await body(url)
  }

  private func match(_ files: [BackupScanner.ScannedFile]) async throws -> Set<Match> {
    let result = try await BackupScanner.matchFiles(
      files, photoLibraryService: library, progress: { _ in })
    return Set(result.matched.map { Match($0.file.filename, $0.asset.id, $0.variant) })
  }

  private static let jpegRender = TestAssetFactory.makeResource(
    type: .fullSizePhoto, originalFilename: "FullSizeRender.JPG", fileSize: 4)
  private static let motion = TestAssetFactory.makeResource(
    type: .pairedVideo, originalFilename: "IMG_0001.MOV")

  // MARK: - Converted stills

  @Test(arguments: ["IMG_0001.HEIC", "IMG_0001.heif"])
  func convertedJPEGIsTheEditedVariant(_ original: String) async throws {
    asset("a", original)
    #expect(try await match([file("IMG_0001.JPG")]) == [Match("IMG_0001.JPG", "a", .edited)])
  }

  @Test func convertedJPEGWithIncludedOriginal() async throws {
    asset("a", "IMG_0001.HEIC")
    #expect(
      try await match([file("IMG_0001.JPG"), file("IMG_0001_orig.HEIC")]) == [
        Match("IMG_0001.JPG", "a", .edited), Match("IMG_0001_orig.HEIC", "a", .original),
      ])
  }

  /// Photos can serve the edit itself as HEIC; the export then converts that.
  @Test func convertedHEICEditIsTheEditedVariant() async throws {
    asset(
      "a", "IMG_0001.HEIC", adjusted: true,
      extra: [
        TestAssetFactory.makeResource(
          type: .fullSizePhoto, originalFilename: "FullSizeRender.HEIC")
      ])
    #expect(
      try await match([file("IMG_0001.JPG"), file("IMG_0001_orig.HEIC")]) == [
        Match("IMG_0001.JPG", "a", .edited), Match("IMG_0001_orig.HEIC", "a", .original),
      ])
  }

  @Test func sameNamedConvertedPhotosAreToldApartByDate() async throws {
    asset("a", "IMG_0001.HEIC", index: 1)
    asset("b", "IMG_0001.HEIC", index: 2)
    #expect(
      try await match([
        file("IMG_0001.JPG", index: 2), file("IMG_0001_orig.HEIC", index: 2),
        file("IMG_0001 (1).JPG", index: 1), file("IMG_0001 (1)_orig.HEIC", index: 1),
      ]) == [
        Match("IMG_0001.JPG", "b", .edited), Match("IMG_0001_orig.HEIC", "b", .original),
        Match("IMG_0001 (1).JPG", "a", .edited),
        Match("IMG_0001 (1)_orig.HEIC", "a", .original),
      ])
  }

  /// An edited photo rendered as JPEG and a converted one can share a name too.
  @Test func convertedPhotoIsNotTakenForASameNamedEdit() async throws {
    asset(
      "edited", "IMG_0001.HEIC", index: 1, adjusted: true,
      extra: [Self.jpegRender])
    asset("converted", "IMG_0001.HEIC", index: 2)
    #expect(
      try await match([
        file("IMG_0001.JPG", index: 2), file("IMG_0001 (1).JPG", index: 1),
      ]) == [
        Match("IMG_0001.JPG", "converted", .edited),
        Match("IMG_0001 (1).JPG", "edited", .edited),
      ])
  }

  /// Claiming the converted file for the JPEG photo would let the next export skip a photo
  /// that isn't in the backup.
  @Test(arguments: ["IMG_0001.JPG", "IMG_0001 (1).JPG"], [false, true])
  func convertedPhotoIsNotTakenForASameNamedJPEG(_ name: String, _ jpegIsEdited: Bool)
    async throws
  {
    asset(
      "jpeg", "IMG_0001.JPG", index: 1, adjusted: jpegIsEdited,
      extra: jpegIsEdited ? [Self.jpegRender] : [])
    asset("heic", "IMG_0001.HEIC", index: 2)
    let original = (name as NSString).deletingPathExtension + "_orig.HEIC"
    let matches = try await withImage {
      try await match([file(name, index: 2, url: $0), file(original, index: 2)])
    }
    #expect(matches == [Match(name, "heic", .edited), Match(original, "heic", .original)])
  }

  @Test func sameNamedJPEGAndConvertedPhotoEachKeepTheirFile() async throws {
    asset("jpeg", "IMG_0001.JPG", index: 1)
    asset("heic", "IMG_0001.HEIC", index: 2)
    #expect(
      try await match([file("IMG_0001.JPG", index: 1), file("IMG_0001 (1).JPG", index: 2)]) == [
        Match("IMG_0001.JPG", "jpeg", .original), Match("IMG_0001 (1).JPG", "heic", .edited),
      ])
  }

  /// With neither date aligned, a file still goes to the photo whose name it has.
  @Test func undatedJPEGStaysWithTheJPEGPhoto() async throws {
    asset("jpeg", "IMG_0001.JPG", index: 1)
    asset("heic", "IMG_0001.HEIC", index: 2)
    let matches = try await withImage {
      try await match([file("IMG_0001.JPG", index: 3, url: $0)])
    }
    #expect(matches == [Match("IMG_0001.JPG", "jpeg", .original)])
  }

  /// The same shot kept as HEIC and as JPEG shares its name and date. Only the original's
  /// exact size shows that the file is the JPEG photo's; `file` is 4 bytes.
  @Test(arguments: [4, 9, nil] as [Int64?])
  func sameShotAsHEICAndJPEGNeedsTheOriginalsSize(_ jpegSize: Int64?) async throws {
    asset("jpeg", "IMG_0001.JPG")
    asset("heic", "IMG_0001.HEIC")
    library.resourcesByAssetId["jpeg"] = [
      TestAssetFactory.makeResource(originalFilename: "IMG_0001.JPG", fileSize: jpegSize)
    ]
    let expected: Set<Match> = jpegSize == 4 ? [Match("IMG_0001.JPG", "jpeg", .original)] : []
    #expect(try await match([file("IMG_0001.JPG")]) == expected)
  }

  // MARK: - Live Photos

  /// With conversion on, an unedited Live Photo's motion file is `.editedPairedVideo`, like
  /// the JPEG it belongs to. Recording it as the original's would make the next export write
  /// a second copy.
  @Test func motionFileFollowsItsConvertedStill() async throws {
    asset("a", "IMG_0001.HEIC", extra: [Self.motion])
    #expect(
      try await match([file("IMG_0001.JPG"), file("IMG_0001.MOV")]) == [
        Match("IMG_0001.JPG", "a", .edited), Match("IMG_0001.MOV", "a", .editedPairedVideo),
      ])
  }

  /// The same holds when Photos rendered the edit as JPEG, without any conversion.
  @Test func motionFileFollowsItsEditedStill() async throws {
    asset("a", "IMG_0001.HEIC", adjusted: true, extra: [Self.jpegRender, Self.motion])
    #expect(
      try await match([file("IMG_0001.JPG"), file("IMG_0001.MOV")]) == [
        Match("IMG_0001.JPG", "a", .edited), Match("IMG_0001.MOV", "a", .editedPairedVideo),
      ])
  }

  /// Conversion turned on after the HEIC and its motion file were exported.
  @Test func motionFileStaysWithAnUnconvertedStill() async throws {
    asset("a", "IMG_0001.HEIC", extra: [Self.motion])
    #expect(
      try await match([
        file("IMG_0001.HEIC"), file("IMG_0001.MOV"), file("IMG_0001.JPG"),
      ]) == [
        Match("IMG_0001.HEIC", "a", .original),
        Match("IMG_0001.MOV", "a", .originalPairedVideo),
        Match("IMG_0001.JPG", "a", .edited),
      ])
  }

  /// The JPEG belongs to another photo, so it says nothing about this motion file.
  @Test func motionFileIgnoresAnotherPhotosJPEG() async throws {
    asset("jpeg", "IMG_0001.JPG", index: 1)
    asset("live", "IMG_0001.HEIC", index: 2, extra: [Self.motion])
    #expect(
      try await match([file("IMG_0001.JPG", index: 1), file("IMG_0001.MOV", index: 2)]) == [
        Match("IMG_0001.JPG", "jpeg", .original),
        Match("IMG_0001.MOV", "live", .originalPairedVideo),
      ])
  }

  /// The unconverted HEIC can't be matched, because a duplicate has its name and date, but it
  /// is still there for the motion file to belong to.
  @Test func motionFileStaysWithAnAmbiguousStill() async throws {
    asset("a", "IMG_0001.HEIC", adjusted: true, extra: [Self.jpegRender, Self.motion])
    asset("copy", "IMG_0001.HEIC")
    #expect(
      try await match([
        file("IMG_0001.HEIC"), file("IMG_0001.MOV"), file("IMG_0001.JPG"),
      ]) == [
        Match("IMG_0001.JPG", "a", .edited), Match("IMG_0001.MOV", "a", .originalPairedVideo),
      ])
  }

  // MARK: - Edits next to photos that could have been converted

  /// A photo duplicated in Photos before one copy was edited, exported without conversion.
  @Test func editedPhotoKeepsItsFilesNextToAnUneditedDuplicate() async throws {
    asset("edited", "IMG_0001.HEIC", adjusted: true, extra: [Self.jpegRender])
    asset("copy", "IMG_0001.HEIC")
    #expect(
      try await match([file("IMG_0001.JPG"), file("IMG_0001_orig.HEIC")]) == [
        Match("IMG_0001.JPG", "edited", .edited), Match("IMG_0001_orig.HEIC", "edited", .original),
      ])
  }

  @Test func editedJPEGKeepsItsFilesNextToTheSameShotAsHEIC() async throws {
    asset("jpeg", "IMG_0001.JPG", adjusted: true, extra: [Self.jpegRender])
    asset("heic", "IMG_0001.HEIC")
    #expect(
      try await match([file("IMG_0001.JPG"), file("IMG_0001_orig.JPG")]) == [
        Match("IMG_0001.JPG", "jpeg", .edited), Match("IMG_0001_orig.JPG", "jpeg", .original),
      ])
  }

  // MARK: - Files that are not conversions

  /// Only HEIC is converted, and only to `.JPG`.
  @Test(arguments: [
    ("IMG_0001.PNG", "IMG_0001.JPG"), ("IMG_0001.DNG", "IMG_0001.JPG"),
    ("IMG_0001.HEIC", "IMG_0001.PNG"), ("IMG_0001.HEIC", "IMG_0002.JPG"),
    ("IMG_0001.JPG", "IMG_0001_orig.JPG"),
  ])
  func otherFormatsAndNamesStayUnmatched(_ original: String, _ onDisk: String) async throws {
    asset("a", original)
    #expect(try await match([file(onDisk)]).isEmpty)
  }

  /// A JPEG from another moment, for example of a photo since deleted, can share the name and
  /// the dimensions. Claiming it would let the next export skip a HEIC that isn't backed up.
  @Test(arguments: ["IMG_0001.JPG", "IMG_0001_orig.HEIC"])
  func fileWithAnotherDateIsNotClaimed(_ name: String) async throws {
    asset("a", "IMG_0001.HEIC", index: 1)
    let matches = try await withImage { try await match([file(name, index: 2, url: $0)]) }
    #expect(matches.isEmpty)
  }

  /// Only a primary HEIC is converted; an alternate next to a RAW original is not.
  @Test func alternateHEICIsNotConverted() async throws {
    asset(
      "raw", "IMG_0002.DNG",
      extra: [
        TestAssetFactory.makeResource(type: .alternatePhoto, originalFilename: "IMG_0002.HEIC")
      ])
    #expect(try await match([file("IMG_0002.JPG")]).isEmpty)
  }

  /// A photo whose own Photos filename ends in `_orig` keeps its file.
  @Test(arguments: ["IMG_0001_orig.HEIC", "IMG_0001_orig (1).HEIC"])
  func photoNamedOrigKeepsItsOwnFile(_ name: String) async throws {
    asset("a", "IMG_0001.HEIC", index: 1)
    asset("named", "IMG_0001_orig.HEIC", index: 1)
    #expect(
      try await match([file("IMG_0001.JPG"), file(name)]) == [
        Match("IMG_0001.JPG", "a", .edited), Match(name, "named", .original),
      ])
  }

  // MARK: - Albums

  @Test(arguments: [true, false])
  func convertedLivePhotoInAnAlbumFolderIsAdopted(_ includesOriginals: Bool) async throws {
    let photo = asset("a", "IMG_0001.HEIC", extra: [Self.motion])
    library.assetsByAlbumLocalId["trip"] = [photo]
    var expected: Set<Match> = [
      Match("IMG_0001.JPG", "a", .edited), Match("IMG_0001.MOV", "a", .editedPairedVideo),
    ]
    if includesOriginals {
      expected.formUnion([
        Match("IMG_0001_orig.HEIC", "a", .original),
        Match("IMG_0001_orig.MOV", "a", .originalPairedVideo),
      ])
    }
    let files = expected.map { file($0.filename) }
    let plan = try await BackupScanner.matchCollectionFolders(
      ScannedCollections(
        directories: [Fixture.directory(.albums, ["Trip"], files)], isCaseSensitiveVolume: false),
      collections: [Fixture.album("trip", "Trip")], existingPlacements: [],
      photoLibraryService: library, fingerprintCache: BackupScanner.FingerprintCache(),
      progress: { _ in })
    let adoption = try #require(plan.adoptions.first)
    #expect(
      Set(adoption.matched.map { Match($0.file.filename, $0.asset.id, $0.variant) }) == expected)
  }
}
