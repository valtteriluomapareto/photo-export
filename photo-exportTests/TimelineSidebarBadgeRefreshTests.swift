import AppKit
import SwiftUI
import Observation
import Testing

@testable import Photo_Export

#if DEBUG
  @MainActor
  @Suite(.serialized, .timeLimit(.minutes(2)))
  struct TimelineSidebarBadgeRefreshTests {
    @Observable
    final class RenderTick { var value = 0 }

    private struct TickProbe: View {
      let tick: RenderTick
      let counter: BodyInvalidationCounter
      var body: some View {
        // swiftlint:disable:next redundant_discardable_let
        let _ = counter.record("sidebar-barrier:\(tick.value)")
        Color.clear.frame(width: 1, height: 1)
      }
    }

    private struct Host: View {
      @State private var sidebarNavigation = SidebarNavigation()
      let service: FakePhotoLibraryService
      let manager: ExportManager
      let counter: BodyInvalidationCounter
      let tick: RenderTick
      @State private var selection: Set<LibrarySelection> = [.timelineMonth(year: 2026, month: 9)]

      var body: some View {
        TimelineSidebarView(
          selectionSet: $selection, photoLibraryService: service, navigation: sidebarNavigation
        )
        .overlay(alignment: .topLeading) { ProgressProbe() }
        .overlay { TickProbe(tick: tick, counter: counter) }
        .overlay(alignment: .bottomLeading) {
          ExportManagerRenderProbe(manager: manager, counter: counter)
        }
      }
    }

    /// Renders for each per-asset progress change, so a test can wait for one to reach SwiftUI
    /// before checking that the month rows did not render for it.
    private struct ProgressProbe: View {
      @Environment(ExportProgressState.self) private var progress
      @Environment(\.bodyInvalidationCounter) private var counter
      var body: some View {
        // A declaration keeps the probe out of ViewBuilder's view expressions.
        // swiftlint:disable:next redundant_discardable_let
        let _ = counter?.record(
          "progress-probe:\(progress.currentAssetFilename ?? ""):\(progress.totalJobsCompleted)")
        Color.clear.frame(width: 1, height: 1)
      }
    }

    @MainActor
    private final class Fixture {
      let root = TestScratch.directory("TimelineSidebarBadgeRefresh")
      let suite = TestScratch.suiteName("TimelineBadgeRefresh")
      let defaults: UserDefaults
      let service = FakePhotoLibraryService()
      let library: PhotoLibraryManager
      let store: ExportRecordStore
      let manager: ExportManager
      let destination = FakeExportDestination()
      let writer = FakeAssetResourceWriter()
      let counter = BodyInvalidationCounter()
      let tick = RenderTick()
      let clock = TestClock()
      let window: NSWindow

      init(twoVisibleMonths: Bool = false, freezeRefresh: Bool = false) async {
        defaults = TestScratch.defaults(suiteName: suite)
        service.yearCounts = [(2026, twoVisibleMonths ? 4 : 2), (2025, 2)]
        for year in [2026, 2025] {
          let date = Calendar.current.date(from: DateComponents(year: year, month: 9, day: 15))!
          service.assetsByYearMonth["\(year)-9"] = ["first-\(year)", "second-\(year)"].map {
            TestAssetFactory.makeAsset(id: $0, creationDate: date)
          }
        }
        if twoVisibleMonths {
          let date = Calendar.current.date(from: DateComponents(year: 2026, month: 8, day: 15))!
          service.assetsByYearMonth["2026-8"] = ["a", "b"].map {
            TestAssetFactory.makeAsset(id: $0, creationDate: date)
          }
        }
        service.cachedCountOverride = { scope, adjusted in
          switch scope {
          case .timeline(_, 9): adjusted ? 0 : 2
          case .timeline(2026, 8) where twoVisibleMonths: adjusted ? 0 : 2
          default: 0
          }
        }
        library = PhotoLibraryManager(
          overrideService: service, refreshClock: freezeRefresh ? clock : nil)
        store = ExportRecordStore(baseDirectoryURL: root, notificationClock: clock)
        await store.configureAndWait(for: "A")
        for year in [2026, 2025] {
          store.markVariantExported(
            assetId: "first-\(year)", variant: .original, year: year, month: 9,
            relPath: "\(year)/09/", filename: "first.jpg", exportedAt: Date())
        }
        store.flushPendingNotifications()
        let collections = CollectionExportRecordStore(baseDirectoryURL: root)
        await collections.configureAndWait(for: "A")
        manager = ExportManager(
          photoLibraryService: service, exportDestination: destination, exportRecordStore: store,
          collectionExportRecordStore: collections,
          assetResourceWriter: writer, fileSystem: FakeFileSystem(),
          userDefaults: defaults)
        let content = Host(service: service, manager: manager, counter: counter, tick: tick)
          .environment(library).environment(store).environment(manager)
          .environment(manager.progressState)
          .environment(\.bodyInvalidationCounter, counter)
          .environment(\.accessibilityEnabled, true).defaultAppStorage(defaults)
        window = HostedViewHarness.makeWindow(
          contentRect: NSRect(x: -10_000, y: -10_000, width: 300, height: 500),
          styleMask: [.borderless])

        window.contentView = NSHostingView(rootView: content)
        window.orderFront(nil)
      }

      func barrier() async throws {
        tick.value += 1
        let key = "sidebar-barrier:\(tick.value)"
        try #require(await observe(in: window) { counter.count(for: key) > 0 })
        window.contentView?.layoutSubtreeIfNeeded()
      }

      func close() async {
        manager.cancelAndClear()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        try? await store.flush()
        destination.cleanup()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
      }

      var readinessDescription: String {
        let loads = counter.count(for: "timeline-counts-loaded")
        let years = NativeViewAccess.texts(in: window)
        let month = NativeViewAccess.texts(identifiedBy: "timeline-month:2026-9", in: window)
        let expandedYear = NativeViewAccess.texts(identifiedBy: "timeline-year:2026", in: window)
        let collapsedYear = NativeViewAccess.texts(identifiedBy: "timeline-year:2025", in: window)
        return "loads=\(loads), tasks=\(counter.tasks.count), years=\(years), "
          + "month=\(month), expanded=\(expandedYear), collapsed=\(collapsedYear)"
      }
    }

    private func caption(_ text: String, row: String, in f: Fixture) -> Bool {
      NativeViewAccess.texts(identifiedBy: row, in: f.window).contains {
        $0 == text || $0.hasSuffix(", " + text)
      }
    }

    /// Fails before property-specific manager observation: pause and layout leave this badge unchanged.
    @Test
    func monthRowsSkipPauseAndVideoLayout() async throws {
      let f = await Fixture()
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
          }
        )
        for task in f.counter.tasks { _ = await finished(task) }
        f.window.contentView?.layoutSubtreeIfNeeded()
        try await ExportManagerRenderProbe.change(
          manager: f.manager, counter: f.counter, in: f.window
        ) {
          f.manager.queueCoordinator.enqueue([
            .init(
              assetLocalIdentifier: "queued", placement: .timeline(year: 2026, month: 9),
              selection: .edited)
          ])
        }
        let key = "timeline-month-body:2026-9"
        let before = f.counter.count(for: key)
        try #require(before > 0)
        try await ExportManagerRenderProbe.change(
          manager: f.manager, counter: f.counter, in: f.window
        ) {
          f.manager.pause()
        }
        let pause = f.counter.count(for: key) - before
        #expect(pause == 0)
        let paused = f.counter.count(for: key)
        try await ExportManagerRenderProbe.change(
          manager: f.manager, counter: f.counter, in: f.window
        ) {
          f.manager.videoLayout = .subfolder
        }
        let layout = f.counter.count(for: key) - paused
        #expect(layout == 0)
      } cleanup: {
        await f.close()
      }
    }

    @Test
    func dirtyMonthPublishesWhileDiscoveryIsSuspended() async throws {
      let f = await Fixture(twoVisibleMonths: true, freezeRefresh: true)
      let gate = AsyncCheckpoint()
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
              && f.counter.count(for: "timeline-counts-loaded") > 0
          })
        f.service.inventoryCheckpoint = gate
        var requests: [PhotoFetchScope] = []
        f.service.cachedCountOverride = { scope, _ in
          requests.append(scope)
          return 3
        }
        var changes: [PhotoLibraryQuery: Bool] = [:]
        for year in [2026, 2025] {
          for month in 1...12 {
            changes[PhotoLibraryQuery(scope: .timeline(year: year, month: month))] = false
          }
        }
        // Keep the new August membership consistent with the reported total.
        // Otherwise only a transient frame before membership arrives shows "3".
        let date = try #require(f.service.assetsByYearMonth["2026-8"]?.first?.creationDate)
        f.service.assetsByYearMonth["2026-8", default: []].append(
          TestAssetFactory.makeAsset(id: "third", creationDate: date))
        let august = PhotoLibraryQuery(scope: .timeline(year: 2026, month: 8))
        for tick in 0..<11 {
          changes[august] = tick == 0
          f.library.invalidateCache(queryChanges: changes)
          f.clock.advance(by: 0.1)
          try await f.barrier()
          if tick == 5 { try #require(await gate.waitForEnter(count: 1)) }
        }
        #expect(f.library.libraryRefresh.timelineRevision > 0)
        #expect(f.library.libraryRefresh.sourceRevision(for: august) == 1)
        let updated = await observe(in: f.window) {
          caption("3", row: "timeline-month:2026-8", in: f)
        }
        let diagnostics = f.readinessDescription
        #expect(updated, "Held discovery: \(diagnostics)")
        #expect(requests == [august.scope])
        #expect(
          caption("September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f))
      } cleanup: {
        f.service.inventoryCheckpoint = nil
        await gate.releaseAll()
        await f.close()
      }
    }

    @Test
    func refreshDoesNotFlashPlainTotalsOrRereadUnchangedRows() async throws {
      let f = await Fixture(twoVisibleMonths: true, freezeRefresh: true)
      try await withCleanup {
        let plain = "sidebar-status:August:2:none"
        let checking = "sidebar-status:August:2:progress.indicator"
        try #require(
          await observe(in: f.window) {
            f.counter.count(for: plain) > 0
              && caption(
                "September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
              && caption("2025, 1 of 2 photos exported", row: "timeline-year:2025", in: f)
          })
        for task in f.counter.tasks { _ = await finished(task) }
        try await f.barrier()
        let flashes = f.counter.count(for: checking)
        let reads = f.service.scopeFetchCalls.count
        var counts = 0
        f.service.cachedCountOverride = { _, _ in
          counts += 1
          return 2
        }
        var changes: [PhotoLibraryQuery: Bool] = [:]
        for year in [2026, 2025] {
          for month in 1...12 {
            changes[PhotoLibraryQuery(scope: .timeline(year: year, month: month))] = false
          }
        }
        let completed = f.counter.count(for: "timeline-counts-loaded")
        for _ in 0..<4 { f.library.invalidateCache(queryChanges: changes) }
        try await f.barrier()
        f.library.libraryRefresh.flush()
        try await f.barrier()
        #expect(f.counter.count(for: "timeline-counts-loaded") == completed)
        #expect(counts == 0)
        #expect(f.service.scopeFetchCalls.count == reads)
        #expect(f.counter.count(for: checking) == flashes)
        f.library.invalidateCache()
        try await f.barrier()
        #expect(f.counter.count(for: checking) == flashes)
        #expect(caption("2", row: "timeline-month:2026-8", in: f))
      } cleanup: {
        await f.close()
      }
    }

    @Test
    func unrelatedPendingBadgesStayVisibleUntilMembershipReplacesThem() async throws {
      let f = await Fixture(twoVisibleMonths: true, freezeRefresh: true)
      let stream = AsyncThrowingStream<[AssetDescriptor], any Error>.makeStream()
      let month = "timeline-month:2026-9"
      let year = "timeline-year:2025"
      let partial = "September 2026, 1 of 2 photos exported"
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption(partial, row: month, in: f)
              && caption("2025, 1 of 2 photos exported", row: year, in: f)
          })
        for task in f.counter.tasks { _ = await finished(task) }
        var reading = false
        f.service.progressiveStreamOverride = { scope in
          guard scope == .timeline(year: 2026, month: 9) else { return nil }
          reading = true
          return stream.stream
        }
        f.library.invalidateCache()
        f.store.markVariantExported(
          assetId: "a", variant: .original, year: 2026, month: 8,
          relPath: "2026/08/", filename: "a.jpg", exportedAt: f.clock.now())
        f.store.flushPendingNotifications()
        try await f.barrier()
        #expect(caption(partial, row: month, in: f))
        #expect(caption("2025, 1 of 2 photos exported", row: year, in: f))

        f.library.libraryRefresh.flush()
        try #require(await observe(in: f.window) { reading })
        try await f.barrier()
        #expect(caption(partial, row: month, in: f))

        // Same total, different members. The old partial result must yield to zero.
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 2))!
        stream.continuation.yield(
          ["new", "second-2026"].map { TestAssetFactory.makeAsset(id: $0, creationDate: date) })
        stream.continuation.finish()
        try #require(
          await observe(in: f.window) {
            caption("2", row: month, in: f)
              && caption("2026, 1 of 4 photos exported", row: "timeline-year:2026", in: f)
          })
      } cleanup: {
        stream.continuation.finish()
        await f.close()
      }
    }

    @Test
    func pendingDuringRefreshDoesNotFollowADestinationSwitch() async throws {
      let f = await Fixture(freezeRefresh: true)
      try await withCleanup {
        let row = "timeline-month:2026-9"
        let partial = "September 2026, 1 of 2 photos exported"
        try #require(await observe(in: f.window) { caption(partial, row: row, in: f) })
        f.library.invalidateCache()
        try await f.barrier()
        #expect(caption(partial, row: row, in: f))
        await f.store.configureAndWait(for: "B")
        try #require(await observe(in: f.window) { caption("2", row: row, in: f) })
        #expect(!caption(partial, row: row, in: f))
        f.library.isAuthorized = false
        try #require(
          await observe(in: f.window) {
            NativeViewAccess.texts(identifiedBy: row, in: f.window).isEmpty
          })
      } cleanup: {
        await f.close()
      }
    }

    @Test
    func invalidatedRefreshKeepsNavigationCountsWithoutStaleCoverage() async throws {
      let f = await Fixture(freezeRefresh: true)
      let cache = CollectionCountCache()
      let gate = AsyncCheckpoint()
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption("2026, 1 of 2 photos exported", row: "timeline-year:2026", in: f)
              && caption("2025, 1 of 2 photos exported", row: "timeline-year:2025", in: f)
          })
        let labels = NativeViewAccess.texts(identifiedBy: "timeline-year:2026", in: f.window)
        #expect(labels.contains("2026, 1 of 2 photos exported"))
        for task in f.counter.tasks { _ = await finished(task) }
        f.service.cachedCountOverride = { scope, adjusted in
          if scope == .timeline(year: 2026, month: 9) {
            return try await cache.count(for: adjusted ? "adjusted" : "total") {
              await gate.enter()
              return adjusted ? 0 : 2
            }
          }
          if case .timeline(_, 9) = scope { return adjusted ? 0 : 2 }
          return 0
        }
        let before = f.counter.tasks.count
        f.library.invalidateCache()
        f.library.libraryRefresh.flush()
        try #require(await gate.waitForEnter(count: 1))
        // Invalidation precedes the clock's coalesced notification to the view.
        f.library.invalidateCache()
        await cache.invalidateAll()
        await gate.releaseAll()
        let refreshTasks = Array(f.counter.tasks.dropFirst(before))
        try #require(!refreshTasks.isEmpty)
        for task in refreshTasks { _ = await finished(task) }
        f.manager.versionSelection = .editedWithOriginals
        try await f.barrier()
        #expect(caption("2", row: "timeline-year:2026", in: f))
        #expect(caption("2", row: "timeline-month:2026-9", in: f))
        #expect(caption("2", row: "timeline-year:2025", in: f))
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 9))!
        f.service.assetsByYearMonth["2026-9", default: []] += ["new", "another"].map {
          TestAssetFactory.makeAsset(id: $0, creationDate: date)
        }
        f.service.yearCounts = [(2026, 4), (2025, 2)]
        f.service.cachedCountOverride = { scope, adjusted in
          switch scope {
          case .timeline(2026, 9): adjusted ? 0 : 4
          case .timeline(2025, 9): adjusted ? 0 : 2
          default: 0
          }
        }
        let completions = f.counter.count(for: "timeline-counts-loaded")
        f.library.libraryRefresh.flush()
        try #require(
          await observe(in: f.window) {
            f.counter.count(for: "timeline-counts-loaded") > completions
              && caption("2025, 1 of 2 photos exported", row: "timeline-year:2025", in: f)
              && caption("2026, 1 of 4 photos exported", row: "timeline-year:2026", in: f)
              && caption(
                "September 2026, 1 of 4 photos exported", row: "timeline-month:2026-9", in: f)
          })
        try await f.barrier()
        #expect(caption("2025, 1 of 2 photos exported", row: "timeline-year:2025", in: f))
      } cleanup: {
        await gate.releaseAll()
        for task in f.counter.tasks { _ = await finished(task) }
        await f.close()
      }
    }

    @Test
    func activeMonthAndYearKeepFractionsWhileExportsAdvanceDuringValidation() async throws {
      let f = await Fixture(freezeRefresh: true)
      let gate = AsyncCheckpoint()
      let month = "sidebar-status:September:"
      let year = "sidebar-status:2026:"
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            f.counter.count(for: year + "1 / 2:none") > 0
              && f.counter.count(for: month + "1 / 2:none") > 0
          })
        for task in f.counter.tasks { _ = await finished(task) }
        f.manager.setCurrentJob(
          .init(
            assetLocalIdentifier: "second-2026",
            placement: .timeline(year: 2026, month: 9), selection: .edited))
        try #require(
          await observe(in: f.window) {
            f.counter.count(for: month + "1 / 2:arrow.up.circle") > 0
          })
        let before = f.counter.snapshot()
        let scope = PhotoFetchScope.timeline(year: 2026, month: 9)
        f.service.cachedCountOverride = { current, _ in
          if current == scope { await gate.enter() }
          if case .timeline(_, 9) = current { return 2 }
          return 0
        }
        f.library.invalidateCache(queryChanges: [PhotoLibraryQuery(scope: scope): true])
        f.library.libraryRefresh.flush()
        try #require(await gate.waitForEnter(count: 1))
        f.store.markVariantInProgress(
          assetId: "second-2026", variant: .original, year: 2026, month: 9,
          relPath: "2026/09/", filename: "second.jpg")
        f.store.flushPendingNotifications()
        try await f.barrier()
        f.store.markVariantExported(
          assetId: "second-2026", variant: .original, year: 2026, month: 9,
          relPath: "2026/09/", filename: "second.jpg", exportedAt: f.clock.now())
        f.store.flushPendingNotifications()
        try await f.barrier()
        for key in [month + "2:arrow.up.circle", year + "2:none", year + "2:checkmark"] {
          #expect(f.counter.count(for: key) == before[key, default: 0], "Unexpected \(key)")
        }
        await gate.releaseAll()
        try #require(
          await observe(in: f.window) {
            f.counter.count(for: year + "2:checkmark") > 0
          })
      } cleanup: {
        await gate.releaseAll()
        await f.close()
      }
    }

    @Test
    func heldRefreshRevokesCoverageUntilCurrentCountsArrive() async throws {
      let f = await Fixture()
      let gate = AsyncCheckpoint()
      var failure: Error?
      do {
        let initiallyReady = await observe(in: f.window) {
          f.counter.count(for: "timeline-counts-loaded") > 0
            && caption(
              "September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
            && caption("2026, 1 of 2 photos exported", row: "timeline-year:2026", in: f)
            && caption("2025, 1 of 2 photos exported", row: "timeline-year:2025", in: f)
        }
        let initialDiagnostics = f.readinessDescription
        try #require(initiallyReady, "Initial sidebar: \(initialDiagnostics)")
        // Complete every initial appearance load before changing fake responses.
        for task in f.counter.tasks { _ = await finished(task) }
        f.service.cachedCountOverride = { scope, adjusted in
          if scope == .timeline(year: 2026, month: 9) { await gate.enter() }
          switch scope {
          case .timeline(_, 9): return adjusted ? 0 : 2
          default: return 0
          }
        }
        let tasksBeforeRefresh = f.counter.tasks.count
        let completionsBeforeRefresh = f.counter.count(for: "timeline-counts-loaded")
        f.library.invalidateCache()
        f.library.libraryRefresh.flush()
        let refreshStarted = await gate.waitForEnter(count: 1)
        try #require(refreshStarted)
        let refreshTasks = Array(f.counter.tasks.dropFirst(tasksBeforeRefresh))
        let capturedRefresh = !refreshTasks.isEmpty
        try #require(capturedRefresh)
        // Force real row evaluation while counts are held, as another file completes.
        f.store.markVariantExported(
          assetId: "second-2026", variant: .original, year: 2026, month: 9,
          relPath: "2026/09/", filename: "second.jpg", exportedAt: Date())
        f.store.flushPendingNotifications()
        let badgesStayVisible = await observe(in: f.window) {
          caption("2", row: "timeline-month:2026-9", in: f)
            && caption("2", row: "timeline-year:2026", in: f)
            && !caption(
              "September 2026, 2 of 2 photos exported", row: "timeline-month:2026-9", in: f)
        }
        let heldDiagnostics = f.readinessDescription
        #expect(badgesStayVisible, "Held refresh: \(heldDiagnostics)")
        f.manager.queueCoordinator.enqueue([
          .init(
            assetLocalIdentifier: "other", placement: .timeline(year: 2026, month: 9),
            selection: .edited)
        ])
        try #require(
          await observe(in: f.window) {
            caption("1 queued", row: "timeline-year:2026", in: f)
              && caption("1 queued", row: "timeline-month:2026-9", in: f)
          })
        f.manager.cancelAndClear()
        await gate.releaseAll()
        for task in refreshTasks { _ = await finished(task) }
        for task in f.counter.tasks { _ = await finished(task) }
        let refreshed = f.counter.count(for: "timeline-counts-loaded") > completionsBeforeRefresh
        try #require(refreshed)
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 2 of 2 photos exported", row: "timeline-month:2026-9", in: f)
              && caption("2026, 2 of 2 photos exported", row: "timeline-year:2026", in: f)
          })
        let complete = NativeViewAccess.texts(identifiedBy: "timeline-year:2026", in: f.window)
        #expect(complete.contains("2026, 2 of 2 photos exported"))
        f.service.cachedCountOverride = { scope, adjusted in
          if scope == .timeline(year: 2026, month: 9), !adjusted {
            throw CocoaError(.fileReadUnknown)
          }
          switch scope {
          case .timeline(_, 9): return adjusted ? 0 : 2
          default: return 0
          }
        }
        let completionsBeforeFailure = f.counter.count(for: "timeline-counts-loaded")
        f.library.invalidateCache()
        f.library.libraryRefresh.flush()
        let failedCoverageClears = await observe(in: f.window) {
          f.counter.count(for: "timeline-counts-loaded") > completionsBeforeFailure
            && caption(
              "Export status unavailable for September 2026, 2 photos",
              row: "timeline-month:2026-9", in: f)
            && caption(
              "2026, Export status unavailable, 2 photos", row: "timeline-year:2026", in: f)
            && !caption("2026, 2 of 2 photos exported", row: "timeline-year:2026", in: f)
            && caption("2025, 1 of 2 photos exported", row: "timeline-year:2025", in: f)
        }
        let failedDiagnostics = f.readinessDescription
        #expect(failedCoverageClears, "Failed coverage: \(failedDiagnostics)")
      } catch { failure = error }
      await gate.releaseAll()
      for task in f.counter.tasks { _ = await finished(task) }
      await f.close()
      if let failure { throw failure }
    }

    /// Filename and counter updates leave the month alone. The shared row
    /// observes its own placement and can update without rebuilding MonthRow.
    @Test
    func monthRowsSkipPerAssetProgressButFollowTheInFlightPlacement() async throws {
      let f = await Fixture()
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
          })
        for task in f.counter.tasks { _ = await finished(task) }
        f.window.contentView?.layoutSubtreeIfNeeded()
        let key = "timeline-month-body:2026-9"
        let rows = f.counter.count(for: key)
        try #require(rows > 0)
        let progress = f.manager.progressState
        for step in 1...3 {
          progress.currentAssetFilename = "IMG_000\(step).JPG"
          progress.totalJobsCompleted = step
          let probe = "progress-probe:IMG_000\(step).JPG:\(step)"
          try #require(await observe(in: f.window) { f.counter.count(for: probe) > 0 })
        }
        #expect(
          f.counter.count(for: key) == rows,
          "Per-asset progress re-rendered the month row: \(rows) → \(f.counter.count(for: key))")
        f.manager.setCurrentJob(
          .init(
            assetLocalIdentifier: "active",
            placement: .timeline(year: 2026, month: 9), selection: .edited))
        #expect(
          await observe(in: f.window) {
            caption("Exporting September 2026", row: "timeline-month:2026-9", in: f)
          })
      } cleanup: {
        await f.close()
      }
    }

    @Test
    func queueStepsOnlyInvalidateTheOwningMonth() async throws {
      let f = await Fixture(twoVisibleMonths: true)
      let gate = AsyncCheckpoint()
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
              && caption("2", row: "timeline-month:2026-8", in: f)
          })
        for task in f.counter.tasks { _ = await finished(task) }
        f.store.flushPendingNotifications()
        try await f.barrier()
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15))!
        let ids = ["isolation-a", "isolation-b", "isolation-c"]
        f.service.assetsByYearMonth["2026-9"] = ids.map {
          TestAssetFactory.makeAsset(id: $0, creationDate: date)
        }
        for id in ids {
          f.service.resourcesByAssetId[id] = [
            ResourceDescriptor(type: .photo, originalFilename: "\(id).JPG")
          ]
        }
        f.writer.checkpoint = gate
        let unrelated = ObservationProbe { _ = f.manager.queuedCount(year: 2026, month: 8) }
        let before = f.counter.count(for: "timeline-month-body:2026-8")
        f.manager.queueCoordinator.enqueue(
          ids.map {
            f.manager.queuedTestJob($0, placement: .timeline(year: 2026, month: 9))
          })
        try #require(
          await observe(in: f.window) {
            caption("3 queued", row: "timeline-month:2026-9", in: f)
          })
        try await f.barrier()
        #expect(f.counter.count(for: "timeline-month-body:2026-8") - before == 0)
        #expect(unrelated.changeCount == 0)
        let placement = ObservationProbe { _ = f.manager.progressState.currentJobPlacement }
        for step in 1...2 {
          let before = f.counter.count(for: "timeline-month-body:2026-8")
          let writes = unrelated.changeCount
          if step == 1 {
            f.manager.queueCoordinator.processQueueIfNeeded()
          } else {
            await gate.release()
          }
          try #require(await gate.waitForEnter(count: step))
          // Consecutive jobs keep the same active placement but change its waiting depth.
          let snapshot = f.manager.queueCoordinator.monthState(
            placementId: ExportPlacement.timeline(year: 2026, month: 9).id
          ).snapshot
          #expect(snapshot.isActive)
          #expect(snapshot.queued == ids.count - step)
          #expect(snapshot.individuallyQueued)
          try #require(
            await observe(in: f.window) {
              caption(
                "Exporting September 2026, \(3 - step) queued", row: "timeline-month:2026-9", in: f)
            })
          let active = NativeViewAccess.texts(identifiedBy: "timeline-year:2026", in: f.window)
          #expect(active.contains("2026, Exporting, \(3 - step) queued"))
          f.store.flushPendingNotifications()
          try await f.barrier()
          #expect(f.counter.count(for: "timeline-month-body:2026-8") - before == 0)
          #expect(unrelated.changeCount - writes == 0)
          #expect(placement.changeCount == 1)
        }
        f.manager.pause()
        await gate.release()
        try #require(await observe(in: f.window) { !f.manager.isRunning })
        try await f.barrier()
        #expect(f.manager.currentJobPlacement == nil)
        #expect(placement.changeCount == 2)
        placement.stop()
        unrelated.stop()
      } cleanup: {
        let held = f.manager.currentTask
        f.manager.cancelAndClear()
        await gate.releaseAll()
        if let held { _ = await finished(held) }
        for task in f.counter.tasks { _ = await finished(task) }
        await f.close()
      }
    }

    @Test
    func cancellationFromMonthPublicationCannotDispatchOrRestoreTheOldJob() async {
      let f = await Fixture()
      await withCleanup {
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15))!
        f.service.assetsByYearMonth["2026-9"] = [
          TestAssetFactory.makeAsset(id: "cancelled-before-dispatch", creationDate: date)
        ]
        f.service.resourcesByAssetId["cancelled-before-dispatch"] = [
          ResourceDescriptor(type: .photo, originalFilename: "cancelled.JPG")
        ]
        let placement = ExportPlacement.timeline(year: 2026, month: 9)
        f.manager.queueCoordinator.enqueue([
          .init(
            assetLocalIdentifier: "cancelled-before-dispatch", placement: placement,
            selection: .edited)
        ])
        let state = f.manager.queueCoordinator.monthState(placementId: placement.id)
        var cancelled = false
        let probe = ObservationProbe(
          { _ = f.manager.queuedCount(year: 2026, month: 9) },
          onChange: {
            guard !cancelled else { return }
            cancelled = true
            f.manager.cancelAndClear()
          })
        f.manager.queueCoordinator.processQueueIfNeeded()
        let task = f.manager.currentTask
        #expect(cancelled)
        #expect(task == nil)
        #expect(f.manager.currentJobAssetId == nil)
        #expect(f.manager.currentJobPlacement == nil)
        #expect(state.snapshot == .init())
        #expect(!f.manager.isRunning)
        #expect(!f.manager.isProcessing)
        #expect(f.manager.pendingJobs.isEmpty)
        #expect(f.manager.queueCount == 0)
        if let task { _ = await finished(task) }
        #expect(f.writer.writeCalls.isEmpty)
        #expect(f.manager.currentJobAssetId == nil)
        #expect(f.manager.currentJobPlacement == nil)
        #expect(state.snapshot == .init())
        probe.stop()
      } cleanup: {
        await f.close()
      }
    }

    @Test
    func recordPublicationOnlyInvalidatesChangedMonths() async throws {
      let f = await Fixture(twoVisibleMonths: true)
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
              && caption("2", row: "timeline-month:2026-8", in: f)
          })
        for task in f.counter.tasks { _ = await finished(task) }
        f.store.flushPendingNotifications()
        try await f.barrier()
        let a = ObservationProbe {
          _ = f.store.sidebarHistory(for: [.timeline(year: 2026, month: 9)])
        }
        let b = ObservationProbe {
          _ = f.store.sidebarHistory(for: [.timeline(year: 2026, month: 8)])
        }
        let bodiesA = f.counter.count(for: "timeline-month-body:2026-9")
        let bodiesB = f.counter.count(for: "timeline-month-body:2026-8")
        f.store.markVariantExported(
          assetId: "second-2026", variant: .original,
          year: 2026, month: 9, relPath: "2026/09/", filename: "publication.jpg",
          exportedAt: f.clock.now())
        f.store.flushPendingNotifications()
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 2 of 2 photos exported", row: "timeline-month:2026-9", in: f)
          })
        try await f.barrier()
        #expect(a.changeCount == 1)
        #expect(b.changeCount == 0)
        // Each changed month receives one snapshot publication; the other month receives none.
        #expect(f.counter.count(for: "timeline-month-body:2026-9") - bodiesA <= 1)
        #expect(f.counter.count(for: "timeline-month-body:2026-8") - bodiesB == 0)
        a.stop()
        b.stop()
      } cleanup: {
        await f.close()
      }
    }

    @Test
    func monthQueueBadgeFollowsEnqueueAndFirstDequeue() async throws {
      let f = await Fixture()
      let gate = AsyncCheckpoint()
      try await withCleanup {
        try #require(
          await observe(in: f.window) {
            caption("September 2026, 1 of 2 photos exported", row: "timeline-month:2026-9", in: f)
          })
        let date = Calendar.current.date(from: DateComponents(year: 2026, month: 9, day: 15))!
        let ids = ["queued-a", "queued-b"]
        f.service.assetsByYearMonth["2026-9"] = ids.map {
          TestAssetFactory.makeAsset(id: $0, creationDate: date)
        }
        for id in ids {
          f.service.resourcesByAssetId[id] = [
            ResourceDescriptor(type: .photo, originalFilename: "\(id).JPG")
          ]
        }
        f.writer.checkpoint = gate
        f.manager.queueCoordinator.enqueue(
          ids.map {
            f.manager.queuedTestJob($0, placement: .timeline(year: 2026, month: 9))
          })
        #expect(
          await observe(in: f.window) {
            caption("2 queued", row: "timeline-month:2026-9", in: f)
          })
        f.manager.queueCoordinator.processQueueIfNeeded()
        try #require(await gate.waitForEnter(count: 1))
        #expect(
          await observe(in: f.window) {
            caption("Exporting September 2026, 1 queued", row: "timeline-month:2026-9", in: f)
          })
      } cleanup: {
        let held = f.manager.currentTask
        f.manager.cancelAndClear()
        await gate.releaseAll()
        if let held { _ = await finished(held) }
        for task in f.counter.tasks { _ = await finished(task) }
        await f.close()
      }
    }
  }
#endif
