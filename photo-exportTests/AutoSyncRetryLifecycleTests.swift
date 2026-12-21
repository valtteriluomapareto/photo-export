import Foundation
import Testing

@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct AutoSyncRetryLifecycleTests {
  private func destination(_ id: String = "retry-A") -> DestinationSnapshot {
    DestinationSnapshot(stableId: id, fingerprint: nil, isAvailable: true, safety: .safe)
  }

  private func retryState(
    at date: Date, category: AutoSyncFailureCategory = .iCloudTransient,
    scope: AutoSyncRetryScopeKey = .timeline, assetId: String = "asset",
    variant: ExportVariant = .original
  ) -> AutoSyncRetryState {
    var retry = AutoSyncRetryState.empty
    retry.recordFailure(
      scope: scope, assetId: assetId, variant: variant,
      category: category, errorSignature: "network", at: date,
      nextEligibleAt: category.nextEligibleAt(attemptCount: 1, from: date))
    return retry
  }

  private func attach(
    _ manager: AutoSyncManager, _ builder: FakeAutoSyncEnvironmentBuilder,
    destinationId: String = "retry-A",
    scopes: AutoExportScopeSelection = AutoExportScopeSelection(timeline: true)
  ) {
    builder.userDefaults.set(true, forKey: AutoSyncManager.enabledDefaultsKey)
    builder.destination.subject.send(destination(destinationId))
    builder.scopes.subject.send(scopes)
    manager.attach(to: builder.environment)
  }

  @Test func retryAvailabilityFollowsScopeAndHold() {
    let builder = FakeAutoSyncEnvironmentBuilder()
    let auto = AutoSyncManager()
    #expect(auto.retryAvailability(for: .timeline) == .off)
    attach(auto, builder)
    #expect(auto.retryAvailability(for: .timeline) == .selected)
    auto.holdAfterManualStop()
    #expect(auto.retryAvailability(for: .timeline) == .held)
    #expect(auto.retryAvailability(for: .favorites) == .excluded)
    builder.scopes.subject.send(.init(timeline: false, favorites: true))
    #expect(auto.retryAvailability(for: .timeline) == .excluded)
    #expect(auto.retryAvailability(for: .favorites) == .held)
    auto.runNow()
    #expect(auto.retryAvailability(for: .favorites) == .selected)
  }

  /// Model either side of the token boundary at the Photos source seam. When a
  /// pre-Stop fetch already includes the insert, its follow-up has no delta.
  @Test(arguments: [false, true])
  func catchUpCrossingStopPreservesWork(consumedByFirst: Bool) async throws {
    let builder = FakeAutoSyncEnvironmentBuilder()
    let auto = AutoSyncManager()
    attach(auto, builder)
    let observed = builder.clock.now()
    let gate = AsyncCheckpoint()
    let fetch = Task { @MainActor in
      await gate.enter()
      builder.photos.push(
        .init(
          insertedLocalIdentifiers: consumedByFirst ? ["new"] : [], observedAt: observed))
    }
    let started = await gate.waitForEnter(count: 1)
    builder.clock.advance(by: 1)
    auto.holdAfterManualStop()
    builder.clock.advance(by: 1)
    let follow = PhotoLibraryPersistentChangeAdapter.PendingCatchUp(
      trigger: .observer, observedAt: builder.clock.now())
    await gate.releaseAll()
    await fetch.value
    #expect(started)
    builder.photos.push(
      .init(
        insertedLocalIdentifiers: consumedByFirst ? [] : ["new"], observedAt: follow.observedAt))
    #expect(
      builder.dirtyStore.load(destinationId: "retry-A").scope(.timeline).pendingAssetIds.contains(
        "new"))
    builder.clock.advance(by: 60)
    if consumedByFirst {
      #expect(auto.activeRunFanOutTask == nil)
      #expect(builder.exportRunner.receivedContexts.isEmpty)
      auto.runNow()
      builder.clock.advance(by: 0)
    }
    let run = try #require(auto.activeRunFanOutTask)
    await run.value
    #expect(builder.exportRunner.receivedContexts.count == 1)
  }

  @Test(arguments: [false, true])
  func manualStopKeepsAutomaticWorkButSuppressesOldTriggers(relaunch: Bool) async throws {
    let builder = FakeAutoSyncEnvironmentBuilder()
    var auto = AutoSyncManager()
    let h = await ExportManagerHarness(label: "ManualStop", destinationId: "retry-A")
    defer {
      h.manager.cancelAndClear()
      h.dest.cleanup()
      h.store.drainSynchronously()
      h.collectionStore.drainSynchronously()
      try? FileManager.default.removeItem(at: h.storeRoot)
    }
    let retry = retryState(at: builder.clock.now())
    try builder.retryStore.save(retry, destinationId: "retry-A")
    attach(auto, builder)
    let before = builder.clock.now()
    builder.photos.push(.init(insertedLocalIdentifiers: ["before"], observedAt: before))
    let stale = builder.clock.scheduledCallbacks
    h.manager.queueCoordinator.pause()
    h.photoLib.favoritesAssets = [TestAssetFactory.makeAsset(id: "photo")]
    h.manager.startExportFavorites()
    for task in h.manager.currentPreparationTasks { await task.value }
    builder.exportRunner.subject.send(
      .init(activeContext: nil, isManualActive: true, isAutoSyncActive: false))
    builder.clock.advance(by: 25)
    ExportCommands.cancel(h.manager, autoSync: auto)
    let stopped = try #require(await h.manager.lastExport.load("retry-A"))
    #expect(stopped.stopped && stopped.unfinished == 1)
    h.manager.progressState.notice = nil
    #expect(await h.manager.lastExport.load("retry-A") == stopped)
    builder.exportRunner.subject.send(.idle)
    #expect(auto.isEnabled && builder.userDefaults.bool(forKey: AutoSyncManager.enabledDefaultsKey))
    #expect(h.manager.queueCount == 0 && !h.manager.isPaused)
    if relaunch {
      auto = AutoSyncManager()
      auto.attach(to: builder.environment)
    }
    builder.destination.subject.send(destination("retry-B"))
    builder.destination.subject.send(destination())
    builder.photos.push(.init(insertedLocalIdentifiers: ["late"], observedAt: before))
    builder.clock.advance(by: 240)
    #expect(auto.state == .idle)
    #expect(builder.exportRunner.receivedContexts.isEmpty)
    #expect(
      builder.dirtyStore.load(destinationId: "retry-A").scope(.timeline).pendingAssetIds == [
        "before", "late",
      ])
    #expect(builder.retryStore.load(destinationId: "retry-A") == retry)
    if relaunch {
      auto.runNow()
    } else {
      builder.photos.push(.init(insertedLocalIdentifiers: ["new"], observedAt: builder.clock.now()))
    }
    for callback in stale { callback() }
    #expect(auto.activeRunFanOutTask == nil)
    builder.clock.advance(by: 30)
    // An overdue retry can schedule its immediate run on the next timer turn.
    builder.clock.advance(by: 0)
    let run = try #require(auto.activeRunFanOutTask)
    await run.value
    #expect(builder.exportRunner.receivedContexts.count == 1)
  }

  @Test(arguments: [false, true])
  func onlyNewWorkReleasesAStopWhileDestinationIsValidating(newWork: Bool) async throws {
    let builder = FakeAutoSyncEnvironmentBuilder()
    var auto = AutoSyncManager()
    attach(auto, builder)
    let before = builder.clock.now()
    auto.holdAfterManualStop()
    builder.destination.subject.send(.none)
    auto = AutoSyncManager()
    auto.attach(to: builder.environment)
    builder.clock.advance(by: 10)
    builder.photos.push(.init(insertedLocalIdentifiers: ["late"], observedAt: before))
    builder.photos.push(.init(deletedLocalIdentifiers: ["gone"], observedAt: builder.clock.now()))
    if newWork {
      builder.photos.push(.init(insertedLocalIdentifiers: ["new"], observedAt: builder.clock.now()))
    }
    builder.destination.subject.send(destination())
    builder.clock.advance(by: 120)
    if newWork {
      let run = try #require(auto.activeRunFanOutTask)
      await run.value
    }
    #expect(builder.exportRunner.receivedContexts.count == (newWork ? 1 : 0))
  }

  private func failureSummary(at date: Date, signature: String = "network") -> ExportRunSummary {
    let failure = ExportRunFailureDetail(
      assetId: "asset", placement: .timeline(year: 2026, month: 9),
      variant: .original, category: .iCloudTransient,
      errorSignature: signature, localizedDescription: "Temporary network error", failedAt: date)
    return ExportRunSummary(
      context: ExportRunContext(
        source: .autoSync, visibility: .background,
        scope: .timelineFullLibrary, selection: .edited),
      endedAt: date, enqueuedCount: 1, completedCount: 0,
      failedCount: 1, skippedCount: 0, cancelReason: nil,
      result: .failed, failures: [failure])
  }

  @Test
  func failedRunRetriesAtBackoffWithoutAnotherExternalEvent() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    attach(manager, builder)
    builder.exportRunner.nextRunSummary = failureSummary(
      at: builder.clock.now().addingTimeInterval(10))

    builder.clock.advance(by: 10)
    let firstTask = try #require(manager.activeRunFanOutTask)
    await firstTask.value
    let first = try #require(
      builder.retryStore.load(destinationId: "retry-A").entry(
        scope: .timeline, assetId: "asset", variant: .original))
    #expect(first.attemptCount == 1)
    #expect(first.nextEligibleAt == builder.clock.now().addingTimeInterval(30))

    builder.clock.advance(by: 29)
    #expect(builder.exportRunner.receivedContexts.count == 1)
    builder.exportRunner.nextRunSummary = failureSummary(
      at: builder.clock.now().addingTimeInterval(1))
    builder.clock.advance(by: 1)
    #expect(builder.exportRunner.receivedContexts.count == 1)
    builder.clock.advance(by: 0)  // Run the zero-delay retry debounce.
    let secondTask = try #require(manager.activeRunFanOutTask)
    await secondTask.value
    #expect(builder.exportRunner.receivedContexts.count == 2)
    #expect(builder.exportRunner.receivedContexts[1].reason == .retryBackoff)
    let second = try #require(
      builder.retryStore.load(destinationId: "retry-A").entry(
        scope: .timeline, assetId: "asset", variant: .original))
    #expect(second.attemptCount == 2)
    #expect(second.nextEligibleAt == builder.clock.now().addingTimeInterval(120))
  }

  @Test
  func dueRetryWaitsForOwnedFanOutIncludingBetweenScopes() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    let gate = AsyncCheckpoint()
    var fanOuts: [Task<Void, Never>] = []
    try await withCleanup {
      builder.exportRunner.gateForInvocation = { index in index == 2 ? gate : nil }
      let failureAt = builder.clock.now().addingTimeInterval(-18)
      try builder.retryStore.save(retryState(at: failureAt), destinationId: "retry-A")
      attach(manager, builder, scopes: AutoExportScopeSelection(timeline: true, favorites: true))

      builder.clock.advance(by: 10)
      await gate.waitForEnter(count: 1)
      let firstTask = try #require(manager.activeRunFanOutTask)
      fanOuts.append(firstTask)
      #expect(
        builder.exportRunner.receivedContexts.map(\.scope) == [
          .timelineFullLibrary, .favoritesFull,
        ])
      // Simulate the idle publication between per-scope exports. Manager ownership,
      // not the runner's current-state mirror, must prevent an overlapping retry.
      builder.exportRunner.subject.send(.idle)
      builder.clock.advance(by: 2)  // Eligibility at t=12 while scope 2 is parked.
      #expect(builder.exportRunner.receivedContexts.count == 2)
      await gate.release()
      await firstTask.value
      builder.clock.advance(by: 0)
      let secondTask = try #require(manager.activeRunFanOutTask)
      fanOuts.append(secondTask)
      await secondTask.value
      #expect(builder.exportRunner.receivedContexts.count == 4)
      #expect(builder.exportRunner.receivedContexts[2].reason == .retryBackoff)
      builder.clock.advance(by: 0)
      #expect(builder.exportRunner.receivedContexts.count == 4)
    } cleanup: {
      await gate.releaseAll()
      if let current = manager.activeRunFanOutTask { fanOuts.append(current) }
      for task in fanOuts { _ = await finished(task) }
    }
  }

  @Test
  func matchedCompletionPrunesOnlyVariantsThatAreDone() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    let firstGate = AsyncCheckpoint()
    var fanOuts: [Task<Void, Never>] = []
    try await withCleanup {
      builder.exportRunner.gateForInvocation = { index in index == 1 ? firstGate : nil }
      let failedAt = builder.clock.now()
      var retry = retryState(at: failedAt)
      retry.recordFailure(
        scope: .timeline, assetId: "asset", variant: .edited,
        category: .iCloudTransient, errorSignature: "network", at: failedAt,
        nextEligibleAt: failedAt.addingTimeInterval(30))
      try builder.retryStore.save(retry, destinationId: "retry-A")
      attach(manager, builder)
      builder.clock.advance(by: 10)
      await firstGate.waitForEnter(count: 1)
      let task = try #require(manager.activeRunFanOutTask)
      fanOuts.append(task)
      builder.exportRunner.retryVariantDone = { _, _, variant in variant == .original }
      await firstGate.release()
      await task.value

      let remaining = builder.retryStore.load(destinationId: "retry-A")
      #expect(remaining.entry(scope: .timeline, assetId: "asset", variant: .original) == nil)
      #expect(remaining.entry(scope: .timeline, assetId: "asset", variant: .edited) != nil)
    } cleanup: {
      await firstGate.releaseAll()
      if let current = manager.activeRunFanOutTask { fanOuts.append(current) }
      for task in fanOuts { _ = await finished(task) }
    }
  }

  @Test
  func retryDueDuringManualRunWaitsUntilManualFinishes() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    try builder.retryStore.save(retryState(at: builder.clock.now()), destinationId: "retry-A")
    attach(manager, builder)
    builder.clock.advance(by: 10)
    let launchTask = try #require(manager.activeRunFanOutTask)
    await launchTask.value

    let manual = ExportRunContext(
      source: .manual, visibility: .userVisible,
      scope: .timelineFullLibrary, selection: .edited)
    builder.exportRunner.subject.send(
      ExportRunState(
        activeContext: manual, isManualActive: true, isAutoSyncActive: false))
    builder.clock.advance(by: 20)
    #expect(builder.exportRunner.receivedContexts.count == 1)
    builder.exportRunner.subject.send(.idle)
    builder.clock.advance(by: 0)
    let retryTask = try #require(manager.activeRunFanOutTask)
    await retryTask.value
    #expect(builder.exportRunner.receivedContexts.last?.reason == .retryBackoff)
  }

  @Test
  func retryDueDuringImportWaitsUntilImportFinishes() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    try builder.retryStore.save(retryState(at: builder.clock.now()), destinationId: "retry-A")
    attach(manager, builder)
    builder.clock.advance(by: 10)
    let launchTask = try #require(manager.activeRunFanOutTask)
    await launchTask.value

    builder.importing.subject.send(true)
    builder.clock.advance(by: 20)
    #expect(builder.exportRunner.receivedContexts.count == 1)
    builder.importing.subject.send(false)
    builder.clock.advance(by: 0)
    let retryTask = try #require(manager.activeRunFanOutTask)
    await retryTask.value
    #expect(builder.exportRunner.receivedContexts.last?.reason == .retryBackoff)
  }

  @Test func disabledAndUnknownScopeEntriesDoNotArmRetryTimer() throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    var retry = retryState(at: builder.clock.now())
    let unknown = try #require(retry.entriesByPlacement["timeline"]?["asset"])
    retry.entriesByPlacement["future-scope"] = ["asset": unknown]
    retry.entriesByPlacement.removeValue(forKey: "timeline")
    try builder.retryStore.save(retry, destinationId: "retry-A")
    attach(manager, builder)
    #expect(builder.clock.pendingCount == 1)  // Only app-launch debounce.
    manager.setEnabled(false)
    #expect(builder.clock.pendingCount == 0)
    builder.clock.advance(by: 60)
    #expect(builder.exportRunner.receivedContexts.isEmpty)
  }

  /// Guard: neither a hard failure nor an unreachable destination arms a retry timer.
  @Test(
    arguments: [
      AutoSyncFailureCategory.destinationPermission, .destinationUnavailable,
    ])
  func hardFailureHasNoAutomaticRetryLoop(category: AutoSyncFailureCategory) async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    try builder.retryStore.save(
      retryState(at: builder.clock.now(), category: category),
      destinationId: "retry-A")
    attach(manager, builder)
    #expect(builder.clock.pendingCount == 1)  // App-launch, no retry timer.
    builder.clock.advance(by: 10)
    let task = try #require(manager.activeRunFanOutTask)
    await task.value
    builder.clock.advance(by: 3600)
    #expect(builder.exportRunner.receivedContexts.count == 1)
    #expect(builder.clock.pendingCount == 0)
  }

  @Test
  func destinationSwitchBackToARearmsOnlyAsRetryTimer() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    try builder.retryStore.save(retryState(at: builder.clock.now()), destinationId: "retry-A")
    attach(manager, builder)
    builder.destination.subject.send(destination("retry-B"))
    builder.destination.subject.send(destination("retry-A"))

    builder.clock.advance(by: 3)
    let selectedTask = try #require(manager.activeRunFanOutTask)
    await selectedTask.value
    #expect(builder.exportRunner.receivedContexts.count == 1)
    builder.clock.advance(by: 26)
    #expect(builder.exportRunner.receivedContexts.count == 1)
    builder.clock.advance(by: 1)
    builder.clock.advance(by: 0)
    let retryTask = try #require(manager.activeRunFanOutTask)
    await retryTask.value
    #expect(builder.exportRunner.receivedContexts.count == 2)
    #expect(builder.exportRunner.receivedContexts[1].reason == .retryBackoff)
  }

  @Test
  func changedFailureCategoryOrSignatureRestartsBackoffAtFirstAttempt() async throws {
    for changedPart in ["category", "signature"] {
      let manager = AutoSyncManager()
      let builder = FakeAutoSyncEnvironmentBuilder()
      var retry = AutoSyncRetryState.empty
      let priorCategory: AutoSyncFailureCategory =
        changedPart == "category" ? .photoKitTransient : .iCloudTransient
      let priorSignature = changedPart == "signature" ? "old-network" : "network"
      for _ in 0..<3 {
        retry.recordFailure(
          scope: .timeline, assetId: "asset", variant: .original,
          category: priorCategory, errorSignature: priorSignature,
          at: builder.clock.now(), nextEligibleAt: nil)
      }
      try builder.retryStore.save(retry, destinationId: "retry-A")
      attach(manager, builder)
      builder.exportRunner.nextRunSummary = failureSummary(
        at: builder.clock.now().addingTimeInterval(10))
      builder.clock.advance(by: 10)
      let task = try #require(manager.activeRunFanOutTask)
      await task.value

      let entry = try #require(
        builder.retryStore.load(destinationId: "retry-A").entry(
          scope: .timeline, assetId: "asset", variant: .original))
      #expect(entry.attemptCount == 1)
      #expect(entry.nextEligibleAt == builder.clock.now().addingTimeInterval(30))
    }
  }

  @Test
  func pruningPreservesUnknownStoredScopeAndVariantEntries() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    var retry = retryState(at: builder.clock.now())
    let known = try #require(
      retry.entry(
        scope: .timeline, assetId: "asset", variant: .original))
    retry.entriesByPlacement["future-scope"] = ["asset": ["original": known]]
    retry.entriesByPlacement["timeline"]?["asset"]?["future-variant"] = known
    try builder.retryStore.save(retry, destinationId: "retry-A")
    builder.exportRunner.retryVariantDone = { _, _, _ in true }
    attach(manager, builder)
    builder.clock.advance(by: 10)
    let task = try #require(manager.activeRunFanOutTask)
    await task.value

    let stored = builder.retryStore.load(destinationId: "retry-A")
    #expect(stored.entry(scope: .timeline, assetId: "asset", variant: .original) == nil)
    #expect(stored.entriesByPlacement["timeline"]?["asset"]?["future-variant"] == known)
    #expect(stored.entriesByPlacement["future-scope"]?["asset"]?["original"] == known)
    #expect(builder.clock.pendingCount == 0)
  }

  @Test func legacyRetryEntryWithoutDeadlineDecodesAndDoesNotSchedule() throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    var retry = AutoSyncRetryState.empty
    retry.recordFailure(
      scope: .timeline, assetId: "legacy", variant: .original,
      category: .iCloudTransient, errorSignature: "legacy-network",
      at: builder.clock.now(), nextEligibleAt: nil)
    let legacyBytes = try JSONEncoder().encode(retry)
    let legacyJSON = try #require(String(bytes: legacyBytes, encoding: .utf8))
    #expect(!legacyJSON.contains("nextEligibleAt"))
    let decoded = try JSONDecoder().decode(AutoSyncRetryState.self, from: legacyBytes)
    #expect(
      decoded.entry(scope: .timeline, assetId: "legacy", variant: .original)?
        .nextEligibleAt == nil)
    try builder.retryStore.save(decoded, destinationId: "retry-A")
    attach(manager, builder)
    #expect(builder.clock.pendingCount == 1)  // App-launch only.
  }

  @Test func earliestSelectedRetryDeadlineWinsAndConsumedEntryCannotLoop() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    var state = AutoSyncReducer.State.initial
    state.enabled = true
    state.destination = destination()
    state.scopeSelection = AutoExportScopeSelection(timeline: true, favorites: true)
    state.current = .idle
    var retry = AutoSyncRetryState.empty
    retry.recordFailure(
      scope: .timeline, assetId: "early", variant: .original,
      category: .iCloudTransient, errorSignature: "early", at: now,
      nextEligibleAt: now.addingTimeInterval(30))
    retry.recordFailure(
      scope: .favorites, assetId: "late", variant: .original,
      category: .iCloudTransient, errorSignature: "late", at: now,
      nextEligibleAt: now.addingTimeInterval(120))
    let (armed, armEffects) = AutoSyncReducer.reduce(
      .retryStateChanged(destinationId: "retry-A", retryState: retry), in: state, now: now)
    #expect(armEffects == [.scheduleRetryTimer(fireAt: now.addingTimeInterval(30))])

    let fireAt = now.addingTimeInterval(30)
    let (fired, effects) = AutoSyncReducer.reduce(
      .retryTimerFired, in: armed, now: fireAt)
    #expect(effects.contains(.scheduleDebounce(.retryBackoff, fireAt: fireAt)))
    #expect(effects.contains(.scheduleRetryTimer(fireAt: now.addingTimeInterval(120))))
    let (_, unchangedEffects) = AutoSyncReducer.reduce(
      .retryStateChanged(destinationId: "retry-A", retryState: retry), in: fired, now: fireAt)
    #expect(unchangedEffects.isEmpty)
  }

  @Test func legacyManualIdleTransitionRequestsCurrentDestinationPruning() {
    let now = Date(timeIntervalSince1970: 1_700_000_000)
    var state = AutoSyncReducer.State.initial
    state.enabled = true
    state.destination = destination("retry-B")
    state.scopeSelection = AutoExportScopeSelection(timeline: true)
    state.current = .waiting(.manualExportActive)
    state.exportRunState = ExportRunState(
      activeContext: nil, isManualActive: true, isAutoSyncActive: false)

    let (_, effects) = AutoSyncReducer.reduce(
      .exportRunStateChanged(.idle), in: state, now: now)
    #expect(effects.contains(.pruneDoneRetryEntries(destinationId: "retry-B")))
  }

  @Test
  func staleACompletionAfterSwitchNeverQueriesBRecordsForPruning() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    let oldGate = AsyncCheckpoint()
    var fanOuts: [Task<Void, Never>] = []
    try await withCleanup {
      builder.exportRunner.gateForInvocation = { index in index == 1 ? oldGate : nil }
      let bRetry = retryState(at: builder.clock.now())
      try builder.retryStore.save(bRetry, destinationId: "retry-B")
      var queryCount = 0
      builder.exportRunner.retryVariantDone = { _, _, _ in
        queryCount += 1
        return true
      }
      attach(manager, builder)
      builder.clock.advance(by: 10)
      await oldGate.waitForEnter(count: 1)
      let oldTask = try #require(manager.activeRunFanOutTask)
      fanOuts.append(oldTask)

      builder.destination.subject.send(destination("retry-B"))
      await oldGate.release()
      await oldTask.value
      #expect(queryCount == 0)
      #expect(builder.retryStore.load(destinationId: "retry-B") == bRetry)
      #expect(manager.currentRetryState == bRetry)
    } cleanup: {
      await oldGate.releaseAll()
      if let current = manager.activeRunFanOutTask { fanOuts.append(current) }
      for task in fanOuts { _ = await finished(task) }
    }
  }

  /// The real runner ends an automatic run when Auto Export is turned off; this fake keeps
  /// it running to cover the defensive guard against a late runner after re-enabling.
  @Test
  func rapidReenableWaitsForOldRunnerThenStartsDueRetry() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    let gate = AsyncCheckpoint()
    var fanOuts: [Task<Void, Never>] = []
    try await withCleanup {
      builder.exportRunner.gateForInvocation = { index in index == 1 ? gate : nil }
      try builder.retryStore.save(retryState(at: builder.clock.now()), destinationId: "retry-A")
      attach(manager, builder)
      builder.clock.advance(by: 10)
      await gate.waitForEnter(count: 1)
      let oldTask = try #require(manager.activeRunFanOutTask)
      fanOuts.append(oldTask)
      let context = try #require(builder.exportRunner.receivedContexts.first)
      builder.exportRunner.subject.send(
        ExportRunState(
          activeContext: context, isManualActive: false, isAutoSyncActive: true))
      manager.setEnabled(false)
      manager.setEnabled(true)
      builder.clock.advance(by: 20)
      builder.clock.advance(by: 0)
      #expect(manager.activeRunFanOutTask == nil)
      #expect(builder.exportRunner.receivedContexts.count == 1)
      await gate.releaseAll()
      await oldTask.value
      builder.exportRunner.subject.send(.idle)
      builder.clock.advance(by: 0)
      let retryTask = try #require(manager.activeRunFanOutTask)
      fanOuts.append(retryTask)
      await retryTask.value
      #expect(builder.exportRunner.receivedContexts.count == 2)
      #expect(builder.exportRunner.receivedContexts.last?.reason == .retryBackoff)
    } cleanup: {
      await gate.releaseAll()
      if let current = manager.activeRunFanOutTask { fanOuts.append(current) }
      for task in fanOuts { _ = await finished(task) }
    }
  }

  // MARK: - Auto Export eligibility

  /// `ExportManager`'s eligibility check forwards here; it reads the current destination's
  /// retry state, so the wiring is exercised without the app.
  @Test func eligibilityReadsTheCurrentDestinationsRetryState() throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    let now = builder.clock.now()
    let album = ExportPlacement(
      kind: .album, id: "album:1", displayName: "Trip", collectionLocalIdentifier: "1",
      relativePath: "Collections/Albums/Trip/", createdAt: now)
    var retry = AutoSyncRetryState.empty
    func record(
      _ assetId: String, _ category: AutoSyncFailureCategory, deadline: Date?,
      scope: AutoSyncRetryScopeKey = .timeline
    ) {
      retry.recordFailure(
        scope: scope, assetId: assetId, variant: .original, category: category,
        errorSignature: "sig", at: now.addingTimeInterval(-60), nextEligibleAt: deadline)
    }
    record("unreachable", .destinationUnavailable, deadline: nil)
    record("denied", .destinationPermission, deadline: nil)
    record("backing-off", .iCloudTransient, deadline: now.addingTimeInterval(30))
    record("due", .iCloudTransient, deadline: now)
    record(
      "album-denied", .destinationPermission, deadline: nil,
      scope: AutoSyncManager.retryScopeKey(for: album))
    try builder.retryStore.save(retry, destinationId: "retry-A")
    attach(manager, builder)
    defer { manager.setEnabled(false) }

    let timeline = ExportPlacement.timeline(year: 2026, month: 9)
    func eligible(_ assetId: String, _ placement: ExportPlacement = timeline) -> Bool {
      manager.isAutoSyncEligible(
        assetId: assetId, placement: placement, variant: .original, now: now)
    }
    #expect(eligible("unreachable"))
    #expect(!eligible("denied"))
    #expect(!eligible("backing-off"))
    #expect(eligible("due"))
    #expect(eligible("never-failed"))
    #expect(!eligible("album-denied", album))
    #expect(eligible("album-denied"), "A failure in an album does not hold the timeline")
    #expect(
      manager.isAutoSyncEligible(
        assetId: "denied", placement: timeline, variant: .edited, now: now))
  }

  /// A legacy ENOENT entry stored as Destination Unavailable is retried by the next run.
  /// Failing again with ENOENT, it becomes an unknown failure on its own backoff.
  @Test
  func legacyUnavailableEntryRetriesAndAMissingFileStartsBackoff() async throws {
    let manager = AutoSyncManager()
    let builder = FakeAutoSyncEnvironmentBuilder()
    let start = builder.clock.now()
    var legacy = AutoSyncRetryState.empty
    for _ in 0..<3 {
      legacy.recordFailure(
        scope: .timeline, assetId: "asset", variant: .original,
        category: .destinationUnavailable, errorSignature: "NSPOSIXErrorDomain:\(ENOENT)",
        at: start.addingTimeInterval(-600), nextEligibleAt: nil)
    }
    try builder.retryStore.save(legacy, destinationId: "retry-A")
    attach(manager, builder)
    defer { manager.setEnabled(false) }
    let placement = ExportPlacement.timeline(year: 2026, month: 9)
    #expect(
      manager.isAutoSyncEligible(
        assetId: "asset", placement: placement, variant: .original, now: start))

    let failedAt = start.addingTimeInterval(10)
    let signal = AutoSyncFailureCategory.classify(
      NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT)))
    builder.exportRunner.nextRunSummary = ExportRunSummary(
      context: ExportRunContext(
        source: .autoSync, visibility: .background, scope: .timelineFullLibrary,
        selection: .edited),
      endedAt: failedAt, enqueuedCount: 1, completedCount: 1, failedCount: 1, skippedCount: 0,
      cancelReason: nil, result: .failed,
      failures: [
        ExportRunFailureDetail(
          assetId: "asset", placement: placement, variant: .original,
          category: signal.category, errorSignature: signal.errorSignature,
          localizedDescription: signal.localizedDescription, failedAt: failedAt)
      ])
    builder.clock.advance(by: 10)
    let task = try #require(manager.activeRunFanOutTask)
    await task.value

    let entry = try #require(
      builder.retryStore.load(destinationId: "retry-A").entry(
        scope: .timeline, assetId: "asset", variant: .original))
    #expect(entry.category == .unknown)
    #expect(entry.attemptCount == 1)
    #expect(entry.nextEligibleAt == failedAt.addingTimeInterval(30))
    #expect(
      !manager.isAutoSyncEligible(
        assetId: "asset", placement: placement, variant: .original, now: failedAt))
  }
}
