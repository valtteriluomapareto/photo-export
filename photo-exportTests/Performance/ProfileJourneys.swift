import AppKit
import SwiftUI
import Testing

@testable import Photo_Export

#if DEBUG
  @MainActor
  @Suite(
    .serialized, .timeLimit(.minutes(20)),
    .enabled(if: ProcessInfo.processInfo.environment["PE_JOURNEY"] != nil))
  struct ProfileJourneys {
    @Test func scripted() async throws {
      let env = ProcessInfo.processInfo.environment
      try #require(env["CI"] != "true")
      let size = try #require(Int(env["PE_JOURNEY"] ?? ""))
      try #require([1000, 50000, 500000].contains(size))
      let profile = try await Session(size: size, visible: env["PE_VISIBLE"] == "1")
      try await withCleanup {
        try await profile.exercise(long: env["PE_LONG"] == "1")
      } cleanup: {
        await profile.close()
      }
    }

    @MainActor private final class Session {
      let fixture: JourneyLibrary
      let export: ExportManagerHarness
      let library: PhotoLibraryManager
      let clock = TestClock()
      let counter = BodyInvalidationCounter()
      let window: NSWindow
      let inventory: Int
      let visible: Bool
      var service: FakePhotoLibraryService { fixture.service }
      let gate = AsyncCheckpoint()
      let selection = AssetSelectionModel()

      init(size: Int, visible: Bool) async throws {
        self.visible = visible
        inventory = size
        fixture = try JourneyLibrary(size: size)
        library = PhotoLibraryManager(overrideService: fixture.service, refreshClock: clock)
        export = await ExportManagerHarness(label: "ProfileJourney", photoLib: fixture.service)
        let destination = ExportDestinationManager(skipRestore: true, userDefaults: export.defaults)
        destination.configureForScreenshotMode()
        export.defaults.set(true, forKey: "hasCompletedOnboarding")
        let news = WhatsNewState(userDefaults: export.defaults, currentVersion: "test", catalog: [])
        news.markAsSeen()
        let harness = HostedViewHarness(
          library: library, export: export, destination: destination,
          autoSync: AutoSyncManager(), whatsNew: news)
        let x = visible ? 80 : -10000
        window = HostedViewHarness.makeWindow(
          contentRect: NSRect(x: x, y: x, width: 1200, height: 800),
          styleMask: [.titled, .closable])
        window.contentView = NSHostingView(
          rootView:
            harness.environment(
              LibraryRootView(
                screenshotSurfaceKey: nil, timelineHistoryState: .ready,
                initialSurface: .init(
                  section: .timeline, selection: .timelineMonth(year: 2025, month: 6)),
                assetSelection: selection)
            )
            .environment(\.bodyInvalidationCounter, counter)
            .environment(\.accessibilityEnabled, true)
            .defaultAppStorage(export.defaults))
      }

      func close() async {
        await gate.releaseAll()
        export.manager.cancelAndClear()
        window.orderOut(nil)
        window.contentView = nil
        window.close()
        await export.manager.waitForQueueDrained()
        export.store.drainSynchronously()
        export.collectionStore.drainSynchronously()
        export.dest.cleanup()
      }

      var elements: [AnyObject] { NativeViewAccess.elements(in: window) }
      var table: NSTableView? { elements.compactMap { $0 as? NSTableView }.first }

      func exercise(long: Bool) async throws {
        if visible { window.center() }
        window.orderFront(nil)
        try #require(
          await observe(in: window) {
            counter.count(for: "timeline-counts-loaded") > 0
              && NativeViewAccess.containsText("0 of 120 photos exported", in: window)
              && !service.startCachingCalls.isEmpty
          })
        try await step("P02") {
          try await Task.sleep(for: .seconds(long ? 60 : 1))
        }
        try await step("P03") {
          let outline = try #require(table as? NSOutlineView)
          let year = try #require(outline.item(atRow: 1))
          let rows = outline.numberOfRows
          outline.collapseItem(year)
          try await requireUI { outline.numberOfRows == rows - 12 }
          outline.expandItem(year)
          try await requireUI { outline.numberOfRows == rows }
        }
        try await step("P04") {
          let list = try #require(table)
          let may = AsyncThrowingStream<[AssetDescriptor], any Error>.makeStream()
          var requested = false
          service.progressiveStreamOverride = { scope in
            guard scope == .timeline(year: 2025, month: 5), !requested else { return nil }
            requested = true
            return may.stream
          }
          defer {
            service.progressiveStreamOverride = nil
            may.continuation.finish()
          }
          let loads = counter.count(for: "grid-load-finished")
          list.selectRowIndexes(IndexSet(integer: 6), byExtendingSelection: false)
          try await requireUI { requested && list.selectedRow == 6 && selection.asset == nil }
          list.selectRowIndexes(IndexSet(integer: 7), byExtendingSelection: false)
          try await requireUI { selection.asset?.id == "j-2025-6-0" }
          may.continuation.yield(try #require(service.assetsByYearMonth["2025-5"]))
          may.continuation.finish()
          try await requireUI {
            counter.count(for: "grid-load-finished") >= loads + 2 && list.selectedRow == 7
              && selection.asset?.id == "j-2025-6-0"
              && NativeViewAccess.containsText("j-2025-6-0.JPG", in: window)
          }
        }
        try await step("P05") { try await scrollGrid() }
        try await step("P06") {
          try await switchSection("Collections", count: 40)
          try await switchSection("Timeline", count: 120)
        }
        try await step("P07") { try await detail() }
        try await duringExport()
        counter.reset()
        try await step("P12") { try await navigation(long: long) }
      }

      func requireUI(_ predicate: () -> Bool, source: SourceLocation = #_sourceLocation)
        async throws
      {
        let until = ContinuousClock.now.advanced(by: .seconds(8))
        try #require(await observe(in: window) { predicate() || ContinuousClock.now > until })
        try #require(predicate(), sourceLocation: source)
      }

      var metrics: [String: Int] = [:]
      func step(_ id: String, _ operation: () async throws -> Void) async throws {
        print("Starting journey \(id)")
        metrics = [:]
        let loads = counter.count(for: "month-grid-body")
        let meter = MainThreadBenchMeter()
        meter.start()
        try await operation()
        let timing = meter.stop()
        let result: [String: Any] = [
          "id": id, "inventory": inventory, "visible": visible, "complete": true,
          "ms": timing.wall * 1000, "busyMs": timing.busy * 1000, "metrics": metrics,
          "gridBodies": counter.count(for: "month-grid-body") - loads,
        ]
        let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
        let line = try #require(String(data: data, encoding: .utf8))
        print("JOURNEY " + line)
      }

      func select(_ month: Int) async throws {
        let list = try #require(table)
        let before = counter.count(for: "grid-load-finished")
        list.selectRowIndexes(IndexSet(integer: month + 1), byExtendingSelection: false)
        try await requireUI {
          list.selectedRow == month + 1 && counter.count(for: "grid-load-finished") > before
            && fixture.previewID == "j-2025-\(month)-0"
        }
      }

      func switchSection(_ title: String, count: Int) async throws {
        let control = try #require(
          elements.compactMap { $0 as? NSSegmentedControl }.first {
            $0.segmentCount == 2 && $0.label(forSegment: 0) == "Timeline"
          })
        control.selectedSegment = title == "Collections" ? 1 : 0
        try #require(control.sendAction(control.action, to: control.target))
        try await requireUI {
          NativeViewAccess.containsText("0 of \(count) photos exported", in: window)
        }
      }

      func grid() throws -> NSScrollView {
        try #require(
          elements.compactMap { $0 as? NSScrollView }.first {
            !($0.documentView is NSTableView)
              && ($0.documentView?.bounds.height ?? 0) > $0.bounds.height * 2
          })
      }

      func scrollGrid(advanceExport: Bool = false) async throws {
        let scroll = try grid()
        let document = try #require(scroll.documentView)
        let previous = service.startCachingCalls.count
        let previousIDs = Set((service.startCachingCalls.last ?? []).map(\.id))
        let loads = service.decodedThumbnailCalls.count
        let end = document.bounds.height - scroll.contentView.bounds.height
        document.scroll(NSPoint(x: 0, y: end))
        try await requireUI {
          scroll.documentVisibleRect.minY > end / 2 && service.startCachingCalls.count > previous
            && service.decodedThumbnailCalls.count > loads
        }
        let newIDs = Set(service.startCachingCalls.dropFirst(previous).flatMap { $0.map(\.id) })
        try #require(!newIDs.subtracting(previousIDs).isEmpty)
        if advanceExport {
          await gate.release()
          try #require(await gate.waitForEnter(count: 5))
          try #require(scroll.documentVisibleRect.minY > end / 2)
        }
        metrics["preheatBatches"] = service.startCachingCalls.count - previous
        metrics["thumbnailReads"] = service.decodedThumbnailCalls.count - loads
        document.scroll(.zero)
        try await requireUI { scroll.documentVisibleRect.minY < 2 }
      }

      func detail() async throws {
        let assets = try #require(service.assetsByYearMonth["2025-6"])
        for asset in assets.dropFirst().prefix(3) {
          selection.asset = asset
          try await requireUI {
            fixture.previewID == asset.id
              && NativeViewAccess.containsText(asset.id + ".JPG", in: window)
          }
        }
        metrics["previews"] = 3
      }

      func residentBytes() throws -> Int {
        var info = mach_task_basic_info()
        var size = mach_msg_type_number_t(
          MemoryLayout<mach_task_basic_info>.stride / MemoryLayout<integer_t>.stride)
        let status = withUnsafeMutablePointer(to: &info) { pointer in
          pointer.withMemoryRebound(to: integer_t.self, capacity: Int(size)) {
            task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &size)
          }
        }
        try #require(status == KERN_SUCCESS)
        return Int(info.resident_size)
      }
      func duringExport() async throws {
        export.writer.checkpoint = gate
        export.manager.startExportMonth(year: 2025, month: 6)
        await gate.release(3)
        try #require(await gate.waitForEnter(count: 4))
        try #require(export.manager.isRunning && export.manager.totalJobsCompleted == 3)
        try await step("P09") {
          try await scrollGrid(advanceExport: true)
          try #require(export.manager.isRunning && export.manager.totalJobsCompleted == 4)
          metrics["completedAtScroll"] = export.manager.totalJobsCompleted
        }
        try await requireUI {
          NativeViewAccess.containsText("4 of 120 photos exported", in: window)
            && NativeViewAccess.element("timeline-month:2025-5", in: window) != nil
        }
        for task in counter.tasks { try #require(await finished(task)) }
        try await step("P10") {
          let before = service.scopeFetchCalls.count
          let refreshes = counter.count(for: "grid-refresh-finished")
          let gridLoads = counter.count(for: "grid-load-finished")
          let unrelated = library.coverageInventory.entry(for: .timeline(year: 2025, month: 5))
          let loads = counter.count(for: "timeline-counts-loaded")
          let quietRow = "timeline-month-body:2025-5"
          let quiet = counter.count(for: quietRow)
          try #require(quiet > 0)
          var changes: [PhotoLibraryQuery: Bool] = [:]
          for (year, _) in service.yearCounts {
            for month in 1...12 {
              changes[PhotoLibraryQuery(scope: .timeline(year: year, month: month))] = false
            }
          }
          let target = PhotoFetchScope.timeline(year: 2025, month: 7)
          changes[PhotoLibraryQuery(scope: target)] = true
          let date = try #require(service.assetsByYearMonth["2025-7"]?.first?.creationDate)
          let asset = TestAssetFactory.makeAsset(id: "j-extra", creationDate: date)
          service.assetsByYearMonth["2025-7", default: []].append(asset)
          service.indexedTimeline?[asset.id] = asset
          service.yearCounts[0].count += 1
          fixture.requests.removeAll()
          library.invalidateCache(
            changedThumbnailAssetIDs: [asset.id], queryChanges: changes, treeChanged: false)
          clock.advance(by: 0.5)
          try await requireUI {
            counter.count(for: "timeline-counts-loaded") > loads
              && library.coverageInventory.entry(for: target).members?[asset.id] != nil
              && NativeViewAccess.texts(identifiedBy: "timeline-month:2025-7", in: window)
                .contains { $0 == "81" || $0.hasSuffix(", 81") }
          }
          metrics["unrelatedRowChanges"] = counter.count(for: quietRow) - quiet
          metrics["scopeReads"] = service.scopeFetchCalls.count - before
          metrics["gridRefreshes"] = counter.count(for: "grid-refresh-finished") - refreshes
          metrics["gridLoads"] = counter.count(for: "grid-load-finished") - gridLoads
          metrics["scopeReadsOutsideJuly"] =
            service.scopeFetchCalls.dropFirst(before).filter { $0 != target }.count
          try #require(
            library.coverageInventory.entry(for: .timeline(year: 2025, month: 5)) === unrelated)
          try #require(counter.count(for: "grid-load-finished") == gridLoads)
          metrics["countQueries"] = fixture.requests.count
          try #require(fixture.requests == [target])
          // Capture redraws as findings. Validate scope with the actual requests and visible value.
          try #require(
            NativeViewAccess.texts(identifiedBy: "timeline-month:2025-5", in: window)
              .contains { $0 == "80" || $0.hasSuffix(", 80") })
          try #require(counter.count(for: "grid-refresh-finished") == refreshes)
        }
        await gate.releaseAll()
        await export.manager.waitForQueueDrained()
        try await export.store.flush()
        try #require(export.manager.totalJobsCompleted == 120)
        try #require(export.manager.progressState.manualSummary?.failedCount == 0)
        let history = ExportRecordStore(baseDirectoryURL: export.storeRoot)
        defer { history.drainSynchronously() }
        await history.configureAndWait(for: "test")
        let assets = try #require(service.assetsByYearMonth["2025-6"])
        try #require(Set(history.recordsById.keys) == Set(assets.map(\.id)))
        let directory = export.dest.rootURL.appendingPathComponent("2025/06")
        let files = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        try #require(Set(files) == Set(assets.map { $0.id + ".JPG" }))
        try await requireUI {
          NativeViewAccess.containsText("120 of 120 photos exported", in: window)
        }
      }

      func navigation(long: Bool) async throws {
        let start = ContinuousClock.now
        var cycles = 0
        repeat {
          try await select(5)
          try await select(6)
          cycles += 1
          for task in counter.tasks { try #require(await finished(task)) }
          service.clearJourneyCalls()
          fixture.requests.removeAll()
          let rss = try residentBytes()
          if cycles == 1 { metrics["firstResidentBytes"] = rss }
          metrics["lastResidentBytes"] = rss
          metrics["peakSampledResidentBytes"] = max(metrics["peakSampledResidentBytes"] ?? 0, rss)
        } while long ? (ContinuousClock.now - start < .seconds(600)) : cycles < 3
        metrics["cycles"] = cycles
      }
    }
  }
#endif
