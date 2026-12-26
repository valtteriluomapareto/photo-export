import AppKit
import Combine
import SwiftUI
import Testing

@testable import Photo_Export

#if DEBUG
  @MainActor
  @Suite(.serialized)
  struct ImportFailurePresentationTests {
    enum History: CaseIterable { case timeline, collection }

    private final class Presenter: ObservableObject {
      @Published var isShown = true
    }

    private struct SheetHost: View {
      @ObservedObject var presenter: Presenter
      let manager: ExportManager
      @State private var presented = true
      var body: some View {
        Group {
          if presenter.isShown {
            Color.clear.sheet(isPresented: $presented) { ImportView() }
              .holdsAutoExportForImportedSettings(manager, while: presented)
          } else {
            Color.clear
          }
        }
        .frame(width: 300, height: 200)
      }
    }

    private final class FailingLogIO: JSONLRecordLogIO, @unchecked Sendable {
      private let lock = NSLock()
      private var armed = false
      private let production = ProductionJSONLRecordLogIO()
      func arm(_ value: Bool) { lock.withLock { armed = value } }
      func readIfPresent(at url: URL) throws -> Data? { try production.readIfPresent(at: url) }
      func openForAppending(at url: URL) throws -> FileHandle {
        try production.openForAppending(at: url)
      }
      func write(_ data: Data, to handle: FileHandle) throws {
        if lock.withLock({ armed }) { throw CocoaError(.fileWriteOutOfSpace) }
        try production.write(data, to: handle)
      }
      func synchronize(_ handle: FileHandle) throws { try production.synchronize(handle) }
    }

    @MainActor
    private final class Fixture {
      let photos = FakePhotoLibraryService()
      let destination = FakeExportDestination()
      let io = FailingLogIO()
      let checker = GatedReconciliationFileChecker()
      let timeline: ExportRecordStore
      let collections: CollectionExportRecordStore
      let manager: ExportManager
      let destinationManager: ExportDestinationManager
      let presenter = Presenter()
      let root = TestScratch.directory("ImportFailurePresentation")
      let defaultsName = TestScratch.suiteName("ImportFailure")
      let defaults: UserDefaults
      let favorites = ExportPlacement.favorites()
      var window: NSWindow?
      var hosted: NSView?
      static let hostHeight: CGFloat = 600

      init(fault: History? = nil) async {
        defaults = TestScratch.defaults(suiteName: defaultsName)
        timeline = ExportRecordStore(
          baseDirectoryURL: root, reconciliationFileChecker: checker,
          recordLogIO: fault == .timeline ? io : ProductionJSONLRecordLogIO())
        collections = CollectionExportRecordStore(
          baseDirectoryURL: root, reconciliationFileChecker: checker,
          recordLogIO: fault == .collection ? io : ProductionJSONLRecordLogIO())
        await timeline.configureAndWait(for: "A")
        await collections.configureAndWait(for: "A")
        manager = ExportManager(
          photoLibraryService: photos, exportDestination: destination,
          exportRecordStore: timeline, collectionExportRecordStore: collections,
          assetResourceWriter: FakeAssetResourceWriter(), fileSystem: FakeFileSystem(),
          userDefaults: defaults)
        destinationManager = ExportDestinationManager(skipRestore: true, userDefaults: defaults)
        destinationManager.configureForScreenshotMode()
      }

      func seedHistory() async throws {
        timeline.markExported(
          assetId: "history", year: 2026, month: 9, relPath: "2026/09/",
          filename: "HISTORY.JPG", exportedAt: Date(timeIntervalSince1970: 100))
        collections.upsertPlacement(favorites)
        collections.markVariantExported(
          assetId: "history", placement: favorites, variant: .original,
          filename: "HISTORY.JPG", exportedAt: Date(timeIntervalSince1970: 100))
        try await timeline.flush()
        try await collections.flush()
      }

      func plantMatch() throws {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15))!
        let asset = TestAssetFactory.makeAsset(id: "matched", creationDate: date)
        photos.assetsByYearMonth["2026-9"] = [asset]
        photos.resourcesByAssetId[asset.id] = [
          TestAssetFactory.makeResource(originalFilename: "FILE.JPG")
        ]
        let folder = try destination.urlForMonth(year: 2026, month: 9, createIfNeeded: true)
        let file = folder.appendingPathComponent("FILE.JPG")
        try Data("photo".utf8).write(to: file)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: file.path)
      }

      func show(asSheet: Bool = false) {
        if asSheet {
          show(SheetHost(presenter: presenter, manager: manager), style: [.titled])
        } else {
          show(ImportView(), style: [.borderless])
        }
      }

      private func show<Content: View>(_ content: Content, style: NSWindow.StyleMask) {
        let hosted = NSHostingView(
          rootView:
            content
            .environment(manager).environment(timeline).environment(collections)
            .environment(\.accessibilityEnabled, true)
            .environmentObject(destinationManager))
        let hostWindow = NSWindow(
          contentRect: NSRect(x: -10000, y: -10000, width: 460, height: Self.hostHeight),
          styleMask: style, backing: .buffered, defer: false)
        hostWindow.isReleasedWhenClosed = false
        hostWindow.contentView = hosted
        window = hostWindow
        self.hosted = hosted
        hostWindow.orderFront(nil)
      }

      func close() {
        manager.cancelImport()
        window?.orderOut(nil)
        if let sheet = window?.attachedSheet {
          window?.endSheet(sheet)
          sheet.close()
        }
        window?.contentView = nil
        window?.close()
        window = nil
        hosted = nil
        io.arm(false)
        timeline.drainSynchronously()
        collections.drainSynchronously()
        destination.cleanup()
        defaults.removePersistentDomain(forName: defaultsName)
        try? FileManager.default.removeItem(at: root)
      }
    }

    private func reached(_ gate: AsyncCheckpoint) async -> Bool {
      await gate.waitForEnter(count: 1)
    }
    private func shows(_ title: String, in f: Fixture) async -> Bool {
      let shown = await observe { contains(title, in: f) }
      #expect(shown)
      return shown
    }

    private func contains(_ text: String, in f: Fixture) -> Bool {
      guard let window = f.window else { return false }
      return NativeViewAccess.containsText(text, in: window)
    }

    private func button(_ title: String, in f: Fixture) -> AnyObject? {
      f.window.flatMap { NativeViewAccess.button(title, in: $0) }
    }

    private func press(_ title: String, in window: NSWindow) throws {
      let button = try #require(NativeViewAccess.button(title, in: window))
      let press: (() -> Bool)? = button.accessibilityPerformPress
      let action = try #require(press)
      _ = action()
    }

    @Test(.timeLimit(.minutes(2)))
    func nativeCloseDismissesTheActualImportSheet() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.show(asSheet: true)
      let parent = try #require(f.window)
      try #require(await observe(in: parent) { parent.attachedSheet != nil })
      let sheet = try #require(parent.attachedSheet)
      try #require(await observe(in: sheet) { NativeViewAccess.button("Close", in: sheet) != nil })
      try press("Close", in: sheet)
      try #require(await observe(in: parent) { parent.attachedSheet == nil })
    }

    enum SheetEnd: CaseIterable { case use, close, presenterRemoved }

    /// Every way to finish with the sheet must also let Auto Export continue.
    @Test(.timeLimit(.minutes(2)), arguments: SheetEnd.allCases)
    func sheetOffersSettingsAndHoldsAutoExportUntilItEnds(end: SheetEnd) async throws {
      let f = await Fixture()
      defer { f.close() }
      f.manager.importResult = ImportReport(
        matchedCount: 6, ambiguousCount: 0, unmatchedCount: 0, totalScanned: 6,
        detectedSettings: [
          DetectedExportSetting(setting: .convertHEIC, result: .on, onCount: 5, total: 5),
          DetectedExportSetting(setting: .separateVideos, result: .mixed, onCount: 2, total: 3),
        ])
      f.show(asSheet: true)
      let parent = try #require(f.window)
      try #require(await observe(in: parent) { parent.attachedSheet != nil })
      let sheet = try #require(parent.attachedSheet)
      try #require(
        await observe(in: sheet) {
          NativeViewAccess.button("Use These Settings", in: sheet) != nil
            && f.manager.holdsAutoExport
        })
      for text in [
        "This backup seems to use different settings", "Convert HEIC to JPEG",
        "5 of 5 HEIC photos were saved as JPEG", "Separate videos into a subfolder",
        "2 of 3 videos are in a “videos” folder. This setting stays off.",
      ] {
        #expect(NativeViewAccess.containsText(text, in: sheet), "\(text)")
      }
      let updated = "Export settings updated. You can change them in Settings → Advanced."
      switch end {
      case .use:
        try press("Use These Settings", in: sheet)
        #expect(!f.manager.holdsAutoExport)
        try #require(
          await observe(in: sheet) { NativeViewAccess.containsText(updated, in: sheet) })
        #expect(NativeViewAccess.button("Use These Settings", in: sheet) == nil)
      case .close:
        try press("Close", in: sheet)
      case .presenterRemoved:
        // As when Photos access is lost while the sheet is open.
        f.presenter.isShown = false
      }
      try #require(await observe { !f.manager.holdsAutoExport })
      #expect(f.manager.convertHEICToJPEG == (end == .use))
      #expect(f.manager.videoLayout == .flat)
    }

    @Test(.timeLimit(.minutes(2)))
    func resultRendersCollectionRowsFromTheActualReport() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.manager.importResult = ImportReport(
        matchedCount: 1, ambiguousCount: 0, unmatchedCount: 0, totalScanned: 1,
        collectionFilesScanned: 4, collectionMatchedCount: 3,
        unrecognizedCollectionFolders: ["Collections/Albums/Trips/Old/", "Collections/Favorites/"])
      f.show()
      try #require(await shows("Import Complete", in: f))
      #expect(contains("Album and Favorites files matched", in: f))
      #expect(contains("Album folders not linked to an album", in: f))
      #expect(
        contains(
          "“Trips/Old”, “Favorites”. These are usually albums renamed, moved or deleted in Photos since they were exported. Their files are left as they are.",
          in: f))
    }

    @Test(.timeLimit(.minutes(2)))
    func rootFailureIsTerminalPreservesHistoryAndCanRetry() async throws {
      let f = await Fixture()
      defer { f.close() }
      var started = false
      var terminal: (error: String?, stage: BackupScanner.ImportStage?, report: ImportReport?)?
      let subscription = f.manager.isImportingFlagOnlyPublisher.sink { active in
        if active {
          started = true
        } else if started {
          terminal = (f.manager.importError, f.manager.importStage, f.manager.importResult)
        }
      }
      defer { subscription.cancel() }
      try await f.seedHistory()
      let timelineBefore = f.timeline.exportInfo(assetId: "history")
      let collectionBefore = f.collections.exportInfo(assetId: "history", placement: f.favorites)
      f.destination.selectedFolderURL = f.destination.rootURL.appendingPathComponent("missing")
      f.show()
      f.manager.startImport()
      await f.manager.waitForImportCompletion()
      #expect(
        !f.manager.isImporting && f.manager.importStage == nil && f.manager.importResult == nil)
      #expect(f.manager.importError?.isEmpty == false)
      #expect(terminal?.error == f.manager.importError && terminal?.error != nil)
      #expect(terminal?.stage == nil && terminal?.report == nil)
      #expect(f.timeline.exportInfo(assetId: "history") == timelineBefore)
      #expect(
        f.collections.exportInfo(assetId: "history", placement: f.favorites) == collectionBefore)
      let reopenedTimeline = ExportRecordStore(baseDirectoryURL: f.root)
      let reopenedCollections = CollectionExportRecordStore(baseDirectoryURL: f.root)
      await reopenedTimeline.configureAndWait(for: "A")
      await reopenedCollections.configureAndWait(for: "A")
      #expect(reopenedTimeline.exportInfo(assetId: "history") == timelineBefore)
      #expect(
        reopenedCollections.exportInfo(assetId: "history", placement: f.favorites)
          == collectionBefore)
      reopenedTimeline.drainSynchronously()
      reopenedCollections.drainSynchronously()
      guard await shows("Import Failed", in: f) else { return }
      #expect(button("Cancel", in: f) == nil)
      let importError = try #require(f.manager.importError)
      #expect(contains(importError, in: f))
      #expect(button("Close", in: f) != nil)
      let failure = f.manager.importError
      await f.timeline.configureAndWait(for: nil)
      f.manager.startImport()  // Rejected start must preserve the failure.
      #expect(f.manager.importError == failure)
      let blocked = await observe { button("Retry", in: f)?.isAccessibilityEnabled?() == false }
      try #require(blocked)
      try press("Retry", in: try #require(f.window))
      #expect(!f.manager.isImporting && f.manager.importError == failure)
      await f.timeline.configureAndWait(for: "A")
      f.destinationManager.clearSelection()
      let disconnected = await observe {
        button("Retry", in: f)?.isAccessibilityEnabled?() == false
      }
      try #require(disconnected)
      f.destinationManager.configureForScreenshotMode()
      f.destination.selectedFolderURL = f.destination.rootURL
      let eligible = await observe { button("Retry", in: f)?.isAccessibilityEnabled?() == true }
      try #require(eligible)
      try press("Retry", in: try #require(f.window))
      #expect(f.manager.isImporting)
      #expect(f.manager.importError == nil, "An accepted retry clears failure synchronously")
      await f.manager.waitForImportCompletion()
      #expect(f.manager.importError == nil && f.manager.importResult != nil)
      #expect(terminal?.error == nil && terminal?.stage == .done)
      #expect(terminal?.report == f.manager.importResult)
      _ = await shows("Import Complete", in: f)
      #expect(
        f.destination.openedScopeURLs.map(\.path).sorted()
          == f.destination.closedScopeURLs.map(\.path).sorted())
    }

    /// A failure already showing at the first layout must render whole.
    @Test(.timeLimit(.minutes(2)))
    func failureViewRendersWhenItIsTheFirstLayout() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.destination.selectedFolderURL = f.destination.rootURL.appendingPathComponent("missing")
      f.manager.startImport()
      await f.manager.waitForImportCompletion()
      let importError = try #require(f.manager.importError)
      f.show()
      guard await shows("Import Failed", in: f) else { return }
      let window = try #require(f.window)
      let hosted = try #require(f.hosted)
      // Wait for the display cycle that fits the window to the view, so teardown can't pre-empt
      // the layout pass this test is about.
      let fitted = await observe { window.frame.height < Fixture.hostHeight }
      try #require(fitted)
      #expect(window.contentLayoutRect.height >= hosted.fittingSize.height)
      #expect(contains(importError, in: f))
      #expect(
        contains(
          "Check that your backup drive is connected. Close this sheet to reselect the export folder if access needs renewing, then try again.",
          in: f))
      #expect(button("Cancel", in: f) == nil)
      #expect(button("Close", in: f) != nil)
    }

    @Test(.timeLimit(.minutes(2)))
    func deniedScopeStopsProgressWithoutClosingAnUnopenedScope() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.destination.scopedAccessAvailable = false
      f.show()
      f.manager.startImport()
      await f.manager.waitForImportCompletion()
      #expect(!f.manager.isImporting && f.manager.importStage == nil)
      #expect(f.manager.importError?.isEmpty == false)
      #expect(f.destination.beginScopedAccessCount == 1)
      #expect(f.destination.endScopedAccessCount == 0 && f.destination.openedScopeURLs.isEmpty)
      guard await shows("Import Failed", in: f) else { return }
      #expect(button("Cancel", in: f) == nil)
      #expect(
        contains(
          "Check that your backup drive is connected. Close this sheet to reselect the export folder if access needs renewing, then try again.",
          in: f))
    }

    @Test(.timeLimit(.minutes(2)), arguments: History.allCases)
    func failedHistoryWriteRequiresRecoveryBeforeRetry(history: History) async throws {
      let f = await Fixture(fault: history)
      defer { f.close() }
      try await f.seedHistory()
      try f.plantMatch()
      f.io.arm(true)
      f.show()
      f.manager.startImport()
      await f.manager.waitForImportCompletion()
      #expect(!f.manager.isImporting && f.manager.importResult == nil)
      #expect(f.manager.importError?.isEmpty == false)
      #expect((history == .timeline ? f.timeline.state : f.collections.state) == .persistenceFailed)
      guard await shows("Import Failed", in: f) else { return }
      let blocked = await observe { button("Retry", in: f)?.isAccessibilityEnabled?() == false }
      try #require(blocked)
      #expect(
        contains(
          "Close this sheet and resolve the export history alert before retrying. Keep the app open to preserve unsaved progress.",
          in: f))
      let failure = f.manager.importError
      try press("Retry", in: try #require(f.window))
      #expect(!f.manager.isImporting && f.manager.importError == failure)
      f.io.arm(false)
      if history == .timeline {
        await f.timeline.retryHistoryPersistence()
      } else {
        await f.collections.retryHistoryPersistence()
      }
      let eligible = await observe { button("Retry", in: f)?.isAccessibilityEnabled?() == true }
      try #require(eligible)
      try press("Retry", in: try #require(f.window))
      #expect(f.manager.isImporting && f.manager.importError == nil)
      await f.manager.waitForImportCompletion()
      #expect(f.manager.importResult?.matchedCount == 1)
      #expect(f.manager.importError == nil)
      _ = await shows("Import Complete", in: f)
      #expect(
        f.destination.openedScopeURLs.map(\.path).sorted()
          == f.destination.closedScopeURLs.map(\.path).sorted())
    }

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func generationInvalidationBeforeTaskEntrySettlesActivity(unavailable: Bool) async throws {
      let f = await Fixture()
      defer { f.close() }
      f.manager.startImport()
      let old = try #require(f.manager.importTask)
      if unavailable {
        f.manager.interruptForDestinationUnavailable()
      } else {
        f.manager.cancelAndClear()
      }
      #expect(!old.isCancelled)
      await old.value
      #expect(!f.manager.isImporting)
      #expect(f.manager.importStage == nil)
      #expect(f.manager.importError == nil && f.manager.importResult == nil)
      #expect(f.destination.beginScopedAccessCount == 0)
    }

    @Test(.timeLimit(.minutes(2)))
    func oldMatchingTaskCannotReplaceNewFailure() async throws {
      let f = await Fixture()
      let gate = AsyncCheckpoint()
      var imports: [Task<Void, Never>] = []
      try await withCleanup {
        try f.plantMatch()
        f.photos.fetchAssetsCheckpointByYear[2026] = gate
        f.manager.startImport()
        let old = try #require(f.manager.importTask)
        imports.append(old)
        let matching = await reached(gate)
        try #require(matching)
        f.manager.cancelImport()
        f.photos.fetchAssetsCheckpointByYear[2026] = nil
        f.destination.selectedFolderURL = f.destination.rootURL.appendingPathComponent("missing")
        f.manager.startImport()
        let current = try #require(f.manager.importTask)
        imports.append(current)
        await current.value
        #expect(f.manager.importError?.isEmpty == false)
        let failure = f.manager.importError
        await gate.releaseAll()
        await old.value
        #expect(old.isCancelled)
        #expect(f.manager.importError == failure)
        #expect(
          !f.manager.isImporting && f.manager.importStage == nil && f.manager.importResult == nil)
        #expect(
          f.destination.openedScopeURLs.map(\.path).sorted()
            == f.destination.closedScopeURLs.map(\.path).sorted())
      } cleanup: {
        await gate.releaseAll()
        if let current = f.manager.importTask { imports.append(current) }
        for task in imports { _ = await finished(task) }
        f.close()
      }
    }

    @Test(.timeLimit(.minutes(2)), arguments: [false, true])
    func generationOnlyInterruptionDuringMatchingSettlesWithoutFailure(unavailable: Bool)
      async throws
    {
      let f = await Fixture()
      let gate = AsyncCheckpoint()
      var imports: [Task<Void, Never>] = []
      try await withCleanup {
        try f.plantMatch()
        f.photos.fetchAssetsCheckpointByYear[2026] = gate
        f.show()
        f.manager.startImport()
        let old = try #require(f.manager.importTask)
        imports.append(old)
        let matching = await reached(gate)
        try #require(matching)
        if unavailable {
          f.manager.interruptForDestinationUnavailable()
        } else {
          f.manager.cancelAndClear()
        }
        #expect(!old.isCancelled)
        var lateStages: [BackupScanner.ImportStage?] = []
        let subscription = f.manager.importStagePublisher.dropFirst().sink { lateStages.append($0) }
        defer { subscription.cancel() }
        await gate.releaseAll()
        await old.value
        #expect(
          lateStages.allSatisfy { $0 == nil },
          "Invalidated matching must publish no transient stale progress")
        #expect(!f.manager.isImporting && f.manager.importStage == nil)
        #expect(f.manager.importError == nil && f.manager.importResult == nil)
        _ = await shows("Import Stopped", in: f)
        #expect(
          f.destination.openedScopeURLs.map(\.path).sorted()
            == f.destination.closedScopeURLs.map(\.path).sorted())
      } cleanup: {
        await gate.releaseAll()
        if let current = f.manager.importTask { imports.append(current) }
        for task in imports { _ = await finished(task) }
        f.close()
      }
    }

    @Test(.timeLimit(.minutes(2)))
    func idleRejectedStartAndCancelStayCloseableWithoutFailure() async throws {
      let f = await Fixture()
      let gate = AsyncCheckpoint()
      var imports: [Task<Void, Never>] = []
      try await withCleanup {
        await f.timeline.configureAndWait(for: nil)
        f.show()
        f.manager.startImport()
        #expect(!f.manager.isImporting && f.manager.importError == nil)
        guard await shows("Import Stopped", in: f) else { return }
        #expect(button("Cancel", in: f) == nil)
        #expect(button("Close", in: f) != nil)
        await f.timeline.configureAndWait(for: "A")
        try f.plantMatch()
        f.photos.fetchAssetsCheckpointByYear[2026] = gate
        f.manager.startImport()
        let old = try #require(f.manager.importTask)
        imports.append(old)
        let matching = await reached(gate)
        try #require(matching)
        let shown = await shows("Importing Existing Backup", in: f)
        try #require(shown)
        try press("Cancel", in: try #require(f.window))
        #expect(
          !f.manager.isImporting && f.manager.importError == nil && f.manager.importResult == nil)
        await gate.releaseAll()
        await old.value
        #expect(old.isCancelled)
        _ = await shows("Import Stopped", in: f)
      } cleanup: {
        await gate.releaseAll()
        if let current = f.manager.importTask { imports.append(current) }
        for task in imports { _ = await finished(task) }
        f.close()
      }
    }

  }
#endif
