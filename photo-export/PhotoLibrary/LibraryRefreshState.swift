import Foundation
import Observation

/// Coalesces expensive UI queries without delaying source or preview-content observations.
@Observable
@MainActor
final class LibraryRefreshState {
  private(set) var revision = 0
  private(set) var timelineRevision = 0
  private(set) var collectionRevision = 0
  private(set) var treeSource = 0

  struct CountRequest<Subject: Equatable>: Equatable {
    let subject: Subject
    let revision: Int
  }
  private(set) var tree: [PhotoCollectionDescriptor]?
  private(set) var years: [PhotoLibraryYearCount] = []

  @ObservationIgnored private weak var service: (any PhotoLibraryService)?
  @ObservationIgnored private let clock: any AutoSyncClock
  @ObservationIgnored private var scheduled: (any AutoSyncCancellable)?
  @ObservationIgnored private var hasPending = false
  @ObservationIgnored private var pendingChanges: [PhotoLibraryQuery: Bool]?
  @Observable @MainActor fileprivate final class Source {
    var revision: Int
    init(_ revision: Int) { self.revision = revision }
  }

  @ObservationIgnored private var sources: [PhotoLibraryQuery: Source] = [:]
  @ObservationIgnored private var deadline: Date?
  @ObservationIgnored private var queryRevisions: [PhotoLibraryQuery: Int] = [:]
  @ObservationIgnored private var generation = 0
  @ObservationIgnored private var treeGeneration: Int?
  @ObservationIgnored private var yearsGeneration: Int?
  @ObservationIgnored private var treeTask: Task<[PhotoCollectionDescriptor], Error>?
  @ObservationIgnored private var yearsTask: Task<[PhotoLibraryYearCount], Error>?

  init(service: any PhotoLibraryService, clock: any AutoSyncClock) {
    self.service = service
    self.clock = clock
  }

  func begin(_ query: PhotoLibraryQuery) {
    if queryRevisions[query] == nil {
      queryRevisions[query] = 0
      sources[query] = Source(generation)
    }
  }

  func end(_ query: PhotoLibraryQuery) {
    queryRevisions.removeValue(forKey: query)
    sources.removeValue(forKey: query)
  }

  func sourceRevision(for query: PhotoLibraryQuery) -> Int {
    sources[query]?.revision ?? generation
  }

  struct QueryRevision: Equatable {
    let query: PhotoLibraryQuery
    let revision: Int
  }

  func queryRefresh(for query: PhotoLibraryQuery) -> QueryRevision {
    QueryRevision(query: query, revision: queryRevision(for: query))
  }

  func queryRevision(for query: PhotoLibraryQuery) -> Int {
    access(keyPath: \.revision)
    return queryRevisions[query] ?? 0
  }

  func invalidate(changes: [PhotoLibraryQuery: Bool]?, treeChanged: Bool) {
    generation &+= 1
    var affected = false
    for (query, source) in sources where changes?[query] != false {
      source.revision = generation
      affected = true
    }
    if treeChanged {
      treeSource &+= 1
      treeGeneration = nil
      treeTask?.cancel()
      treeTask = nil
    }
    yearsGeneration = nil
    yearsTask?.cancel()
    yearsTask = nil
    if !hasPending {
      pendingChanges = changes
    } else if let old = pendingChanges, let changes {
      // Missing information is unknown, so only keys known in both events can stay silent.
      pendingChanges = old.reduce(into: [:]) { merged, entry in
        if let changed = changes[entry.key] { merged[entry.key] = entry.value || changed }
      }
    } else {
      pendingChanges = nil
    }
    // Discovery still runs for a library event with no affected registered queries.
    // Noise must never push a real change further out, even during continuous export.
    if hasPending && !affected { return }
    let now = clock.now()
    let limit = deadline ?? now.addingTimeInterval(1)
    deadline = limit
    hasPending = true
    scheduled?.cancel()
    scheduled = clock.schedule(after: max(0, min(0.5, limit.timeIntervalSince(now)))) {
      [weak self] in self?.flush()
    }
  }

  /// Also provides a deterministic boundary for callers that need the pending UI refresh now.
  func flush() {
    scheduled?.cancel()
    scheduled = nil
    deadline = nil
    guard hasPending else { return }
    hasPending = false
    let next = revision &+ 1
    var timeline = false
    var collections = false
    for query in queryRevisions.keys where pendingChanges?[query] != false {
      queryRevisions[query] = next
      guard query.mediaTypeRawValue == nil else { continue }
      if case .timeline = query.scope { timeline = true } else { collections = true }
    }
    if timeline { timelineRevision = next }
    if collections { collectionRevision = next }
    pendingChanges = nil
    revision = next
  }

  func loadTree() async {
    guard let service, !Task.isCancelled else { return }
    let captured = treeSource
    guard treeGeneration != captured else { return }
    let task: Task<[PhotoCollectionDescriptor], Error>
    if let existing = treeTask {
      task = existing
    } else {
      task = Task { try await service.loadCollectionTree() }
      treeTask = task
    }
    let result = try? await task.value
    guard treeSource == captured, !Task.isCancelled, treeGeneration != captured else { return }
    treeTask = nil
    treeGeneration = captured
    if tree != result { tree = result }
  }

  func loadYears() async {
    guard let service, !Task.isCancelled else { return }
    let captured = generation
    guard yearsGeneration != captured else { return }
    let task: Task<[PhotoLibraryYearCount], Error>
    if let existing = yearsTask {
      task = existing
    } else {
      task = Task { try await service.loadYearsWithCounts() }
      yearsTask = task
    }
    let result = (try? await task.value) ?? []
    guard generation == captured, !Task.isCancelled, yearsGeneration != captured else { return }
    yearsTask = nil
    yearsGeneration = captured
    if years != result { years = result }
  }
}
