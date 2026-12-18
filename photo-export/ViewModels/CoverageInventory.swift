import Foundation
import Observation

/// Membership is shared by the sidebar, its parents and tiles. Two concurrent reads bound
/// Photos work even when a collapsed folder contains hundreds of albums.
@MainActor
final class CoverageInventory {
  @MainActor @Observable
  final class Entry {
    @ObservationIgnored fileprivate var waiters: Set<UUID> = []
    @ObservationIgnored fileprivate var count: CoverageIndex.Count?
    var readerCount: Int { waiters.count }
    let scope: PhotoFetchScope
    fileprivate(set) var members: [String: AssetDescriptor]?
    fileprivate(set) var failed = false
    @ObservationIgnored fileprivate var job: Task<Void, Never>?

    init(scope: PhotoFetchScope) { self.scope = scope }

    fileprivate func read(from library: PhotoLibraryManager) async {
      guard !Task.isCancelled, library.isAuthorized else { return }
      var assets: [String: AssetDescriptor] = [:]
      do {
        for try await batch in library.coverageAssets(in: scope) {
          guard !Task.isCancelled else { return }
          for asset in batch {
            guard assets.updateValue(asset, forKey: asset.id) == nil else {
              failed = true
              return
            }
          }
        }
        guard !Task.isCancelled, library.isAuthorized else { return }
        members = assets
      } catch {
        if !Task.isCancelled { failed = true }
      }
    }
  }

  // Views retain their own entries. Keep a small warm set for navigation and
  // otherwise release the descriptors and their counts when the final view leaves.
  private struct Slot { weak var value: Entry? }
  private var entries: [PhotoFetchScope: Slot] = [:]
  private var recent: [Entry] = []
  private var running = 0
  private var waiting: [CheckedContinuation<Void, Never>] = []

  func invalidate(keeping unchanged: Set<PhotoFetchScope> = []) {
    for scope in entries.keys where !unchanged.contains(scope) || entries[scope]?.value == nil {
      entries.removeValue(forKey: scope)?.value?.job?.cancel()
    }
    recent.removeAll { !unchanged.contains($0.scope) }
  }

  func entry(for scope: PhotoFetchScope) -> Entry {
    if let current = entries[scope]?.value { return current }
    let fresh = Entry(scope: scope)
    entries[scope] = Slot(value: fresh)
    return fresh
  }

  private func remember(_ entry: Entry) {
    guard let members = entry.members, members.count <= 4096 else { return }
    recent.append(entry)
    while recent.count > 16 || recent.reduce(0, { $0 + ($1.members?.count ?? 0) }) > 8192 {
      recent.removeFirst()
    }
  }

  /// A parent may be the only reader of a collapsed group. Change its subscriptions
  /// by entry identity so replacing one member never cancels a sibling.
  @MainActor
  final class Demand {
    private let token = UUID()
    private weak var inventory: CoverageInventory?
    private var held: [Entry] = []

    func update(_ requested: [Entry], library: PhotoLibraryManager) {
      let next = library.coverageInventory
      if inventory !== next { clear() }
      inventory = next
      let ids = Set(requested.map(ObjectIdentifier.init))
      next.release(held.filter { !ids.contains(ObjectIdentifier($0)) }, token: token)
      next.acquire(requested, library: library, token: token)
      held = requested
    }

    func clear() {
      inventory?.release(held, token: token)
      held.removeAll()
    }
  }

  private func acquire(_ requested: [Entry], library: PhotoLibraryManager, token: UUID) {
    for entry in requested where entry.members == nil && entries[entry.scope]?.value === entry {
      entry.waiters.insert(token)
      if entry.job == nil { start(entry, library: library) }
    }
  }

  #if DEBUG
    /// Test harness for the same subscription lifetime used by CoverageView.
    func load(_ requested: [Entry], library: PhotoLibraryManager) async {
      guard !Task.isCancelled else { return }
      let demand = Demand()
      demand.update(requested, library: library)
      await withTaskCancellationHandler {
        for entry in requested { await entry.job?.value }
        demand.clear()
      } onCancel: {
        Task { @MainActor in demand.clear() }
      }
    }
  #endif

  private func release(_ pending: [Entry], token: UUID) {
    for entry in pending where entry.waiters.remove(token) != nil && entry.waiters.isEmpty {
      entry.job?.cancel()
      entry.job = nil
    }
  }

  private func start(_ entry: Entry, library: PhotoLibraryManager) {
    let job = Task(priority: .utility) { [weak library] in
      // Prefer newly visible groups when a large folder is still loading.
      while self.running >= 2 && !Task.isCancelled {
        await withCheckedContinuation { self.waiting.append($0) }
      }
      defer { self.waiting.popLast()?.resume() }
      guard !Task.isCancelled, let library else { return }
      self.running += 1
      defer { self.running -= 1 }
      entry.failed = false
      await entry.read(from: library)
      if !Task.isCancelled { self.remember(entry) }
    }
    entry.job = job
  }
}

/// One incremental count per placement. Store flushes invalidate just the changed
/// member IDs, including replacements that leave aggregate record counts unchanged.
@MainActor
final class CoverageIndex {
  @MainActor @Observable
  fileprivate final class Count {
    @ObservationIgnored weak var entry: CoverageInventory.Entry?
    @ObservationIgnored var settings: ExportSettingsSnapshot?
    @ObservationIgnored var covered: Set<String> = []
    @ObservationIgnored var failed: Set<String> = []
    @ObservationIgnored var dirty: Set<String> = []
    var revision = 0

    func update(
      entry: CoverageInventory.Entry, members: [String: AssetDescriptor],
      settings: ExportSettingsSnapshot, status: (AssetDescriptor) -> AssetExportStatus.State
    ) -> (exported: Int, hasFailure: Bool) {
      _ = revision
      func insert(_ member: AssetDescriptor) {
        switch status(member) {
        case .complete: covered.insert(member.id)
        case .failed: failed.insert(member.id)
        default: break
        }
      }
      if self.entry !== entry || self.settings != settings {
        self.entry = entry
        self.settings = settings
        covered.removeAll()
        failed.removeAll()
        for member in members.values { insert(member) }
      } else {
        for id in dirty {
          covered.remove(id)
          failed.remove(id)
          if let member = members[id] { insert(member) }
        }
      }
      dirty.removeAll(keepingCapacity: true)
      return (covered.count, !failed.isEmpty)
    }

    func invalidate(_ ids: Set<String>) {
      guard let members = entry?.members else { return }
      for id in ids where members[id] != nil { dirty.insert(id) }
      if !dirty.isEmpty { revision &+= 1 }
    }
  }

  private struct Slot { weak var value: Count? }
  private var counts: [String: Slot] = [:]

  func reset() {
    let old = counts
    counts.removeAll()
    for slot in old.values { slot.value?.revision &+= 1 }
  }

  func changed(_ ids: Set<String>, placementId: String? = nil) {
    if let placementId {
      counts[placementId]?.value?.invalidate(ids)
    } else {
      for slot in counts.values { slot.value?.invalidate(ids) }
    }
  }

  func coverage(
    entry: CoverageInventory.Entry, placement: ExportPlacement,
    settings: ExportSettingsSnapshot, status: (AssetDescriptor) -> AssetExportStatus.State
  ) -> (exported: Int, hasFailure: Bool)? {
    guard let members = entry.members else { return nil }
    let count = counts[placement.id]?.value ?? Count()
    if entry.count !== count {
      entry.count = count
      counts[placement.id] = Slot(value: count)
    }
    return count.update(entry: entry, members: members, settings: settings, status: status)
  }
}
