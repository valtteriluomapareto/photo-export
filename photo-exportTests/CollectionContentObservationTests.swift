import AppKit
import SwiftUI
import Testing

@testable import Photo_Export

#if DEBUG
  @MainActor
  @Suite(.serialized)
  struct CollectionContentObservationTests {
    @MainActor
    private final class Navigation: ObservableObject {
      @Published var selection: LibrarySelection = .favorites
      @Published var title = "Favorites"
      @Published var asset: AssetDescriptor?
      @Published var renderPhase = 0
      @Published var scrollTargetID: String?
    }

    @MainActor
    private struct Parent: View {
      let manager: ExportManager
      @ObservedObject var navigation: Navigation
      let service: FakePhotoLibraryService
      let counter: BodyInvalidationCounter

      var body: some View {
        // A declaration keeps the probe out of ViewBuilder's view expressions.
        // swiftlint:disable:next redundant_discardable_let
        let _ = counter.record("parent:\(manager.queueCount)")
        let scope = navigation.selection
        let phase = navigation.renderPhase
        let pane = CollectionContentView(
          selection: navigation.selection, title: navigation.title,
          versionSelection: manager.versionSelection,
          livePhotosPaired: manager.livePhotosPairedExport,
          onExportCollection: {
            switch scope {
            case .favorites: manager.startExportFavorites()
            case .album(let id): manager.startExportAlbum(collectionId: id)
            case .sharedAlbum(let id): manager.startExportSharedAlbum(collectionId: id)
            default: break
            }
          },
          selectedAsset: $navigation.asset, photoLibraryService: service
        )
        ScrollViewReader { proxy in
          pane.equatable()
            .onChange(of: navigation.scrollTargetID) { _, id in
              if let id { proxy.scrollTo(id, anchor: .top) }
            }
            .overlay {
              Color.clear.frame(width: 1, height: 1)
                .task(id: phase) { counter.record("render-phase:\(phase)") }
            }
        }
      }
    }

    @MainActor
    private final class Fixture {
      let navigation = Navigation()
      let counter = BodyInvalidationCounter()
      let clock = TestClock()
      let service: FakePhotoLibraryService
      let library: PhotoLibraryManager
      let manager: ExportManager
      let timeline: ExportRecordStore
      let records: CollectionExportRecordStore
      let destination: ExportDestinationManager
      let fakeDestination = FakeExportDestination()
      let root = TestScratch.directory("CollectionContentObservation")
      let defaultsName = TestScratch.suiteName("CollectionObservation")
      let defaults: UserDefaults
      let window: NSWindow
      let favorite = ExportPlacement.favorites()

      init(preselectFirstAsset: Bool = false) async {
        service = BulkLibraryFixture.makeFakeLibrary(
          timelineAssets: 0,
          albumFolders: 1, albumsPerFolder: 1, assetsPerAlbum: 10_000)
        service.favoritesAssets = service.assetsByAlbumLocalId["bulk-album-0-0"]!
        // Seed selection before the host captures the pane's rendering inputs.
        if preselectFirstAsset { navigation.asset = service.favoritesAssets.first }
        library = PhotoLibraryManager(overrideService: service)
        defaults = TestScratch.defaults(suiteName: defaultsName)
        timeline = ExportRecordStore(baseDirectoryURL: root)
        records = CollectionExportRecordStore(baseDirectoryURL: root, notificationClock: clock)
        await timeline.configureAndWait(for: "test")
        await records.configureAndWait(for: "test")
        records.upsertPlacement(favorite)
        manager = ExportManager(
          photoLibraryService: service, exportDestination: fakeDestination,
          exportRecordStore: timeline, collectionExportRecordStore: records,
          assetResourceWriter: FakeAssetResourceWriter(), fileSystem: FakeFileSystem(),
          userDefaults: defaults)
        destination = ExportDestinationManager(skipRestore: true, userDefaults: defaults)
        // Deliver the coalesced setup publication now so it cannot land after a test's baseline.
        records.flushPendingNotifications()
        let hosted = NSHostingView(
          rootView: Parent(
            manager: manager, navigation: navigation,
            service: service, counter: counter
          )
          .environment(library).environment(records).environment(manager)
          .environmentObject(destination).environment(\.bodyInvalidationCounter, counter)
          .environment(\.accessibilityEnabled, true)
          .environment(\.locale, Locale(identifier: "en_US")))
        window = NSWindow(
          contentRect: NSRect(x: -10_000, y: -10_000, width: 600, height: 400),
          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosted
      }

      func show() { window.orderFront(nil) }

      func close() {
        manager.cancelAndClear()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        counter.reset()
        timeline.drainSynchronously()
        records.drainSynchronously()
        try? FileManager.default.removeItem(at: root)
        defaults.removePersistentDomain(forName: defaultsName)
        fakeDestination.cleanup()
      }

      func renderBarrier() async throws {
        navigation.renderPhase += 1
        let key = "render-phase:\(navigation.renderPhase)"
        try #require(await observe(in: window) { counter.count(for: key) > 0 })
        window.contentView?.layoutSubtreeIfNeeded()
      }

      var readinessDescription: String {
        "scans=\(counter.count(for: "summaryScan")), "
          + "bodies=\(counter.count(for: "collectionBody")), "
          + "preheatStarts=\(service.startCachingCalls.count)"
      }
    }

    @Test(.timeLimit(.minutes(2)))
    func mountedGridScrollingPreheatsAssetsBeyondInitialWindow() async throws {
      let f = await Fixture(preselectFirstAsset: true)
      defer { f.close() }
      f.show()
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "grid-load-finished") > 0
            && NativeViewAccess.containsText("0 of 10,000 photos exported", in: f.window)
        })
      try await f.renderBarrier()
      let beyondInitialWindow = Set(f.service.favoritesAssets.dropFirst(500).map(\.id))
      f.navigation.scrollTargetID = f.service.favoritesAssets[800].id
      try #require(
        await observe(in: f.window) {
          f.service.decodedThumbnailCalls.contains { beyondInitialWindow.contains($0.assetId) }
        })
      try await f.renderBarrier()
      try #require(
        await observe(in: f.window) {
          f.service.startCachingCalls.contains { batch in
            batch.contains { beyondInitialWindow.contains($0.id) }
          }
        })
      #expect(f.service.startCachingCalls.allSatisfy { $0.count <= 500 })
      #expect(!f.service.stopCachingCalls.isEmpty)
    }

    /// Unrelated queue publications must not re-render the pane, through either its inputs (the
    /// `CollectionContentView.==` conformance) or its observations. SwiftUI currently applies the
    /// view's Equatable conformance even without `.equatable()`, so removing the parent's
    /// modifier alone doesn't fail this.
    @Test(.timeLimit(.minutes(2)))
    func unrelatedQueuePublicationsDoNotRescanLoadedCollection() async throws {
      let f = await Fixture(preselectFirstAsset: true)
      defer { f.close() }
      f.show()
      let loaded = await observe(in: f.window) {
        NativeViewAccess.containsText("0 of 10,000 photos exported", in: f.window)
          && f.service.startCachingCalls.count == 1
      }
      let diagnostics = f.readinessDescription
      try #require(
        loaded, "Must measure a loaded collection with an actual matching placement: \(diagnostics)"
      )
      try await f.renderBarrier()
      let scans = f.counter.count(for: "summaryScan")
      let bodies = f.counter.count(for: "collectionBody")
      let revision = f.records.mutationCounter
      try #require(scans > 0)
      for index in 1...10 {
        let key = "parent:\(index)"
        let parent = f.counter.count(for: key)
        f.manager.progressState.currentAssetFilename = "unrelated-\(index).JPG"
        f.manager.progressState.totalJobsCompleted = index
        f.manager.queueCoordinator.enqueue([
          ExportManager.ExportJob(
            assetLocalIdentifier: "unrelated-\(index)",
            placement: .timeline(year: 2025, month: 1), selection: .edited)
        ])
        let acknowledged = await observe(in: f.window) { f.counter.count(for: key) > parent }
        try #require(acknowledged, "Parent must process the actual queue-count publication")
        try await f.renderBarrier()
      }
      // Surface any record publication still inside its coalescing window.
      f.records.flushPendingNotifications()
      try await f.renderBarrier()
      #expect(f.records.mutationCounter == revision, "record publication during the loop")
      let extraScans = f.counter.count(for: "summaryScan") - scans
      let extraBodies = f.counter.count(for: "collectionBody") - bodies
      #expect(extraScans == 0)
      #expect(extraBodies == 0)
    }
  }
#endif

#if DEBUG
  extension CollectionContentObservationTests {
    @Test(.timeLimit(.minutes(2)))
    func paneCanAppendDuringAnEarlierScan() async throws {
      let f = await Fixture()
      let gate = AsyncCheckpoint()
      let asset = TestAssetFactory.makeAsset(id: "favorite")
      f.service.favoritesAssets = [asset]
      f.destination.configureForScreenshotMode()
      f.show()
      do {
        try #require(await observe(in: f.window) { f.counter.count(for: "grid-load-finished") > 0 })
        f.service.fetchAssetsCheckpointByYear[2025] = gate
        f.manager.queueCoordinator.pause()
        f.manager.startExportYear(year: 2025)
        try #require(await gate.waitForEnter(count: 1))
        try await f.renderBarrier()
        let button = try #require(NativeViewAccess.button("Add to Queue", in: f.window))
        try #require(button.isAccessibilityEnabled?() == true)
        let press = try #require(button.accessibilityPerformPress as (() -> Bool)?)
        _ = press()
        await gate.releaseAll()
        for task in f.manager.currentPreparationTasks { await task.value }
        #expect(f.manager.isPaused)
        #expect(f.manager.pendingJobs.map(\.assetLocalIdentifier) == ["favorite"])
      } catch {
        await gate.releaseAll()
        f.close()
        throw error
      }
      f.close()
    }

    @Test(.timeLimit(.minutes(2)))
    func mixedPaneExplainsWhatCanBeAddedWhilePaused() async throws {
      let f = await Fixture()
      defer { f.close() }
      let assets = Array(f.service.favoritesAssets.prefix(4))
      f.destination.configureForScreenshotMode()
      f.service.favoritesAssets = assets
      f.records.markVariantExported(
        assetId: assets[0].id, placement: f.favorite, variant: .original,
        filename: "done.JPG", exportedAt: Date())
      f.records.flushPendingNotifications()
      f.show()
      try #require(await observe(in: f.window) { f.counter.count(for: "grid-load-finished") > 0 })
      f.service.favoritesAssets = Array(assets.prefix(3))
      f.manager.queueCoordinator.pause()
      f.manager.startExportFavorites()
      for task in f.manager.currentPreparationTasks { await task.value }
      f.service.favoritesAssets = assets
      try await f.renderBarrier()
      let mixed = NativeViewAccess.texts(in: f.window)
      #expect(mixed.contains("2 queued") && mixed.contains("1 of 4 photos exported"))
      #expect(
        NativeViewAccess.element("collection-export-primary", in: f.window)?
          .isAccessibilityEnabled?() == true)
      f.manager.startExportFavorites()
      for task in f.manager.currentPreparationTasks { await task.value }
      try await f.renderBarrier()
      let allQueued = NativeViewAccess.texts(in: f.window)
      #expect(allQueued.contains("3 queued"))
      #expect(NativeViewAccess.element("collection-export-primary", in: f.window) == nil)
      #expect(f.manager.isPaused && f.manager.queueCount == 3)
    }

    @Test(.timeLimit(.minutes(2)))
    func settingsRecordsMembershipAndLiveBindingStillRender() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.destination.configureForScreenshotMode()
      let adjusted = TestAssetFactory.makeAsset(
        id: "adjusted", creationDate: Date(timeIntervalSince1970: 1_700_000_000),
        hasAdjustments: true)
      let live = TestAssetFactory.makeAsset(
        id: "live", creationDate: Date(timeIntervalSince1970: 1_700_086_400),
        isLivePhoto: true)
      let plain = TestAssetFactory.makeAsset(id: "plain")
      f.service.favoritesAssets = [adjusted, live, plain]
      f.records.markVariantExported(
        assetId: adjusted.id, placement: f.favorite, variant: .edited,
        filename: "ADJUSTED.JPG", exportedAt: Date())
      for asset in [live, plain] {
        f.records.markVariantExported(
          assetId: asset.id, placement: f.favorite, variant: .original,
          filename: "IMG.JPG", exportedAt: Date())
      }
      f.records.flushPendingNotifications()
      f.show()
      let initial = await observe(in: f.window) {
        NativeViewAccess.containsText("3 of 3 photos exported", in: f.window)
          && f.counter.count(for: "thumbnail-body:adjusted") > 0
      }
      try #require(initial)
      #expect(NativeViewAccess.element("collection-export-primary", in: f.window) == nil)
      let selectedBefore = f.counter.count(for: "thumbnail-body:live")
      f.navigation.asset = live
      let rebound = await observe(in: f.window) {
        f.counter.count(for: "thumbnail-body:live") > selectedBefore
      }
      try #require(rebound, "A live binding change must update the pane's selected-thumbnail input")
      #expect(f.navigation.asset == live)

      f.manager.versionSelection = .editedWithOriginals
      let originals = await observe(in: f.window) {
        NativeViewAccess.containsText("2 of 3 photos exported", in: f.window)
      }
      try #require(originals)
      f.manager.livePhotosPairedExport = true
      let paired = await observe(in: f.window) {
        NativeViewAccess.containsText("1 of 3 photos exported", in: f.window)
      }
      try #require(paired)
      f.records.markVariantExported(
        assetId: adjusted.id, placement: f.favorite, variant: .original,
        filename: "ORIGINAL.HEIC", exportedAt: Date())
      f.records.flushPendingNotifications()
      let status = await observe(in: f.window) {
        NativeViewAccess.containsText("2 of 3 photos exported", in: f.window)
      }
      try #require(status)
      f.service.favoritesAssets.append(
        TestAssetFactory.makeAsset(id: "new-member", mediaType: .video))
      f.library.libraryRevision += 1
      f.library.libraryRefresh.flush()
      let refreshed = await observe(in: f.window) {
        NativeViewAccess.containsText("2 of 4 items exported", in: f.window)
          && NativeViewAccess.element("collection-export-primary", in: f.window)?
            .isAccessibilityEnabled?() == true
      }
      try #require(refreshed)
      #expect(f.navigation.asset == live)

      let descriptor = PhotoCollectionDescriptor(
        id: "shared:shared", localIdentifier: "shared", title: "Shared", kind: .sharedAlbum,
        pathComponents: [], children: [])
      f.service.collectionTree.append(descriptor)
      f.library.invalidateCache(changedThumbnailAssetIDs: [])
      f.library.libraryRefresh.flush()
      let shared = try ExportPlacementResolver().placement(
        for: .sharedAlbum(collectionId: "shared"), collections: [descriptor], existingPlacements: []
      )
      f.records.upsertPlacement(shared)
      f.records.markVariantExported(
        assetId: adjusted.id, placement: shared, variant: .original,
        filename: "SHARED.JPG", exportedAt: Date())
      f.records.flushPendingNotifications()
      try #require(
        f.clock.pendingCount == 0, "Record publications must finish before shared-album navigation")
      f.service.assetsBySharedAlbumLocalId["shared"] = [adjusted]
      f.navigation.asset = nil
      f.navigation.selection = .sharedAlbum(collectionId: "shared")
      f.navigation.title = "Updated shared title"
      let sharedRendered = await observe(in: f.window) {
        NativeViewAccess.containsText("1 of 1 photo exported", in: f.window)
          && NativeViewAccess.containsText("Shared albums export at reduced quality", in: f.window)
          && NativeViewAccess.containsText("Updated shared title", in: f.window)
      }
      try #require(sharedRendered)
      f.manager.versionSelection = .edited
      let bannerRemoved = await observe(in: f.window) {
        !NativeViewAccess.containsText("Shared albums export at reduced quality", in: f.window)
      }
      #expect(bannerRemoved)
    }

    @Test(.timeLimit(.minutes(2)))
    func readinessAndRenderedActionsFollowCurrentScopeAfterNavigation() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.destination.configureForScreenshotMode()
      f.navigation.title = "Same title"
      f.service.favoritesAssets = [TestAssetFactory.makeAsset(id: "scope-asset")]
      f.service.assetsByAlbumLocalId["bulk-album-0-0"] = [
        TestAssetFactory.makeAsset(id: "scope-asset")
      ]
      f.service.assetsBySharedAlbumLocalId["shared-action"] = [
        TestAssetFactory.makeAsset(id: "scope-asset")
      ]
      f.service.collectionTree.append(
        PhotoCollectionDescriptor(
          id: "shared-action", localIdentifier: "shared-action",
          title: "Shared action", kind: .sharedAlbum, pathComponents: [], children: []))
      f.show()
      let ready = await observe(in: f.window) {
        NativeViewAccess.element("collection-export-primary", in: f.window)?
          .isAccessibilityEnabled?() == true
      }
      try #require(ready)
      await f.records.configureAndWait(for: nil)
      let disabled = await observe(in: f.window) {
        NativeViewAccess.element("collection-export-primary", in: f.window)?
          .isAccessibilityEnabled?() == false
      }
      try #require(disabled)
      await f.records.configureAndWait(for: "test")
      let reenabled = await observe(in: f.window) {
        NativeViewAccess.element("collection-export-primary", in: f.window)?
          .isAccessibilityEnabled?() == true
      }
      try #require(reenabled)
      let button = try #require(NativeViewAccess.button("Export Favorites", in: f.window))
      let press = try #require(button.accessibilityPerformPress as (() -> Bool)?)
      _ = press()
      let favoriteRan = await observe(in: f.window) {
        f.records.exportInfo(assetId: "scope-asset", placement: f.favorite) != nil
      }
      try #require(favoriteRan)
      await f.manager.waitForQueueDrained()

      for (selection, assetId, kind, localId) in [
        (
          LibrarySelection.album(collectionId: "bulk-album-0-0"),
          "scope-asset",
          ExportPlacement.Kind.album, "bulk-album-0-0"
        ),
        (
          .sharedAlbum(collectionId: "shared-action"), "scope-asset",
          .sharedAlbum, "shared-action"
        ),
      ] {
        f.navigation.selection = selection
        let title = kind == .sharedAlbum ? "Export Shared Album" : "Export Album"
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.button(title, in: f.window)?.isAccessibilityEnabled?() == true
          })
        let button = try #require(NativeViewAccess.button(title, in: f.window))
        let press = try #require(button.accessibilityPerformPress as (() -> Bool)?)
        _ = press()
        let ran = await observe(in: f.window) {
          guard
            let placement = f.records.placements(matching: kind).first(where: {
              $0.collectionLocalIdentifier == localId
            })
          else { return false }
          return f.records.exportInfo(assetId: assetId, placement: placement) != nil
        }
        try #require(ran, "The action passed to the rendered pane must dispatch the current scope")
        await f.manager.waitForQueueDrained()
      }
    }
  }
#endif
