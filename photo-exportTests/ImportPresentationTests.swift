import AppKit
import Combine
import SwiftUI
import Testing

@testable import Photo_Export

struct ImportPresentationTests {
  enum RecoveryCase: CaseIterable { case album, skipped, noMatch }

  @MainActor
  @Test(.timeLimit(.minutes(2)), arguments: RecoveryCase.allCases)
  func recoveryShowsTheActualResult(scenario: RecoveryCase) async throws {
    let skipAlbums = scenario == .skipped
    let h = await CollectionImportHarness("AlbumRecovery")
    let folder = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("AlbumRecovery"))
    folder.configureForScreenshotMode()
    let window = HostedViewHarness.makeWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 400), styleMask: [.borderless])
    let gate = AsyncCheckpoint()
    try await withCleanup {
      typealias Fixture = CollectionBackupFixture
      let date = Fixture.date(1)
      let asset = h.addAsset("a", "PHOTO.JPG", date: date)
      h.library.collectionTree = [Fixture.album("trip", "Trip")]
      h.library.assetsByAlbumLocalId["trip"] = scenario == .noMatch ? [] : [asset]
      if skipAlbums {
        await h.collections.configureAndWait(for: nil)
        let year = Calendar.current.component(.year, from: date)
        let month = Calendar.current.component(.month, from: date)
        h.library.fetchAssetsCheckpointByYear[year] = gate
        h.library.assetsByYearMonth["\(year)-\(month)"] = [asset]
        try Fixture.plant(
          at: h.root, String(format: "%04d/%02d/", year, month), "PHOTO.JPG", date: date)
      } else {
        h.library.fetchAssetsCheckpointByAlbumId["trip"] = gate
      }
      try Fixture.plant(at: h.root, "Collections/Albums/Trip/", "PHOTO.JPG", date: date)
      try Fixture.plant(at: h.root, "Collections/Albums/Old/", "OLD.JPG", date: Fixture.date(2))

      var completions = 0
      window.contentView = NSHostingView(
        rootView: DestinationRecordRecoveryView(
          mode: .orphanedProgress, onRebuildComplete: { completions += 1 }, onUseAsIs: nil
        ).environment(h.manager).environmentObject(folder).environment(\.accessibilityEnabled, true)
      )
      window.orderFront(nil)
      let rebuild = "Rebuild Records from Destination"
      try #require(
        await observe(in: window) { NativeViewAccess.button(rebuild, in: window) != nil })
      let button = try #require(NativeViewAccess.button(rebuild, in: window))
      _ = button.accessibilityPerformPress?()
      try #require(await gate.waitForEnter(count: 1))
      try #require(
        await observe(in: window) { NativeViewAccess.button(rebuild, in: window) == nil })
      await gate.releaseAll()
      try #require(await observe(in: window) { NativeViewAccess.button("Done", in: window) != nil })
      #expect(completions == 1)
      #expect(h.manager.importResult?.collectionMatchedCount == (scenario == .album ? 1 : 0))
      let text = NativeViewAccess.texts(in: window).joined(separator: " ")
      #expect(!text.contains("no export records"))
      if scenario == .noMatch {
        #expect(text.contains("0 files matched"))
        #expect(!text.contains("Progress restored"))
      } else {
        #expect(text.contains("1 file matched"))
      }
      if skipAlbums {
        #expect(text.contains(ImportPresentation.collectionsSkippedGuidance))
      } else {
        #expect(text.contains("Old") && text.contains("left as they are"))
      }
    } cleanup: {
      await gate.releaseAll()
      window.orderOut(nil)
      window.contentView = nil
      window.close()
      await h.cleanup()
    }
  }

  @Test func retryRequiresTimelineAndDestinationButAllowsUnreadyCollectionWithoutRecovery() {
    func canRetry(
      destination: Bool = true, timeline: RecordStoreState = .ready,
      collections: RecordStoreState = .ready, importing: Bool = false, active: Bool = false
    ) -> Bool {
      ImportPresentation.canRetry(
        destinationCanImport: destination, timeline: timeline, collections: collections,
        importing: importing, activeExport: active)
    }
    #expect(canRetry())
    #expect(canRetry(collections: .loading))
    #expect(canRetry(collections: .unconfigured))
    #expect(!canRetry(destination: false))
    #expect(!canRetry(timeline: .loading))
    #expect(!canRetry(timeline: .unconfigured))
    #expect(!canRetry(collections: .failed))
    #expect(!canRetry(collections: .persistenceFailed))
    #expect(!canRetry(importing: true))
    #expect(!canRetry(active: true))
  }

  @Test func matchedFilesCountEachPlacementAndExcludeUnmatchedFiles() {
    func matches(timeline: Int, albums: Int, skipped: Bool = false) -> Int {
      let report = ImportReport(
        matchedCount: timeline, ambiguousCount: 1, unmatchedCount: 2, totalScanned: timeline + 3,
        collectionFilesScanned: albums + 1, collectionMatchedCount: albums,
        collectionsSkipped: skipped)
      return ImportPresentation.matchedFiles(report)
    }
    #expect(matches(timeline: 0, albums: 0) == 0)
    #expect(matches(timeline: 3, albums: 0) == 3)
    #expect(matches(timeline: 0, albums: 2) == 2)
    #expect(matches(timeline: 3, albums: 2) == 5)
    #expect(matches(timeline: 3, albums: 0, skipped: true) == 3)
  }

  @Test func reportRowsKeepTimelineCollectionsAmbiguitiesAndPruningDistinct() {
    let report = ImportReport(
      matchedCount: 1, ambiguousCount: 2, unmatchedCount: 3, totalScanned: 6,
      prunedVariants: 5, prunedRecords: 4, collectionFilesScanned: 7, collectionMatchedCount: 6,
      unrecognizedCollectionFolders: ["Collections/Albums/Trips/Old/", "Collections/Favorites/"])
    let rows = ImportPresentation.rows(report)
    #expect(
      rows.map(\.label) == [
        "Timeline files scanned", "Matched to Photos library", "Ambiguous (skipped)",
        "No matching asset found", "Album and Favorites files scanned",
        "Album and Favorites files matched", "Album folders not linked to an album",
        "Records pruned (file missing)",
      ])
    #expect(rows.map(\.value) == ["6", "1", "2", "3", "7", "6", "2", "4 records, 5 variants"])
    #expect(
      rows[6].caption
        == "“Trips/Old”, “Favorites”. These are usually albums renamed, moved or deleted in Photos since they were exported. Their files are left as they are."
    )
    let empty = ImportReport(matchedCount: 0, ambiguousCount: 0, unmatchedCount: 0, totalScanned: 0)
    #expect(
      ImportPresentation.rows(empty).map(\.label) == [
        "Timeline files scanned", "Matched to Photos library",
      ])
    let prune = ImportReport(
      matchedCount: 0, ambiguousCount: 0, unmatchedCount: 0, totalScanned: 0, prunedVariants: 2,
      prunedRecords: 2)
    #expect(ImportPresentation.rows(prune).last?.value == "2")
  }

  @Test func settingEvidenceReadsNaturally() {
    func text(_ setting: DetectedExportSetting.Setting, _ on: Int, _ total: Int) -> String {
      ImportPresentation.evidence(
        for: DetectedExportSetting(
          setting: setting, result: on == total ? .on : .mixed, onCount: on, total: total))
    }
    #expect(text(.originals, 12, 12) == "12 of 12 edited or converted items have their original")
    #expect(text(.convertHEIC, 214, 214) == "214 of 214 HEIC photos were saved as JPEG")
    #expect(text(.livePhotoVideos, 1, 1) == "1 of 1 Live Photo has its video")
    #expect(
      text(.separateVideos, 40, 95)
        == "40 of 95 videos are in a “videos” folder. This setting stays off.")
    #expect(
      text(.convertHEIC, 1, 3) == "1 of 3 HEIC photos was saved as JPEG. This setting stays off.")
  }

  /// The recovery sheet rebuilds through the same import, so it must offer the settings too.
  @MainActor
  @Test(.timeLimit(.minutes(2)))
  func recoveryOffersTheBackupsSettings() async throws {
    let h = await CollectionImportHarness("SettingsRecovery", videoLayout: .flat)
    let folder = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("SettingsRecovery"))
    folder.configureForScreenshotMode()
    let window = HostedViewHarness.makeWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 480, height: 400), styleMask: [.borderless])
    let gate = AsyncCheckpoint()
    var waits = false
    let subscription = h.manager.isImportingPublisher.sink { waits = $0 }
    try await withCleanup {
      typealias Fixture = CollectionBackupFixture
      // One photo or video per setting, so the sheet has its longest content.
      h.library.assetsByYearMonth["2023-11"] = [
        h.addAsset("heic", "HEIC.HEIC", date: Fixture.date(1), originalUTI: "public.heic"),
        h.addAsset(
          "edit", "EDIT.JPG", date: Fixture.date(2), hasAdjustments: true,
          extraResources: [
            TestAssetFactory.makeResource(
              type: .fullSizePhoto, originalFilename: "FullSizeRender.JPG")
          ]),
        h.addAsset(
          "live", "LIVE.JPG", date: Fixture.date(3), isLivePhoto: true,
          extraResources: [
            TestAssetFactory.makeResource(type: .pairedVideo, originalFilename: "LIVE.MOV")
          ]),
        h.addAsset("movie", "MOVIE.MOV", date: Fixture.date(4), mediaType: .video),
      ]
      for (path, name, index) in [
        ("2023/11/", "HEIC.JPG", 1), ("2023/11/", "HEIC_orig.HEIC", 1), ("2023/11/", "EDIT.JPG", 2),
        ("2023/11/", "EDIT_orig.JPG", 2),
        ("2023/11/", "LIVE.JPG", 3), ("2023/11/", "LIVE.MOV", 3),
        ("2023/11/videos/", "MOVIE.MOV", 4),
      ] {
        try Fixture.plant(at: h.root, path, name, date: Fixture.date(index))
      }
      h.library.fetchAssetsCheckpointByYear[2023] = gate
      window.contentView = NSHostingView(
        rootView: DestinationRecordRecoveryView(
          mode: .orphanedProgress, onRebuildComplete: {}, onUseAsIs: nil
        ).environment(h.manager).environmentObject(folder).environment(\.accessibilityEnabled, true)
      )
      window.orderFront(nil)
      @MainActor func press(_ title: String) async throws {
        try #require(
          await observe(in: window) {
            NativeViewAccess.button(title, in: window)?.isAccessibilityEnabled?() == true
          })
        _ = NativeViewAccess.button(title, in: window)?.accessibilityPerformPress?()
      }
      let rebuild = "Rebuild Records from Destination"
      try await press(rebuild)
      try #require(await gate.waitForEnter(count: 1))
      try #require(
        await observe(in: window) { NativeViewAccess.button(rebuild, in: window) == nil })
      await gate.releaseAll()
      try #require(
        await observe(in: window) {
          NativeViewAccess.button("Use These Settings", in: window) != nil
        })
      #expect(waits && !h.manager.isImporting)
      #expect(
        h.manager.suggestedImportSettings.filter { $0.result == .on }.map(\.setting)
          == DetectedExportSetting.Setting.allCases)
      // Nothing is cut off, from the title to the last button.
      try #require(
        await observe(in: window) {
          ["Use These Settings", "Done"].allSatisfy { title in
            guard let frame = NativeViewAccess.button(title, in: window)?.accessibilityFrame?()
            else { return false }
            return window.frame.contains(frame)
          } && window.frame.height >= (window.contentView?.fittingSize.height ?? .infinity)
        })
      try await press("Use These Settings")
      #expect(h.manager.includeOriginals && h.manager.convertHEICToJPEG)
      #expect(h.manager.livePhotosPairedExport && h.manager.videoLayout == .subfolder)
      #expect(!waits)
      try #require(
        await observe(in: window) {
          NativeViewAccess.containsText(
            "Export settings updated. You can change them in Settings → Advanced.", in: window)
        })
      #expect(NativeViewAccess.button("Use These Settings", in: window) == nil)
    } cleanup: {
      await gate.releaseAll()
      subscription.cancel()
      window.orderOut(nil)
      window.contentView = nil
      window.close()
      await h.cleanup()
    }
  }

  @Test func unlinkedFoldersLimitNamesButPreserveRelativePaths() {
    #expect(
      ImportPresentation.unlinkedFoldersCaption([
        "Collections/Albums/Trips/Paris/", "Collections/Favorites/", "Collections/Albums/Old/",
        "Collections/Albums/Omitted/",
      ])
        == "“Trips/Paris”, “Favorites”, “Old” and 1 more. These are usually albums renamed, moved or deleted in Photos since they were exported. Their files are left as they are."
    )
  }
}
