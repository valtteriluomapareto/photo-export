import Foundation
import Observation

/// Keep navigation totals visible during reloads. Only a successful read at the
/// current Photos revision may be used to verify export coverage.
@Observable
@MainActor
final class TimelineSidebarCounts {
  struct MonthCounts: Equatable {
    let total: Int
    let revision: Int
    var failed = false
  }

  private(set) var countsByYearMonth: [String: MonthCounts] = [:]
  @ObservationIgnored private let service: any PhotoLibraryService
  @ObservationIgnored private var generation = 0

  init(service: any PhotoLibraryService) {
    self.service = service
  }

  @ObservationIgnored private let demand = SidebarQueryDemand()

  func endObservation(in library: PhotoLibraryManager) {
    demand.clear(library: library)
    generation &+= 1
  }

  /// Load the preferred year first, including collapsed years, one year's months at a time.
  func loadCounts(
    forYears years: [Int], preferredYear: Int? = nil, revision: Int = 0,
    library: PhotoLibraryManager? = nil
  ) async {
    guard !Task.isCancelled else { return }
    generation &+= 1
    let gen = generation
    if let library {
      let scopes: [PhotoFetchScope] = years.flatMap { year in
        (1...12).map { PhotoFetchScope.timeline(year: year, month: $0) }
      }
      demand.update(Set(scopes), library: library)
    }
    var ordered = years
    if let preferredYear, let index = ordered.firstIndex(of: preferredYear) {
      ordered.remove(at: index)
      ordered.insert(preferredYear, at: 0)
    }
    for year in ordered {
      guard isCurrent(gen) else { return }
      await withTaskGroup(of: Void.self) { group in
        for month in 1...12 {
          let query = PhotoLibraryQuery(scope: .timeline(year: year, month: month))
          let source = library?.libraryRefresh.sourceRevision(for: query) ?? revision
          if library != nil, let old = countsByYearMonth["\(year)-\(month)"],
            old.revision == source, !old.failed
          {
            continue
          }
          group.addTask { [weak self] in
            await self?.loadMonth(
              year: year, month: month, revision: source, generation: gen,
              library: library, query: query)
          }
        }
      }
    }
  }

  func reset() {
    generation &+= 1
    if !countsByYearMonth.isEmpty { countsByYearMonth = [:] }
  }

  func monthsWithAssets(for year: Int) -> [Int] {
    (1...12).filter { (countsByYearMonth["\(year)-\($0)"]?.total ?? 0) > 0 }
  }

  /// Keep all twelve queue dependencies, even while Photos is loading.
  func months(for year: Int) -> [Int: MonthCounts?] {
    Dictionary(uniqueKeysWithValues: (1...12).map { ($0, countsByYearMonth["\(year)-\($0)"]) })
  }

  private func loadMonth(
    year: Int, month: Int, revision: Int, generation: Int,
    library: PhotoLibraryManager?, query: PhotoLibraryQuery
  ) async {
    guard isCurrent(generation) else { return }
    let key = "\(year)-\(month)"
    let value: MonthCounts
    do {
      let total = try await service.cachedCountAssets(in: .timeline(year: year, month: month))
      guard isCurrent(generation) else { return }
      value = MonthCounts(total: total, revision: revision)
    } catch is CancellationError {
      return
    } catch {
      guard isCurrent(generation) else { return }
      value = MonthCounts(
        total: countsByYearMonth[key]?.total ?? 0, revision: revision, failed: true)
    }
    if let library, library.libraryRefresh.sourceRevision(for: query) != revision { return }
    if countsByYearMonth[key] != value { countsByYearMonth[key] = value }
  }

  private func isCurrent(_ gen: Int) -> Bool {
    gen == generation && !Task.isCancelled
  }
}
