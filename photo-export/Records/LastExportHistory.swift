import Foundation
import Observation

/// An immutable report, independent of both current disk coverage and the Auto Export scheduler.
struct LastExport: Identifiable, Codable, Equatable, Sendable {
  let id: UUID
  let destination: String
  let root: URL?
  let source: ExportRunSource
  let endedAt: Date
  let groups: [QueueReceipt.Group]
  let legacy: ExportRunSummary?

  var stopped: Bool {
    if let legacy { return [.cancelled, .interrupted, .superseded].contains(legacy.result) }
    return groups.contains { $0.state == .stopped }
  }
  var incomplete: Bool { groups.contains(where: \.scanIncomplete) }
  var written: Int? { legacy == nil ? groups.reduce(0) { $0 + $1.written } : nil }
  var alreadyPresent: Int { groups.reduce(0) { $0 + $1.history + $1.unchanged + $1.adopted } }
  var failed: Int { groups.reduce(0) { $0 + $1.failed } }
  var unfinished: Int { groups.reduce(0) { $0 + $1.remaining + $1.skipped + $1.deferred } }
  var title: String {
    if stopped { return "Export stopped" }
    if failed > 0 || legacy?.result == .failed || (legacy?.failedCount ?? 0) > 0 {
      return "Export finished with issues"
    }
    if let legacy, legacy.skippedCount > 0 { return "Export finished with skipped items" }
    if incomplete || unfinished > 0 { return "Export incomplete" }
    return "Export complete"
  }

  /// Validate before any view adds counters from disk. Every displayed sum
  /// is a subset of this nonnegative total.
  func isValid(for id: String) -> Bool {
    guard destination == id, legacy == nil, !groups.isEmpty,
      Set(groups.map(\.id)).count == groups.count
    else { return false }
    var budget = Int.max
    for group in groups {
      let counts = [
        group.admitted, group.processed, group.written, group.adopted,
        group.unchanged, group.history, group.shared, group.failed, group.partial,
        group.skipped, group.deferred,
      ]
      for count in counts {
        guard count >= 0, count <= budget else { return false }
        budget -= count
      }
      guard !group.scanning, group.processed <= group.admitted, group.partial <= group.failed,
        group.written + group.adopted + group.unchanged + group.failed + group.deferred
          == group.processed,
        group.remaining == 0 || group.state == .stopped
      else { return false }
    }
    return true
  }

  /// Legacy counts describe jobs and variants. There was no separate write count.
  static func previous(_ summary: ExportRunSummary, destination: String) -> Self {
    Self(
      id: summary.context.runId, destination: destination, root: nil,
      source: summary.context.source, endedAt: summary.endedAt, groups: [], legacy: summary)
  }
}

/// One local file per destination. Enqueue writes in submission order, even during
/// a rapid switch away and back. A disk load never overrides a newer in-memory result.
@MainActor @Observable
final class LastExportHistory {
  private let root: URL?
  private let io = DispatchQueue(label: "PhotoExport.LastExport", qos: .utility)
  private var recent: [String: LastExport] = [:]
  private(set) var unsaved: Set<String> = []
  @ObservationIgnored private var automatic: (run: UUID, batch: UUID)?

  @ObservationIgnored private var leading: (destination: String, groups: [QueueReceipt.Group])?

  init(root: URL? = nil) { self.root = root }

  func beginScope(run: UUID, batch: UUID) {
    if automatic?.batch != batch { leading = nil }
    automatic = (run, batch)
  }

  func current(_ id: String) -> LastExport? { recent[id] }

  func finish(_ requests: [ExportRequest]) {
    guard let receipt = QueueReceipt(requests: requests, active: nil),
      let destination = receipt.destinationID, Self.valid(destination),
      requests.allSatisfy({ $0.destinationID == destination && $0.root == receipt.root })
    else { return }
    let batch = automatic?.run == receipt.id ? automatic?.batch : nil
    let id = batch ?? receipt.id
    let previous = recent[destination]
    let sameBatch = previous?.id == id && receipt.source == .autoSync
    let earlier = batch != nil && leading?.destination == destination ? leading?.groups ?? [] : []
    // An idle scheduled check should not replace the last meaningful result.
    if receipt.source == .autoSync && !sameBatch
      && receipt.groups.allSatisfy({
        $0.admitted == 0 && !$0.scanIncomplete && $0.state != .stopped
      })
    {
      if batch != nil { leading = (destination, earlier + receipt.groups) }
      return
    }
    leading = nil
    let result = LastExport(
      id: id, destination: destination, root: receipt.root, source: receipt.source,
      endedAt: Date(), groups: (sameBatch ? previous?.groups ?? [] : earlier) + receipt.groups,
      legacy: nil)
    recent[destination] = result
    unsaved.remove(destination)
    guard let root else { return }
    io.async { [weak self] in
      do {
        let file = Self.file(root, destination)
        try FileManager.default.createDirectory(
          at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(result).write(to: file, options: .atomic)
      } catch {
        Task { @MainActor in
          guard let self, self.recent[destination] == result else { return }
          self.unsaved.insert(destination)
        }
      }
    }
  }

  func load(_ destination: String) async -> LastExport? {
    guard Self.valid(destination) else { return nil }
    if let value = recent[destination] { return value }
    guard let root else { return nil }
    let saved: LastExport? = await withCheckedContinuation { continuation in
      io.async {
        let url = Self.file(root, destination)
        if let data = try? Data(contentsOf: url) {
          let value = try? JSONDecoder().decode(LastExport.self, from: data)
          continuation.resume(returning: value?.isValid(for: destination) == true ? value : nil)
          return
        }
        let legacy = root.appending(path: "AutoSync/destinations").appending(path: destination)
          .appending(path: "lastRunSummary.json")
        guard let data = try? Data(contentsOf: legacy),
          let summary = try? JSONDecoder().decode(ExportRunSummary.self, from: data)
        else {
          continuation.resume(returning: nil)
          return
        }
        continuation.resume(returning: .previous(summary, destination: destination))
      }
    }
    return recent[destination] ?? saved
  }

  func flush() async {
    await withCheckedContinuation { continuation in io.async { continuation.resume() } }
  }

  private nonisolated static func valid(_ id: String) -> Bool {
    !id.isEmpty && id != "." && id != ".." && !id.contains("/") && !id.contains("\0")
  }

  private nonisolated static func file(_ root: URL, _ destination: String) -> URL {
    root.appending(path: "LastExport").appending(path: destination + ".json")
  }
}
