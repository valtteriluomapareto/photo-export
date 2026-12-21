import Foundation

/// Retains only active queries and prevents late fetches from replacing newer observations.
@MainActor
final class PhotoLibraryQueryObservations<Snapshot> {
  struct Ticket {
    let query: PhotoLibraryQuery
    let revision: Int
    let owner: UUID
  }

  private let limit: Int

  init(limit: Int = 1024) { self.limit = limit }

  private var consumers: [PhotoLibraryQuery: Int] = [:]
  private var owners: [PhotoLibraryQuery: UUID] = [:]
  private(set) var snapshots: [PhotoLibraryQuery: Snapshot] = [:]

  func begin(_ query: PhotoLibraryQuery) { consumers[query, default: 0] += 1 }

  func end(_ query: PhotoLibraryQuery) {
    guard let count = consumers[query] else { return }
    if count > 1 {
      consumers[query] = count - 1
    } else {
      consumers.removeValue(forKey: query)
      owners.removeValue(forKey: query)
      snapshots.removeValue(forKey: query)
    }
  }

  func isObserved(_ query: PhotoLibraryQuery) -> Bool { consumers[query] != nil }

  func ticket(for query: PhotoLibraryQuery, revision: Int) -> Ticket? {
    guard isObserved(query) else { return nil }
    let owner = UUID()
    owners[query] = owner
    return Ticket(query: query, revision: revision, owner: owner)
  }

  @discardableResult
  func install(_ snapshot: Snapshot, for ticket: Ticket, revision: Int) -> Bool {
    guard ticket.revision == revision, owners[ticket.query] == ticket.owner,
      isObserved(ticket.query)
    else { return false }
    // A later consumer can fetch post-change content before PhotoKit delivers
    // the callback. Only changes() may advance an existing observation baseline.
    guard snapshots[ticket.query] == nil, snapshots.count < limit else { return false }
    snapshots[ticket.query] = snapshot
    return true
  }

  /// Use the same result that supplied the count, including a real empty result.
  /// A missing collection cannot certify an empty query. Bound additional sidebar
  /// snapshots independently of the size of the library.
  func countTicket(for scope: PhotoFetchScope, revision: Int) -> Ticket? {
    ticket(for: PhotoLibraryQuery(scope: scope), revision: revision)
  }

  func changes(_ update: (Snapshot) -> (snapshot: Snapshot, affected: Bool)) -> [PhotoLibraryQuery:
    Bool]
  {
    var changed: [PhotoLibraryQuery: Bool] = [:]
    for (query, snapshot) in snapshots {
      let result = update(snapshot)
      snapshots[query] = result.snapshot
      changed[query] = result.affected
    }
    return changed
  }
}

/// One owner per mounted count consumer. A grid, overview and sidebar can all
/// share the same query. Empty scopes stay observed to detect the first insertion.
@MainActor
final class SidebarQueryDemand {
  private var scopes: Set<PhotoFetchScope> = []

  func update(_ next: Set<PhotoFetchScope>, library: PhotoLibraryManager) {
    for scope in scopes.subtracting(next) {
      library.endObservingQuery(PhotoLibraryQuery(scope: scope))
    }
    for scope in next.subtracting(scopes) {
      library.beginObservingQuery(PhotoLibraryQuery(scope: scope))
    }
    scopes = next
  }

  func clear(library: PhotoLibraryManager) {
    update([], library: library)
  }
}
