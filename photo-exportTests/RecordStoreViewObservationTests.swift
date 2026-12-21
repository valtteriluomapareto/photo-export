import AppKit
import Observation
import SwiftUI
import Testing

@testable import Photo_Export

#if DEBUG
  @MainActor
  @Suite(.serialized, .timeLimit(.minutes(2)))
  struct RecordStoreViewObservationTests {
    private enum Surface { case month, collection, library, year, sidebars }

    @MainActor
    private final class Tick: ObservableObject {
      @Published var value = 0
    }

    @Observable
    final class GridSelection {
      var asset: AssetDescriptor?
    }

    private struct RenderProbe: View {
      @ObservedObject var tick: Tick
      let counter: BodyInvalidationCounter
      var body: some View {
        // swiftlint:disable:next redundant_discardable_let
        let _ = counter.record("render-tick:\(tick.value)")
        Color.clear.frame(width: 1, height: 1)
      }
    }

    private struct Host: View {
      @State private var sidebarNavigation = SidebarNavigation()
      let surface: Surface
      let service: FakePhotoLibraryService
      let manager: ExportManager
      @Bindable var navigation: GridSelection
      let assetSelection: AssetSelectionModel
      @State private var selection: LibrarySelection?
      @State private var collectionSelection: Set<LibrarySelection> = []

      var body: some View {
        switch surface {
        case .month:
          MonthContentView(
            year: 2026, month: 9, versionSelection: .edited, livePhotosPaired: false,
            onExportMonth: {}, selectedAsset: $navigation.asset, photoLibraryService: service
          )
          .equatable()
        case .collection:
          CollectionContentView(
            selection: .favorites, title: "Favorites", versionSelection: .edited,
            livePhotosPaired: false, onExportCollection: {}, selectedAsset: $navigation.asset,
            photoLibraryService: service
          )
          .equatable()
        case .library:
          LibraryRootView(
            screenshotSurfaceKey: "timeline", timelineHistoryState: .ready,
            assetSelection: assetSelection)
        case .year:
          YearContentView(
            year: 2026, selection: $selection, selectedAsset: $navigation.asset,
            photoLibraryService: service)
        case .sidebars:
          HStack {
            VStack {
              YearRow(
                year: 2026, totalAssets: 2,
                months: Dictionary(
                  uniqueKeysWithValues: (1...12).map {
                    ($0, TimelineSidebarCounts.MonthCounts(total: $0 == 9 ? 2 : 0, revision: 0))
                  }))
              MonthRow(year: 2026, month: 9, count: .init(total: 2, revision: 0))
              Spacer()
            }.frame(width: 260)
            CollectionsSidebarView(
              selectionSet: $collectionSelection, exportManager: manager,
              navigation: sidebarNavigation
            )
            .frame(width: 300)
          }
        }
      }
    }

    @MainActor
    private final class Fixture {
      let root = TestScratch.directory("RecordStoreViewObservation")
      let suite = TestScratch.suiteName("RecordStoreViewObservation")
      let defaults: UserDefaults
      let service = FakePhotoLibraryService()
      let library: PhotoLibraryManager
      let clock = TestClock()
      let timeline: ExportRecordStore
      let collections: CollectionExportRecordStore
      let manager: ExportManager
      let destination = FakeExportDestination()
      let destinationManager: ExportDestinationManager
      let autoSync = AutoSyncManager()
      let counter = BodyInvalidationCounter()
      let tick = Tick()
      let navigation = GridSelection()
      let assetSelection = AssetSelectionModel()
      let window: NSWindow
      let album: ExportPlacement

      init(
        _ surface: Surface,
        stream: AsyncThrowingStream<[AssetDescriptor], any Error>? = nil
      ) async {
        defaults = TestScratch.defaults(suiteName: suite)
        let date: Date =
          if case .library = surface {
            Date()
          } else {
            Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15))!
          }
        let assets = ["first", "second"].map {
          TestAssetFactory.makeAsset(id: $0, creationDate: date)
        }
        let context = CGContext(
          data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 64,
          space: CGColorSpace(name: CGColorSpace.sRGB)!,
          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(NSColor.blue.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let cover = NSImage(cgImage: context.makeImage()!, size: NSSize(width: 16, height: 16))
        for asset in assets { service.hqThumbnailsByAssetId[asset.id] = cover }
        service.assetsByYearMonth["2026-9"] = assets
        service.favoritesAssets = assets
        service.yearCounts = [(2026, 2)]
        let child = PhotoCollectionDescriptor(
          id: "album:trip", localIdentifier: "trip", title: "Trip", kind: .album,
          pathComponents: ["Trips"], children: [])
        service.collectionTree = [
          PhotoCollectionDescriptor(
            id: "folder:trips", localIdentifier: "trips", title: "Trips", kind: .folder,
            pathComponents: [], children: [child])
        ]
        service.assetsByAlbumLocalId["trip"] = assets
        if case .library = surface {
          let now = Date()
          let year = Calendar.current.component(.year, from: now)
          let month = Calendar.current.component(.month, from: now)
          service.assetsByYearMonth = ["\(year)-\(month)": assets]
          service.yearCounts = [(year, 2)]
        }
        if let stream { service.progressiveStreamOverride = { _ in stream } }
        library = PhotoLibraryManager(overrideService: service)
        timeline = ExportRecordStore(baseDirectoryURL: root, notificationClock: clock)
        collections = CollectionExportRecordStore(baseDirectoryURL: root, notificationClock: clock)
        await timeline.configureAndWait(for: "A")
        await collections.configureAndWait(for: "A")
        album = try! ExportPlacementResolver().placement(
          for: .album(collectionId: "trip"), collections: service.collectionTree,
          existingPlacements: [])
        collections.upsertPlacement(.favorites())
        collections.upsertPlacement(album)
        collections.flushPendingNotifications()
        manager = ExportManager(
          photoLibraryService: service, exportDestination: destination,
          exportRecordStore: timeline, collectionExportRecordStore: collections,
          assetResourceWriter: FakeAssetResourceWriter(), fileSystem: FakeFileSystem(),
          userDefaults: defaults)
        destinationManager = ExportDestinationManager(skipRestore: true, userDefaults: defaults)
        destinationManager.configureForScreenshotMode()
        let isLibrary: Bool = if case .library = surface { true } else { false }
        window = HostedViewHarness.makeWindow(
          contentRect: NSRect(x: -10000, y: -10000, width: isLibrary ? 1400 : 800, height: 800),
          styleMask: isLibrary ? [.titled, .closable] : [.borderless])
        // The deterministic stores need their own clock; the shared window factory still applies.
        let whatsNew = WhatsNewState(userDefaults: defaults, currentVersion: "test", catalog: [])
        whatsNew.markAsSeen()
        let content = Host(
          surface: surface, service: service, manager: manager, navigation: navigation,
          assetSelection: assetSelection
        )
        .overlay(alignment: .topLeading) { RenderProbe(tick: tick, counter: counter) }
        .environment(library).environment(timeline).environment(collections)
        .environment(manager).environment(manager.progressState).environment(whatsNew)
        .environmentObject(destinationManager).environmentObject(autoSync)
        .environment(\.bodyInvalidationCounter, counter)
        .environment(\.accessibilityEnabled, true)
        .environment(\.locale, Locale(identifier: "en_US")).defaultAppStorage(defaults)
        window.contentView = NSHostingView(rootView: content)
        window.orderFront(nil)
      }

      func quiesce() async {
        var awaited = 0
        while awaited < counter.tasks.count {
          let pending = counter.tasks[awaited...]
          awaited = counter.tasks.count
          for task in pending { _ = await finished(task) }
        }
        window.contentView?.layoutSubtreeIfNeeded()
      }

      func barrier() async throws {
        tick.value += 1
        let key = "render-tick:\(tick.value)"
        try #require(await observe(in: window) { counter.count(for: key) > 0 })
        await quiesce()
      }

      func write(_ id: String, collection: Bool = false) {
        if collection {
          for placement in [ExportPlacement.favorites(), album] {
            collections.markVariantExported(
              assetId: id, placement: placement, variant: .original, filename: "\(id).JPG",
              exportedAt: clock.now())
          }
        } else {
          timeline.markVariantExported(
            assetId: id, variant: .original, year: 2026, month: 9, relPath: "2026/09/",
            filename: "\(id).JPG", exportedAt: clock.now())
        }
      }

      func count(_ key: String) -> Int {
        if key == "MonthContentView" {
          return counter.count(for: "month-grid-body")
        }
        return counter.count(for: key)
      }

      func measure(_ keys: [String]) -> [String: Int] {
        let values = Dictionary(uniqueKeysWithValues: keys.map { ($0, count($0)) })
        for (key, value) in values { #expect(value > 0, "Mounted body must be counted: \(key)") }
        return values
      }

      func expectBodies(_ before: [String: Int], atMost limit: Int) {
        for (key, value) in before { #expect(count(key) - value <= limit, "\(key)") }
      }

      func bitmap() -> NSBitmapImageRep? {
        guard let view = window.contentView,
          let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds)
        else { return nil }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        return bitmap
      }

      /// The only blue pixels are the two controlled covers in the mounted month tile.
      func coverRegion() -> CGRect? {
        guard let bitmap = bitmap() else { return nil }
        var xs: [Int] = [], ys: [Int] = []
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: 4) {
          for x in stride(from: 0, to: bitmap.pixelsWide, by: 4) {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if color.blueComponent > 0.7 && color.redComponent < 0.2 && color.greenComponent < 0.2 {
              xs.append(x)
              ys.append(y)
            }
          }
        }
        guard xs.count > 200, let left = xs.min(), let right = xs.max(),
          let top = ys.min(), let bottom = ys.max()
        else { return nil }
        return CGRect(x: left, y: top, width: right - left, height: bottom - top)
      }

      func greenPixels(in region: CGRect) -> Int {
        guard let bitmap = bitmap() else { return 0 }
        var count = 0
        for y in Int(region.minY)...Int(region.maxY) {
          for x in Int(region.minX)...Int(region.maxX) {
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            if color.greenComponent > 0.35
              && color.greenComponent > color.redComponent + 0.15
              && color.greenComponent > color.blueComponent + 0.15
            {
              count += 1
            }
          }
        }
        return count
      }

      func close() async {
        manager.cancelAndClear()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        counter.reset()
        try? await timeline.flush()
        try? await collections.flush()
        destination.cleanup()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
      }
    }

    @Test(arguments: [false, true])
    func unavailableHistoryIsNotZeroCoverage(collection: Bool) async throws {
      let f = await Fixture(collection ? .collection : .month)
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("0 of 2 photos exported", in: f.window)
          })
        f.write("first", collection: collection)
        if collection {
          try await f.collections.flush()
          await f.collections.configureAndWait(for: nil)
        } else {
          try await f.timeline.flush()
          await f.timeline.configureAndWait(for: nil)
        }
        try await f.barrier()
        #expect(NativeViewAccess.containsText("Export history unavailable", in: f.window))
        #expect(!NativeViewAccess.containsText("0 of 2 photos exported", in: f.window))
        if collection {
          await f.collections.configureAndWait(for: "A")
        } else {
          await f.timeline.configureAndWait(for: "A")
        }
        try await f.barrier()
        #expect(NativeViewAccess.containsText("1 of 2 photos exported", in: f.window))
      } cleanup: {
        await f.close()
      }
    }

    @Test(arguments: [false, true])
    func oneRecordPublicationLeavesGridAndSiblingTileQuiet(collection: Bool) async throws {
      let f = await Fixture(collection ? .collection : .month)
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("0 of 2 photos exported", in: f.window)
              && ["first", "second"].allSatisfy {
                f.counter.count(for: "asset-tile-body:\($0)") > 0
              }
          })
        // Finish real thumbnail work before attributing any body to the record publication.
        try #require(
          await observe(in: f.window) {
            !f.service.startCachingCalls.isEmpty && f.navigation.asset?.id == "first"
          })
        f.timeline.flushPendingNotifications()
        f.collections.flushPendingNotifications()
        try await f.barrier()
        let bodyKey = collection ? "collectionBody" : "MonthContentView"
        let bodies = f.count(bodyKey)
        let sibling = f.counter.count(for: "asset-tile-body:second")
        f.write("first", collection: collection)
        if collection {
          f.collections.flushPendingNotifications()
        } else {
          f.timeline.flushPendingNotifications()
        }
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("1 of 2 photos exported", in: f.window)
          })
        try await f.barrier()
        #expect(f.count(bodyKey) - bodies == PerformanceBudgets.gridBodiesPerRecordPublication)
        #expect(
          f.counter.count(for: "asset-tile-body:second") - sibling
            == PerformanceBudgets.unrelatedTileBodiesPerRecordPublication)
      } cleanup: {
        await f.close()
      }
    }

    @Test(arguments: [false, true])
    func selectingAssetDoesNotRescanHeader(collection: Bool) async throws {
      let f = await Fixture(collection ? .collection : .month)
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("0 of 2 photos exported", in: f.window)
              && f.navigation.asset?.id == "first"
              && !f.service.startCachingCalls.isEmpty && f.counter.count(for: "summaryScan") > 0
          })
        f.timeline.flushPendingNotifications()
        f.collections.flushPendingNotifications()
        try await f.barrier()
        let scans = f.counter.count(for: "summaryScan")
        let selected = f.counter.count(for: "thumbnail-body:second")
        f.navigation.asset = f.service.favoritesAssets[1]
        try #require(
          await observe(in: f.window) { f.counter.count(for: "thumbnail-body:second") > selected })
        try await f.barrier()
        #expect(f.navigation.asset?.id == "second")
        #expect(
          f.counter.count(for: "summaryScan") - scans == PerformanceBudgets.summaryScansPerSelection
        )
      } cleanup: {
        await f.close()
      }
    }

    @Test func assetSelectionLeavesLibraryLayoutAndSummaryQuiet() async throws {
      let f = await Fixture(.library)
      try await withCleanup {
        try #require(await observe(in: f.window) { f.count("library-root") > 0 })
        try await f.barrier()
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("0 of 2 photos exported", in: f.window)
              && f.assetSelection.asset?.id == "first"
              && !f.service.startCachingCalls.isEmpty && f.counter.count(for: "summaryScan") > 0
          })
        f.timeline.flushPendingNotifications()
        f.collections.flushPendingNotifications()
        try await f.barrier()
        let bodies = f.count("library-root")
        let scans = f.count("summaryScan")
        let selected = f.count("thumbnail-body:second")
        f.assetSelection.asset = f.service.favoritesAssets[1]
        try #require(await observe(in: f.window) { f.count("thumbnail-body:second") > selected })
        try await f.barrier()
        #expect(
          f.count("library-root") - bodies == PerformanceBudgets.libraryBodiesPerAssetSelection)
        #expect(f.count("summaryScan") - scans == PerformanceBudgets.summaryScansPerSelection)
      } cleanup: {
        await f.close()
      }
    }

    @Test(arguments: [false, true])
    func progressiveLoadScansSummaryOnlyAfterTwoThousandAssetsFinish(collection: Bool) async throws
    {
      let stream = AsyncThrowingStream<[AssetDescriptor], any Error>.makeStream()
      let f = await Fixture(collection ? .collection : .month, stream: stream.stream)
      try await withCleanup {
        try #require(
          await observe(in: f.window) { NativeViewAccess.containsText("0 items", in: f.window) })
        for batch in 0..<10 {
          stream.continuation.yield(
            (0..<200).map {
              TestAssetFactory.makeAsset(id: "progressive-\(batch * 200 + $0)")
            })
          let count = ((batch + 1) * 200).formatted(.number.locale(Locale(identifier: "en_US")))
          try #require(
            await observe(in: f.window) {
              NativeViewAccess.containsText(count + " items", in: f.window)
            })
          try await f.barrier()
          #expect(f.counter.count(for: "summaryScan") == 0)
        }
        stream.continuation.finish()
        let expected = "0 of 2,000 photos exported"
        try #require(
          await observe(in: f.window) {
            !f.service.startCachingCalls.isEmpty
              && NativeViewAccess.containsText(expected, in: f.window)
          })
        try await f.barrier()
        #expect(f.counter.count(for: "summaryScan") > 0)
        #expect(
          f.counter.count(for: "summaryScan") <= PerformanceBudgets.summaryScansPerProgressiveLoad)
      } cleanup: {
        stream.continuation.finish()
        await f.close()
      }
    }

    @Test(arguments: [false, true], [false, true])
    func refreshingGridKeepsSubtitleAndButtonVisibility(collection: Bool, queued: Bool) async throws
    {
      let f = await Fixture(collection ? .collection : .month)
      let stream = AsyncThrowingStream<[AssetDescriptor], any Error>.makeStream()
      let button = collection ? "collection-export-primary" : "month-export-primary"
      let scope: PhotoFetchScope = collection ? .favorites : .timeline(year: 2026, month: 9)
      try await withCleanup {
        f.write("first", collection: collection)
        f.timeline.flushPendingNotifications()
        f.collections.flushPendingNotifications()
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("1 of 2 photos exported", in: f.window)
          })
        f.manager.queueCoordinator.pause()
        if queued {
          if collection {
            f.manager.startExportFavorites()
          } else {
            f.manager.startExportMonth(year: 2026, month: 9)
          }
          for task in f.manager.currentPreparationTasks { await task.value }
          try #require(
            await observe(in: f.window) {
              NativeViewAccess.containsText("1 queued", in: f.window)
                && NativeViewAccess.element(button, in: f.window) == nil
            })
        }
        var refreshing = false
        f.service.progressiveStreamOverride = { current in
          guard current == scope else { return nil }
          refreshing = true
          return stream.stream
        }
        f.library.invalidateCache(queryChanges: [PhotoLibraryQuery(scope: scope): true])
        f.library.libraryRefresh.flush()
        try #require(await observe(in: f.window) { refreshing })
        let scans = f.count("summaryScan")
        for publish in [false, true] {
          if publish {
            // A write to the same placement must not promote the held list
            // to a verified 2 of 2 or make an append command available.
            f.write("second", collection: collection)
            f.timeline.flushPendingNotifications()
            f.collections.flushPendingNotifications()
          }
          try await f.barrier()
          #expect(f.count("summaryScan") == scans)
          #expect(NativeViewAccess.containsText("1 of 2 photos exported", in: f.window))
          if queued {
            #expect(NativeViewAccess.containsText("1 queued", in: f.window))
            #expect(NativeViewAccess.element(button, in: f.window) == nil)
          } else {
            #expect(
              NativeViewAccess.element(button, in: f.window)?.isAccessibilityEnabled?() == false)
          }
        }
        stream.continuation.yield([TestAssetFactory.makeAsset(id: "replacement")])
        stream.continuation.finish()
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("0 of 1 photo exported", in: f.window)
              && NativeViewAccess.element(button, in: f.window)?.isAccessibilityEnabled?() == true
          })
      } cleanup: {
        stream.continuation.finish()
        await f.close()
      }
    }

    /// Passes before: badges change only when the coalesced record publication reaches the grid.
    @Test func monthPaneRendersOncePerRecordPublication() async throws {
      let f = await Fixture(.month)
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("0 of 2 photos exported", in: f.window)
              && ["first", "second"].allSatisfy {
                f.counter.count(for: "asset-tile-body:\($0)") > 0
              }
          })
        await f.quiesce()
        let before = f.measure(["MonthContentView"])
        for id in ["first", "second"] {
          f.write(id)
          try await f.barrier()
          f.expectBodies(before, atMost: 0)
        }
        f.clock.advance(by: 0.201)
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("2 of 2 photos exported", in: f.window)
              && ["first", "second"].allSatisfy {
                f.counter.count(for: "asset-tile-body:\($0)") > 0
              }
          })
        try await f.barrier()
        f.expectBodies(before, atMost: 1)
      } cleanup: {
        await f.close()
      }
    }

    /// Passes before: the lazy month tile updates without extra parent-body evaluations.
    @Test func yearPaneTilesFollowRecordsOncePerPublication() async throws {
      let f = await Fixture(.year)
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.containsText("2 photos", in: f.window) && f.coverRegion() != nil
          })
        let cover = try #require(f.coverRegion())
        #expect(f.greenPixels(in: cover) == 0)
        await f.quiesce()
        let before = f.measure(["year-content-body:2026"])
        for id in ["first", "second"] {
          f.write(id)
          try await f.barrier()
          f.expectBodies(before, atMost: 0)
        }
        f.clock.advance(by: 0.201)
        try #require(
          await observe(in: f.window) {
            f.greenPixels(in: cover) > 5
              && NativeViewAccess.containsText("2 of 2 photos exported", in: f.window)
          })
        try await f.barrier()
        f.expectBodies(before, atMost: 1)
      } cleanup: {
        await f.close()
      }
    }

    /// Passes before: each store refreshes its own rows and leaves the other sidebar quiet.
    @Test func sidebarRowsRenderOncePerOwnRecordPublication() async throws {
      let f = await Fixture(.sidebars)
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.texts(identifiedBy: "timeline-month:2026-9", in: f.window).contains(
              "2")
              && NativeViewAccess.texts(identifiedBy: "collection-row:favorites", in: f.window)
                .contains("2")
              && NativeViewAccess.texts(identifiedBy: "collection-row:folder:trips", in: f.window)
                .contains { $0.hasSuffix(", 2") || $0 == "2" }
          })
        await f.quiesce()
        let timelineKeys = ["timeline-month-body:2026-9", "timeline-year-body:2026"]
        let collectionKeys = ["collection-row-body:favorites", "folder-row-body:folder:trips"]
        for collection in [false, true] {
          let own = f.measure(collection ? collectionKeys : timelineKeys)
          let sibling = f.measure(collection ? timelineKeys : collectionKeys)
          for id in ["first", "second"] {
            f.write(id, collection: collection)
            try await f.barrier()
            f.expectBodies(own, atMost: 0)
            f.expectBodies(sibling, atMost: 0)
          }
          f.clock.advance(by: 0.201)
          try #require(
            await observe(in: f.window) {
              collection
                ? NativeViewAccess.texts(identifiedBy: "collection-row:favorites", in: f.window)
                  .contains("Favorites, 2 of 2 photos exported")
                  && NativeViewAccess.texts(
                    identifiedBy: "collection-row:folder:trips", in: f.window
                  ).contains { $0.hasSuffix("Trips, 2 of 2 photos exported") }
                : NativeViewAccess.texts(identifiedBy: "timeline-month:2026-9", in: f.window)
                  .contains("September 2026, 2 of 2 photos exported")
                  && NativeViewAccess.texts(identifiedBy: "timeline-year:2026", in: f.window)
                    .contains("2026, 2 of 2 photos exported")
            })
          try await f.barrier()
          f.expectBodies(own, atMost: 1)
          f.expectBodies(sibling, atMost: 0)
        }
      } cleanup: {
        await f.close()
      }
    }
  }
#endif
