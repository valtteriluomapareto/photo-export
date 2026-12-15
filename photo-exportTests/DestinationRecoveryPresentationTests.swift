import AppKit
import SwiftUI
import Testing

@testable import Photo_Export

#if DEBUG
  @MainActor
  @Suite(.timeLimit(.minutes(2)), .serialized)
  struct DestinationRecoveryPresentationTests {
    enum Problem: CaseIterable { case unreachable, permission }

    @MainActor
    private final class Scope {
      var allowed = true
      var saveAllowed = true
    }

    @MainActor
    private final class Fixture {
      let root = TestScratch.directory("DestinationRecoveryPresentation")
      let suite = TestScratch.suiteName("DestinationRecovery")
      let defaults: UserDefaults
      let scope: Scope
      let destination: ExportDestinationManager
      let service = FakePhotoLibraryService()
      let library: PhotoLibraryManager
      let timeline: ExportRecordStore
      let collections: CollectionExportRecordStore
      let fakeDestination = FakeExportDestination()
      let manager: ExportManager
      let autoSync = AutoSyncManager()
      let whatsNew: WhatsNewState
      let hosted: HostedViewHarness
      var window: NSWindow?
      var folder: URL { root.appendingPathComponent("Backup") }

      init(restoreFailure: Bool = false) async throws {
        defaults = TestScratch.defaults(suiteName: suite)
        if restoreFailure {
          defaults.set(Data("bad bookmark".utf8), forKey: "ExportDestinationBookmark")
        }
        let scope = Scope()
        self.scope = scope
        destination = ExportDestinationManager(
          skipRestore: !restoreFailure, userDefaults: defaults,
          sameFolderEvidenceProvider: { _ in .differentFromStored },
          bookmarkSaver: { _ in scope.saveAllowed },
          volumeNotificationCenter: NotificationCenter(),
          validationScopeAcquirer: { _ in scope.allowed }, validationScopeReleaser: { _ in })
        library = PhotoLibraryManager(overrideService: service)
        let export = await ExportManagerHarness(
          label: "DestinationRecoveryPresentation", destinationId: "A",
          storeRootURL: root.appendingPathComponent("Records"), userDefaults: defaults,
          photoLib: service, dest: fakeDestination)
        timeline = export.store
        collections = export.collectionStore
        manager = export.manager
        whatsNew = WhatsNewState(userDefaults: defaults, currentVersion: "test", catalog: [])
        whatsNew.markAsSeen()
        hosted = HostedViewHarness(
          library: library, export: export, destination: destination, autoSync: autoSync,
          whatsNew: whatsNew)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if !restoreFailure {
          await destination.persistSelectionAndWait(folder)
          await destination.revalidateAndWait()
          // The app configures both stores with the selected destination after validation.
          let selected = try #require(destination.destinationId)
          await timeline.configureAndWait(for: selected)
          await collections.configureAndWait(for: selected)
        }
        service.collectionTree = [
          PhotoCollectionDescriptor(
            id: "folder:folder", localIdentifier: "folder", title: "Folder", kind: .folder,
            pathComponents: [],
            children: [
              PhotoCollectionDescriptor(
                id: "album:album", localIdentifier: "album", title: "Album", kind: .album,
                pathComponents: ["Folder"], children: [])
            ])
        ]
      }

      func setProblem(_ problem: Problem) async throws {
        if problem == .permission {
          scope.allowed = false
        } else {
          try FileManager.default.removeItem(at: folder)
        }
        if problem == .unreachable {
          await destination.persistSelectionAndWait(URL(fileURLWithPath: folder.path))
        }
        await destination.revalidateAndWait()
      }

      func show(size: CGSize = CGSize(width: 1200, height: 800)) {
        let hosted = NSHostingView(
          rootView: self.hosted.environment(
            LibraryRootView(screenshotSurfaceKey: nil, timelineHistoryState: .ready).frame(
              width: size.width, height: size.height)
          )
          .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults))
        let owned = HostedViewHarness.makeWindow(
          contentRect: NSRect(x: -10000, y: -10000, width: size.width, height: size.height),
          styleMask: [.titled, .closable])
        owned.contentView = hosted
        window = owned
        hosted.layoutSubtreeIfNeeded()
        owned.orderFront(nil)
        hosted.layoutSubtreeIfNeeded()
      }

      func close() {
        autoSync.setEnabled(false)
        manager.cancelAndClear()
        window?.contentView = nil
        window?.close()
        window = nil
        timeline.drainSynchronously()
        collections.drainSynchronously()
        fakeDestination.cleanup()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
      }
    }

    private func bannerElements(in f: Fixture) -> [AnyObject] {
      guard let window = f.window else { return [] }
      return NativeViewAccess.identifiedElements("destination-status-banner", in: window)
        .flatMap { NativeViewAccess.elements(in: $0) }
    }

    private func bannerShows(_ text: String, in f: Fixture) -> Bool {
      bannerElements(in: f).contains {
        $0.accessibilityLabel?() == text || $0.accessibilityTitle?() == text
          || NativeViewAccess.containsText(text, in: $0)
      }
    }

    private func bannerOffersFolder(in f: Fixture) -> Bool {
      bannerElements(in: f).contains {
        $0.accessibilityRole?() == .button
          && ($0.accessibilityLabel?() == "Choose Folder…"
            || $0.accessibilityTitle?() == "Choose Folder…")
      }
    }

    private let reconnect =
      "Export folder is unavailable. Reconnect the drive or network share to export."
    private let permission =
      "Export folder access needs restoring. Reconnect the drive, then choose the same folder if needed."

    @Test func missingFolderIsUnreachableRatherThanNotDirectoryAndCanRecoverIdentity() async throws
    {
      let f = try await Fixture()
      defer { f.close() }
      let id = try #require(f.destination.destinationId)
      try await f.setProblem(.unreachable)
      #expect(f.destination.statusMessage == "Export folder is not reachable (drive unplugged?)")
      #expect(!f.destination.canExportNow && !f.destination.canImportNow)
      #expect(f.destination.destinationId == nil)
      try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: true)
      await f.destination.revalidateAndWait()
      #expect(f.destination.canExportNow && f.destination.canImportNow)
      #expect(f.destination.destinationId == id)
      let file = f.root.appendingPathComponent("regular-file")
      try Data("file".utf8).write(to: file)
      await f.destination.persistSelectionAndWait(file)
      await f.destination.revalidateAndWait()
      #expect(f.destination.statusMessage == "Selected path is not a folder")
    }

    /// The full destination/history help matrix is pinned by ManualExportAvailabilityTests.
    @Test func unavailableDestinationDisablesTheActualPrimaryExport() async throws {
      let f = try await Fixture()
      defer { f.close() }
      try await f.setProblem(.unreachable)
      f.show()
      let window = try #require(f.window)
      try #require(
        await observe(in: window) {
          NativeViewAccess.button("Export All", in: window)?.isAccessibilityEnabled?() == false
        })
      #expect(f.destination.exportUnavailableHelp == reconnect)
    }

    @Test(arguments: Problem.allCases, [false, true])
    func rootBannerSurvivesOldProgressRegardlessOfAutoExport(problem: Problem, enabled: Bool)
      async throws
    {
      for size in [CGSize(width: 1200, height: 800), LibraryRootView.minimumWindowSize] {
        try await checkWarning(problem, enabled: enabled, size: size)
      }
    }

    private func checkWarning(_ problem: Problem, enabled: Bool, size: CGSize) async throws {
      let f = try await Fixture()
      defer { f.close() }
      f.autoSync.setEnabled(enabled)
      f.manager.progressState.totalJobsEnqueued = 3
      f.manager.progressState.totalJobsCompleted = size == LibraryRootView.minimumWindowSize ? 1 : 3
      try await f.setProblem(problem)
      f.show(size: size)
      let expected = problem == .unreachable ? reconnect : permission
      let rendered = await observe { !bannerElements(in: f).isEmpty }
      try #require(rendered, "The actual main-window warning must render")
      #expect(bannerShows(expected, in: f))
      let window = try #require(f.window)
      let view = try #require(window.contentView)
      view.layoutSubtreeIfNeeded()
      let visible = window.convertToScreen(view.convert(view.bounds, to: nil))
      let warning = try #require(
        bannerElements(in: f).first { $0.accessibilityRole?() == .staticText })
      let frame = try #require(warning.accessibilityFrame?())
      #expect(visible.contains(frame), "Warning \(frame) should fit within \(visible)")
      #expect(bannerOffersFolder(in: f) == (problem == .permission))
      if problem == .permission {
        let button = try #require(NativeViewAccess.button("Choose Folder…", in: window))
        let buttonFrame = try #require(button.accessibilityFrame?())
        #expect(visible.contains(buttonFrame))
        #expect(button.isAccessibilityEnabled?() == true)
      }
      #expect(f.autoSync.isEnabled == enabled)
      if problem == .unreachable {
        try FileManager.default.createDirectory(at: f.folder, withIntermediateDirectories: true)
      } else {
        f.scope.allowed = true
      }
      await f.destination.revalidateAndWait()
      let cleared = await observe { bannerElements(in: f).isEmpty }
      #expect(cleared)
      f.destination.clearSelection()
      let noSelection = await observe { bannerElements(in: f).isEmpty }
      #expect(noSelection)
    }
    @Test func failedBookmarkRestoreShowsRecoveryEvenWithoutResolvedURL() async throws {
      let f = try await Fixture(restoreFailure: true)
      defer { f.close() }
      #expect(f.destination.selectedFolderURL == nil)
      #expect(!f.destination.canExportNow && !f.destination.canImportNow)
      f.show()
      let rendered = await observe { bannerShows(permission, in: f) }
      #expect(rendered)
      #expect(bannerOffersFolder(in: f))
      #expect(f.destination.exportUnavailableHelp == permission)
      f.destination.clearSelection()
      let cleared = await observe { bannerElements(in: f).isEmpty }
      #expect(cleared)
    }

    @Test func failedBookmarkSaveDoesNotBlockUsablePriorFolder() async throws {
      let f = try await Fixture()
      defer { f.close() }
      let id = try #require(f.destination.destinationId)
      let second = f.root.appendingPathComponent("Other")
      try FileManager.default.createDirectory(at: second, withIntermediateDirectories: true)
      f.scope.saveAllowed = false
      await f.destination.selectFolderAndWait(second)
      #expect(f.destination.selectedFolderURL == f.folder)
      #expect(f.destination.destinationId == id)
      #expect(f.destination.canExportNow && f.destination.canImportNow)
      #expect(f.destination.statusMessage == "Failed to save access to selected folder")
      f.show()
      let rendered = await observe {
        f.window.flatMap {
          NativeViewAccess.button("Export All", in: $0)?.isAccessibilityEnabled?()
        } == true
      }
      #expect(rendered)
      #expect(bannerElements(in: f).isEmpty)
      #expect(!bannerOffersFolder(in: f))
    }

  }
#endif
