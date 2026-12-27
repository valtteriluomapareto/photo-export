import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Exports photos whose location in Photos differs from the file's, through the real queue.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct LocationExportTests {
  private static let helsinki = PhotoLocation(latitude: 60.1699, longitude: 24.9384)!
  private static let folder = "2025/03/"
  private static let date = Calendar.current.date(
    from: DateComponents(year: 2025, month: 3, day: 15))!

  @MainActor
  private final class Fixture {
    let h: ExportManagerHarness
    let embedder = FakeLocationEmbedder()
    let converter = FakeImageConverter()
    let reader: LocatedPhotoReader
    var manager: ExportManager { h.manager }

    init(embedLocation: Bool = true, includeOriginals: Bool = false) async {
      let library = FakePhotoLibraryService()
      reader = LocatedPhotoReader(library)
      h = await ExportManagerHarness(
        label: "LocationExport", photoLib: library, photoKitReader: reader,
        imageConverter: converter, locationEmbedder: embedder)
      h.manager.embedLocation = embedLocation
      h.manager.includeOriginals = includeOriginals
    }

    @discardableResult
    func add(
      _ id: String, _ filename: String, location: PhotoLocation? = LocationExportTests.helsinki,
      edited: Bool = false, uti: String? = "public.jpeg", live: Bool = false,
      mediaType: PHAssetMediaType = .image, size: Int64? = nil
    ) -> AssetDescriptor {
      let asset = TestAssetFactory.makeAsset(
        id: id, creationDate: LocationExportTests.date, mediaType: mediaType,
        hasAdjustments: edited, originalUTI: uti, isLivePhoto: live)
      let previous = h.photoLib.assetsByYearMonth["2025-3"] ?? []
      h.photoLib.assetsByYearMonth["2025-3"] = previous.filter { $0.id != id } + [asset]
      var resources = [
        TestAssetFactory.makeResource(
          type: mediaType == .video ? .video : .photo, originalFilename: filename, fileSize: size)
      ]
      let ext = (filename as NSString).pathExtension
      if edited {
        resources.append(
          TestAssetFactory.makeResource(
            type: .fullSizePhoto, originalFilename: "FullSizeRender.\(ext)", fileSize: size))
      }
      if live {
        let stem = (filename as NSString).deletingPathExtension
        resources.append(
          TestAssetFactory.makeResource(type: .pairedVideo, originalFilename: "\(stem).MOV"))
      }
      h.photoLib.resourcesByAssetId[id] = resources
      reader.locations[id] = location
      return asset
    }

    func run() async {
      manager.startExportMonth(year: 2025, month: 3)
      await manager.waitForQueueDrained()
    }

    func runAlbum(shared: Bool = false) async {
      let album =
        shared
        ? CollectionBackupFixture.sharedAlbum("trip", "Trip")
        : CollectionBackupFixture.album("trip", "Trip")
      h.photoLib.collectionTree = [album]
      let assets = h.photoLib.assetsByYearMonth["2025-3"] ?? []
      if shared {
        h.photoLib.assetsBySharedAlbumLocalId["trip"] = assets
        manager.startExportSharedAlbum(collectionId: "trip")
      } else {
        h.photoLib.assetsByAlbumLocalId["trip"] = assets
        manager.startExportAlbum(collectionId: "trip")
      }
      await manager.waitForQueueDrained()
    }

    /// Exports the month or the album and returns the files there.
    @discardableResult
    func run(album: Bool) async throws -> [String: Data] {
      guard album else {
        await run()
        return try files()
      }
      await runAlbum()
      return try files(try #require(h.collectionStore.placements.values.first).relativePath)
    }

    /// Every file in `folder`, hidden ones included.
    func files(_ folder: String = LocationExportTests.folder) throws -> [String: Data] {
      let directory = h.dest.rootURL.appendingPathComponent(folder)
      var result: [String: Data] = [:]
      for name in (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [] {
        result[name] = try Data(contentsOf: directory.appendingPathComponent(name))
      }
      return result
    }

    /// What Photos has, byte for byte.
    func untouched(_ id: String, _ type: PHAssetResourceType = .photo) throws -> Data {
      let resource = try #require(
        h.photoLib.resourcesByAssetId[id]?.first(where: { $0.type == type }))
      return FakeAssetResourceWriter.content(for: resource, assetId: id)
    }

    func located(_ id: String, _ type: PHAssetResourceType = .photo) throws -> Data {
      try untouched(id, type) + FakeLocationEmbedder.marker(LocationExportTests.helsinki)
    }

    func record(
      _ id: String, _ variant: ExportVariant = .original, album: Bool = false
    ) -> ExportVariantRecord? {
      guard album else { return h.store.exportInfo(assetId: id)?.variants[variant] }
      return h.collectionStore.placements.values.first.flatMap {
        h.collectionStore.exportInfo(assetId: id, placement: $0)?.variants[variant]
      }
    }

    func retryTargets() -> [RetryTarget] {
      ExportIssuesProjection.snapshot(
        destinationId: "test", timeline: h.store, collections: h.collectionStore,
        retryState: .empty, retryDestinationId: nil
      ).rows.compactMap { RetryTarget($0, manager: manager) }
    }

    func plant(_ name: String, _ data: Data) throws {
      let directory = h.dest.rootURL.appendingPathComponent(LocationExportTests.folder)
      try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
      try data.write(to: directory.appendingPathComponent(name))
    }

    func forgetHistory() async {
      h.store.drainSynchronously()
      await h.store.configureAndWait(for: "after-reinstall")
    }

    func close() { h.dest.cleanup() }
  }

  // MARK: - Which files a photo gets

  @Test(arguments: [false, true])
  func offLeavesEveryFileAsPhotosHasIt(includeOriginals: Bool) async throws {
    let f = await Fixture(embedLocation: false, includeOriginals: includeOriginals)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    #expect(f.embedder.calls.isEmpty)
    #expect(try f.files() == ["Beach.jpg": f.untouched("beach")])
    #expect(f.record("beach")?.status == .done)
    #expect(f.record("beach")?.location == nil)
  }

  @Test(arguments: [false, true])
  func uneditedPhotoGetsTheLocationAndAnUntouchedOriginal(includeOriginals: Bool) async throws {
    let f = await Fixture(includeOriginals: includeOriginals)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    var expected = ["Beach.jpg": try f.located("beach")]
    if includeOriginals { expected["Beach_orig.jpg"] = try f.untouched("beach") }
    #expect(try f.files() == expected)
    #expect(f.record("beach")?.filename == "Beach.jpg")
    #expect(
      f.record("beach")?.location == (includeOriginals ? .embeddedWithOriginal : .embedded))
    #expect(f.record("beach", .edited) == nil)
    // Both files carry the photo's date.
    #expect(
      Set(f.h.fileSystem.timestampCalls.map(\.url.lastPathComponent)) == Set(expected.keys))
    await expectNothingLeftToExport(f)
  }

  @Test(arguments: [false, true])
  func editedPhotoGetsTheLocationAndItsOriginalStaysUntouched(includeOriginals: Bool)
    async throws
  {
    let f = await Fixture(includeOriginals: includeOriginals)
    defer { f.close() }
    f.add("cat", "Cat.jpg", edited: true)
    await f.run()
    var expected = ["Cat.jpg": try f.located("cat", .fullSizePhoto)]
    if includeOriginals { expected["Cat_orig.jpg"] = try f.untouched("cat") }
    #expect(try f.files() == expected)
    #expect(f.record("cat", .edited)?.location == .embedded)
    #expect(f.record("cat", .original)?.location == nil)
    #expect(f.embedder.calls.count == 1)
    await expectNothingLeftToExport(f)
  }

  @Test(arguments: [false, true])
  func photoThatAlreadyHasTheLocationIsUnchanged(includeOriginals: Bool) async throws {
    let f = await Fixture(includeOriginals: includeOriginals)
    defer { f.close() }
    f.embedder.outcome = .unchanged
    f.add("dog", "Dog.jpg")
    await f.run()
    #expect(try f.files() == ["Dog.jpg": f.untouched("dog")])
    #expect(f.record("dog")?.status == .done)
    #expect(f.record("dog")?.location == nil)
    await expectNothingLeftToExport(f)
  }

  @Test func photoWithoutALocationInPhotosIsNotChecked() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("dog", "Dog.jpg", location: nil)
    await f.run()
    #expect(f.embedder.calls.isEmpty)
    #expect(try f.files() == ["Dog.jpg": f.untouched("dog")])
  }

  @Test func convertedPhotoGetsTheLocationAndKeepsItsHEIC() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.manager.convertHEICToJPEG = true
    f.add("beach", "Beach.HEIC", uti: "public.heic")
    await f.run()
    let files = try f.files()
    #expect(Set(files.keys) == ["Beach.JPG", "Beach_orig.HEIC"])
    #expect(files["Beach_orig.HEIC"] == (try f.untouched("beach")))
    #expect(
      files["Beach.JPG"]?.suffix(8) == FakeLocationEmbedder.marker(Self.helsinki).suffix(8))
    #expect(f.record("beach", .edited)?.location == .embedded)
    #expect(f.embedder.calls.count == 1)
  }

  @Test func livePhotoKeepsOneVideoNextToItsMainFile() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.manager.livePhotosPairedExport = true
    f.add("beach", "Beach.jpg", live: true)
    await f.run()
    #expect(
      try f.files() == [
        "Beach.jpg": f.located("beach"), "Beach_orig.jpg": f.untouched("beach"),
        "Beach.MOV": f.untouched("beach", .pairedVideo),
      ])
    #expect(f.embedder.calls.count == 1)
    await expectNothingLeftToExport(f)
  }

  @Test func videosAreNotChanged() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("clip", "Clip.MOV", uti: "com.apple.quicktime-movie", mediaType: .video)
    await f.run()
    #expect(f.embedder.calls.isEmpty)
    #expect(f.record("clip")?.status == .done)
  }

  /// A shared album has one reduced copy, not an original.
  @Test func sharedAlbumPhotoGetsTheLocationButNoOriginal() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.runAlbum(shared: true)
    let placement = try #require(f.h.collectionStore.placements.values.first)
    #expect(try f.files(placement.relativePath) == ["Beach.jpg": f.located("beach")])
    f.add("beach", "Beach.jpg", edited: true)
    await f.runAlbum(shared: true)
    #expect(f.h.writer.writeCalls.count == 1)
  }

  // MARK: - After the first export

  private func expectNothingLeftToExport(_ f: Fixture) async {
    let before = try? f.files()
    let writes = f.h.writer.writeCalls.count
    for embed in [true, false] {
      f.manager.embedLocation = embed
      await f.run()
    }
    #expect(f.h.writer.writeCalls.count == writes)
    #expect((try? f.files()) == before)
  }

  @Test(arguments: [false, true])
  func laterEditIsStillExported(includeOriginals: Bool) async throws {
    let f = await Fixture(includeOriginals: includeOriginals)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    let first = try f.files()
    f.add("beach", "Beach.jpg", edited: true)
    await f.run()
    #expect(f.record("beach", .edited)?.status == .done)
    let files = try f.files()
    #expect(files.values.contains(try f.located("beach", .fullSizePhoto)))
    for (name, data) in first { #expect(files[name] == data) }
  }

  /// The file with the added location isn't Photos' own, so it can't be the untouched original.
  @Test(arguments: [false, true], [false, true])
  func originalIsSavedWhenIncludeOriginalsIsTurnedOnAfterAnEdit(
    album: Bool, editExportedFirst: Bool
  ) async throws {
    let f = await Fixture()
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    try await f.run(album: album)
    f.add("beach", "Beach.jpg", edited: true)
    if editExportedFirst { try await f.run(album: album) }
    f.manager.includeOriginals = true
    let files = try await f.run(album: album)
    #expect(
      files == [
        "Beach.jpg": try f.located("beach"),
        "Beach (1).jpg": try f.located("beach", .fullSizePhoto),
        "Beach (1)_orig.jpg": try f.untouched("beach"),
      ])
    #expect(f.record("beach", album: album)?.status == .done)
    let writes = f.h.writer.writeCalls.count
    for embed in [true, false] {
      f.manager.embedLocation = embed
      #expect(try await f.run(album: album) == files)
    }
    #expect(f.h.writer.writeCalls.count == writes)
  }

  /// Its bytes are Photos' own, as in records from before the setting existed.
  @Test(arguments: [false, true])
  func untouchedFileStillCountsAsTheOriginalAfterAnEdit(unsupported: Bool) async throws {
    let f = await Fixture(embedLocation: unsupported)
    defer { f.close() }
    f.embedder.outcome = .unsupported
    f.add("beach", "Beach.jpg")
    await f.run()
    #expect(f.record("beach")?.location == (unsupported ? .missing : nil))
    f.add("beach", "Beach.jpg", edited: true)
    f.manager.includeOriginals = true
    await f.run()
    #expect(
      try f.files() == [
        "Beach.jpg": f.untouched("beach"), "Beach (1).jpg": f.untouched("beach", .fullSizePhoto),
      ])
  }

  /// A Live Photo's video keeps the name of the earlier file, which the original can't take.
  @Test(arguments: [false, true], ["Beach", "Beach_orig"])
  func retryingAFailedOriginalAfterAnEditSavesIt(live: Bool, name: String) async throws {
    let f = await Fixture()
    defer { f.close() }
    f.manager.livePhotosPairedExport = live
    f.add("beach", "\(name).jpg", live: live)
    await f.run()
    f.add("beach", "\(name).jpg", edited: true, live: live)
    f.manager.includeOriginals = true
    f.h.fileSystem.beforeMoveHook = { _, destination in
      if destination.lastPathComponent.contains("_orig") { throw CocoaError(.fileWriteUnknown) }
    }
    await f.run()
    f.h.fileSystem.beforeMoveHook = nil
    let before = try f.files()
    let target = try #require(f.retryTargets().first { $0.variant == .original })
    try #require(f.manager.retryFailures([target]))
    await f.manager.waitForQueueDrained()
    #expect(
      try f.files()
        == before.merging(["\(name) (1)_orig.jpg": f.untouched("beach")]) { old, _ in old })
    #expect(f.record("beach")?.status == .done)
  }

  /// Its video is saved, and the name next to it is free.
  @Test func retryingALivePhotosStillAfterAnEditKeepsItWithItsVideo() async throws {
    let f = await Fixture(embedLocation: false)
    defer { f.close() }
    f.manager.livePhotosPairedExport = true
    f.add("beach", "Beach.jpg", live: true)
    f.h.fileSystem.beforeMoveHook = { _, destination in
      if destination.pathExtension == "jpg" { throw CocoaError(.fileWriteUnknown) }
    }
    await f.run()
    f.h.fileSystem.beforeMoveHook = nil
    try #require(Set(f.files().keys) == ["Beach.MOV"])
    f.add("beach", "Beach.jpg", edited: true, live: true)
    f.manager.includeOriginals = true
    let target = try #require(f.retryTargets().first { $0.variant == .original })
    try #require(f.manager.retryFailures([target]))
    await f.manager.waitForQueueDrained()
    #expect(Set(try f.files().keys) == ["Beach.jpg", "Beach.MOV"])
  }

  /// The untouched original is already there, so it isn't saved again.
  @Test(arguments: [false, true], [false, true])
  func originalSavedWithTheLocationIsNotSavedAgainAfterAnEdit(
    album: Bool, editExportedWithoutOriginals: Bool
  ) async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    try await f.run(album: album)
    f.add("beach", "Beach.jpg", edited: true)
    f.manager.includeOriginals = !editExportedWithoutOriginals
    try await f.run(album: album)
    f.manager.includeOriginals = true
    #expect(
      try await f.run(album: album) == [
        "Beach.jpg": f.located("beach"), "Beach_orig.jpg": f.untouched("beach"),
        "Beach (1).jpg": f.located("beach", .fullSizePhoto),
      ])
  }

  @Test func turningItOnLaterLeavesExportedPhotosAlone() async throws {
    let f = await Fixture(embedLocation: false)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    await expectNothingLeftToExport(f)
    #expect(f.embedder.calls.isEmpty)
  }

  @Test func exportingAgainAfterLostHistoryFindsBothFiles() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    let before = try f.files()
    await f.forgetHistory()
    await f.run()
    #expect(try f.files() == before)
    #expect(f.record("beach")?.status == .done)
    #expect(f.record("beach")?.location == .embeddedWithOriginal)
  }

  @Test func missingOriginalIsAddedNextToAnIdenticalMainFile() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    try f.plant("Beach.jpg", f.located("beach"))
    await f.run()
    #expect(
      try f.files() == ["Beach.jpg": f.located("beach"), "Beach_orig.jpg": f.untouched("beach")])
    #expect(f.manager.progressState.manualSummary?.exportedCount == 1)
  }

  /// The converted file is older than the edit, so both are kept.
  @Test func editAfterAConvertedPhotoGetsTheLocationToo() async throws {
    let f = await Fixture()
    defer { f.close() }
    f.manager.convertHEICToJPEG = true
    f.add("beach", "Beach.HEIC", uti: "public.heic")
    await f.run()
    let first = try f.files()
    #expect(Array(first.keys) == ["Beach.JPG"])
    #expect(f.record("beach", .edited)?.location == .embedded)
    #expect(f.record("beach", .edited)?.precedesEdits == true)

    f.add("beach", "Beach.HEIC", edited: true, uti: "public.heic")
    f.h.photoLib.resourcesByAssetId["beach"] = [
      TestAssetFactory.makeResource(type: .photo, originalFilename: "Beach.HEIC"),
      TestAssetFactory.makeResource(type: .fullSizePhoto, originalFilename: "FullSizeRender.JPG"),
    ]
    await f.run()
    #expect(
      try f.files() == [
        "Beach.JPG": try #require(first["Beach.JPG"]),
        "Beach (1).JPG": f.located("beach", .fullSizePhoto),
      ])
    #expect(f.record("beach", .edited)?.location == .embedded)
    #expect(f.record("beach", .edited)?.precedesEdits == false)
  }

  // MARK: - When the location can't be added

  @Test(arguments: [false, true])
  func unsupportedFileIsExportedUnchangedAndReported(includeOriginals: Bool) async throws {
    let f = await Fixture(includeOriginals: includeOriginals)
    defer { f.close() }
    f.embedder.outcome = .unsupported
    f.add("beach", "Beach.HEIC", uti: "public.heic")
    await f.run()
    #expect(try f.files() == ["Beach.HEIC": f.untouched("beach")])
    #expect(f.record("beach")?.status == .done)
    #expect(f.record("beach")?.location == .missing)
    let summary = try #require(f.manager.progressState.manualSummary)
    #expect(summary.result == .completed)
    #expect(summary.missingLocationCount == 1)
    #expect(summary.message == "Export complete · 1 location couldn’t be added")
    await expectNothingLeftToExport(f)
  }

  /// An edited photo must not fall back to exporting its original.
  @Test func unsupportedEditedPhotoIsStillExportedAsTheEdit() async throws {
    let f = await Fixture()
    defer { f.close() }
    f.embedder.outcome = .unsupported
    f.add("cat", "Cat.jpg", edited: true)
    await f.run()
    #expect(try f.files() == ["Cat.jpg": f.untouched("cat", .fullSizePhoto)])
    #expect(f.record("cat", .edited)?.location == .missing)
  }

  @Test func fullDriveWhileAddingTheLocationStopsTheRun() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.embedder.hook = { throw CocoaError(.fileWriteOutOfSpace) }
    f.add("beach", "Beach.jpg")
    f.add("cat", "Cat.jpg")
    f.manager.startExportMonth(year: 2025, month: 3)
    for task in f.manager.currentPreparationTasks { await task.value }
    await f.manager.currentTask?.value
    await f.manager.recovery.settlement?.value
    #expect(f.h.writer.writeCalls.count == 1)
    #expect(try f.files().isEmpty)
    #expect(f.record("beach")?.status != .done)
    f.manager.cancelAndClear()
  }

  @Test func cancellingWhileAddingTheLocationLeavesNothing() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    let manager = f.manager
    f.embedder.hook = {
      DispatchQueue.main.sync { MainActor.assumeIsolated { manager.cancelAndClear() } }
    }
    f.add("beach", "Beach.jpg")
    f.manager.startExportMonth(year: 2025, month: 3)
    for task in f.manager.currentPreparationTasks { await task.value }
    let task = f.manager.currentTask
    await task?.value
    await f.manager.waitForQueueDrained()
    #expect(try f.files().isEmpty)
    #expect(f.record("beach")?.status != .done)
  }

  // MARK: - Choosing and committing two names

  @Test func takenOriginalNameMovesBothFilesToTheNextName() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    let other = Data("someone else's file".utf8)
    try f.plant("Beach_orig.jpg", other)
    await f.run()
    #expect(
      try f.files() == [
        "Beach_orig.jpg": other, "Beach (1).jpg": f.located("beach"),
        "Beach (1)_orig.jpg": f.untouched("beach"),
      ])
    #expect(f.record("beach")?.filename == "Beach (1).jpg")
  }

  @Test func identicalLeftoverOriginalIsUsed() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    try f.plant("Beach_orig.jpg", f.untouched("beach"))
    await f.run()
    #expect(
      try f.files() == ["Beach.jpg": f.located("beach"), "Beach_orig.jpg": f.untouched("beach")])
    #expect(f.h.fileSystem.moveCalls.map(\.to.lastPathComponent) == ["Beach.jpg"])
  }

  /// The file has the same bytes, but it is another photo's only copy.
  @Test func originalNameOfAnotherPhotoIsNotShared() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    try f.plant("Beach_orig.jpg", f.untouched("beach"))
    f.h.store.markVariantExported(
      assetId: "twin", variant: .original, year: 2025, month: 3, relPath: Self.folder,
      filename: "Beach_orig.jpg", exportedAt: Date())
    await f.run()
    #expect(
      try f.files() == [
        "Beach_orig.jpg": f.untouched("beach"), "Beach (1).jpg": f.located("beach"),
        "Beach (1)_orig.jpg": f.untouched("beach"),
      ])
  }

  /// The video's name follows the still's, so the still can't move to another name.
  @Test func livePhotoWithATakenOriginalNameIsSavedWithoutTheLocation() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.manager.livePhotosPairedExport = true
    f.add("beach", "Beach.jpg", live: true)
    let other = Data("someone else's file".utf8)
    try f.plant("Beach_orig.jpg", other)
    await f.run()
    #expect(
      try f.files() == [
        "Beach_orig.jpg": other, "Beach.jpg": f.untouched("beach"),
        "Beach.MOV": f.untouched("beach", .pairedVideo),
      ])
    #expect(f.record("beach")?.location == .missing)
  }

  @Test func mainNameTakenAtTheLastMomentMovesBothFiles() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    let other = Data("arrived first".utf8)
    f.h.fileSystem.beforeMoveHook = { _, to in
      if to.lastPathComponent == "Beach.jpg" { try other.write(to: to) }
    }
    await f.run()
    #expect(
      try f.files() == [
        "Beach.jpg": other, "Beach (1).jpg": f.located("beach"),
        "Beach (1)_orig.jpg": f.untouched("beach"),
      ])
  }

  @Test(arguments: ["Beach.jpg", "Beach_orig.jpg"])
  func failureOfEitherFileLeavesNeitherAndTheNextRunSavesBoth(failing name: String)
    async throws
  {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    f.h.fileSystem.beforeMoveHook = { _, to in
      if to.lastPathComponent == name { throw CocoaError(.fileWriteUnknown) }
    }
    await f.run()
    #expect(try f.files().isEmpty)
    #expect(f.record("beach")?.status == .failed)
    f.h.fileSystem.beforeMoveHook = nil
    await f.run()
    #expect(
      try f.files() == ["Beach.jpg": f.located("beach"), "Beach_orig.jpg": f.untouched("beach")])
    #expect(f.record("beach")?.status == .done)
  }

  @Test func retryingAFailedPhotoSavesBothFiles() async throws {
    let f = await Fixture(includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    f.h.fileSystem.beforeMoveHook = { _, _ in throw CocoaError(.fileWriteUnknown) }
    await f.run()
    f.h.fileSystem.beforeMoveHook = nil
    let targets = f.retryTargets()
    try #require(targets.count == 1)
    try #require(f.manager.retryFailures(targets))
    await f.manager.waitForQueueDrained()
    #expect(
      try f.files() == ["Beach.jpg": f.located("beach"), "Beach_orig.jpg": f.untouched("beach")])
    #expect(f.record("beach")?.location == .embeddedWithOriginal)
  }

  // MARK: - Copies between Timeline and albums

  /// The location may have been removed in Photos, or the setting turned off, since.
  @Test(arguments: [false, true], [false, true])
  func fileWithAnAddedLocationIsNeverCopied(
    embedLocation: Bool, savedWithOriginal: Bool
  ) async throws {
    let f = await Fixture(includeOriginals: savedWithOriginal)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    f.manager.includeOriginals = false
    f.manager.embedLocation = embedLocation
    await f.runAlbum()
    let placement = try #require(f.h.collectionStore.placements.values.first)
    #expect(f.h.fileSystem.copyCalls.isEmpty)
    #expect(
      try f.files(placement.relativePath)
        == ["Beach.jpg": embedLocation ? f.located("beach") : f.untouched("beach")])
    let record = f.h.collectionStore.exportInfo(assetId: "beach", placement: placement)
    #expect(record?.variants[.original]?.location == (embedLocation ? .embedded : nil))
  }

  @Test(arguments: [false, true])
  func albumFileWithAnAddedLocationIsNotCopiedToTheTimeline(savedWithOriginal: Bool) async throws {
    let f = await Fixture(includeOriginals: savedWithOriginal)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.runAlbum()
    f.manager.includeOriginals = false
    f.manager.embedLocation = false
    await f.run()
    #expect(f.h.fileSystem.copyCalls.isEmpty)
    #expect(try f.files() == ["Beach.jpg": f.untouched("beach")])
  }

  @Test func untouchedFileIsCopiedAndThenGetsTheLocation() async throws {
    let f = await Fixture(embedLocation: false)
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    f.manager.embedLocation = true
    f.manager.includeOriginals = true
    await f.runAlbum()
    let placement = try #require(f.h.collectionStore.placements.values.first)
    #expect(f.h.writer.writeCalls.count == 1)
    #expect(
      try f.files(placement.relativePath)
        == ["Beach.jpg": f.located("beach"), "Beach_orig.jpg": f.untouched("beach")])
    #expect(try f.files() == ["Beach.jpg": f.untouched("beach")])
  }

  /// Import can't tell that a file has an added location, but its size gives it away.
  @Test(arguments: [false, true])
  func importedFileOfAnotherSizeIsNotCopied(edited: Bool) async throws {
    let f = await Fixture(embedLocation: false)
    defer { f.close() }
    let type: PHAssetResourceType = edited ? .fullSizePhoto : .photo
    f.add("beach", "Beach.jpg", edited: edited, size: 200)
    try f.plant("Beach.jpg", f.located("beach", type))
    f.h.store.markVariantExported(
      assetId: "beach", variant: edited ? .edited : .original, year: 2025, month: 3,
      relPath: Self.folder, filename: "Beach.jpg", exportedAt: Date())
    await f.runAlbum()
    let placement = try #require(f.h.collectionStore.placements.values.first)
    #expect(f.h.fileSystem.copyCalls.isEmpty)
    #expect(try f.files(placement.relativePath) == ["Beach.jpg": f.untouched("beach", type)])
  }

  /// Photos doesn't always report a size. An `_orig` must still be Photos' own file.
  @Test func importedFileIsNotCopiedToAnOriginalWhenPhotosGivesNoSize() async throws {
    let f = await Fixture(embedLocation: false, includeOriginals: true)
    defer { f.close() }
    f.add("beach", "Beach.jpg", edited: true)
    try f.plant("Beach.jpg", f.located("beach"))
    f.h.store.markVariantExported(
      assetId: "beach", variant: .original, year: 2025, month: 3, relPath: Self.folder,
      filename: "Beach.jpg", exportedAt: Date())
    await f.runAlbum()
    let placement = try #require(f.h.collectionStore.placements.values.first)
    #expect(try f.files(placement.relativePath)["Beach_orig.jpg"] == f.untouched("beach"))
  }

  // MARK: - Saved history

  @Test func historyKeepsTheResultAfterRestart() async throws {
    let f = await Fixture()
    defer { f.close() }
    f.add("beach", "Beach.jpg")
    await f.run()
    await f.runAlbum()
    let placement = try #require(f.h.collectionStore.placements.values.first)
    f.h.store.drainSynchronously()
    f.h.collectionStore.drainSynchronously()
    let timeline = ExportRecordStore(baseDirectoryURL: f.h.storeRoot)
    await timeline.configureAndWait(for: "test")
    let collections = CollectionExportRecordStore(baseDirectoryURL: f.h.storeRoot)
    await collections.configureAndWait(for: "test")
    #expect(timeline.exportInfo(assetId: "beach")?.variants[.original]?.location == .embedded)
    #expect(
      collections.exportInfo(assetId: "beach", placement: placement)?.variants[.original]?.location
        == .embedded)
  }

  @Test func recordsFromOtherVersionsStillLoad() throws {
    let decoder = JSONDecoder()
    let old = #"{"filename":"Beach.jpg","status":"done","reason":null}"#
    #expect(
      try decoder.decode(ExportVariantRecord.self, from: Data(old.utf8)).location == nil)
    let newer = #"{"filename":"Beach.jpg","status":"done","reason":null,"location":"future"}"#
    #expect(
      try decoder.decode(ExportVariantRecord.self, from: Data(newer.utf8)).location == nil)
    let plain = ExportVariantRecord(
      filename: "Beach.jpg", status: .done, exportDate: nil, lastError: nil)
    let json = try #require(String(bytes: try JSONEncoder().encode(plain), encoding: .utf8))
    #expect(!json.contains("location"))
  }

  @Test func settingsSavedByOlderVersionsStillLoad() throws {
    let current = ExportSettingsSnapshot(selection: .editedWithOriginals, embedLocation: true)
    let data = try JSONEncoder().encode(current)
    #expect(try JSONDecoder().decode(ExportSettingsSnapshot.self, from: data) == current)
    var object = try #require(
      try JSONSerialization.jsonObject(with: data) as? [String: Any])
    object["embedLocation"] = nil
    let old = try JSONDecoder().decode(
      ExportSettingsSnapshot.self, from: JSONSerialization.data(withJSONObject: object))
    #expect(old == ExportSettingsSnapshot(selection: .editedWithOriginals))
  }

  @Test func settingIsOffByDefaultAndSurvivesRestart() async {
    let defaults = TestScratch.defaults("LocationSetting")
    let first = await ExportManagerHarness(label: "LocationSetting", userDefaults: defaults)
    defer { first.dest.cleanup() }
    #expect(!first.manager.embedLocation)
    first.manager.embedLocation = true
    let second = await ExportManagerHarness(label: "LocationSetting", userDefaults: defaults)
    defer { second.dest.cleanup() }
    #expect(second.manager.embedLocation)
    #expect(ExportSettingsSnapshot(manager: second.manager).embedLocation)
  }
}
