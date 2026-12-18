import Foundation
import Testing

@testable import Photo_Export

@MainActor
@Suite(.timeLimit(.minutes(2)))
struct ScopedSidebarRefreshTests {
  private let april = PhotoLibraryQuery(scope: .timeline(year: 2026, month: 4))
  private let june = PhotoLibraryQuery(scope: .timeline(year: 2026, month: 6))

  @Test func unrelatedNotificationKeepsCurrentBadgeAndMembership() async throws {
    let dir = TestScratch.directory("ScopedSidebarRefresh")
    let store = ExportRecordStore(baseDirectoryURL: dir)
    defer {
      store.drainSynchronously()
      try? FileManager.default.removeItem(at: dir)
    }
    await store.configureAndWait(for: "A")
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service, refreshClock: TestClock())
    library.beginObservingQuery(june)
    defer { library.endObservingQuery(june) }
    let date = Calendar.current.date(from: DateComponents(year: 2026, month: 6, day: 1))!
    service.assetsByYearMonth["2026-6"] = [
      TestAssetFactory.makeAsset(id: "member", creationDate: date)
    ]
    store.markExported(
      assetId: "member", year: 2026, month: 6, relPath: "2026/06/",
      filename: "member.jpg", exportedAt: date)
    store.flushPendingNotifications()
    let group = CoverageGroup.timeline(
      year: 2026, months: [6: .init(total: 1, revision: library.libraryRevision)],
      total: 1, store: store, library: library)
    await group.load()
    try #require(group.result().complete)
    let held = library.coverageInventory.entry(for: june.scope)
    for _ in 0..<3 {
      library.invalidateCache(queryChanges: [april: true, june: false])
      let status = SidebarStatus(group.result())
      #expect(status.count == "1")
      #expect(status.symbol == "checkmark")
      #expect(library.coverageInventory.entry(for: june.scope) === held)
    }
    library.invalidateCache(queryChanges: [april: false])
    #expect(!group.result().complete)
    #expect(library.coverageInventory.entry(for: june.scope) !== held)
  }

  @Test func countSnapshotsObserveEmptyScopesAndRespectPredicateAndLifetime() throws {
    let queries = PhotoLibraryQueryObservations<[String]>()
    let filtered = PhotoLibraryQuery(scope: june.scope, mediaType: .image)
    queries.begin(filtered)
    #expect(queries.countTicket(for: june.scope, revision: 0) == nil)
    queries.begin(june)
    let obsolete = try #require(queries.countTicket(for: june.scope, revision: 0))
    #expect(!queries.install([], for: obsolete, revision: 1))
    #expect(queries.changes { ($0, false) }[june] == nil)
    let ticket = try #require(queries.countTicket(for: june.scope, revision: 1))
    #expect(queries.install([], for: ticket, revision: 1))
    let later = try #require(queries.ticket(for: june, revision: 1))
    #expect(!queries.install(["newer"], for: later, revision: 1))
    #expect(queries.snapshots[june] == [])
    #expect(queries.changes { ($0, false) }[june] == false)
    #expect(queries.changes { _ in (["first"], true) }[june] == true)
    queries.end(june)
    #expect(queries.snapshots.isEmpty)
    queries.end(filtered)
  }

  @Test func snapshotLimitAppliesToGridAndCountConsumersTogether() throws {
    let queries = PhotoLibraryQueryObservations<String>(limit: 1)
    queries.begin(june)
    queries.begin(april)
    let count = try #require(queries.countTicket(for: june.scope, revision: 1))
    #expect(queries.install("June", for: count, revision: 1))
    let grid = try #require(queries.ticket(for: april, revision: 1))
    #expect(!queries.install("April", for: grid, revision: 1))
    #expect(queries.changes { ($0, false) }[april] == nil)
    queries.end(june)
    let retry = try #require(queries.countTicket(for: april.scope, revision: 2))
    #expect(queries.install("April", for: retry, revision: 2))
    queries.end(april)
    #expect(queries.snapshots.isEmpty)
  }

  @Test func sustainedNoiseCannotStarveChangedQuery() {
    let clock = TestClock()
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service, refreshClock: clock)
    library.beginObservingQuery(april)
    library.beginObservingQuery(june)
    defer {
      library.endObservingQuery(april)
      library.endObservingQuery(june)
    }
    for tick in 0..<30 {
      library.invalidateCache(queryChanges: [april: tick == 0, june: false])
      clock.advance(by: 0.1)
      if tick == 10 { #expect(library.libraryRefresh.queryRevision(for: april) > 0) }
    }
    #expect(library.libraryRefresh.queryRevision(for: june) == 0)
  }

  @Test func timelineOnlyRequestsChangedMonthsAndDiscoversFirstInsertion() async {
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service, refreshClock: TestClock())
    let counts = TimelineSidebarCounts(service: service)
    var requests: [PhotoFetchScope] = []
    var inserted = false
    service.cachedCountOverride = { scope, _ in
      requests.append(scope)
      return inserted && scope == june.scope ? 1 : 0
    }
    await counts.loadCounts(forYears: [2026], library: library)
    defer { counts.endObservation(in: library) }
    #expect(requests.count == 12)
    var changes = Dictionary(
      uniqueKeysWithValues: requests.map { (PhotoLibraryQuery(scope: $0), false) })
    requests.removeAll()
    let probe = ObservationProbe { _ = counts.countsByYearMonth }
    library.invalidateCache(queryChanges: changes)
    await counts.loadCounts(forYears: [2026], library: library)
    #expect(requests.isEmpty)
    #expect(probe.changeCount == 0)
    inserted = true
    changes[june] = true
    library.invalidateCache(queryChanges: changes)
    await counts.loadCounts(forYears: [2026], library: library)
    #expect(requests == [june.scope])
    #expect(counts.monthsWithAssets(for: 2026) == [6])
    changes[june] = nil
    changes[PhotoLibraryQuery(scope: june.scope, mediaType: .video)] = false
    library.invalidateCache(queryChanges: changes)
    await counts.loadCounts(forYears: [2026], library: library)
    #expect(requests == [june.scope, june.scope])
  }

  @Test func selectiveCacheRetainsOnlyProvenKeys() async throws {
    let cache = CollectionCountCache()
    for key in ["total", "adjusted", "unknown"] {
      _ = try await cache.count(for: key) { 1 }
    }
    let gate = AsyncCheckpoint()
    let held = Task {
      try await cache.count(for: "kept") {
        await gate.enter()
        return 2
      }
    }
    await gate.waitForEnter(count: 1)
    await cache.invalidateAll(keeping: ["total", "adjusted", "kept"])
    await gate.releaseAll()
    #expect(try await held.value == 2)
    #expect(try await cache.count(for: "total") { 9 } == 1)
    #expect(try await cache.count(for: "adjusted") { 9 } == 1)
    #expect(try await cache.count(for: "unknown") { 9 } == 9)
  }

  @Test func collapsedParentKeepsItsUnchangedRead() async throws {
    let service = FakePhotoLibraryService()
    let library = PhotoLibraryManager(overrideService: service)
    let stream = AsyncThrowingStream<[AssetDescriptor], any Error>.makeStream()
    var reads = 0
    service.progressiveStreamOverride = { scope in
      guard scope == june.scope else { return nil }
      reads += 1
      return stream.stream
    }
    let inventory = library.coverageInventory
    let demand = CoverageInventory.Demand()
    defer {
      stream.continuation.finish()
      demand.clear()
    }
    let sibling = inventory.entry(for: june.scope)
    demand.update([inventory.entry(for: april.scope), sibling], library: library)
    try #require(await observe { reads == 1 })
    library.invalidateCache(queryChanges: [april: true, june: false])
    demand.update([sibling], library: library)
    demand.update([inventory.entry(for: april.scope), sibling], library: library)
    #expect(sibling.readerCount == 1)
    stream.continuation.yield([TestAssetFactory.makeAsset(id: "kept")])
    stream.continuation.finish()
    try #require(await observe { sibling.members?["kept"] != nil })
    #expect(reads == 1)
  }
}
