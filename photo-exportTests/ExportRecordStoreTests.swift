import Foundation
import Testing

@testable import Photo_Export

@MainActor
struct ExportRecordStoreTests {
  @Test func testLoadEmptyStore() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destA")
    #expect(store.recordsById.isEmpty)
  }

  @Test func testUpsertAndQuery() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destA")
    let id = "asset-1"
    store.markExported(
      assetId: id, year: 2025, month: 2, relPath: "2025/02/", filename: "IMG_0001.JPG",
      exportedAt: Date())
    store.drainSynchronously()
    #expect(store.isExported(assetId: id))
    let info = store.exportInfo(assetId: id)
    #expect(info?.variants[.original]?.filename == "IMG_0001.JPG")
    #expect(info?.year == 2025)
    #expect(info?.month == 2)
  }

  @Test func testMonthSummary() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destA")
    store.markExported(
      assetId: "a1", year: 2025, month: 1, relPath: "2025/01/", filename: "A.jpg",
      exportedAt: Date())
    store.markExported(
      assetId: "a2", year: 2025, month: 1, relPath: "2025/01/", filename: "B.jpg",
      exportedAt: Date())
    store.markFailed(assetId: "a3", error: "disk full", at: Date())  // wrong year/month defaults
    store.drainSynchronously()
    let s1 = store.monthSummary(year: 2025, month: 1, totalAssets: 5)
    #expect(s1.exportedCount == 2)
    #expect(s1.totalCount == 5)
    #expect(s1.status == .partial)
    let s2 = store.monthSummary(year: 2025, month: 2, totalAssets: 3)
    #expect(s2.exportedCount == 0)
    #expect(s2.status == .notExported)
  }

  @Test func testFailureUpsert() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destA")
    let id = "asset-fail"
    store.markFailed(assetId: id, error: "network", at: Date())
    store.drainSynchronously()
    let info = store.exportInfo(assetId: id)
    #expect(info?.variants[.original]?.status == .failed)
    #expect(info?.variants[.original]?.lastError == "network")
  }

  @Test func testPersistenceAcrossLaunchesAndDeletion() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store1 = ExportRecordStore(baseDirectoryURL: tempDir)
    await store1.configureAndWait(for: "destA")
    store1.markInProgress(
      assetId: "x1", year: 2025, month: 3, relPath: "2025/03/", filename: nil)
    store1.markExported(
      assetId: "x2", year: 2025, month: 3, relPath: "2025/03/", filename: "X2.jpg",
      exportedAt: Date())
    for variant in (store1.exportInfo(assetId: "x1").map { Array($0.variants.keys) } ?? []) {
      store1.removeVariant(assetId: "x1", variant: variant)
    }
    store1.drainSynchronously()

    // New instance, same root and destination id
    let store2 = ExportRecordStore(baseDirectoryURL: tempDir)
    await store2.configureAndWait(for: "destA")
    #expect(store2.exportInfo(assetId: "x2")?.variants[.original]?.status == .done)
    #expect(store2.exportInfo(assetId: "x1") == nil)
  }

  @Test func testInProgressToDoneTransition() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destA")
    store.markInProgress(
      assetId: "t1", year: 2025, month: 4, relPath: "2025/04/", filename: "tmp.mov")
    store.drainSynchronously()
    #expect(store.exportInfo(assetId: "t1")?.variants[.original]?.status == .inProgress)
    store.markExported(
      assetId: "t1", year: 2025, month: 4, relPath: "2025/04/", filename: "final.mov",
      exportedAt: Date())
    store.drainSynchronously()
    let rec = store.exportInfo(assetId: "t1")
    #expect(rec?.variants[.original]?.status == .done)
    #expect(rec?.variants[.original]?.filename == "final.mov")
  }

  @Test func testCorruptedLogLineIsSkipped() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    let destId = "destA"
    await store.configureAndWait(for: destId)
    store.markExported(
      assetId: "ok", year: 2025, month: 5, relPath: "2025/05/", filename: "OK.jpg",
      exportedAt: Date())
    store.drainSynchronously()
    // Append an invalid line to the destination-specific log
    let logURL = tempDir.appendingPathComponent(destId, isDirectory: true)
      .appendingPathComponent("export-records.jsonl")
    let invalid = Data("{ this is not valid json }\n".utf8)
    try invalid.append(to: logURL)

    // Reload - invalid line should be skipped, valid records preserved
    let store2 = ExportRecordStore(baseDirectoryURL: tempDir)
    await store2.configureAndWait(for: destId)
    #expect(store2.exportInfo(assetId: "ok")?.variants[.original]?.status == .done)
  }

  @Test func testPerDestinationIsolation() async throws {
    let root = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: root)

    await store.configureAndWait(for: "destA")
    store.markExported(
      assetId: "a1", year: 2025, month: 6, relPath: "2025/06/", filename: "A1.jpg",
      exportedAt: Date())
    store.drainSynchronously()
    #expect(store.isExported(assetId: "a1"))

    await store.configureAndWait(for: "destB")
    #expect(!store.isExported(assetId: "a1"))
    store.markExported(
      assetId: "b1", year: 2025, month: 6, relPath: "2025/06/", filename: "B1.jpg",
      exportedAt: Date())
    store.drainSynchronously()
    #expect(store.isExported(assetId: "b1"))

    await store.configureAndWait(for: "destA")
    #expect(store.isExported(assetId: "a1"))
    #expect(!store.isExported(assetId: "b1"))
  }

  @Test func testNilDestinationShowsEmpty() async throws {
    let root = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: root)

    await store.configureAndWait(for: "destA")
    store.markExported(
      assetId: "a1", year: 2025, month: 7, relPath: "2025/07/", filename: "A1.jpg",
      exportedAt: Date())
    store.drainSynchronously()
    #expect(store.isExported(assetId: "a1"))

    await store.configureAndWait(for: nil)
    #expect(!store.isExported(assetId: "a1"))
    #expect(store.monthSummary(year: 2025, month: 7, totalAssets: 1).exportedCount == 0)
  }

  // MARK: - Strict, asset-aware isExported

  @Test func strictIsExportedDefaultModeUneditedAsset() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destStrict")
    let asset = TestAssetFactory.makeAsset(id: "u", hasAdjustments: false)
    // .original.done at any filename satisfies an unedited asset's requirement.
    store.markVariantExported(
      assetId: asset.id, variant: .original, year: 2025, month: 1,
      relPath: "2025/01/", filename: "vacation_orig.JPG", exportedAt: Date())
    store.drainSynchronously()
    #expect(store.isExported(asset: asset, selection: .edited, livePhotosPaired: false))
    #expect(
      store.isExported(asset: asset, selection: .editedWithOriginals, livePhotosPaired: false))
  }

  @Test func strictIsExportedDefaultModeAdjustedAsset() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destStrict2")
    let asset = TestAssetFactory.makeAsset(id: "a", hasAdjustments: true)
    // Only .original.done — adjusted asset requires .edited under default mode.
    store.markVariantExported(
      assetId: asset.id, variant: .original, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001.JPG", exportedAt: Date())
    store.drainSynchronously()
    #expect(!store.isExported(asset: asset, selection: .edited, livePhotosPaired: false))

    store.markVariantExported(
      assetId: asset.id, variant: .edited, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001 (1).JPG", exportedAt: Date())
    store.drainSynchronously()
    #expect(store.isExported(asset: asset, selection: .edited, livePhotosPaired: false))
  }

  @Test func strictIsExportedIncludeOriginalsAdjustedAssetRequiresBoth() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destStrict3")
    let asset = TestAssetFactory.makeAsset(id: "a", hasAdjustments: true)
    store.markVariantExported(
      assetId: asset.id, variant: .edited, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001.JPG", exportedAt: Date())
    store.drainSynchronously()
    #expect(
      !store.isExported(asset: asset, selection: .editedWithOriginals, livePhotosPaired: false))

    store.markVariantExported(
      assetId: asset.id, variant: .original, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001_orig.JPG", exportedAt: Date())
    store.drainSynchronously()
    #expect(
      store.isExported(asset: asset, selection: .editedWithOriginals, livePhotosPaired: false))
  }

  /// Per-thumbnail badge and header summary use the same `isExported(asset:selection:livePhotosPaired:)`
  /// overload. With the toggle on, a Live Photo whose `.original` is `.done` but
  /// `.originalPairedVideo` is `.pending` must NOT be reported as exported — otherwise the grid
  /// shows a green check while the header still reads partial. Pins the call-site contract that
  /// MonthContentView's thumbnail grid forwards `livePhotosPaired`.
  @Test func strictIsExportedLivePhotoPairedPendingNotComplete() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destLivePair")
    let live = TestAssetFactory.makeAsset(id: "live", isLivePhoto: true)
    store.markVariantExported(
      assetId: live.id, variant: .original, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001.HEIC", exportedAt: Date())
    store.markVariantInProgress(
      assetId: live.id, variant: .originalPairedVideo, year: 2025, month: 1,
      relPath: "2025/01/", filename: nil)
    store.drainSynchronously()

    // Toggle off → legacy behaviour: still-only is exported.
    #expect(store.isExported(asset: live, selection: .edited, livePhotosPaired: false))
    // Toggle on → paired video pending blocks completion.
    #expect(!store.isExported(asset: live, selection: .edited, livePhotosPaired: true))

    // Mark the paired video done → both modes agree.
    store.markVariantExported(
      assetId: live.id, variant: .originalPairedVideo, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001.MOV", exportedAt: Date())
    store.drainSynchronously()
    #expect(store.isExported(asset: live, selection: .edited, livePhotosPaired: true))
  }

  // MARK: - Asset-aware sidebar coverage

  @Test(arguments: [false, true])
  func sidebarUsesCurrentEditsAndIgnoresFilenameSuffixes(adjusted: Bool) async throws {
    let dir = TestScratch.directory("SidebarCurrentEdits")
    let store = ExportRecordStore(baseDirectoryURL: dir)
    defer {
      store.drainSynchronously()
      try? FileManager.default.removeItem(at: dir)
    }
    await store.configureAndWait(for: "A")
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service)
    let date = Calendar.current.date(from: DateComponents(year: 2025, month: 5, day: 15))!
    service.assetsByYearMonth["2025-5"] = [
      TestAssetFactory.makeAsset(id: "current", creationDate: date, hasAdjustments: adjusted),
      TestAssetFactory.makeAsset(id: "missing", creationDate: date),
    ]
    for id in ["current", "removed"] {
      store.markVariantExported(
        assetId: id, variant: .original, year: 2025, month: 5,
        relPath: "2025/05/", filename: id == "current" ? "vacation_orig.JPG" : "old.JPG",
        exportedAt: date)
    }
    store.flushPendingNotifications()
    let group = CoverageGroup.timeline(
      year: 2025, months: [5: .init(total: 2, revision: library.libraryRevision)], total: 2,
      store: store, library: library)
    #expect(group.result().exported == nil)
    await group.load()
    #expect(group.result().exported == (adjusted ? 0 : 1))
    #expect(!group.result().complete)
    store.markVariantExported(
      assetId: "current", variant: .edited, year: 2025, month: 5,
      relPath: "2025/05/", filename: "vacation.JPG", exportedAt: date)
    store.flushPendingNotifications()
    #expect(group.result(selection: .editedWithOriginals).exported == 1)
    library.invalidateCache()
    #expect(group.result().exported == nil)
  }

  @Test(arguments: [false, true])
  func yearCoverageFollowsLivePhotoRequirements(includeOriginals: Bool) async throws {
    let dir = TestScratch.directory("SidebarLivePhotos")
    let store = ExportRecordStore(baseDirectoryURL: dir)
    defer {
      store.drainSynchronously()
      try? FileManager.default.removeItem(at: dir)
    }
    await store.configureAndWait(for: "A")
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service)
    let selection: ExportVersionSelection = includeOriginals ? .editedWithOriginals : .edited
    for month in 3...4 {
      let date = Calendar.current.date(from: DateComponents(year: 2025, month: month, day: 15))!
      let id = "m\(month)"
      service.assetsByYearMonth["2025-\(month)"] = [
        TestAssetFactory.makeAsset(
          id: id, creationDate: date, hasAdjustments: month == 3 && includeOriginals,
          isLivePhoto: month == 3)
      ]
      store.markVariantExported(
        assetId: id, variant: .original, year: 2025, month: month,
        relPath: "2025/0\(month)/", filename: "\(id).HEIC", exportedAt: date)
    }
    if includeOriginals {
      for variant in [ExportVariant.edited, .originalPairedVideo] {
        store.markVariantExported(
          assetId: "m3", variant: variant, year: 2025, month: 3,
          relPath: "2025/03/", filename: variant == .edited ? "edit.JPG" : "original.MOV",
          exportedAt: Date())
      }
    }
    let paired: ExportVariant = includeOriginals ? .editedPairedVideo : .originalPairedVideo
    store.markVariantInProgress(
      assetId: "m3", variant: paired, year: 2025, month: 3,
      relPath: "2025/03/", filename: nil)
    store.flushPendingNotifications()
    let year = CoverageGroup.timeline(
      year: 2025,
      months: [
        3: .init(total: 1, revision: library.libraryRevision),
        4: .init(total: 1, revision: library.libraryRevision),
      ], total: 2, store: store, library: library)
    await year.load()
    func result() -> CoverageGroup.Result {
      year.result(selection: selection, livePhotosPaired: true)
    }
    #expect(year.result(selection: selection, livePhotosPaired: false).complete)
    #expect(result().exported == 1)
    store.markVariantFailed(assetId: "m3", variant: paired, error: "disk full", at: Date())
    store.flushPendingNotifications()
    #expect(result().hasFailure)
    #expect(result().exported == 1)
    store.markVariantFailed(
      assetId: "m3", variant: paired, error: "no motion resource",
      reason: .pairedVideoUnavailable, at: Date())
    store.flushPendingNotifications()
    #expect(result().complete)
    #expect(!result().hasFailure)
    store.markVariantExported(
      assetId: "m3", variant: paired, year: 2025, month: 3,
      relPath: "2025/03/", filename: "motion.MOV", exportedAt: Date())
    store.flushPendingNotifications()
    #expect(result().complete)
  }

  /// R2-10: explicit standalone case for an unedited asset under
  /// `editedWithOriginals`. The asset has only `.original.done`; that's all that's
  /// required for an unedited asset under either selection.
  @Test func strictIsExportedIncludeOriginalsUneditedAssetSatisfiedByOriginalDone() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destUnedited")
    let asset = TestAssetFactory.makeAsset(id: "u", hasAdjustments: false)
    store.markVariantExported(
      assetId: asset.id, variant: .original, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001.JPG", exportedAt: Date())
    store.drainSynchronously()
    #expect(
      store.isExported(asset: asset, selection: .editedWithOriginals, livePhotosPaired: false))
  }

  @Test func testDoneCountTracksTransitionsAndMoves() async throws {
    let tempDir = TestScratch.directory("ExportRecordStore")
    let store = ExportRecordStore(baseDirectoryURL: tempDir)
    await store.configureAndWait(for: "destD")
    // Export to month 9
    store.markExported(
      assetId: "t", year: 2025, month: 9, relPath: "2025/09/", filename: "A.jpg",
      exportedAt: Date())
    store.drainSynchronously()
    #expect(store.monthSummary(year: 2025, month: 9, totalAssets: 10).exportedCount == 1)
    // Mark failed -> should decrement month 9
    store.markFailed(assetId: "t", error: "oops", at: Date())
    store.drainSynchronously()
    #expect(store.monthSummary(year: 2025, month: 9, totalAssets: 10).exportedCount == 0)
    // Re-export same id to month 10 -> counts move
    store.markExported(
      assetId: "t", year: 2025, month: 10, relPath: "2025/10/", filename: "B.jpg",
      exportedAt: Date())
    store.drainSynchronously()
    #expect(store.monthSummary(year: 2025, month: 9, totalAssets: 10).exportedCount == 0)
    #expect(store.monthSummary(year: 2025, month: 10, totalAssets: 10).exportedCount == 1)
  }

  // MARK: - ExportVariantRecord.subfolder (issue #38)

  /// Legacy snapshot JSON written before the `subfolder` field existed must
  /// continue to decode, with `subfolder == nil`. Synthesized `Codable`
  /// treats missing keys as nil for optionals — this test pins that
  /// behaviour against a future custom-decoder regression.
  @Test func variantRecordDecodesLegacySnapshotWithoutSubfolder() throws {
    let legacyJSON = Data(
      """
      {
        "filename": "IMG_0001.JPG",
        "status": "done",
        "exportDate": 759456000,
        "lastError": null
      }
      """.utf8)
    let decoder = JSONDecoder()
    let decoded = try decoder.decode(ExportVariantRecord.self, from: legacyJSON)
    #expect(decoded.filename == "IMG_0001.JPG")
    #expect(decoded.status == .done)
    #expect(decoded.subfolder == nil)
  }

  /// Round-trip with `subfolder = "videos"` preserves the value across
  /// encode + decode. Pins that the field flows through the same Codable
  /// pipeline both `ExportRecord` (timeline) and `RecordBody` (collection)
  /// use to wrap `ExportVariantRecord`.
  @Test func variantRecordRoundTripPreservesSubfolder() throws {
    let original = ExportVariantRecord(
      filename: "IMG_0002.MOV",
      status: .done,
      exportDate: Date(timeIntervalSince1970: 759456000),
      lastError: nil,
      subfolder: "videos")
    let encoder = JSONEncoder()
    let data = try encoder.encode(original)
    let decoded = try JSONDecoder().decode(ExportVariantRecord.self, from: data)
    #expect(decoded == original)
    #expect(decoded.subfolder == "videos")
  }
}

extension Data {
  fileprivate func append(to url: URL) throws {
    if !FileManager.default.fileExists(atPath: url.path) {
      FileManager.default.createFile(atPath: url.path, contents: nil)
    }
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seekToEnd()
    try handle.write(contentsOf: self)
    try handle.synchronize()
  }
}
