import AppKit
import Combine
import Observation
import SwiftUI
import Testing

@testable import Photo_Export

#if DEBUG
  @MainActor
  @Suite(.timeLimit(.minutes(2)), .serialized)
  struct ManualExportFeedbackViewTests {
    @Observable
    final class RenderTick { var value = 0 }

    private struct RenderBarrier: View {
      let tick: RenderTick
      let counter: BodyInvalidationCounter
      var body: some View {
        // swiftlint:disable:next redundant_discardable_let
        let _ = counter.record("progress-barrier:\(tick.value)")
        Color.clear.frame(width: 1, height: 1)
      }
    }

    @MainActor
    private final class LoginService: LoginItemService {
      var status: LoginItemController.Status = .notRegistered
      func register() throws {}
      func unregister() throws {}
      var opened = 0
      func openSystemLoginItems() { opened += 1 }
    }

    @MainActor
    private final class Fixture {
      let root = TestScratch.directory("ManualExportFeedbackView")
      let suite = TestScratch.suiteName("ManualFeedbackView")
      let defaults: UserDefaults
      let core: AppCore
      var timeline: ExportRecordStore { core.exportRecordStore }
      var collections: CollectionExportRecordStore { core.collectionExportRecordStore }
      var manager: ExportManager { core.exportManager }
      let loginService = LoginService()
      var loginItem: LoginItemController { core.loginItemController }
      let counter = BodyInvalidationCounter()
      let tick = RenderTick()
      var window: NSWindow?
      var hosted: NSView?
      var settingsWindow: NSWindow?
      var selectedAtOpen: String?
      var announcements: [String] = []

      init() async {
        defaults = TestScratch.defaults(suiteName: suite)
        defaults.set(SettingsTab.advanced.rawValue, forKey: SettingsTab.storageKey)
        var composition = AppCoreTestHarness.makeTestComposition(label: "ManualFeedbackCore")
        composition.defaults = defaults
        composition.appStateRoot = root
        composition.loginItemService = loginService
        core = AppCoreTestHarness.makeCore(composition)
        core.exportDestinationManager.configureForScreenshotMode()
        await timeline.configureAndWait(for: "A")
        await collections.configureAndWait(for: "A")
        manager.progressState.totalJobsEnqueued = 3
        manager.progressState.totalJobsCompleted = 3
      }

      func seedFailure(covered: Bool = false) {
        let request = ExportRequest(
          batchID: UUID(), source: .manual, generation: 1, store: .timeline,
          destinationID: "A", root: manager.exportDestination.selectedFolderURL,
          settings: .init(selection: .edited))
        request.admit(jobs: 1, alreadyComplete: 0, deferred: 0)
        let effects = ExportJobEffects()
        effects.failures.insert(.original)
        request.captureFailures(
          effects, asset: "failed", placement: .timeline(year: 2026, month: 9))
        request.settle(effects)
        request.finishScan(failed: false)
        manager.progressState.requests = [request]
        timeline.markVariantFailed(
          assetId: "failed", variant: .original, error: "Write failed",
          reason: covered ? .pairedVideoUnavailable : nil, at: Date())
      }

      func show(
        initialSize: CGSize = CGSize(width: 800, height: 120),
        progress: ExportProgressState? = nil,
        successDelay: @escaping @Sendable () async throws -> Void = {}
      ) {
        let hosted = NSHostingView(
          rootView: ExportProgressBar(
            successDelay: successDelay,
            announce: { [weak self] in self?.announcements.append($0) },
            settingsOpener: { [weak self] in
              guard let self else { return }
              selectedAtOpen = defaults.string(forKey: SettingsTab.storageKey)
            }
          )
          .environment(manager).environment(progress ?? manager.progressState)
          .environment(\.accessibilityEnabled, true)
          .overlay { RenderBarrier(tick: tick, counter: counter) }
          .environment(\.bodyInvalidationCounter, counter).defaultAppStorage(defaults))
        let owned = HostedViewHarness.makeWindow(
          contentRect: NSRect(origin: CGPoint(x: -10000, y: -10000), size: initialSize),
          styleMask: [.borderless])

        owned.contentView = hosted
        self.hosted = hosted
        window = owned
        owned.orderFront(nil)
      }

      func renderBarrier() async throws {
        tick.value += 1
        let key = "progress-barrier:\(tick.value)"
        try #require(await observe(in: window) { counter.count(for: key) > 0 })
        window?.contentView?.layoutSubtreeIfNeeded()
      }

      func showSettings() {
        let hosted = NSHostingView(
          rootView: SettingsRootView()
            .photoExportEnvironment(core)
            .environment(\.accessibilityEnabled, true))
        let owned = HostedViewHarness.makeWindow(
          contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 620),
          styleMask: [.borderless])

        owned.contentView = hosted
        settingsWindow = owned
        owned.orderFront(nil)
      }

      func close() {
        core.autoSyncPhotoChangeAdapter?.stop()
        window?.contentView = nil
        window?.close()
        hosted = nil
        settingsWindow?.contentView = nil
        settingsWindow?.close()
        counter.reset()
        manager.cancelAndClear()
        timeline.drainSynchronously()
        collections.drainSynchronously()
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: root)
      }
    }

    private func contains(_ text: String, in f: Fixture) -> Bool {
      f.window.map { NativeViewAccess.containsText(text, in: $0) } == true
    }

    private func reached(_ gate: AsyncCheckpoint) async -> Bool {
      await gate.waitForEnter(count: 1)
    }

    private func settledContentSize(in f: Fixture) async throws -> CGSize {
      let window = try #require(f.window)
      let hosted = try #require(f.hosted)
      // A resize can leave the prior height stable until the next SwiftUI render.
      // Measure after that render, including under a congested main actor.
      try await f.renderBarrier()
      var previous = CGSize.zero
      var stablePasses = 0
      let settled = await observe {
        hosted.layoutSubtreeIfNeeded()
        let size = window.contentLayoutRect.size
        guard size.width > 0, size.height > 0 else { return false }
        stablePasses = size == previous ? stablePasses + 1 : 0
        previous = size
        return stablePasses >= 3
      }
      try #require(settled, "The fitted summary window did not settle")
      #expect(window.contentLayoutRect.height >= hosted.fittingSize.height)
      return window.contentLayoutRect.size
    }

    @Test(arguments: [ColorScheme.light, .dark], [false, true])
    func exportingArrowStaysWhiteOverDarkMaterial(scheme: ColorScheme, scanning: Bool) throws {
      let request = ExportRequest(
        batchID: UUID(), source: .manual, generation: 1, store: .timeline,
        destinationID: "A", root: nil, settings: .init(selection: .edited))
      request.admit(jobs: 2, alreadyComplete: 0, deferred: 0)
      if !scanning { request.finishScan(failed: false) }
      let group = try #require(
        QueueReceipt(requests: [request], active: scanning ? nil : request.id)?.groups.first)
      try #require(group.state == (scanning ? .scanning : .exporting))
      let renderer = ImageRenderer(
        content: group.symbol.frame(width: 20, height: 20)
          .background(.black).environment(\.colorScheme, scheme).accentColor(.orange))
      renderer.scale = 3
      let bitmap = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
      var white = 0
      var blue = 0
      for y in 0..<bitmap.pixelsHigh {
        for x in 0..<bitmap.pixelsWide {
          guard let pixel = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
          if pixel.redComponent > 0.9 && pixel.greenComponent > 0.9 && pixel.blueComponent > 0.9 {
            white += 1
          }
          if pixel.blueComponent > 0.75 && pixel.redComponent < 0.35 { blue += 1 }
        }
      }
      #expect(white > 35)
      #expect(blue > 250)
    }

    @Test(arguments: [1, 3, 20])
    func queueDetailsFitShortQueuesAndScrollAfterSixGroups(count: Int) throws {
      let batch = UUID()
      let requests = (1...count).map { index in
        let request = ExportRequest(
          batchID: batch, source: .manual, generation: 1, store: .timeline,
          destinationID: "A", root: nil, settings: .init(selection: .edited))
        request.title = "Month \(index)"
        request.admit(jobs: 644, alreadyComplete: 0, deferred: 0)
        request.finishScan(failed: false)
        return request
      }
      let receipt = try #require(QueueReceipt(requests: requests, active: requests[count / 2].id))
      let view = QueueDetails(snapshot: .init(), receipt: receipt, showIssues: nil)
        .frame(width: 388)
      let size = NSHostingController(rootView: view)
        .sizeThatFits(in: CGSize(width: 388, height: 900))
      let visible = CGFloat(min(count, 6))
      #expect(size.height >= 40 * visible)
      #expect(size.height <= 52 * visible)
    }

    @Test
    func longFilenameKeepsQueueContextAndControlsAccessible() async throws {
      let f = await Fixture()
      defer { f.close() }
      let progress = ExportProgressState(clock: TestClock())
      let filename = String(repeating: "trip-", count: 40) + ".MOV"
      progress.currentJobPlacement = .timeline(year: 2026, month: 1)
      progress.currentAssetFilename = filename
      progress.totalJobsEnqueued = 2
      f.show(initialSize: CGSize(width: 900, height: 100), progress: progress)
      try await f.renderBarrier()
      let window = try #require(f.window)
      #expect(contains("January 2026, Currently exporting \(filename)", in: f))
      #expect(contains("Export queue · 0 of 2 items", in: f))
      for control in ["Details", "Pause export", "Stop Queue…"] {
        #expect(NativeViewAccess.button(control, in: window) != nil)
      }
    }

    @Test(arguments: [CGFloat(900), 1000, 1360])
    func queueHeightStaysStableAsFilesAndActivityChange(width: CGFloat) async {
      let f = await Fixture()
      defer { f.close() }
      var snapshot = ExportProgressState.Presentation()
      snapshot.placement = .timeline(year: 2026, month: 1)
      snapshot.totalJobsEnqueued = 1240
      snapshot.queue.writing = true
      for completed in [999, 1000] {
        snapshot.totalJobsCompleted = completed
        for filename in [nil, "IMG_8322.HEIC", String(repeating: "trip-", count: 40) + ".MOV"] {
          snapshot.currentAssetFilename = filename
          for activity in [nil, RenderActivity.downloading, .rendering] {
            snapshot.renderActivity = activity
            let row = QueueProgressRow(detailsID: .constant(nil), snapshot: snapshot)
              .environment(f.manager).frame(width: width)
            let size = NSHostingController(rootView: row)
              .sizeThatFits(in: CGSize(width: width, height: 500))
            #expect(size.height == 72)
          }
        }
      }
    }

    @Test(arguments: [RenderActivity.downloading, .rendering])
    func visiblePhaseSurvivesLongFilename(activity: RenderActivity) async throws {
      let f = await Fixture()
      defer { f.close() }
      let clock = TestClock()
      let progress = ExportProgressState(clock: clock)
      progress.totalJobsEnqueued = 2
      progress.currentAssetFilename = String(repeating: "trip-", count: 40) + ".MOV"
      progress.renderActivity = activity
      clock.advance(by: 0.2)
      f.show(progress: progress)
      let window = try #require(f.window)
      let phase = activity == .downloading ? "Downloading" : "Rendering"
      try await f.renderBarrier()
      #expect(NativeViewAccess.texts(in: window).contains(phase))
    }

    @Test
    func progressContentWaitsForClockTicksAndShowsLatestValues() async throws {
      let f = await Fixture()
      defer { f.close() }
      let clock = TestClock()
      let progress = ExportProgressState(clock: clock)
      progress.totalJobsEnqueued = 4
      progress.currentAssetFilename = "first.JPG"
      clock.advance(by: 0.2)
      f.show(progress: progress)
      try #require(
        await observe(in: f.window) {
          contains("Export queue · 0 of 4 items", in: f)
            && contains("Currently exporting first.JPG", in: f)
        })
      try await f.renderBarrier()
      let bodies = f.counter.count(for: "export-progress-body")
      progress.totalJobsCompleted = 1
      progress.currentAssetFilename = "intermediate.JPG"
      progress.totalJobsCompleted = 2
      progress.totalJobsEnqueued = 5
      progress.currentAssetFilename = "latest.JPG"
      progress.renderActivity = .rendering
      try await f.renderBarrier()
      #expect(progress.totalJobsCompleted == 2)
      #expect(progress.totalJobsEnqueued == 5)
      #expect(f.counter.count(for: "export-progress-body") - bodies == 0)
      #expect(contains("Export queue · 0 of 4 items", in: f))
      clock.advance(by: 0.2)
      try #require(
        await observe(in: f.window) {
          contains("Export queue · 2 of 5 items", in: f)
            && contains("Rendering", in: f) && contains("latest.JPG", in: f)
        })
      #expect(f.counter.count(for: "export-progress-body") > bodies)
    }

    @Test(arguments: [120.0, 600.0])
    func multilineFailureFitsFirstLayoutAndMountedReplacements(initialHeight: Double) async throws {
      let f = await Fixture()
      defer { f.close() }
      f.seedFailure()
      let path =
        "/Volumes/Family Photo Backup/Collections/Albums/"
        + "Summer trips with family and friends/Coastal walks and mountain holidays/"
        + "Original photos and edited copies/2026/09/IMG_20260914_123456_original.HEIC"
      let detail =
        "The export could not finish writing its history for \(path). "
        + "The backup drive disconnected before the history could be saved. "
        + "Reconnect the drive, keep Photo Export open to preserve unsaved progress, "
        + "and retry saving export history before starting another export."
      f.manager.progressState.manualSummary = ManualExportSummary(
        completedCount: 3, failedCount: 1, failureMessage: detail)
      f.show(initialSize: CGSize(width: 480, height: initialHeight))
      let rendered = await observe {
        contains("2 exported · 1 failed", in: f)
      }
      try #require(rendered)
      let narrow = try await settledContentSize(in: f)
      #expect(narrow.width == 480)

      let window = try #require(f.window)
      window.setContentSize(CGSize(width: 800, height: narrow.height))
      let wide = try await settledContentSize(in: f)
      #expect(wide.width == 800)
      // On measured macOS 15.8.2, this root hosting view takes its window minimum
      // from the content's zero-width height. Width-dependent wrapping is checked on
      // macOS 26+, while all replacement/layout/action assertions still run on 15.
      if #available(macOS 26, *) {
        #expect(narrow.height > wide.height, "Narrow columns must wrap the full failure detail")
      }

      f.manager.progressState.manualSummary = ManualExportSummary(
        completedCount: 3, failedCount: 1, failureMessage: nil)
      let shortened = await observe { window.contentLayoutRect.height < wide.height }
      try #require(shortened)
      let short = try await settledContentSize(in: f)

      f.manager.progressState.manualSummary = ManualExportSummary(
        completedCount: 3, failedCount: 1, failureMessage: detail)
      let expanded = await observe { window.contentLayoutRect.height > short.height }
      try #require(expanded)
      let replaced = try await settledContentSize(in: f)
      #expect(replaced.width == 800)
      #expect(replaced.height == wide.height)
      let issues = try #require(f.window.flatMap { NativeViewAccess.button("View Issues", in: $0) })
      #expect(issues.isAccessibilityEnabled?() == true)
      #expect(issues.accessibilityPerformPress?() == true)
      #expect(f.selectedAtOpen == SettingsTab.exportIssues.rawValue)
      let dismiss = try #require(f.window.flatMap { NativeViewAccess.button("Dismiss", in: $0) })
      #expect(dismiss.isAccessibilityEnabled?() == true)
      #expect(dismiss.accessibilityPerformPress?() == true)
      #expect(f.manager.progressState.manualSummary?.isDismissed == true)
      let hidden = await observe {
        f.window.map { NativeViewAccess.button("Dismiss", in: $0) == nil } == true
      }
      #expect(hidden)
    }

    @Test(arguments: [false, true])
    func failureShowsOutcomeAndSelectsIssuesBeforeOpeningSettings(settingsAlreadyOpen: Bool)
      async throws
    {
      let f = await Fixture()
      defer { f.close() }
      f.seedFailure()
      f.manager.progressState.manualSummary = ManualExportSummary(
        completedCount: 3, failedCount: 1, failureMessage: nil)
      f.show()
      let rendered = await observe { contains("2 exported · 1 failed", in: f) }
      try #require(rendered)
      #expect(contains("2 exported · 1 failed", in: f))
      let issues = try #require(f.window.flatMap { NativeViewAccess.button("View Issues", in: $0) })
      if settingsAlreadyOpen {
        f.defaults.set(SettingsTab.autoExport.rawValue, forKey: SettingsTab.storageKey)
        f.showSettings()
        let mounted = await observe {
          f.settingsWindow.map { NativeViewAccess.selectedTab("Auto Export", in: $0) } == true
        }
        try #require(mounted)
      }
      #expect(issues.accessibilityPerformPress?() == true)
      #expect(f.selectedAtOpen == SettingsTab.exportIssues.rawValue)
      if !settingsAlreadyOpen { f.showSettings() }
      let issuesShown = await observe {
        f.settingsWindow.map { NativeViewAccess.selectedTab("Export Issues", in: $0) } == true
      }
      #expect(
        issuesShown,
        "The shared Settings binding must show the actual issues tab. Native tabs: \(f.settingsWindow.map { NativeViewAccess.tabDescriptions(in: $0) } ?? "window missing")"
      )
      let dismiss = try #require(f.window.flatMap { NativeViewAccess.button("Dismiss", in: $0) })
      #expect(dismiss.accessibilityPerformPress?() == true)

    }
    @Test func coveredOrUnrelatedFailuresDoNotOfferIssues() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.seedFailure(covered: true)
      f.timeline.markVariantFailed(
        assetId: "unrelated", variant: .original, error: "Old issue", at: Date())
      f.manager.progressState.manualSummary = .init(
        completedCount: 1, failedCount: 1, failureMessage: nil)
      f.show()
      try #require(await observe { contains("0 exported · 1 failed", in: f) })
      let window = try #require(f.window)
      #expect(NativeViewAccess.button("View Issues", in: window) == nil)
      #expect(NativeViewAccess.button("Details", in: window) != nil)
    }

    @Test(arguments: [false, true])
    func statusOpensAutoExportFromAnotherSettingsTab(settingsAlreadyOpen: Bool) async throws {
      let f = await Fixture()
      defer { f.close() }
      if settingsAlreadyOpen {
        f.defaults.set(SettingsTab.exportIssues.rawValue, forKey: SettingsTab.storageKey)
        f.showSettings()
        let settings = try #require(f.settingsWindow)
        try #require(
          await observe(in: settings) {
            NativeViewAccess.selectedTab("Export Issues", in: settings)
          })
      }

      let state: AutoSyncState = settingsAlreadyOpen ? .blocked(.noScopesSelected) : .disabled
      let label =
        settingsAlreadyOpen ? "Auto Export blocked: pick what to export" : "Auto Export is off"
      let window = HostedViewHarness.makeWindow(
        contentRect: NSRect(x: -10000, y: -10000, width: 400, height: 80), styleMask: [.borderless])
      f.window = window
      window.contentView = NSHostingView(
        rootView: AutoSyncStatusPill(
          state: state,
          settingsOpener: { [weak f] in
            f?.selectedAtOpen = f?.defaults.string(forKey: SettingsTab.storageKey)
          }
        )
        .environment(\.accessibilityEnabled, true).defaultAppStorage(f.defaults))
      window.orderFront(nil)
      try #require(await observe(in: window) { NativeViewAccess.button(label, in: window) != nil })
      let button = try #require(NativeViewAccess.button(label, in: window))
      try #require(button.accessibilityPerformPress?() == true)
      try #require(f.selectedAtOpen == SettingsTab.autoExport.rawValue)
      if !settingsAlreadyOpen { f.showSettings() }
      let settings = try #require(f.settingsWindow)
      #expect(
        await observe(in: settings) { NativeViewAccess.selectedTab("Auto Export", in: settings) })
    }

    @Test func settingsSharedEnvironmentSupportsAllTabs() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.defaults.set(SettingsTab.autoExport.rawValue, forKey: SettingsTab.storageKey)
      f.showSettings()
      for title in ["Auto Export", "Export Issues", "Advanced"] {
        let tab: SettingsTab =
          title == "Auto Export"
          ? .autoExport : title == "Export Issues" ? .exportIssues : .advanced
        f.defaults.set(tab.rawValue, forKey: SettingsTab.storageKey)
        try #require(
          await observe(in: f.settingsWindow) {
            f.settingsWindow.map { NativeViewAccess.selectedTab(title, in: $0) } == true
          },
          "Expected \(title). Native tabs: \(f.settingsWindow.map { NativeViewAccess.tabDescriptions(in: $0) } ?? "window missing")"
        )
      }
    }

    /// The real conditional button follows the observed controller, then opens Settings.
    /// Full footer wording is pinned by LoginItemControllerTests.
    @Test func autoExportTabFollowsLoginItemStatus() async throws {
      let f = await Fixture()
      defer { f.close() }
      let window = HostedViewHarness.makeWindow(
        contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 220),
        styleMask: [.borderless])
      window.contentView = NSHostingView(
        rootView: VStack { LoginItemSettingsControls() }
          .environment(f.loginItem).environment(\.accessibilityEnabled, true))
      f.settingsWindow = window
      window.orderFront(nil)
      try #require(
        await observe(in: window) {
          NativeViewAccess.elements(in: window).contains { $0.accessibilityRole?() == .checkBox }
        })
      #expect(NativeViewAccess.element("login-item-open-settings", in: window) == nil)
      #expect(f.loginService.opened == 0)
      f.loginService.status = .requiresApproval
      f.loginItem.refresh()
      try #require(
        await observe(in: window) {
          NativeViewAccess.element("login-item-open-settings", in: window) != nil
        })
      let button = try #require(NativeViewAccess.element("login-item-open-settings", in: window))
      #expect(button.isAccessibilityEnabled?() == true)
      let press = try #require(button.accessibilityPerformPress as (() -> Bool)?)
      _ = press()
      #expect(f.loginService.opened == 1)
    }

    @Test func automaticCompletionAnnouncedOnceAndIdleChecksStayQuiet() async throws {
      let f = await Fixture()
      let other = await Fixture()
      let h = await ExportManagerHarness(label: "AutoAnnouncements")
      defer {
        f.close()
        other.close()
        h.manager.cancelAndClear()
        h.store.drainSynchronously()
        h.collectionStore.drainSynchronously()
        h.dest.cleanup()
        try? FileManager.default.removeItem(at: h.storeRoot)
      }
      h.photoLib.favoritesAssets = [TestAssetFactory.makeAsset(id: "a")]
      h.photoLib.resourcesByAssetId["a"] = [.init(type: .photo, originalFilename: "Secret.JPG")]
      let p = h.manager.progressState
      f.show(progress: p)
      other.show(progress: p)
      func render() async throws {
        try await f.renderBarrier()
        try await other.renderBarrier()
      }
      try await render()
      for _ in 0..<2 {
        let run = await h.manager.runExport(
          context: .init(
            source: .autoSync, visibility: .background, scope: .favoritesFull, selection: .edited))
        #expect(run.result == .completed)
        try await render()
        let speech = f.announcements + other.announcements
        #expect(speech.filter { $0 == "Auto Export complete" }.count == 1)
        #expect(!speech.contains { $0.contains("Secret") })
      }
      h.manager.cancelAndClear()
      try await render()
      #expect(
        (f.announcements + other.announcements).filter { $0 == "Auto Export complete" }.count == 1)
    }

    @Test func announcesMilestonesOnlyOnceAcrossWindows() async throws {
      let f = await Fixture()
      let other = await Fixture()
      defer {
        f.close()
        other.close()
      }
      let clock = TestClock()
      let p = ExportProgressState(clock: clock)
      f.show(progress: p)
      other.show(progress: p)
      func render() async throws {
        try await f.renderBarrier()
        try await other.renderBarrier()
      }
      func speech() -> [String] { f.announcements + other.announcements }
      try await render()
      p.totalJobsEnqueued = 20
      p.currentJobPlacement = .favorites()
      p.currentAssetFilename = "private.jpg"
      p.queue = .init(id: UUID(), writing: true)
      try await render()
      #expect(speech().count == 1)
      #expect(speech().contains { $0.contains("Favorites") })
      p.totalJobsCompleted = 5
      p.currentAssetFilename = "other.jpg"
      try await render()
      #expect(speech().count == 1)
      clock.advance(by: 0.2)
      try await render()
      #expect(speech().count == 2)
      p.totalJobsEnqueued = 40
      p.totalJobsCompleted = 10
      clock.advance(by: 0.2)
      try await render()
      #expect(speech().count == 2)
      p.queue.paused = true
      try await render()
      p.queue.writing = false
      try await render()
      #expect(speech().count == 4)
      #expect(speech().contains { $0.contains("Queue paused") })
      p.manualSummary = .init(completedCount: 10, failedCount: 1, failureMessage: "private.jpg")
      try await render()
      #expect(speech().filter { $0.contains("1 failed") }.count == 1)
      #expect(!speech().contains { $0.contains(".jpg") })
    }

    @Test func destinationDecisionShowsTheEntireRebuildAction() async throws {
      let f = await Fixture()
      defer { f.close() }
      let window = HostedViewHarness.makeWindow(
        contentRect: NSRect(x: -10000, y: -10000, width: 640, height: 480), styleMask: [.borderless]
      )
      window.contentView = NSHostingView(
        rootView:
          DestinationRecordRecoveryView(
            mode: .orphanedProgress, onRebuildComplete: {}, onUseAsIs: {}
          )
          .photoExportEnvironment(f.core)
          .environment(\.accessibilityEnabled, true))
      f.settingsWindow = window
      window.orderFront(nil)
      let title = "Rebuild Records from Destination"
      try #require(await observe(in: window) { NativeViewAccess.button(title, in: window) != nil })
      let button = try #require(NativeViewAccess.button(title, in: window))
      let frame = try #require(button.accessibilityFrame?())
      let label = (title as NSString).size(withAttributes: [
        .font: NSFont.systemFont(ofSize: NSFont.systemFontSize)
      ])
      #expect(frame.width >= label.width)
    }

    @Test func oldMenuResumeCannotActOnTheNextReadyQueue() async {
      let f = await Fixture()
      defer { f.close() }
      let m = f.manager
      let batch = UUID()
      m.progressState.queue.id = batch
      m.recovery.hold(.offline)
      m.recovery.show(.ready)
      var count = 0
      let command = QueueActions(
        pauseTitle: "Resume", pause: { count += 1 }, details: nil, stop: nil)
      let saved = command.boundToRecovery(m, batch: batch)
      saved.pause?()
      #expect(count == 1)
      m.recovery.release()
      m.progressState.queue.id = UUID()
      m.recovery.hold(.offline)
      m.recovery.show(.ready)
      saved.pause?()
      #expect(count == 1)
      m.progressState.queue.id = batch
      saved.pause?()
      #expect(count == 1)
    }

    @Test func recoveryIdentifiesTheFolderAndKeepsEarlierFailuresVisible() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.seedFailure()
      let p = f.manager.progressState
      let request = try #require(p.requests.first)
      request.admit(jobs: 2, alreadyComplete: 0, deferred: 0)
      p.queue.id = request.batchID
      p.queue.destination = URL(fileURLWithPath: "/Backup")
      p.queue.held = true
      p.flushPresentation()
      f.manager.recovery.original = RecoveryFolder(
        volume: "A", file: 14, bytes: 0,
        device: .init(
          root: URL(fileURLWithPath: "/"), local: true, internalDisk: true,
          removable: false, ejectable: false))
      f.show(initialSize: CGSize(width: 800, height: 160))
      try await f.renderBarrier()
      f.manager.recovery.hold(.offline)
      f.manager.recovery.show(.offline)
      try await f.renderBarrier()
      let window = try #require(f.window)
      for title in ["Check Again", "Details", "Locate Folder…", "Stop Queue…"] {
        let button = try #require(NativeViewAccess.button(title, in: window))
        #expect(button.isAccessibilityEnabled?() == true)
      }
      let details = try #require(NativeViewAccess.button("Details", in: window))
      let frame = try #require(details.accessibilityFrame?())
      #expect(frame.height >= 30)
      #expect(contains("Backup · Folder unavailable · 2 items remain · 1 failed", in: f))
      #expect(f.announcements.filter { $0.contains("Folder unavailable") }.count == 1)
      #expect(NativeViewAccess.button("Resume", in: window) == nil)
    }

    @Test func terminalActionsHaveFullSizeTargets() async throws {
      let f = await Fixture()
      defer { f.close() }
      f.seedFailure()
      let p = f.manager.progressState
      f.manager.lastExport.finish(p.requests)
      p.manualSummary = .init(completedCount: 1, failedCount: 1, failureMessage: nil)
      f.show()
      let window = try #require(f.window)
      try #require(
        await observe(in: window) { NativeViewAccess.button("Dismiss", in: window) != nil })
      for title in ["View Summary", "Dismiss"] {
        let button = try #require(NativeViewAccess.button(title, in: window))
        let frame = try #require(button.accessibilityFrame?())
        #expect(frame.height >= 30, "\(title) height: \(frame.height)")
      }
    }

    @Test(arguments: [false, true])
    func openDetailsKeepsResultVisibleAcrossCompletion(failed: Bool) async throws {
      let f = await Fixture()
      defer { f.close() }
      let progress = f.manager.progressState
      let job = f.manager.queuedTestJob("held", placement: .timeline(year: 2026, month: 9))
      f.manager.queueCoordinator.enqueue([job])
      progress.totalJobsCompleted = 0
      progress.requests = [job.request]
      progress.queue.id = job.request.batchID
      f.show()
      let window = try #require(f.window)
      try #require(
        await observe(in: window) {
          NativeViewAccess.button("Details", in: window) != nil
        })
      let button = try #require(NativeViewAccess.button("Details", in: window))
      let frame = try #require(button.accessibilityFrame?())
      #expect(frame.height >= 30, "Details height: \(frame.height)")
      #expect(button.accessibilityPerformPress?() == true)
      try #require(await observe(in: window) { f.counter.count(for: "details-open") > 0 })
      let panel = try #require(
        NSApp.windows.first {
          NativeViewAccess.containsText("Export queue", in: $0)
            && NativeViewAccess.button("Close", in: $0) != nil
        })
      let close = try #require(NativeViewAccess.button("Close", in: panel))
      let effects = ExportJobEffects()
      if failed { effects.failures.insert(.original) } else { effects.wrote = true }
      job.request.settle(effects)
      f.manager.lastExport.finish([job.request])
      progress.totalJobsCompleted = progress.totalJobsEnqueued
      progress.manualSummary = .init(
        completedCount: 1, failedCount: failed ? 1 : 0, failureMessage: nil)
      progress.flushPresentation()
      try await f.renderBarrier()
      let result = try #require(f.manager.lastExport.current("A"))
      try #require(
        await observe(in: panel) {
          NativeViewAccess.containsText(result.title, in: panel)
        })
      #expect(NativeViewAccess.button("Close", in: panel) === close)
      #expect(progress.manualSummary?.isDismissed == false)
      #expect(f.counter.count(for: "details-closed") == 0)
      progress.requests = []
      progress.flushPresentation()
      try #require(await observe(in: window) { f.counter.count(for: "details-closed") > 0 })
    }

    @Test func deferredItemsKeepMatchedResultVisible() async throws {
      let f = await Fixture()
      defer { f.close() }
      let request = ExportRequest(
        batchID: UUID(), source: .manual, generation: 1, store: .timeline,
        destinationID: "A", root: f.manager.exportDestination.selectedFolderURL,
        settings: .init(selection: .edited))
      request.admit(jobs: 1, alreadyComplete: 0, deferred: 1)
      request.finishScan(failed: false)
      let effects = ExportJobEffects()
      effects.wrote = true
      request.settle(effects)
      let progress = f.manager.progressState
      progress.requests = [request]
      f.manager.lastExport.finish([request])
      progress.manualSummary = .init(completedCount: 1, failedCount: 0, failureMessage: nil)
      f.show()
      try await f.renderBarrier()
      #expect(progress.manualSummary?.isDismissed == false)
      #expect(contains("Export incomplete", in: f))
    }

    /// The count is shown once, with the saved result or without it, until it is dismissed.
    @Test(arguments: [false, true])
    func missingLocationsStayVisible(withReport: Bool) async throws {
      let f = await Fixture()
      defer { f.close() }
      let progress = f.manager.progressState
      if withReport {
        let request = ExportRequest(
          batchID: UUID(), source: .manual, generation: 1, store: .timeline,
          destinationID: "A", root: f.manager.exportDestination.selectedFolderURL,
          settings: .init(selection: .edited))
        request.admit(jobs: 1, alreadyComplete: 0, deferred: 0)
        request.finishScan(failed: false)
        let effects = ExportJobEffects()
        effects.wrote = true
        effects.missingLocation = true
        request.settle(effects)
        progress.requests = [request]
        f.manager.lastExport.finish([request])
      }
      progress.manualSummary = .init(
        completedCount: 1, failedCount: 0, failureMessage: nil, missingLocationCount: 1)
      f.show(successDelay: {})
      // Without a saved result, the headline includes the count.
      let missing = "1 location couldn’t be added"
      let shown = withReport ? missing : "Export complete · \(missing)"
      #expect(await observe { contains(shown, in: f) })
      try await f.renderBarrier()
      #expect(progress.manualSummary?.isDismissed == false)
    }

    @Test func successExpiryHidesCompletedSummary() async throws {
      let f = await Fixture()
      let expiry = AsyncCheckpoint()
      try await withCleanup {
        f.manager.progressState.manualSummary = ManualExportSummary(
          completedCount: 3, failedCount: 0, failureMessage: nil)
        f.show(successDelay: { await expiry.enter() })
        let shown = await observe {
          contains("Export complete", in: f)
        }
        try #require(shown)
        try #require(await reached(expiry))
        await expiry.releaseAll()
        let hidden = await observe {
          f.window.map { NativeViewAccess.button("Dismiss", in: $0) == nil } == true
        }
        #expect(hidden)
        #expect(!contains("Export queue · 3 of 3 items", in: f))
        #expect(f.manager.progressState.totalJobsCompleted == 3)
      } cleanup: {
        await expiry.releaseAll()
        f.close()
      }
    }

    @Test func oldSuccessExpiryCannotDismissNewFailure() async throws {
      let f = await Fixture()
      let expiry = AsyncCheckpoint()
      try await withCleanup {
        let success = ManualExportSummary(completedCount: 3, failedCount: 0, failureMessage: nil)
        f.manager.progressState.manualSummary = success
        f.show(successDelay: { await expiry.enter() })
        try #require(await reached(expiry))
        let failure = ManualExportSummary(completedCount: 3, failedCount: 1, failureMessage: nil)
        f.manager.progressState.manualSummary = failure
        await expiry.releaseAll()
        let oldFinished = await observe {
          f.counter.count(for: "progress-expiry-finished:\(success.id)") == 1
        }
        try #require(oldFinished)
        #expect(f.manager.progressState.manualSummary?.id == failure.id)
        #expect(f.manager.progressState.manualSummary?.isDismissed == false)
        let shown = await observe {
          contains("2 exported · 1 failed", in: f)
        }
        #expect(shown)
      } cleanup: {
        await expiry.releaseAll()
        f.close()
      }
    }

  }
#endif
