import Combine
import Foundation
import Testing

@testable import Photo_Export

/// While a sheet offers the settings an imported backup was made with, Auto Export waits, so it
/// can't add files in another format before the user decides.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct ImportSettingsHoldTests {
  typealias Fixture = CollectionBackupFixture

  /// A library of one HEIC photo whose backup is a converted JPEG.
  private func makeHarness() async throws -> CollectionImportHarness {
    let h = await CollectionImportHarness("ImportSettingsHold", videoLayout: .flat)
    let asset = h.addAsset(
      "a", "IMG_0001.HEIC", date: Fixture.date(1), originalUTI: "public.heic")
    h.library.assetsByYearMonth["2023-11"] = [asset]
    try Fixture.plant(at: h.root, "2023/11/", "IMG_0001.JPG", date: Fixture.date(1))
    return h
  }

  enum End: CaseIterable, Sendable { case apply, close }

  /// Export Now has no delay, so a gap between the end of the import and the hold would let it
  /// start with the wrong settings.
  @Test(arguments: End.allCases)
  func exportNowDuringTheImportWaitsForTheDecision(_ end: End) async throws {
    let h = try await makeHarness()
    let builder = FakeAutoSyncEnvironmentBuilder()
    let autoSync = AutoSyncManager()
    let runner = builder.exportRunner
    let photosRead = AsyncCheckpoint()
    try await withCleanup {
      builder.userDefaults.set(true, forKey: AutoSyncManager.enabledDefaultsKey)
      builder.scopes.subject.send(AutoExportScopeSelection(timeline: true))
      builder.destination.subject.send(
        DestinationSnapshot(stableId: "test", fingerprint: nil, isAvailable: true, safety: .safe))
      autoSync.attach(
        to: AutoSyncEnvironment(
          exportRunner: runner, destination: builder.destination, scopes: builder.scopes,
          photos: builder.photos, importing: h.manager, dirtyStateStore: builder.dirtyStore,
          retryStateStore: builder.retryStore, runSummaryStore: builder.runSummaryStore,
          clock: builder.clock, photosAuthorization: builder.photosAuthorization,
          userDefaults: builder.userDefaults))

      let sheet = UUID()
      h.manager.importResultSheetAppeared(sheet)
      h.library.fetchAssetsCheckpointByYear[2023] = photosRead
      h.manager.startImport()
      try #require(await photosRead.waitForEnter(count: 1))
      autoSync.runNow()
      await photosRead.releaseAll()
      await h.manager.waitForImportCompletion()

      try #require(h.manager.suggestedImportSettings.map(\.setting) == [.convertHEIC])
      #expect(autoSync.state == .waiting(.importActive))
      builder.clock.advance(by: 600)
      #expect(builder.clock.pendingCount == 0)
      #expect(runner.receivedContexts.isEmpty)

      switch end {
      case .apply: h.manager.useSuggestedImportSettings()
      case .close: h.manager.importResultSheetDisappeared(sheet)
      }
      #expect(h.manager.convertHEICToJPEG == (end == .apply))
      builder.clock.advance(by: 1)
      #expect(await eventually("the owed run") { runner.receivedContexts.count == 1 })
      #expect(runner.receivedContexts.first?.reason == .userExportNow)
    } cleanup: {
      await photosRead.releaseAll()
      autoSync.setEnabled(false)
      await h.cleanup()
    }
  }

  private func holds(_ h: CollectionImportHarness, during body: () async throws -> Void)
    async rethrows -> [Bool]
  {
    var holds: [Bool] = []
    let subscription = h.manager.isImportingPublisher.sink { holds.append($0) }
    defer { subscription.cancel() }
    try await body()
    return holds
  }

  /// A hold nobody can end would stop Auto Export until the app restarts.
  @Test func importWithoutASheetHoldsNothingAfterwards() async throws {
    let h = try await makeHarness()
    await withCleanup {
      let held = await holds(h) { await h.importBackup() }
      #expect(!h.manager.suggestedImportSettings.isEmpty)
      #expect(held == [false, true, false])
    } cleanup: {
      await h.cleanup()
    }
  }

  @Test func resultWithoutASuggestionHoldsNothing() async throws {
    let h = try await makeHarness()
    await withCleanup {
      h.manager.convertHEICToJPEG = true
      h.manager.importResultSheetAppeared(UUID())
      let held = await holds(h) { await h.importBackup() }
      #expect(h.manager.importResult?.matchedCount == 1)
      #expect(held == [false, true, false])
    } cleanup: {
      await h.cleanup()
    }
  }

  @Test func holdLastsUntilTheLastSheetCloses() async throws {
    let h = try await makeHarness()
    await withCleanup {
      let first = UUID()
      let second = UUID()
      let held = await holds(h) {
        h.manager.importResultSheetAppeared(first)
        h.manager.importResultSheetAppeared(second)
        await h.importBackup()
        h.manager.importResultSheetDisappeared(first)
      }
      #expect(held == [false, true])
      let released = await holds(h) { h.manager.importResultSheetDisappeared(second) }
      #expect(released == [true, false])
    } cleanup: {
      await h.cleanup()
    }
  }

  /// Settings → Advanced stays usable beside the sheet.
  @Test func holdFollowsSettingsChangedElsewhere() async throws {
    let h = try await makeHarness()
    await withCleanup {
      h.manager.importResultSheetAppeared(UUID())
      await h.importBackup()
      let held = await holds(h) {
        h.manager.convertHEICToJPEG = true
        h.manager.convertHEICToJPEG = false
      }
      #expect(held == [true, false, true])
    } cleanup: {
      await h.cleanup()
    }
  }

  /// Auto Export must not resume with only some of the settings changed.
  @Test func applyingSeveralSettingsEndsTheHoldLast() async throws {
    let h = try await makeHarness()
    await withCleanup {
      h.manager.importResultSheetAppeared(UUID())
      h.manager.importResult = ImportReport(
        matchedCount: 4, ambiguousCount: 0, unmatchedCount: 0, totalScanned: 4,
        detectedSettings: DetectedExportSetting.Setting.allCases.map {
          DetectedExportSetting(setting: $0, result: .on, onCount: 1, total: 1)
        })
      var whenReleased: [[Bool]] = []
      let subscription = h.manager.isImportingPublisher.dropFirst().sink { _ in
        whenReleased.append([
          h.manager.includeOriginals, h.manager.convertHEICToJPEG,
          h.manager.livePhotosPairedExport, h.manager.videoLayout == .subfolder,
        ])
      }
      h.manager.useSuggestedImportSettings()
      #expect(whenReleased == [[true, true, true, true]])
      subscription.cancel()
    } cleanup: {
      await h.cleanup()
    }
  }

  /// Importing again from the result starts without a gap, and cancelling leaves no hold.
  @Test func anotherImportTakesOverTheHold() async throws {
    let h = try await makeHarness()
    await withCleanup {
      h.manager.importResultSheetAppeared(UUID())
      await h.importBackup()
      let held = await holds(h) {
        h.manager.startImport()
        let task = h.manager.importTask
        h.manager.cancelImport()
        if let task { _ = await finished(task) }
      }
      #expect(held == [true, false])
      #expect(h.manager.importResult == nil)
    } cleanup: {
      await h.cleanup()
    }
  }
}
