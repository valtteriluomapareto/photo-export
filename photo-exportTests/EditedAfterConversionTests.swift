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
  private static let heicEdit = TestAssetFactory.makeResource(
    type: .fullSizePhoto, originalFilename: "FullSizeRender.HEIC")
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
  private func setPhoto(
    edited: Bool, live: Bool = false, as edit: ResourceDescriptor = Self.edit,
    in h: CollectionImportHarness
  ) {
    var extra = live ? [Self.motion] : []
    if edited { extra += live ? [edit, Self.editedMotion] : [edit] }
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

  private func placement(_ destination: Destination, in h: CollectionImportHarness) throws
    -> ExportPlacement
  {
    guard destination == .album else { return .timeline(year: 2023, month: 11) }
    return try ExportPlacementResolver().placement(
      for: .album(collectionId: "trip"), collections: h.library.collectionTree,
      existingPlacements: Array(h.collections.placements.values))
  }

  private func variants(_ destination: Destination, in h: CollectionImportHarness) throws
    -> [ExportVariant: ExportVariantRecord]
  {
    h.manager.recordStoreRouter.variants(
      forAssetId: "photo", placement: try placement(destination, in: h))
  }

  /// Rewrites the completed records as a version before this fix saved them.
  private func makeRecordsOld(_ destination: Destination, in h: CollectionImportHarness) throws {
    let placement = try placement(destination, in: h)
    for (variant, record) in try variants(destination, in: h) where record.status == .done {
      let filename = try #require(record.filename)
      if destination == .timeline {
        h.timeline.markVariantExported(
          assetId: "photo", variant: variant, year: 2023, month: 11,
          relPath: placement.relativePath, filename: filename, exportedAt: Date())
      } else {
        h.collections.markVariantExported(
          assetId: "photo", placement: placement, variant: variant, filename: filename,
          exportedAt: Date())
      }
    }
  }

  /// The files in `folder` by name.
  private func files(_ folder: String, in h: CollectionImportHarness) throws -> [String: Data] {
    let directory = h.root.appendingPathComponent(folder)
    var result: [String: Data] = [:]
    for name in try FileManager.default.contentsOfDirectory(atPath: directory.path) {
      result[name] = try Data(contentsOf: directory.appendingPathComponent(name))
    }
    return result
  }

  private func files(_ destination: Destination, in h: CollectionImportHarness) throws
    -> [String: Data]
  {
    try files(destination.folder, in: h)
  }

  private func bytes(of resource: ResourceDescriptor) -> Data {
    FakeAssetResourceWriter.content(for: resource, assetId: "photo")
  }

  /// Exports once more and expects that it changes nothing.
  private func expectNothingToExport(_ destination: Destination, in h: CollectionImportHarness)
    async throws
  {
    let listing = try Fixture.listing(of: h.root)
    let writes = h.writer.writeCalls.count
    await export(destination, in: h)
    #expect(try Fixture.listing(of: h.root) == listing)
    #expect(h.writer.writeCalls.count == writes)
  }

  // MARK: - The edit is exported

  @Test(arguments: Destination.allCases, ExportVersionSelection.allCases)
  func laterEditIsExportedNextToTheConvertedFile(
    _ destination: Destination, _ selection: ExportVersionSelection
  ) async throws {
    let h = await makeHarness(selection: selection)
    try await withCleanup {
      await export(destination, in: h)
      var expected = try files(destination, in: h)
      try #require(
        Set(expected.keys)
          == (selection == .edited
            ? ["IMG_0001.JPG"] : ["IMG_0001.JPG", "IMG_0001_orig.HEIC"]))

      setPhoto(edited: true, in: h)
      await export(destination, in: h)
      expected["IMG_0001 (1).JPG"] = bytes(of: Self.edit)
      #expect(try files(destination, in: h) == expected)
      #expect(try variants(destination, in: h)[.edited]?.filename == "IMG_0001 (1).JPG")
      try await expectNothingToExport(destination, in: h)
    } cleanup: {
      await h.cleanup()
    }
  }

  /// Photos can serve the edit as HEIC, which the export converts like the original.
  @Test func laterEditServedAsHEICIsConverted() async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(.timeline, in: h)
      let converted = try #require(try files(.timeline, in: h)["IMG_0001.JPG"])

      setPhoto(edited: true, as: Self.heicEdit, in: h)
      await export(.timeline, in: h)
      let after = try files(.timeline, in: h)
      #expect(Set(after.keys) == ["IMG_0001.JPG", "IMG_0001 (1).JPG"])
      #expect(after["IMG_0001.JPG"] == converted)
      #expect(after["IMG_0001 (1).JPG"] != converted)
      try await expectNothingToExport(.timeline, in: h)
    } cleanup: {
      await h.cleanup()
    }
  }

  @Test(arguments: ExportVersionSelection.allCases)
  func editedLivePhotoKeepsItsStillAndVideoTogether(_ selection: ExportVersionSelection)
    async throws
  {
    let h = await makeHarness(selection: selection, live: true)
    try await withCleanup {
      await export(.timeline, in: h)
      var expected = try files(.timeline, in: h)
      try #require(expected.count == (selection == .edited ? 2 : 4))

      setPhoto(edited: true, live: true, in: h)
      await export(.timeline, in: h)
      expected["IMG_0001 (1).JPG"] = bytes(of: Self.edit)
      expected["IMG_0001 (1).MOV"] = bytes(of: Self.editedMotion)
      #expect(try files(.timeline, in: h) == expected)
      try await expectNothingToExport(.timeline, in: h)
    } cleanup: {
      await h.cleanup()
    }
  }

  @Test func autoExportPicksUpTheEdit() async throws {
    let h = await makeHarness()
    try await withCleanup {
      h.library.yearCounts = [(2023, 1)]
      await export(.timeline, in: h)
      setPhoto(edited: true, in: h)
      _ = await h.manager.runExport(
        context: ExportRunContext(
          source: .autoSync, visibility: .background, scope: .timelineFullLibrary,
          selection: .edited))
      #expect(try files(.timeline, in: h)["IMG_0001 (1).JPG"] == bytes(of: Self.edit))
    } cleanup: {
      await h.cleanup()
    }
  }

  @Test func editRevertedBeforeTheNextExportWritesNothing() async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(.timeline, in: h)
      setPhoto(edited: true, in: h)
      setPhoto(edited: false, in: h)
      try await expectNothingToExport(.timeline, in: h)
    } cleanup: {
      await h.cleanup()
    }
  }

  // MARK: - Albums reuse files from elsewhere in the backup

  /// The first album export after the edit must not copy Timeline's converted JPEG, whether or
  /// not this version wrote its record.
  @Test(arguments: [false, true])
  func newAlbumGetsTheEditInsteadOfTimelinesOldFile(_ timelineRecordIsOld: Bool) async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(.timeline, in: h)
      if timelineRecordIsOld { try makeRecordsOld(.timeline, in: h) }
      setPhoto(edited: true, in: h)
      await export(.album, in: h)
      #expect(try files(.album, in: h) == ["IMG_0001.JPG": bytes(of: Self.edit)])
    } cleanup: {
      await h.cleanup()
    }
  }

  /// The album's own record is known to precede the edit; Timeline's is from an older version.
  @Test func existingAlbumDoesNotCopyAnOldTimelineFileAsTheEdit() async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(.timeline, in: h)
      try makeRecordsOld(.timeline, in: h)
      await export(.album, in: h)
      setPhoto(edited: true, in: h)
      await export(.album, in: h)
      #expect(try files(.album, in: h)["IMG_0001 (1).JPG"] == bytes(of: Self.edit))
    } cleanup: {
      await h.cleanup()
    }
  }

  /// Timeline is searched first. Its old file is passed over for the album's current one.
  @Test func currentEditInAnotherAlbumIsStillReused() async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(.timeline, in: h)
      setPhoto(edited: true, in: h)
      await export(.album, in: h)
      let writes = h.writer.writeCalls.count
      h.library.collectionTree.append(Fixture.album("best", "Best"))
      h.library.assetsByAlbumLocalId["best"] = h.library.assetsByAlbumLocalId["trip"]
      h.manager.startExportAlbum(collectionId: "best")
      await h.manager.waitForQueueDrained()
      #expect(
        try files("Collections/Albums/Best/", in: h) == ["IMG_0001.JPG": bytes(of: Self.edit)])
      #expect(h.writer.writeCalls.count == writes)
    } cleanup: {
      await h.cleanup()
    }
  }

  // MARK: - History from an import or an older version

  @Test(arguments: Destination.allCases)
  func editAfterAnImportIsExported(_ destination: Destination) async throws {
    let h = await makeHarness(live: true)
    try await withCleanup {
      await export(destination, in: h)
      await h.wipeHistory()
      await h.importBackup()
      try #require(try variants(destination, in: h)[.edited]?.status == .done)

      setPhoto(edited: true, live: true, in: h)
      await export(destination, in: h)
      let after = try files(destination, in: h)
      #expect(after.count == 4)
      #expect(after["IMG_0001 (1).JPG"] == bytes(of: Self.edit))
      #expect(after["IMG_0001 (1).MOV"] == bytes(of: Self.editedMotion))
    } cleanup: {
      await h.cleanup()
    }
  }

  /// An older version's record says nothing about edits. A scan that sees the photo unedited
  /// settles it, also when conversion is now off.
  @Test(arguments: Destination.allCases, [true, false])
  func scanBeforeTheEditSettlesAnOldRecord(
    _ destination: Destination, _ stillConverts: Bool
  ) async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(destination, in: h)
      try makeRecordsOld(destination, in: h)
      h.manager.convertHEICToJPEG = stillConverts
      await export(destination, in: h)

      setPhoto(edited: true, in: h)
      await export(destination, in: h)
      #expect(try files(destination, in: h)["IMG_0001 (1).JPG"] == bytes(of: Self.edit))
    } cleanup: {
      await h.cleanup()
    }
  }

  /// Without such a scan the file could be the edit itself, so it isn't exported again.
  @Test(arguments: Destination.allCases)
  func oldRecordFirstSeenAfterTheEditIsLeftAlone(_ destination: Destination) async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(destination, in: h)
      try makeRecordsOld(destination, in: h)
      setPhoto(edited: true, in: h)
      try await expectNothingToExport(destination, in: h)
    } cleanup: {
      await h.cleanup()
    }
  }

  /// A scan can overlap history maintenance, when nothing may change the records.
  @Test(arguments: Destination.allCases)
  func scanSettlesOldRecordsOnlyAfterMaintenance(_ destination: Destination) async throws {
    let h = await makeHarness()
    let gate = AsyncCheckpoint()
    let admission =
      destination == .timeline ? h.timeline.mutationAdmission : h.collections.mutationAdmission
    var maintenance: Task<Void, Never>?
    try await withCleanup {
      await export(destination, in: h)
      #expect(try variants(destination, in: h)[.edited]?.precedesEdits == true)
      try makeRecordsOld(destination, in: h)
      maintenance = admission.requestCheckpoint { await gate.enter() }
      let closed = await gate.waitForEnter(count: 1)
      try #require(closed)
      switch destination {
      case .timeline: h.manager.startExportMonth(year: 2023, month: 11)
      case .album: h.manager.startExportAlbum(collectionId: "trip")
      }
      let waiting = await eventually("the scan waits for maintenance") {
        admission.pendingWaiterCount > 0
      }
      try #require(waiting)
      let record = try #require(try variants(destination, in: h)[.edited])
      #expect(record.precedesEdits == nil)
      await gate.releaseAll()
      await maintenance?.value
      await h.manager.waitForQueueDrained()
      #expect(try variants(destination, in: h)[.edited]?.precedesEdits == true)
    } cleanup: {
      await gate.releaseAll()
      await maintenance?.value
      await h.cleanup()
    }
  }

  // MARK: - Interrupted exports of the edit

  /// Whichever way writing the new still first fails, both files end up at one new stem and
  /// the old pair stays as it was.
  enum Interruption: CaseIterable, Sendable {
    /// The still fails and its video is written; the next export adds the still.
    case stillFails
    /// As above, but Retry adds the still.
    case retryStill
    /// The run stops at the still, so the video is still the old one when Retry runs.
    case retryStillBeforeVideo
    /// The drive fills up at the still and the held queue resumes.
    case resumeQueue
    case cancel
  }

  @Test(arguments: Interruption.allCases)
  func interruptedEditEndsAsOneNewPair(_ interruption: Interruption) async throws {
    let h = await makeHarness(live: true)
    let gate = AsyncCheckpoint()
    try await withCleanup {
      await export(.timeline, in: h)
      var expected = try files(.timeline, in: h)
      try #require(expected.count == 2)
      setPhoto(edited: true, live: true, in: h)

      let writer = h.writer
      let error: CocoaError.Code =
        [.resumeQueue, .retryStillBeforeVideo].contains(interruption)
        ? .fileWriteOutOfSpace : .fileWriteUnknown
      writer.writeHook = { [weak writer] _ in
        if writer?.writeCalls.last?.resource.type == .fullSizePhoto { throw CocoaError(error) }
      }
      switch interruption {
      case .stillFails:
        await export(.timeline, in: h)
        writer.writeHook = nil
        await export(.timeline, in: h)
      case .retryStill, .retryStillBeforeVideo:
        await export(.timeline, in: h)
        writer.writeHook = nil
        let record = try #require(try variants(.timeline, in: h)[.edited])
        try #require(record.status == .failed)
        let attempt = FailedAttempt(
          assetID: "photo", placement: try placement(.timeline, in: h), variant: .edited,
          record: record)
        let target = try #require(
          attempt.target(for: h.manager, destination: h.destinationId))
        try #require(h.manager.retryFailures([target]))
        await h.manager.waitForQueueDrained()
        #expect(try variants(.timeline, in: h)[.edited]?.status == .done)
        await export(.timeline, in: h)
      case .resumeQueue:
        h.destination.recoveryFolder = RecoveryFolder(volume: "A", file: 14, bytes: 900_000_000)
        h.manager.startExportMonth(year: 2023, month: 11)
        for task in h.manager.currentPreparationTasks { await task.value }
        await h.manager.currentTask?.value
        await h.manager.recovery.settlement?.value
        try #require(h.manager.recovery.reason == .full)
        writer.writeHook = nil
        await h.manager.checkRecovery(resume: false)
        await h.manager.checkRecovery(resume: true)
        try #require(!h.manager.recovery.isHolding)
        await h.manager.waitForQueueDrained()
      case .cancel:
        writer.writeHook = nil
        writer.checkpoint = gate
        h.manager.startExportMonth(year: 2023, month: 11)
        let reached = await gate.waitForEnter(count: 1)
        try #require(reached)
        let task = h.manager.currentTask
        h.manager.cancelAndClear()
        writer.checkpoint = nil
        await gate.releaseAll()
        await task?.value
        await export(.timeline, in: h)
      }

      expected["IMG_0001 (1).JPG"] = bytes(of: Self.edit)
      expected["IMG_0001 (1).MOV"] = bytes(of: Self.editedMotion)
      #expect(try files(.timeline, in: h) == expected)
      try await expectNothingToExport(.timeline, in: h)
    } cleanup: {
      await gate.releaseAll()
      await h.cleanup()
    }
  }

  /// Photos sometimes has no file for an edit. The usual `_orig` fallback covers the photo.
  @Test func editPhotosCannotProvideFallsBackToTheOriginal() async throws {
    let h = await makeHarness()
    try await withCleanup {
      await export(.timeline, in: h)
      var expected = try files(.timeline, in: h)
      setPhoto(edited: true, in: h)
      h.library.resourcesByAssetId["photo"]?.removeAll { $0.type == .fullSizePhoto }
      await export(.timeline, in: h)
      let original = TestAssetFactory.makeResource(originalFilename: "IMG_0001.HEIC")
      expected["IMG_0001_orig.HEIC"] = bytes(of: original)
      #expect(try files(.timeline, in: h) == expected)
      try await expectNothingToExport(.timeline, in: h)
    } cleanup: {
      await h.cleanup()
    }
  }

  // MARK: - Status

  @Test(arguments: ExportVersionSelection.allCases)
  func editedPhotoIsNotShownAsExported(_ selection: ExportVersionSelection) async throws {
    let h = await makeHarness(selection: selection)
    try await withCleanup {
      await export(.timeline, in: h)
      setPhoto(edited: true, in: h)
      let photo = try #require(h.library.assetsByYearMonth["2023-11"]?.first)
      let settings = ExportSettingsSnapshot(selection: selection, convertHEICToJPEG: true)
      let status = AssetExportStatus(
        asset: photo, kind: .timeline, variants: try variants(.timeline, in: h),
        settings: settings)
      #expect(status.state == (selection == .edited ? .missing : .partial))
      let rows = AssetDetailStatusRow.rows(
        asset: photo, kind: .timeline, variants: try variants(.timeline, in: h),
        settings: settings)
      #expect(rows.last?.text == "Edited JPEG: Not exported")
    } cleanup: {
      await h.cleanup()
    }
  }
}
