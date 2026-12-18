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
    #expect(queries.changes { ($0, false) }[june] == false)
    #expect(queries.changes { _ in (["first"], true) }[june] == true)
    queries.end(june)
    #expect(queries.snapshots.isEmpty)
    queries.end(filtered)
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
}
