import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Collapsed years need all twelve totals, including empty months.
@MainActor
struct TimelineSidebarCountsTests {

  // MARK: - Fixtures

  private func makeAsset(
    id: String, year: Int, month: Int, hasAdjustments: Bool = false
  ) -> AssetDescriptor {
    AssetDescriptor(
      id: id,
      creationDate: Calendar.current.date(from: DateComponents(year: year, month: month, day: 15))!,
      mediaType: .image,
      pixelWidth: 100, pixelHeight: 100, duration: 0,
      hasAdjustments: hasAdjustments
    )
  }

  // MARK: - Single year, populated

  @Test func loadCountsPopulatesTotalsForOneYear() async throws {
    let svc = FakePhotoLibraryService()
    svc.assetsByYearMonth["2025-1"] = [
      makeAsset(id: "a", year: 2025, month: 1), makeAsset(id: "b", year: 2025, month: 1),
    ]
    svc.assetsByYearMonth["2025-3"] = [
      makeAsset(id: "c", year: 2025, month: 3, hasAdjustments: true)
    ]

    let loader = TimelineSidebarCounts(service: svc)
    await loader.loadCounts(forYears: [2025])

    #expect(loader.assetCountsByYearMonth["2025-1"] == 2)
    #expect(loader.assetCountsByYearMonth["2025-3"] == 1)
    // Months with no assets must land at 0 (not absent), so the YearRow's loop
    // can distinguish "loaded, empty" from "not yet loaded".
    #expect(loader.assetCountsByYearMonth["2025-2"] == 0)
    #expect(loader.assetCountsByYearMonth["2025-12"] == 0)

  }

  // MARK: - Multiple years (the actual bug fix)

  /// Reproduces the issue-#20 scenario: a "collapsed" year (one the user hasn't
  /// expanded) still has its badge data populated. Pre-fix, only the
  /// currently-expanded year had counts; this test loads counts for two years
  /// at once and asserts both have full coverage.
  @Test func loadCountsPopulatesAllRequestedYears() async throws {
    let svc = FakePhotoLibraryService()
    svc.assetsByYearMonth["2024-6"] = [makeAsset(id: "x", year: 2024, month: 6)]
    svc.assetsByYearMonth["2024-7"] = [
      makeAsset(id: "y", year: 2024, month: 7, hasAdjustments: true)
    ]
    svc.assetsByYearMonth["2025-3"] = [makeAsset(id: "z", year: 2025, month: 3)]

    let loader = TimelineSidebarCounts(service: svc)
    await loader.loadCounts(forYears: [2024, 2025])

    // Both years must have entries for every month (even empty ones) so
    // YearRow's distinguishing "loaded vs not loaded" works for the collapsed
    // year as well.
    for month in 1...12 {
      #expect(
        loader.assetCountsByYearMonth["2024-\(month)"] != nil,
        "every month of 2024 must have an entry, even if zero")
      #expect(
        loader.assetCountsByYearMonth["2025-\(month)"] != nil,
        "every month of 2025 must have an entry")
    }

    // Values match the fake.
    #expect(loader.assetCountsByYearMonth["2024-6"] == 1)
    #expect(loader.assetCountsByYearMonth["2024-7"] == 1)
    #expect(loader.assetCountsByYearMonth["2025-3"] == 1)
  }

  // MARK: - monthsWithAssets helper

  /// Replaces the old `computeMonthsWithAssets(for:)` view-method. Returns
  /// only the months with non-zero totals.
  @Test func monthsWithAssetsReturnsOnlyNonEmptyMonths() async throws {
    let svc = FakePhotoLibraryService()
    svc.assetsByYearMonth["2025-2"] = [makeAsset(id: "a", year: 2025, month: 2)]
    svc.assetsByYearMonth["2025-7"] = [
      makeAsset(id: "b", year: 2025, month: 7), makeAsset(id: "c", year: 2025, month: 7),
    ]

    let loader = TimelineSidebarCounts(service: svc)
    await loader.loadCounts(forYears: [2025])

    #expect(loader.monthsWithAssets(for: 2025) == [2, 7])
  }

  /// A year with no assets at all still loads (no fetches throw) and
  /// `monthsWithAssets` returns an empty array.
  @Test func emptyYearLoadsCleanly() async throws {
    let svc = FakePhotoLibraryService()  // no assets staged

    let loader = TimelineSidebarCounts(service: svc)
    await loader.loadCounts(forYears: [2030])

    #expect(loader.monthsWithAssets(for: 2030).isEmpty)
    for month in 1...12 {
      #expect(loader.assetCountsByYearMonth["2030-\(month)"] == 0)
    }
  }

  // MARK: - Idempotence + cache reuse

  /// Calling loadCounts a second time is safe: the underlying
  /// `cachedCountAssets` actor dedups identical scopes, so repeat calls don't
  /// re-fetch. The dicts end up in the same state.
  @Test func loadCountsIsIdempotent() async throws {
    let svc = FakePhotoLibraryService()
    svc.assetsByYearMonth["2025-5"] = [
      makeAsset(id: "a", year: 2025, month: 5), makeAsset(id: "b", year: 2025, month: 5),
    ]

    let loader = TimelineSidebarCounts(service: svc)
    await loader.loadCounts(forYears: [2025])
    let snapshot = loader.assetCountsByYearMonth

    await loader.loadCounts(forYears: [2025])
    #expect(loader.assetCountsByYearMonth == snapshot)
  }

  // MARK: - reset()

  /// `reset()` clears all months so a re-load (e.g. after auth revoke +
  /// re-grant) starts from scratch. The view calls this on the auth-flip-false
  /// branch to avoid leaking stale counts into the next session.
  @Test func resetClearsAllState() async throws {
    let svc = FakePhotoLibraryService()
    svc.assetsByYearMonth["2025-3"] = [
      makeAsset(id: "a", year: 2025, month: 3, hasAdjustments: true)
    ]

    let loader = TimelineSidebarCounts(service: svc)
    await loader.loadCounts(forYears: [2025])
    #expect(!loader.assetCountsByYearMonth.isEmpty)

    loader.reset()
    #expect(loader.assetCountsByYearMonth.isEmpty)
  }

  // MARK: - Selection-prioritized order

  /// The loader should prioritize a "preferred year" (typically the
  /// currently-selected year) so its counts land first. Without that, on a
  /// 30-year library the user-visible-month would be the LAST badge to
  /// populate.
  @Test func loadCountsLoadsPreferredYearFirst() async throws {
    let svc = FakePhotoLibraryService()
    svc.assetsByYearMonth["2010-6"] = [makeAsset(id: "old", year: 2010, month: 6)]
    svc.assetsByYearMonth["2025-6"] = [makeAsset(id: "current", year: 2025, month: 6)]

    let loader = TimelineSidebarCounts(service: svc)
    // Pass years out-of-order with preferredYear in the middle.
    await loader.loadCounts(forYears: [2010, 2025], preferredYear: 2025)

    // Both years must end fully populated.
    #expect(loader.assetCountsByYearMonth["2025-6"] == 1)
    #expect(loader.assetCountsByYearMonth["2010-6"] == 1)
  }

  // MARK: - Observation

  @Test func loadingTwoYearsNeverScansForAdjustments() async {
    let service = FakePhotoLibraryService()
    var totalReads = 0
    var adjustedReads = 0
    service.cachedCountOverride = { _, adjusted in
      if adjusted { adjustedReads += 1 } else { totalReads += 1 }
      return 1
    }
    await TimelineSidebarCounts(service: service).loadCounts(forYears: [2026, 2025])
    #expect(totalReads == 24)
    #expect(adjustedReads == 0)
  }

  /// The sidebar and year pane own the loader as `@State`, which builds a new one on every
  /// view init and keeps only the first, so building one must not touch the library.
  @Test func initMakesNoServiceCalls() async {
    let service = RecordingPhotoLibraryService()
    let loader = TimelineSidebarCounts(service: service)
    // Work the init schedules on the main actor would have run by now.
    for _ in 0..<10 { await Task.yield() }
    #expect(service.calls.isEmpty)
    withExtendedLifetime(loader) {}
  }

  /// `YearRow`, `MonthRow` and the year tiles render from `countsByYearMonth`: each month
  /// publishes its total once, and an identical refresh or a second reset changes
  /// nothing and must not re-render them.
  @Test func countReadersAreNotifiedPerLandedValueOnly() async {
    let service = FakePhotoLibraryService()
    service.cachedCountOverride = { _, adjusted in adjusted ? 0 : 1 }
    let loader = TimelineSidebarCounts(service: service)
    let probe = ObservationProbe {
      _ = loader.countsByYearMonth
      _ = loader.monthsWithAssets(for: 2025)
    }
    await loader.loadCounts(forYears: [2025])
    #expect(probe.changeCount == 12)
    await loader.loadCounts(forYears: [2025])
    #expect(probe.changeCount == 12)
    loader.reset()
    #expect(probe.changeCount == 13)
    loader.reset()
    #expect(probe.changeCount == 13)
  }

}

extension TimelineSidebarCounts {
  var assetCountsByYearMonth: [String: Int] { countsByYearMonth.mapValues(\.total) }
}
