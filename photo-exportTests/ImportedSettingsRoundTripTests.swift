import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Exports with one setting on, then imports the folder on a fresh setup, where every setting is
/// off. The import finds the setting, and once it is applied new photos export in the backup's
/// format again.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct ImportedSettingsRoundTripTests {
  typealias Fixture = CollectionBackupFixture
  typealias Setting = DetectedExportSetting.Setting

  private func turnOffAll(_ manager: ExportManager) {
    manager.includeOriginals = false
    manager.convertHEICToJPEG = false
    manager.livePhotosPairedExport = false
    manager.videoLayout = .flat
  }

  private func isOn(_ setting: Setting, _ manager: ExportManager) -> Bool {
    switch setting {
    case .originals: manager.includeOriginals
    case .convertHEIC: manager.convertHEICToJPEG
    case .livePhotoVideos: manager.livePhotosPairedExport
    case .separateVideos: manager.videoLayout == .subfolder
    }
  }

  /// Adds a photo or video whose files depend on `setting`.
  private func add(_ index: Int, for setting: Setting, to h: CollectionImportHarness) {
    let stem = "IMG_000\(index)"
    let asset: AssetDescriptor
    switch setting {
    case .originals:
      asset = h.addAsset(
        stem, "\(stem).HEIC", date: Fixture.date(index), hasAdjustments: true,
        originalUTI: "public.heic",
        extraResources: [
          TestAssetFactory.makeResource(
            type: .fullSizePhoto, originalFilename: "FullSizeRender.JPG")
        ])
    case .convertHEIC:
      asset = h.addAsset(
        stem, "\(stem).HEIC", date: Fixture.date(index), originalUTI: "public.heic")
    case .livePhotoVideos:
      asset = h.addAsset(
        stem, "\(stem).HEIC", date: Fixture.date(index), originalUTI: "public.heic",
        isLivePhoto: true,
        extraResources: [
          TestAssetFactory.makeResource(type: .pairedVideo, originalFilename: "\(stem).MOV")
        ])
    case .separateVideos:
      asset = h.addAsset(stem, "\(stem).MOV", date: Fixture.date(index), mediaType: .video)
    }
    h.library.assetsByYearMonth["2023-11", default: []].append(asset)
  }

  private func export(_ h: CollectionImportHarness) async {
    h.manager.startExportMonth(year: 2023, month: 11)
    await h.manager.waitForQueueDrained()
  }

  private func paths(_ h: CollectionImportHarness) throws -> Set<String> {
    Set(try Fixture.listing(of: h.root).keys)
  }

  /// The files a new sixth photo adds with `setting` on.
  private func expectedNewFiles(_ setting: Setting) -> Set<String> {
    switch setting {
    case .originals: ["/2023/11/IMG_0006.JPG", "/2023/11/IMG_0006_orig.HEIC"]
    case .convertHEIC: ["/2023/11/IMG_0006.JPG"]
    case .livePhotoVideos: ["/2023/11/IMG_0006.HEIC", "/2023/11/IMG_0006.MOV"]
    case .separateVideos: ["/2023/11/videos/IMG_0006.MOV"]
    }
  }

  @Test(arguments: Setting.allCases, [true, false])
  func suggestedSettingContinuesTheBackup(_ setting: Setting, _ applies: Bool) async throws {
    let h = await CollectionImportHarness("ImportedSettings", videoLayout: .flat)
    try await withCleanup {
      for index in 1...5 { add(index, for: setting, to: h) }
      switch setting {
      case .originals: h.manager.includeOriginals = true
      case .convertHEIC: h.manager.convertHEICToJPEG = true
      case .livePhotoVideos: h.manager.livePhotosPairedExport = true
      case .separateVideos: h.manager.videoLayout = .subfolder
      }
      await export(h)
      let backup = try paths(h)

      await h.wipeHistory()
      turnOffAll(h.manager)
      await h.importBackup()
      #expect(h.manager.importError == nil)
      #expect(
        h.manager.suggestedImportSettings == [
          DetectedExportSetting(setting: setting, result: .on, onCount: 5, total: 5)
        ])
      // The import itself changes nothing.
      #expect(Setting.allCases.allSatisfy { !isOn($0, h.manager) })

      if applies {
        h.manager.useSuggestedImportSettings()
        #expect(Setting.allCases.filter { isOn($0, h.manager) } == [setting])
        #expect(h.manager.suggestedImportSettings.isEmpty)
      }
      add(6, for: setting, to: h)
      await export(h)
      let new = try paths(h).subtracting(backup)
      if applies {
        #expect(new == expectedNewFiles(setting))
      } else {
        // Control: without it the new photo, or for HEICs the whole month, differs.
        #expect(!new.isEmpty && new != expectedNewFiles(setting))
      }
    } cleanup: {
      await h.cleanup()
    }
  }

  @Test func backupMadeWithDefaultsSuggestsNothing() async throws {
    let h = await CollectionImportHarness("ImportedDefaults", videoLayout: .flat)
    try await withCleanup {
      for (offset, setting) in Setting.allCases.enumerated() {
        add(offset + 1, for: setting, to: h)
      }
      await export(h)
      await h.wipeHistory()
      await h.importBackup()
      #expect(h.manager.importResult?.matchedCount == 4)
      #expect(h.manager.importResult?.detectedSettings == [])
      #expect(h.manager.suggestedImportSettings.isEmpty)
    } cleanup: {
      await h.cleanup()
    }
  }
}
