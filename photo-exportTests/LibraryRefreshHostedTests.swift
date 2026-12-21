import AppKit
import Observation
import SwiftUI
import Testing

@testable import Photo_Export

@MainActor
@Suite(.serialized, .timeLimit(.minutes(2)))
struct LibraryRefreshHostedTests {
  @Observable @MainActor final class Phase {
    var value = 0
    var flip = false
    let navigation = SidebarNavigation()
  }

  private struct Probe: View {
    let phase: Phase
    let counter: BodyInvalidationCounter
    var body: some View {
      // swiftlint:disable:next redundant_discardable_let
      let _ = counter.record("refresh-barrier:\(phase.value)")
      Color.clear.frame(width: 1, height: 1)
    }
  }

  private struct Host: View {
    let service: FakePhotoLibraryService
    let manager: ExportManager
    let phase: Phase
    let counter: BodyInvalidationCounter
    let collections: Bool
    @State var selection: Set<LibrarySelection> = []
    @State private var asset: AssetDescriptor?
    var body: some View {
      HStack {
        if collections != phase.flip {
          CollectionsSidebarView(
            selectionSet: $selection, exportManager: manager, navigation: phase.navigation)
        } else {
          TimelineSidebarView(
            selectionSet: $selection, photoLibraryService: service, navigation: phase.navigation)
          MonthContentView(
            year: 2026, month: 9, versionSelection: .edited, livePhotosPaired: false,
            onExportMonth: {}, selectedAsset: $asset, photoLibraryService: service)
        }
        Probe(phase: phase, counter: counter)
      }
    }
  }

  @MainActor private final class Fixture {
    let service = FakePhotoLibraryService()
    let clock = TestClock()
    let library: PhotoLibraryManager
    let export: ExportManagerHarness
    let counter = BodyInvalidationCounter()
    let phase = Phase()
    let window: NSWindow

    init(collections: Bool = false, selection: Set<LibrarySelection> = []) async {
      let date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15))!
      let assets = [TestAssetFactory.makeAsset(id: "A", creationDate: date)]
      service.assetsByYearMonth["2026-9"] = assets
      service.yearCounts = [(2026, 1)]
      service.favoritesAssets = assets
      service.collectionTree = [
        PhotoCollectionDescriptor(
          id: "album:family", localIdentifier: "family", title: "Family", kind: .album,
          pathComponents: [], children: [])
      ]
      service.assetsByAlbumLocalId["family"] = assets
      library = PhotoLibraryManager(overrideService: service, refreshClock: clock)
      export = await ExportManagerHarness(label: "LibraryRefreshHosted", photoLib: service)
      let destination = ExportDestinationManager(skipRestore: true, userDefaults: export.defaults)
      let harness = HostedViewHarness(
        library: library, export: export, destination: destination, autoSync: AutoSyncManager(),
        whatsNew: WhatsNewState(userDefaults: export.defaults, currentVersion: "test", catalog: []))
      window = HostedViewHarness.makeWindow(
        contentRect: NSRect(x: -10000, y: -10000, width: 900, height: 700), styleMask: [.borderless]
      )
      window.contentView = NSHostingView(
        rootView: harness.environment(
          Host(
            service: service, manager: export.manager, phase: phase, counter: counter,
            collections: collections, selection: selection)
        )
        .environment(\.bodyInvalidationCounter, counter)
        .environment(\.accessibilityEnabled, true).defaultAppStorage(export.defaults))
    }

    var table: NSTableView? {
      NativeViewAccess.elements(in: window).compactMap { $0 as? NSTableView }.first
    }

    func show() { window.orderFront(nil) }

    func barrier() async throws {
      phase.value += 1
      let key = "refresh-barrier:\(phase.value)"
      try #require(await observe(in: window) { counter.count(for: key) > 0 })
    }

    func close() async {
      window.orderOut(nil)
      window.contentView = nil
      window.close()
      library.libraryRefresh.flush()
      export.manager.cancelAndClear()
      export.store.drainSynchronously()
      export.collectionStore.drainSynchronously()
      export.dest.cleanup()
    }
  }

  @Test func timelineRestoresScrollAfterReturningFromCollections() async throws {
    let f = await Fixture()
    try await withCleanup {
      f.service.yearCounts = (2022...2026).reversed().map { ($0, 12) }
      f.phase.navigation.expandedYears = Set(2022...2026)
      f.service.cachedCountOverride = { _, _ in 1 }
      f.show()
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "timeline-counts-loaded") > 0
        })
      try await f.barrier()
      try #require(await observe(in: f.window) { (f.table?.numberOfRows ?? 0) >= 60 })
      let first = try #require(f.table)
      let scroll = try #require(first.enclosingScrollView)
      first.scroll(NSPoint(x: 0, y: 430))
      try await f.barrier()
      let offset = scroll.documentVisibleRect.minY
      try #require(offset > 300)
      f.phase.flip = true
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "collections-sidebar") > 0
        })
      let loads = f.counter.count(for: "timeline-counts-loaded")
      f.phase.flip = false
      try #require(
        await observe(in: f.window) { f.counter.count(for: "timeline-counts-loaded") > loads })
      try #require(await observe(in: f.window) { (f.table?.numberOfRows ?? 0) >= 60 })
      try await f.barrier()
      let restored = try #require(f.table?.enclosingScrollView)
      #expect(abs(restored.documentVisibleRect.minY - offset) < 2)
      #expect(f.phase.navigation.expandedYears == Set(2022...2026))
    } cleanup: {
      await f.close()
    }
  }

  @Test func collectionsRestoreIndependentlyAndClampToAShorterList() async throws {
    let f = await Fixture(collections: true, selection: [.favorites])
    try await withCleanup {
      f.service.collectionTree = (1...50).map {
        PhotoCollectionDescriptor(
          id: "album:\($0)", localIdentifier: "\($0)", title: "Album \($0)", kind: .album,
          pathComponents: [], children: [])
      }
      f.phase.navigation.timeline.offset = 420
      f.phase.navigation.collections.offset = 185
      f.service.collectionTreeError = CocoaError(.fileReadUnknown)
      f.show()
      try #require(
        await observe(in: f.window) { f.counter.count(for: "collection-count-result") > 0 })
      try await f.barrier()
      let selected = try #require(f.table?.selectedRow)
      try #require(selected >= 0)
      f.service.collectionTreeError = nil
      f.library.invalidateCache()
      f.library.libraryRefresh.flush()
      try #require(await observe(in: f.window) { f.table?.numberOfRows ?? 0 >= 50 })
      try await f.barrier()
      let first = try #require(f.table)
      let initial = try #require(first.enclosingScrollView?.documentVisibleRect.minY)
      #expect(abs(initial - 185) < 2)
      first.scroll(NSPoint(x: 0, y: 310))
      try await f.barrier()
      let offset = try #require(first.enclosingScrollView?.documentVisibleRect.minY)
      try #require(offset > 250)
      for shorter in [false, true] {
        let loads = f.counter.count(for: "timeline-counts-loaded")
        f.phase.flip = true
        try #require(
          await observe(in: f.window) { f.counter.count(for: "timeline-counts-loaded") > loads })
        try await f.barrier()
        #expect(f.table?.enclosingScrollView?.documentVisibleRect.minY == 0)
        if shorter {
          f.service.collectionTree = Array(f.service.collectionTree.prefix(1))
          f.library.invalidateCache()
          f.library.libraryRefresh.flush()
        }
        let count = f.counter.count(for: "collection-count-result")
        f.phase.flip = false
        try #require(
          await observe(in: f.window) { f.counter.count(for: "collection-count-result") > count })
        try await f.barrier()
        let restored = try #require(f.table?.enclosingScrollView)
        #expect(abs(restored.documentVisibleRect.minY - (shorter ? 0 : offset)) < 2)
        // AppKit can defer selecting a virtualized row until it comes into view.
        let table = try #require(f.table)
        table.scroll(.zero)
        try await f.barrier()
        #expect(table.selectedRow == selected)
        if !shorter {
          table.scroll(NSPoint(x: 0, y: offset))
          try await f.barrier()
        }
      }
    } cleanup: {
      await f.close()
    }
  }

  @Test func explicitCollapseAndNestedFoldersSurviveRefreshAndSwitches() async throws {
    let f = await Fixture(selection: [.timelineMonth(year: 2026, month: 9)])
    let navigation = f.phase.navigation
    try await withCleanup {
      for id in ["inner", "outer"] {
        f.service.collectionTree = [
          PhotoCollectionDescriptor(
            id: "folder:\(id)", localIdentifier: id, title: id, kind: .folder,
            pathComponents: [], children: f.service.collectionTree)
        ]
      }
      f.show()
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.element("timeline-month:2026-9", in: f.window) != nil
        })
      navigation.expandedYears.remove(2026)
      try await f.barrier()
      let loads = f.counter.count(for: "timeline-counts-loaded")
      f.library.invalidateCache()
      f.library.libraryRefresh.flush()
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "timeline-counts-loaded") > loads
        })
      #expect(navigation.expandedYears.isEmpty)
      f.phase.flip = true
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "folder-row-body:folder:outer") > 0
        })
      navigation.expandedFolders = ["folder:outer", "folder:inner"]
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.element("collection-row:album:family", in: f.window) != nil
        })
      let count = f.counter.count(for: "timeline-counts-loaded")
      f.phase.flip = false
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "timeline-counts-loaded") > count
        })
      try await f.barrier()
      #expect(navigation.expandedYears.isEmpty)
      #expect(NativeViewAccess.element("timeline-month:2026-9", in: f.window) == nil)
      f.phase.flip = true
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.element("collection-row:album:family", in: f.window) != nil
        })
      #expect(navigation.expandedFolders == ["folder:outer", "folder:inner"])
    } cleanup: {
      await f.close()
    }
  }

  @Test(arguments: [false, true])
  func delayedMonthsRestoreUnlessUserScrolls(manual: Bool) async throws {
    let f = await Fixture(selection: [.timelineMonth(year: 2026, month: 9)])
    let gate = AsyncCheckpoint()
    try await withCleanup {
      f.service.yearCounts = (2022...2026).reversed().map { ($0, 12) }
      f.phase.navigation.expandedYears = Set(2022...2026)
      f.service.cachedCountOverride = { scope, _ in
        if scope == .timeline(year: 2022, month: 9) { await gate.enter() }
        return 1
      }
      f.phase.navigation.timeline.offset = 420
      f.show()
      try #require(await gate.waitForEnter(count: 1))
      try await f.barrier()
      let table = try #require(f.table)
      let scroll = try #require(table.enclosingScrollView)
      try #require(await observe(in: f.window) { table.numberOfRows >= 48 })
      #expect(scroll.documentVisibleRect.minY < 10)
      if manual {
        NotificationCenter.default.post(
          name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        table.scroll(NSPoint(x: 0, y: 180))
        try await f.barrier()
      }
      await gate.releaseAll()
      try #require(
        await observe(in: f.window) { f.counter.count(for: "timeline-counts-loaded") > 0 })
      try #require(await observe(in: f.window) { table.numberOfRows >= 65 })
      try await f.barrier()
      let offset = scroll.documentVisibleRect.minY
      if manual {
        #expect(abs(offset - 420) > 20)
        #expect(offset > 0)
      } else {
        #expect(abs(offset - 420) < 2)
      }
    } cleanup: {
      await gate.releaseAll()
      await f.close()
    }
  }

  @Test func fiveInvalidationsProduceOneGridRefreshAndInventoryLoad() async throws {
    let f = await Fixture()
    try await withCleanup {
      f.show()
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.element("timeline-year:2026", in: f.window) != nil
            && NativeViewAccess.containsText("0 of 1 photo exported", in: f.window)
            && f.service.scopeFetchCalls.count == 1
        })
      let inventory = f.service.inventoryThreads.value["years"]?.count ?? 0
      let fetches = f.service.scopeFetchCalls.count
      for _ in 0..<5 {
        f.library.invalidateCache(changedThumbnailAssetIDs: [])
        try await f.barrier()
      }
      #expect(f.library.libraryRevision == 5)
      #expect(f.service.scopeFetchCalls.count == fetches)
      #expect(f.service.inventoryThreads.value["years"]?.count == inventory)
      f.clock.advance(by: 0.5)
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "grid-refresh-finished") >= 1
            && (f.service.inventoryThreads.value["years"]?.count ?? 0) >= inventory + 1
        })
      try await f.barrier()
      #expect(f.service.scopeFetchCalls.count == fetches + 1)
      #expect(f.counter.count(for: "grid-refresh-finished") == 1)
      #expect(f.service.inventoryThreads.value["years"]?.count == inventory + 1)
      let query = PhotoLibraryQuery(scope: .timeline(year: 2026, month: 9))
      f.library.invalidateCache(changedThumbnailAssetIDs: [], queryChanges: [query: false])
      f.clock.advance(by: 0.5)
      try #require(
        await observe(in: f.window) {
          (f.service.inventoryThreads.value["years"]?.count ?? 0) >= inventory + 2
        })
      try await f.barrier()
      #expect(f.service.scopeFetchCalls.count == fetches + 1)
    } cleanup: {
      await f.close()
    }
  }

  @Test func initialFavoritesAndAlbumCountsArriveInOneBatch() async throws {
    let f = await Fixture(collections: true)
    let tree = AsyncCheckpoint()
    let album = AsyncCheckpoint()
    try await withCleanup {
      f.service.inventoryCheckpoint = tree
      f.service.cachedCountOverride = { scope, _ in
        if scope != .favorites { await album.enter() }
        return 2
      }
      f.show()
      try #require(await tree.waitForEnter(count: 1))
      try await f.barrier()
      #expect(f.counter.count(for: "collection-count-result") == 0)
      await tree.releaseAll()
      try #require(await album.waitForEnter(count: 1))
      try await f.barrier()
      let favorites = "collection-row:favorites"
      #expect(!NativeViewAccess.texts(identifiedBy: favorites, in: f.window).contains("2"))
      await album.releaseAll()
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.texts(identifiedBy: "collection-row:album:family", in: f.window)
            .contains("2")
            && NativeViewAccess.texts(identifiedBy: favorites, in: f.window).contains("2")
        })
      #expect(f.counter.count(for: "collection-count-result") == 2)
    } cleanup: {
      await tree.releaseAll()
      await album.releaseAll()
      await f.close()
    }
  }

  @Test func albumOnlyRefreshReusesFavoritesAndTree() async throws {
    let f = await Fixture(collections: true)
    try await withCleanup {
      f.show()
      let row = "collection-row:album:family"
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.texts(identifiedBy: row, in: f.window).contains("1")
        })
      let scans = f.service.inventoryThreads.value["tree"]?.count
      var reads: [PhotoFetchScope] = []
      f.service.cachedCountOverride = { scope, _ in
        reads.append(scope)
        return 2
      }
      let album = PhotoLibraryQuery(scope: .album(collectionId: "family"))
      let favorites = PhotoLibraryQuery(scope: .favorites)
      f.library.invalidateCache(queryChanges: [album: false, favorites: false], treeChanged: false)
      f.library.libraryRefresh.flush()
      try await f.barrier()
      #expect(reads.isEmpty)
      f.library.invalidateCache(queryChanges: [album: true, favorites: false], treeChanged: false)
      f.library.libraryRefresh.flush()
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.texts(identifiedBy: row, in: f.window).contains("2")
        })
      #expect(reads == [album.scope])
      #expect(f.service.inventoryThreads.value["tree"]?.count == scans)
      #expect(
        NativeViewAccess.texts(identifiedBy: "collection-row:favorites", in: f.window).contains("1")
      )
    } cleanup: {
      await f.close()
    }
  }

  @Test func countBatchRendersOnceAndNeverPublishesPartialCounts() async throws {
    let f = await Fixture(collections: true)
    let favorite = AsyncCheckpoint()
    let album = AsyncCheckpoint()
    try await withCleanup {
      f.show()
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.texts(identifiedBy: "collection-row:album:family", in: f.window)
            .contains("1")
        })
      f.service.cachedCountOverride = { scope, _ in
        await (scope == .favorites ? favorite : album).enter()
        return 3
      }
      f.library.invalidateCache(changedThumbnailAssetIDs: [])
      f.library.libraryRefresh.flush()
      await favorite.waitForEnter(count: 1)
      await album.waitForEnter(count: 1)
      try await f.barrier()
      let bodies = f.counter.count(for: "collections-sidebar")
      let consumed = f.counter.count(for: "collection-count-result")
      await favorite.releaseAll()
      try #require(
        await observe(in: f.window) {
          f.counter.count(for: "collection-count-result") > consumed
        })
      try await f.barrier()
      #expect(f.counter.count(for: "collections-sidebar") - bodies == 0)
      await album.releaseAll()
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.texts(identifiedBy: "collection-row:album:family", in: f.window)
            .contains("3")
            && NativeViewAccess.texts(identifiedBy: "collection-row:favorites", in: f.window)
              .contains("3")
        })
      try await f.barrier()
      #expect(f.counter.count(for: "collections-sidebar") - bodies <= 1)
    } cleanup: {
      await favorite.releaseAll()
      await album.releaseAll()
      await f.close()
    }
  }
}
