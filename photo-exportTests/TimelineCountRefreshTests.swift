import Combine
import Foundation
import Testing

@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct TimelineCountRefreshTests {
  @Test func emptyMonthMustBeCurrentBeforeYearCanBeComplete() async throws {
    let dir = TestScratch.directory("SidebarEmptyMonth")
    let store = ExportRecordStore(baseDirectoryURL: dir)
    defer {
      store.drainSynchronously()
      try? FileManager.default.removeItem(at: dir)
    }
    await store.configureAndWait(for: "A")
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service)
    let date = Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 12))!
    service.assetsByYearMonth["2025-1"] = [
      TestAssetFactory.makeAsset(id: "one", creationDate: date)
    ]
    store.markExported(
      assetId: "one", year: 2025, month: 1, relPath: "2025/01/",
      filename: "one.jpg", exportedAt: date)
    store.flushPendingNotifications()
    let revision = library.libraryRevision
    func year(_ february: TimelineSidebarCounts.MonthCounts?) -> CoverageGroup {
      .timeline(
        year: 2025, months: [1: .init(total: 1, revision: revision), 2: february],
        total: 1, store: store, library: library)
    }
    let complete = year(.init(total: 0, revision: revision))
    await complete.load()
    #expect(complete.result().complete)
    #expect(year(nil).result().exported == nil)
    let stale = year(.init(total: 0, revision: revision - 1)).result()
    #expect(stale.exported == nil)
    #expect(!stale.unavailable)
    let failed = year(.init(total: 0, revision: revision, failed: true)).result()
    #expect(failed.unavailable)
    #expect(!failed.complete)
    #expect(year(.init(total: 0, revision: revision)).result().complete)
  }

  @Test func lateRefreshCannotReplaceNewerCounts() async throws {
    let service = FakePhotoLibraryService()
    let loader = TimelineSidebarCounts(service: service)
    service.cachedCountOverride = { _, _ in 1 }
    await loader.loadCounts(forYears: [2025], revision: 1)
    let gate = AsyncCheckpoint()
    service.cachedCountOverride = { scope, _ in
      if scope == .timeline(year: 2025, month: 1) { await gate.enter() }
      return 1
    }
    let old = Task { await loader.loadCounts(forYears: [2025, 2024], revision: 2) }
    await gate.waitForEnter(count: 1)
    #expect(loader.countsByYearMonth["2025-1"] == .init(total: 1, revision: 1))
    service.cachedCountOverride = { _, _ in 2 }
    await loader.loadCounts(forYears: [2025], revision: 3)
    await gate.releaseAll()
    await old.value
    #expect(loader.countsByYearMonth["2025-1"] == .init(total: 2, revision: 3))
    #expect(loader.countsByYearMonth["2024-1"] == nil)
  }

  @Test func invalidatedMonthRetainsOnlyItsOldRevisionAndCanRecover() async throws {
    let service = FakePhotoLibraryService()
    let loader = TimelineSidebarCounts(service: service)
    service.cachedCountOverride = { _, _ in 1 }
    await loader.loadCounts(forYears: [2025], revision: 1)
    let gate = AsyncCheckpoint()
    let cache = CollectionCountCache()
    service.cachedCountOverride = { scope, _ in
      guard scope == .timeline(year: 2025, month: 1) else { return 2 }
      return try await cache.count(for: "January") {
        await gate.enter()
        return 2
      }
    }
    let refresh = Task { await loader.loadCounts(forYears: [2025], revision: 2) }
    await gate.waitForEnter(count: 1)
    await cache.invalidateAll()
    await gate.releaseAll()
    await refresh.value
    #expect(loader.countsByYearMonth["2025-1"] == .init(total: 1, revision: 1))
    #expect(loader.countsByYearMonth["2025-2"] == .init(total: 2, revision: 2))
    service.cachedCountOverride = { _, _ in 2 }
    await loader.loadCounts(forYears: [2025], revision: 3)
    #expect(loader.countsByYearMonth["2025-1"] == .init(total: 2, revision: 3))
  }

  @Test func identicalRefreshDoesNotPublish() async {
    let service = FakePhotoLibraryService()
    service.cachedCountOverride = { _, adjusted in adjusted ? 0 : 1 }
    let loader = TimelineSidebarCounts(service: service)
    await loader.loadCounts(forYears: [2025])
    let probe = ObservationProbe {
      _ = loader.countsByYearMonth
    }
    await loader.loadCounts(forYears: [2025])
    #expect(probe.changeCount == 0)
  }

  @Test(arguments: [0, 1])
  func currentFailureInvalidatesOnlyAffectedMonthAndCanRecover(previous: Int) async {
    let service = FakePhotoLibraryService()
    service.cachedCountOverride = { _, _ in previous }
    let loader = TimelineSidebarCounts(service: service)
    await loader.loadCounts(forYears: [2025], revision: 1)
    service.cachedCountOverride = { scope, _ in
      if scope == .timeline(year: 2025, month: 1) { throw CocoaError(.fileReadUnknown) }
      return 2
    }
    await loader.loadCounts(forYears: [2025], revision: 2)
    #expect(loader.countsByYearMonth["2025-1"] == .init(total: previous, revision: 2, failed: true))
    #expect(loader.countsByYearMonth["2025-2"] == .init(total: 2, revision: 2))
    service.cachedCountOverride = { _, _ in 3 }
    await loader.loadCounts(forYears: [2025], revision: 3)
    #expect(loader.countsByYearMonth["2025-1"] == .init(total: 3, revision: 3))
  }

  @Test func obsoleteErrorCannotReplaceNewerSuccessfulRefresh() async throws {
    let service = FakePhotoLibraryService()
    let gate = AsyncCheckpoint()
    service.cachedCountOverride = { _, _ in
      await gate.enter()
      throw CocoaError(.fileReadUnknown)
    }
    let loader = TimelineSidebarCounts(service: service)
    let old = Task { await loader.loadCounts(forYears: [2025]) }
    var failure: Error?
    do {
      let started = await gate.waitForEnter(count: 12)
      try #require(started)
      service.cachedCountOverride = { _, adjusted in adjusted ? 1 : 2 }
      await loader.loadCounts(forYears: [2025])
    } catch { failure = error }
    await gate.releaseAll()
    await old.value
    #expect(loader.countsByYearMonth["2025-1"] == .init(total: 2, revision: 0))
    if let failure { throw failure }
  }

  @Test func resetAndCancellationRejectNonCooperativeLateWritesAndErrors() async {
    for reset in [true, false] {
      let gate = AsyncCheckpoint()
      let service = FakePhotoLibraryService()
      service.cachedCountOverride = { scope, _ in
        await gate.enter()
        if scope == .timeline(year: 2025, month: 1) { throw CocoaError(.fileReadUnknown) }
        return 9
      }
      let loader = TimelineSidebarCounts(service: service)
      let task = Task { await loader.loadCounts(forYears: [2025, 2024]) }
      await gate.waitForEnter(count: 12)
      if reset { loader.reset() } else { task.cancel() }
      await gate.releaseAll()
      await task.value
      #expect(loader.assetCountsByYearMonth.isEmpty)
    }
  }
}

struct CountCacheFreshnessTests {
  @Test func invalidatedNonCooperativeFetchCannotReturnOrReplaceFreshValue() async throws {
    let cache = CollectionCountCache()
    let gate = AsyncCheckpoint()
    let old = Task {
      try await cache.count(for: "month") {
        await gate.enter()
        return 1
      }
    }
    await gate.waitForEnter(count: 1)
    await cache.invalidateAll()
    #expect(try await cache.count(for: "month") { 2 } == 2)
    await gate.releaseAll()
    do {
      _ = try await old.value
      Issue.record("invalidated counts must not reach sidebar readers")
    } catch { #expect(error is CancellationError) }
    #expect(try await cache.count(for: "month") { 99 } == 2)
  }
}

@MainActor
struct PhotoLibraryCountInvalidationTests {
  @Test func countReadsWaitForAllInvalidationsAndUseFreshTotalAndAdjustedValues() async throws {
    let service = FakePhotoLibraryService()
    let scope = PhotoFetchScope.timeline(year: 2025, month: 1)
    let old = AssetDescriptor(
      id: "old",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 15))!,
      mediaType: .image, pixelWidth: 1,
      pixelHeight: 1, duration: 0, hasAdjustments: false)
    let edited = AssetDescriptor(
      id: "new",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 1, day: 15))!,
      mediaType: .image, pixelWidth: 1,
      pixelHeight: 1, duration: 0, hasAdjustments: true)
    service.assetsByYearMonth["2025-1"] = [old]
    #expect(try await service.cachedCountAssets(in: scope) == 1)
    #expect(try await service.cachedCountAdjustedAssets(in: scope) == 0)
    let gate = AsyncCheckpoint()
    let events = AsyncStream<String>.makeStream()
    var iterator = events.stream.makeAsyncIterator()
    let manager = PhotoLibraryManager(
      overrideService: service,
      countInvalidationOverride: {
        await gate.enter()
        await service.collectionCountCache.invalidateAll()
      },
      countInvalidationWaitObserver: { events.continuation.yield("waiting") })
    manager.invalidateCache()
    await gate.waitForEnter(count: 1)
    let total = Task {
      let value = try await manager.cachedCountAssets(in: scope)
      events.continuation.yield("finished")
      return value
    }
    #expect(await iterator.next() == "waiting", "reader is suspended on A")
    manager.invalidateCache()
    await gate.release()
    await gate.waitForEnter(count: 2)
    // A has finished and B is pending. A one-barrier reader would finish;
    // the correct reader observes B and reports another wait instead.
    #expect(await iterator.next() == "waiting")
    service.assetsByYearMonth["2025-1"] = [old, edited]
    let adjusted = Task { try await manager.cachedCountAdjustedAssets(in: scope) }
    await gate.releaseAll()
    #expect(try await total.value == 2)
    #expect(try await adjusted.value == 1)
    #expect(manager.libraryRevision == 2)
  }
}
