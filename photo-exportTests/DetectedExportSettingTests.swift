import Foundation
import Photos
import Testing

@testable import Photo_Export

/// The settings a backup was made with, detected from real `matchFiles` results: each test
/// names the files the export writes and the photos behind them.
@MainActor
struct DetectedExportSettingTests {
  typealias Fixture = CollectionBackupFixture

  private let library = FakePhotoLibraryService()

  // MARK: - Library and backup

  /// The photo's place in the library, newest last.
  private func name(_ index: Int, _ ending: String) -> String {
    String(format: "IMG_%04d", index) + ending
  }

  private func add(
    _ index: Int, _ ext: String, mediaType: PHAssetMediaType = .image, adjusted: Bool = false,
    extra: [(PHAssetResourceType, String)] = []
  ) {
    let id = "asset-\(index)"
    library.assetsByYearMonth["2023-11", default: []].append(
      TestAssetFactory.makeAsset(
        id: id, creationDate: Fixture.date(index), mediaType: mediaType, hasAdjustments: adjusted,
        originalUTI: ext == ".HEIC" ? "public.heic" : nil))
    library.resourcesByAssetId[id] =
      [
        TestAssetFactory.makeResource(
          type: mediaType == .video ? .video : .photo, originalFilename: name(index, ext))
      ]
      + extra.map { TestAssetFactory.makeResource(type: $0.0, originalFilename: $0.1) }
  }

  /// The setting's result for a backup holding, for each photo, the files with these endings.
  private func detect(
    _ setting: DetectedExportSetting.Setting, in backup: [(index: Int, endings: [String])]
  ) async throws -> DetectedExportSetting? {
    let files = backup.flatMap { index, endings in
      endings.map { ending in
        let inVideos = ending.hasPrefix("videos/")
        let file = Fixture.file(
          name(index, inVideos ? String(ending.dropFirst(7)) : ending), date: Fixture.date(index),
          size: 4)
        return BackupScanner.ScannedFile(
          url: file.url, year: 2023, month: 11, filename: file.filename,
          baseFilename: file.baseFilename, hasCollisionSuffix: file.hasCollisionSuffix,
          fileExtension: file.fileExtension, modificationDate: file.modificationDate,
          fileSize: file.fileSize, subfolder: inVideos ? "videos" : nil)
      }
    }
    let result = try await BackupScanner.matchFiles(
      files, photoLibraryService: library, progress: { _ in })
    return DetectedExportSetting.detect(in: result.matched).first { $0.setting == setting }
  }

  // MARK: - What each file set shows

  enum Shows: Sendable { case on, off, nothing }

  struct Case: Sendable, CustomTestStringConvertible {
    let testDescription: String
    let setting: DetectedExportSetting.Setting
    var ext = ".HEIC"
    var mediaType = PHAssetMediaType.image
    var adjusted = false
    var extra: [(PHAssetResourceType, String)] = []
    let files: [String]
    let shows: Shows
  }

  nonisolated private static let jpegRender: [(PHAssetResourceType, String)] = [
    (.fullSizePhoto, "FullSizeRender.JPG")
  ]
  nonisolated private static let heicRender: [(PHAssetResourceType, String)] = [
    (.fullSizePhoto, "FullSizeRender.HEIC")
  ]
  nonisolated private static let motion: [(PHAssetResourceType, String)] = [
    (.pairedVideo, "IMG_0001.MOV")
  ]

  nonisolated static let cases: [Case] = [
    Case(
      testDescription: "video in videos/", setting: .separateVideos, ext: ".MOV",
      mediaType: .video, files: ["videos/.MOV"], shows: .on),
    Case(
      testDescription: "video in the month folder", setting: .separateVideos, ext: ".MOV",
      mediaType: .video, files: [".MOV"], shows: .off),
    Case(
      testDescription: "edited video in both", setting: .separateVideos, ext: ".MOV",
      mediaType: .video, adjusted: true, files: [".MOV", "videos/.MOV"], shows: .nothing),
    Case(
      testDescription: "motion file isn't a standalone video", setting: .separateVideos,
      extra: motion, files: [".HEIC", ".MOV"], shows: .nothing),

    // The descriptor never says these are Live Photos, as when Photos drops the flag.
    Case(
      testDescription: "Live Photo with motion", setting: .livePhotoVideos, extra: motion,
      files: [".HEIC", ".MOV"], shows: .on),
    Case(
      testDescription: "Live Photo without motion", setting: .livePhotoVideos, extra: motion,
      files: [".HEIC"], shows: .off),
    Case(
      testDescription: "converted Live Photo with motion", setting: .livePhotoVideos,
      extra: motion, files: [".JPG", ".MOV"], shows: .on),
    Case(
      testDescription: "motion without a still", setting: .livePhotoVideos, extra: motion,
      files: [".MOV"], shows: .nothing),
    Case(
      testDescription: "not a Live Photo", setting: .livePhotoVideos, files: [".HEIC"],
      shows: .nothing),

    Case(
      testDescription: "edit with _orig", setting: .originals, adjusted: true, extra: jpegRender,
      files: [".JPG", "_orig.HEIC"], shows: .on),
    Case(
      testDescription: "conversion with _orig", setting: .originals, files: [".JPG", "_orig.HEIC"],
      shows: .on),
    Case(
      testDescription: "edit alone", setting: .originals, adjusted: true, extra: jpegRender,
      files: [".JPG"], shows: .off),
    Case(
      testDescription: "JPEG edit alone, matched as the original", setting: .originals,
      ext: ".JPG", adjusted: true, extra: jpegRender, files: [".JPG"], shows: .off),
    Case(
      testDescription: "JPEG edit with _orig", setting: .originals, ext: ".JPG", adjusted: true,
      extra: jpegRender, files: [".JPG", "_orig.JPG"], shows: .on),
    Case(
      testDescription: "rendered video edit alone", setting: .originals, ext: ".MOV",
      mediaType: .video, adjusted: true, files: [".MOV"], shows: .off),
    Case(
      testDescription: "exported before the edit", setting: .originals, adjusted: true,
      extra: jpegRender, files: [".HEIC"], shows: .nothing),
    Case(
      testDescription: "exported before and after the edit", setting: .originals, adjusted: true,
      extra: jpegRender, files: [".HEIC", ".JPG"], shows: .nothing),
    Case(
      testDescription: "_orig alone, for an unavailable edit", setting: .originals, adjusted: true,
      extra: jpegRender, files: ["_orig.HEIC"], shows: .nothing),
    Case(
      testDescription: "_orig alone, for an unavailable JPEG edit", setting: .originals,
      ext: ".JPG", adjusted: true, extra: jpegRender, files: ["_orig.JPG"], shows: .nothing),
    Case(
      testDescription: "unedited", setting: .originals, files: [".HEIC"], shows: .nothing),

    Case(testDescription: "converted", setting: .convertHEIC, files: [".JPG"], shows: .on),
    Case(testDescription: "HEIC", setting: .convertHEIC, files: [".HEIC"], shows: .off),
    Case(
      testDescription: "converted after the HEIC was exported", setting: .convertHEIC,
      files: [".HEIC", ".JPG"], shows: .on),
    Case(
      testDescription: "edit Photos rendered as JPEG", setting: .convertHEIC, adjusted: true,
      extra: jpegRender, files: [".JPG"], shows: .nothing),
    Case(
      testDescription: "edit Photos rendered as HEIC, converted", setting: .convertHEIC,
      adjusted: true, extra: heicRender, files: [".JPG"],
      shows: .on),
    Case(
      testDescription: "edit Photos rendered as HEIC", setting: .convertHEIC, adjusted: true,
      extra: heicRender, files: [".HEIC", "_orig.HEIC"], shows: .off),
    Case(
      testDescription: "RAW photo's HEIC edit", setting: .convertHEIC, ext: ".DNG",
      adjusted: true, extra: heicRender, files: [".HEIC"], shows: .off),
    Case(
      testDescription: "JPEG photo", setting: .convertHEIC, ext: ".JPG", files: [".JPG"],
      shows: .nothing),
  ]

  @Test(arguments: cases)
  func photoShows(_ testCase: Case) async throws {
    add(
      1, testCase.ext, mediaType: testCase.mediaType, adjusted: testCase.adjusted,
      extra: testCase.extra)
    // A second photo that shows "on", so "off" and "nothing" have different totals.
    let on: [String]
    switch testCase.setting {
    case .separateVideos:
      add(2, ".MOV", mediaType: .video)
      on = ["videos/.MOV"]
    case .livePhotoVideos:
      add(2, ".HEIC", extra: [(.pairedVideo, "IMG_0002.MOV")])
      on = [".HEIC", ".MOV"]
    case .originals:
      add(2, ".HEIC", adjusted: true, extra: Self.jpegRender)
      on = [".JPG", "_orig.HEIC"]
    case .convertHEIC:
      add(2, ".HEIC")
      on = [".JPG"]
    }
    let found = try #require(
      try await detect(testCase.setting, in: [(1, testCase.files), (2, on)]))
    switch testCase.shows {
    case .on: #expect(found.onCount == 2 && found.total == 2)
    case .off: #expect(found.onCount == 1 && found.total == 2)
    case .nothing: #expect(found.onCount == 1 && found.total == 1)
    }
  }

  // MARK: - On, mixed or nothing

  /// Backups of HEIC photos, oldest first: `true` for a converted one.
  @Test(
    arguments: [
      ([true], DetectedExportSetting.Result.on),
      ([false], nil),
      // 95 of 100, with the exceptions older than the newest 5.
      (Array(repeating: false, count: 5) + Array(repeating: true, count: 95), .on),
      (Array(repeating: false, count: 6) + Array(repeating: true, count: 94), .mixed),
      // Turned off for the newest photo.
      (Array(repeating: true, count: 99) + [false], .mixed),
      (Array(repeating: true, count: 94) + [false] + Array(repeating: true, count: 5), .on),
      (Array(repeating: true, count: 95) + [false] + Array(repeating: true, count: 4), .mixed),
      // Turned on for the newest photos.
      (Array(repeating: false, count: 60) + Array(repeating: true, count: 40), .mixed),
    ] as [([Bool], DetectedExportSetting.Result?)])
  func resultNeedsMostPhotosAndTheNewest(
    _ converted: [Bool], _ expected: DetectedExportSetting.Result?
  ) async throws {
    // Added newest first: the result must not depend on the library's order.
    let backup = converted.enumerated().reversed().map { index, converted in
      add(index + 1, ".HEIC")
      return (index: index + 1, endings: [converted ? ".JPG" : ".HEIC"])
    }
    let found = try await detect(.convertHEIC, in: backup)
    #expect(found?.result == expected)
    if let found {
      #expect(found.onCount == converted.filter { $0 }.count && found.total == converted.count)
    }
  }

  /// Import records an edited JPEG exported without its original as the original. Ignoring those
  /// would read this backup as 5 of 5.
  @Test func fewEditsWithOriginalsDontOutweighManyWithout() async throws {
    let backup = (1...105).map { index in
      add(index, ".JPG", adjusted: true, extra: Self.jpegRender)
      return (index: index, endings: index <= 100 ? [".JPG"] : [".JPG", "_orig.JPG"])
    }
    let found = try await detect(.originals, in: backup)
    #expect(
      found == DetectedExportSetting(setting: .originals, result: .mixed, onCount: 5, total: 105))
  }

  // MARK: - Suggestions

  private func found(
    _ setting: DetectedExportSetting.Setting, _ result: DetectedExportSetting.Result
  ) -> DetectedExportSetting {
    DetectedExportSetting(setting: setting, result: result, onCount: 1, total: 2)
  }

  @Test func onlySettingsThatAreOffAreSuggested() {
    let all = [found(.originals, .on), found(.convertHEIC, .on), found(.separateVideos, .mixed)]
    #expect(DetectedExportSetting.suggestions(from: all, enabled: []) == all)
    #expect(
      DetectedExportSetting.suggestions(from: all, enabled: [.originals, .separateVideos])
        == [found(.convertHEIC, .on)])
    #expect(
      DetectedExportSetting.suggestions(from: all, enabled: [.originals, .convertHEIC]) == [])
  }

  @Test func mixedAloneIsNotSuggested() {
    #expect(
      DetectedExportSetting.suggestions(from: [found(.convertHEIC, .mixed)], enabled: []) == [])
  }
}
