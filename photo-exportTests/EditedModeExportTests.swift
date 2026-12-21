import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Covers the export pipeline for the redesigned two-mode selection: filename contract,
/// collision pairing, failure propagation, and selection-aware enqueue/skip behaviour.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct EditedModeExportTests {
  // MARK: - Test harness

  private func makeTestHarness() async -> (
    ExportManager, FakePhotoLibraryService, FakeExportDestination, FakeAssetResourceWriter,
    FakeFileSystem, ExportRecordStore
  ) {
    let h = await ExportManagerHarness(
      label: "EditedModeTest", userDefaults: TestScratch.defaults("EditedMode"))
    return (h.manager, h.photoLib, h.dest, h.writer, h.fileSystem, h.store)
  }

  // MARK: - Default mode: unedited asset writes original at the natural stem

  @Test func editedDefaultExportsUneditedAtOriginalFilename() async throws {
    let (manager, photoLib, dest, writer, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    let unedited = TestAssetFactory.makeAsset(
      id: "plain-asset",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 3, day: 15))!,
      hasAdjustments: false)
    photoLib.assetsByYearMonth["2025-3"] = [unedited]
    photoLib.resourcesByAssetId["plain-asset"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    ]

    manager.startExportMonth(year: 2025, month: 3)
    await manager.waitForQueueDrained()

    #expect(writer.writeCalls.count == 1)
    #expect(writer.writeCalls.first?.resource.type == .photo)
    let record = store.exportInfo(assetId: "plain-asset")
    #expect(record?.variants[.original]?.status == .done)
    #expect(record?.variants[.original]?.filename == "IMG_0001.JPG")
    #expect(record?.variants[.edited] == nil)
  }

  // MARK: - Default mode: adjusted asset writes the edit at the natural stem

  @Test func editedDefaultWritesEditAtNaturalStem() async throws {
    let (manager, photoLib, dest, writer, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    let asset = TestAssetFactory.makeAsset(
      id: "edited-asset",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 4, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-4"] = [asset]
    photoLib.resourcesByAssetId["edited-asset"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]

    manager.startExportMonth(year: 2025, month: 4)
    await manager.waitForQueueDrained()

    #expect(writer.writeCalls.count == 1)
    #expect(writer.writeCalls.first?.resource.type == .fullSizePhoto)
    let record = store.exportInfo(assetId: "edited-asset")
    #expect(record?.variants[.edited]?.status == .done)
    #expect(record?.variants[.edited]?.filename == "IMG_0001.JPG")
    #expect(record?.variants[.original] == nil)
  }

  // MARK: - HEIC original + JPEG edit → edit lands at IMG_0001.JPG

  @Test func heicOriginalPlusJpegEditProducesJpegAtNaturalStem() async throws {
    let (manager, photoLib, dest, writer, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    let asset = TestAssetFactory.makeAsset(
      id: "heic-asset",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 5, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-5"] = [asset]
    photoLib.resourcesByAssetId["heic-asset"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.HEIC"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]

    manager.startExportMonth(year: 2025, month: 5)
    await manager.waitForQueueDrained()

    #expect(writer.writeCalls.count == 1)
    let record = store.exportInfo(assetId: "heic-asset")
    #expect(record?.variants[.edited]?.filename == "IMG_0001.JPG")
  }

  // MARK: - editedWithOriginals adjusted asset writes both files paired

  @Test func editedWithOriginalsWritesPrimaryAndOrigCompanion() async throws {
    let (manager, photoLib, dest, writer, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .editedWithOriginals

    let asset = TestAssetFactory.makeAsset(
      id: "dual-asset",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 6, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-6"] = [asset]
    photoLib.resourcesByAssetId["dual-asset"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]

    manager.startExportMonth(year: 2025, month: 6)
    await manager.waitForQueueDrained()

    #expect(writer.writeCalls.count == 2)
    let record = store.exportInfo(assetId: "dual-asset")
    #expect(record?.variants[.original]?.status == .done)
    #expect(record?.variants[.original]?.filename == "IMG_0001_orig.JPG")
    #expect(record?.variants[.edited]?.status == .done)
    #expect(record?.variants[.edited]?.filename == "IMG_0001.JPG")
  }

  @Test func editedWithOriginalsUneditedAssetWritesOriginalOnly() async throws {
    let (manager, photoLib, dest, writer, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .editedWithOriginals

    let unedited = TestAssetFactory.makeAsset(
      id: "plain",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 7, day: 15))!,
      hasAdjustments: false)
    photoLib.assetsByYearMonth["2025-7"] = [unedited]
    photoLib.resourcesByAssetId["plain"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    ]

    manager.startExportMonth(year: 2025, month: 7)
    await manager.waitForQueueDrained()

    #expect(writer.writeCalls.count == 1)
    let record = store.exportInfo(assetId: "plain")
    #expect(record?.variants[.original]?.status == .done)
    #expect(record?.variants[.original]?.filename == "IMG_0001.JPG")
    #expect(record?.variants[.edited] == nil)
  }

  // MARK: - Default mode adjusted PHOTO with no .fullSizePhoto fails edited variant
  //
  // Boundary explicit: this asserts the photo-only branch of the
  // edited-variant contract. Adjusted videos with no `.fullSizeVideo`
  // take the render path instead — see
  // `ExportManagerVideoRenderTests.adjustedVideoWithOnlyOriginalResourceGoesThroughRenderer`.
  // Splitting the assertion along media kind prevents accidentally
  // widening the render path to images later.

  @Test func defaultModeAdjustedPhotoFailsWhenFullSizePhotoUnavailable() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    let asset = TestAssetFactory.makeAsset(
      id: "broken-edit",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 8, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-8"] = [asset]
    photoLib.resourcesByAssetId["broken-edit"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    ]

    manager.startExportMonth(year: 2025, month: 8)
    await manager.waitForQueueDrained()

    // The .edited variant is recorded as .failed with the issue #22 fallback
    // sentinel (rewritten from the generic "Edited resource unavailable" once
    // `runEditedFallbackOriginal` finished writing the original) and the
    // original is on disk at the `_orig` slot.
    let record = store.exportInfo(assetId: "broken-edit")
    #expect(record?.variants[.edited]?.status == .failed)
    #expect(
      record?.variants[.edited]?.lastError
        == ExportVariantRecovery.editedUnavailableOriginalBackedUpMessage)
    #expect(record?.variants[.original]?.status == .done)
    #expect(record?.variants[.original]?.filename == "IMG_0001_orig.JPG")
  }

  // MARK: - Companion follows the asset's collision-suffixed group stem

  @Test func pairedCompanionFollowsCollisionSuffix() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .editedWithOriginals

    let aOriginal = TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    let bOriginal = TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    let bEdited = TestAssetFactory.makeResource(
      type: .fullSizePhoto, originalFilename: "FullRender.JPG")

    let assetA = TestAssetFactory.makeAsset(
      id: "asset-a",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 9, day: 15))!,
      hasAdjustments: false)
    let assetB = TestAssetFactory.makeAsset(
      id: "asset-b",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 9, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-9"] = [assetA, assetB]
    photoLib.resourcesByAssetId["asset-a"] = [aOriginal]
    photoLib.resourcesByAssetId["asset-b"] = [bOriginal, bEdited]

    manager.startExportMonth(year: 2025, month: 9)
    await manager.waitForQueueDrained()

    // Asset A goes first, gets natural-stem `IMG_0001.JPG` (unedited, no `_orig`).
    #expect(store.exportInfo(assetId: "asset-a")?.variants[.original]?.filename == "IMG_0001.JPG")

    // Asset B's pair allocates the next free stem `IMG_0001 (1)` because the natural-stem
    // edited target `IMG_0001.JPG` is taken by Asset A.
    let bRecord = store.exportInfo(assetId: "asset-b")
    #expect(bRecord?.variants[.edited]?.filename == "IMG_0001 (1).JPG")
    #expect(bRecord?.variants[.original]?.filename == "IMG_0001 (1)_orig.JPG")
  }

  // MARK: - Step-1 fail-path guard for paired `_orig` companion

  @Test func pairedCompanionFailsInsteadOfOverwritingAnotherAssetsFile() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }

    // Default mode for asset B first: writes the edit at the natural stem.
    manager.versionSelection = .edited
    let assetB = TestAssetFactory.makeAsset(
      id: "b",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 11, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-11"] = [assetB]
    photoLib.resourcesByAssetId["b"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]

    manager.startExportMonth(year: 2025, month: 11)
    await manager.waitForQueueDrained()
    #expect(store.exportInfo(assetId: "b")?.variants[.edited]?.filename == "IMG_0001.JPG")

    // Pre-seed `IMG_0001_orig.JPG` with another asset's bytes — asset B's later switch to
    // include-originals must fail rather than overwrite it.
    let monthDir = try dest.urlForMonth(year: 2025, month: 11, createIfNeeded: true)
    FileManager.default.createFile(
      atPath: monthDir.appendingPathComponent("IMG_0001_orig.JPG").path,
      contents: Data("other-asset".utf8))

    manager.versionSelection = .editedWithOriginals
    manager.startExportMonth(year: 2025, month: 11)
    await manager.waitForQueueDrained()

    let bRecord = store.exportInfo(assetId: "b")
    #expect(bRecord?.variants[.original]?.status == .failed)
    // Exact: the final-move guard's "Destination already exists" would also refuse it.
    #expect(
      bRecord?.variants[.original]?.lastError
        == "Paired original filename already exists on disk: IMG_0001_orig.JPG")
    let cData = try Data(contentsOf: monthDir.appendingPathComponent("IMG_0001_orig.JPG"))
    #expect(String(data: cData, encoding: .utf8) == "other-asset")
  }

  // MARK: - Stale .tmp cleanup

  @Test func legacyTempDirectorySurvivesExport() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    let asset = TestAssetFactory.makeAsset(
      id: "legacy-directory",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 12, day: 15))!,
      hasAdjustments: false)
    let resource = TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    photoLib.assetsByYearMonth["2025-12"] = [asset]
    photoLib.resourcesByAssetId[asset.id] = [resource]

    let month = try dest.urlForMonth(year: 2025, month: 12, createIfNeeded: true)
    let output = month.appendingPathComponent("IMG_0001.JPG")
    let folder = month.appendingPathComponent("IMG_0001.JPG.tmp", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    let marker = folder.appendingPathComponent("keep.txt")
    let contents = Data("unrelated file".utf8)
    try contents.write(to: marker)

    manager.startExportMonth(year: 2025, month: 12)
    await manager.waitForQueueDrained()

    #expect(store.exportInfo(assetId: asset.id)?.variants[.original]?.status == .done)
    #expect(
      try Data(contentsOf: output)
        == FakeAssetResourceWriter.content(for: resource, assetId: asset.id))
    #expect(try Data(contentsOf: marker) == contents)
  }

  @Test func staleTempFileIsRemovedBeforeWrite() async throws {
    let (manager, photoLib, dest, _, _, _) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    let asset = TestAssetFactory.makeAsset(
      id: "stale-tmp",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 12, day: 15))!,
      hasAdjustments: false)
    photoLib.assetsByYearMonth["2025-12"] = [asset]
    photoLib.resourcesByAssetId["stale-tmp"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    ]

    let monthDir = try dest.urlForMonth(year: 2025, month: 12, createIfNeeded: true)
    let staleTmp = monthDir.appendingPathComponent("IMG_0001.JPG.tmp")
    FileManager.default.createFile(atPath: staleTmp.path, contents: Data("leftover".utf8))
    #expect(FileManager.default.fileExists(atPath: staleTmp.path))

    manager.startExportMonth(year: 2025, month: 12)
    await manager.waitForQueueDrained()

    #expect(!FileManager.default.fileExists(atPath: staleTmp.path))
  }

  // MARK: - Switching selection enqueues only the missing variant

  @Test func switchingToIncludeOriginalsEnqueuesOnlyMissingOriginal() async throws {
    let (manager, photoLib, dest, writer, _, store) = await makeTestHarness()
    defer { dest.cleanup() }

    manager.versionSelection = .edited
    let asset = TestAssetFactory.makeAsset(
      id: "switch-asset",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-1"] = [asset]
    photoLib.resourcesByAssetId["switch-asset"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]

    manager.startExportMonth(year: 2025, month: 1)
    await manager.waitForQueueDrained()
    #expect(writer.writeCalls.count == 1)
    #expect(store.exportInfo(assetId: "switch-asset")?.variants[.edited]?.status == .done)

    manager.versionSelection = .editedWithOriginals
    manager.startExportMonth(year: 2025, month: 1)
    await manager.waitForQueueDrained()

    #expect(writer.writeCalls.count == 2)
    let rec = store.exportInfo(assetId: "switch-asset")
    #expect(rec?.variants[.original]?.status == .done)
    #expect(rec?.variants[.original]?.filename == "IMG_0001_orig.JPG")
    #expect(rec?.variants[.edited]?.filename == "IMG_0001.JPG")
  }

  // MARK: - Post-edit re-export collides at natural stem with one-time `(1)` suffix

  @Test func postEditReExportLandsAtCollisionSuffixedPath() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    // Initial export: asset is unedited.
    var asset = TestAssetFactory.makeAsset(
      id: "post-edit",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 2, day: 15))!,
      hasAdjustments: false)
    photoLib.assetsByYearMonth["2025-2"] = [asset]
    photoLib.resourcesByAssetId["post-edit"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]
    manager.startExportMonth(year: 2025, month: 2)
    await manager.waitForQueueDrained()
    #expect(store.exportInfo(assetId: "post-edit")?.variants[.original]?.filename == "IMG_0001.JPG")

    // The user later edits the photo in Photos. Re-run default export.
    asset = TestAssetFactory.makeAsset(
      id: "post-edit",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 2, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-2"] = [asset]
    manager.startExportMonth(year: 2025, month: 2)
    await manager.waitForQueueDrained()

    let rec = store.exportInfo(assetId: "post-edit")
    // Old `.original.done` is preserved at natural stem; new `.edited.done` lands at the
    // next available stem because the natural stem is taken.
    #expect(rec?.variants[.original]?.status == .done)
    #expect(rec?.variants[.original]?.filename == "IMG_0001.JPG")
    #expect(rec?.variants[.edited]?.status == .done)
    #expect(rec?.variants[.edited]?.filename == "IMG_0001 (1).JPG")
  }

  // MARK: - Inherited group stem with a real `_orig` user filename

  @Test func userOrigFilenameStaysOnItsGroupStemAfterAdjustment() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .edited

    var asset = TestAssetFactory.makeAsset(
      id: "user-orig",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 3, day: 15))!,
      hasAdjustments: false)
    photoLib.assetsByYearMonth["2025-3"] = [asset]
    photoLib.resourcesByAssetId["user-orig"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "vacation_orig.JPG"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]
    manager.startExportMonth(year: 2025, month: 3)
    await manager.waitForQueueDrained()
    #expect(
      store.exportInfo(assetId: "user-orig")?.variants[.original]?.filename
        == "vacation_orig.JPG")

    // Asset becomes adjusted; re-run default export. The new edit should follow the user's
    // own group stem `vacation_orig`, not collapse to `vacation`.
    asset = TestAssetFactory.makeAsset(
      id: "user-orig",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 3, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-3"] = [asset]
    manager.startExportMonth(year: 2025, month: 3)
    await manager.waitForQueueDrained()

    let rec = store.exportInfo(assetId: "user-orig")
    #expect(rec?.variants[.edited]?.filename == "vacation_orig (1).JPG")
  }

  // MARK: - Pre-allocation: pre-seeded natural-stem file forces pair onto next stem

  @Test func freshPairAvoidsSplitWhenNaturalEditedStemIsTaken() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .editedWithOriginals

    // Seed a stray file at the asset's natural-stem edited filename.
    let monthDir = try dest.urlForMonth(year: 2025, month: 4, createIfNeeded: true)
    FileManager.default.createFile(
      atPath: monthDir.appendingPathComponent("IMG_0001.JPG").path,
      contents: Data("stray".utf8))

    let asset = TestAssetFactory.makeAsset(
      id: "fresh-pair",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 4, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-4"] = [asset]
    photoLib.resourcesByAssetId["fresh-pair"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.HEIC"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullRender.JPG"),
    ]

    manager.startExportMonth(year: 2025, month: 4)
    await manager.waitForQueueDrained()

    let rec = store.exportInfo(assetId: "fresh-pair")
    #expect(rec?.variants[.edited]?.filename == "IMG_0001 (1).JPG")
    #expect(rec?.variants[.original]?.filename == "IMG_0001 (1)_orig.HEIC")
  }

  @Test(arguments: [false, true])
  func collisionShiftedPairSharesStemAndPreservesClaimedMembers(livePhoto: Bool) async throws {
    let (manager, library, destination, _, _, records) = await makeTestHarness()
    defer { destination.cleanup() }
    manager.versionSelection = .editedWithOriginals
    manager.livePhotosPairedExport = livePhoto
    let month = try destination.urlForMonth(year: 2025, month: 4, createIfNeeded: true)
    let originalBytes = Data("keep existing edited photo".utf8)
    let existing = month.appendingPathComponent("PAIR.JPG")
    try originalBytes.write(to: existing)
    records.markVariantExported(
      assetId: "claimed", variant: .original, year: 2025, month: 4, relPath: "2025/04/",
      filename: "PAIR (1)_orig.HEIC", exportedAt: Date())
    let asset = TestAssetFactory.makeAsset(
      id: "pair",
      creationDate: Calendar.current.date(
        from: DateComponents(
          year: 2025, month: 4, day: 15)), hasAdjustments: true, isLivePhoto: livePhoto)
    library.assetsByYearMonth["2025-4"] = [asset]
    library.resourcesByAssetId[asset.id] =
      [
        .init(type: .photo, originalFilename: "PAIR.HEIC", fileSize: 12),
        .init(type: .fullSizePhoto, originalFilename: "RENDER.JPG", fileSize: 12),
      ]
      + (livePhoto
        ? [
          .init(type: .pairedVideo, originalFilename: "PAIR.MOV", fileSize: 12),
          .init(type: .fullSizePairedVideo, originalFilename: "RENDER.MOV", fileSize: 12),
        ] : [])
    manager.startExportMonth(year: 2025, month: 4)
    await manager.waitForQueueDrained()
    let variants = try #require(records.exportInfo(assetId: asset.id)?.variants)
    #expect(variants[.edited]?.filename == "PAIR (2).JPG")
    #expect(variants[.original]?.filename == "PAIR (2)_orig.HEIC")
    #expect(variants[.edited]?.status == .done)
    #expect(variants[.original]?.status == .done)
    if livePhoto {
      #expect(variants[.editedPairedVideo]?.filename == "PAIR (2).MOV")
      #expect(variants[.originalPairedVideo]?.filename == "PAIR (2)_orig.MOV")
      #expect(variants[.editedPairedVideo]?.status == .done)
      #expect(variants[.originalPairedVideo]?.status == .done)
    }
    #expect(try Data(contentsOf: existing) == originalBytes)
    #expect(
      records.exportInfo(assetId: "claimed")?.variants[.original]?.filename == "PAIR (1)_orig.HEIC")
  }

  // MARK: - Sidebar summary accuracy

  @Test func sidebarCoverageForEditedWithOriginalsAdjustedOnlyOneVariantDone() async throws {
    let (_, _, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }

    // Asset is adjusted; only `.edited.done` recorded (no `.original.done`).
    store.markVariantExported(
      assetId: "edited-only-asset", variant: .edited, year: 2025, month: 6,
      relPath: "2025/06/", filename: "IMG_0001.JPG", exportedAt: Date())
    store.drainSynchronously()

    let asset = TestAssetFactory.makeAsset(id: "edited-only-asset", hasAdjustments: true)
    #expect(
      store.coverageStatus(asset, settings: .init(selection: .editedWithOriginals)) != .complete)
  }

  @Test func sidebarCoverageCountsBothVariantsDone() async throws {
    let (_, _, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }

    let now = Date()
    store.markVariantExported(
      assetId: "adj-asset", variant: .original, year: 2025, month: 7,
      relPath: "2025/07/", filename: "IMG_0001_orig.JPG", exportedAt: now)
    store.markVariantExported(
      assetId: "adj-asset", variant: .edited, year: 2025, month: 7,
      relPath: "2025/07/", filename: "IMG_0001.JPG", exportedAt: now)
    store.markExported(
      assetId: "plain-asset", year: 2025, month: 7, relPath: "2025/07/",
      filename: "IMG_0002.JPG", exportedAt: now)
    store.drainSynchronously()

    let settings = ExportSettingsSnapshot(selection: .editedWithOriginals)
    let edited = TestAssetFactory.makeAsset(id: "adj-asset", hasAdjustments: true)
    let plain = TestAssetFactory.makeAsset(id: "plain-asset")
    #expect(store.coverageStatus(edited, settings: settings) == .complete)
    #expect(store.coverageStatus(plain, settings: settings) == .complete)
  }

  // MARK: - Original succeeds and edited fails independently

  @Test func originalSucceedsEvenIfEditedFails() async throws {
    let (manager, photoLib, dest, _, _, store) = await makeTestHarness()
    defer { dest.cleanup() }
    manager.versionSelection = .editedWithOriginals

    let asset = TestAssetFactory.makeAsset(
      id: "mixed",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 2, day: 15))!,
      hasAdjustments: true)
    photoLib.assetsByYearMonth["2025-2"] = [asset]
    photoLib.resourcesByAssetId["mixed"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "IMG_0001.JPG")
    ]

    manager.startExportMonth(year: 2025, month: 2)
    await manager.waitForQueueDrained()

    let record = store.exportInfo(assetId: "mixed")
    #expect(record?.variants[.original]?.status == .done)
    #expect(record?.variants[.edited]?.status == .failed)
  }
}
