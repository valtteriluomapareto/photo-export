import Foundation

/// A snapshot of one batch. Never infer successful writes from the coordinator's job count.
struct QueueReceipt: Equatable, Identifiable {
  enum State: String, Codable, Sendable {
    case scanning = "Scanning"
    case exporting = "Exporting"
    case queued = "Queued"
    case paused = "Paused"
    case complete = "Complete"
    case incomplete = "Incomplete"
    case stopped = "Stopped"
    case empty = "Nothing to export"
    case shared = "Shared with earlier requests"
    case ownComplete = "Additional items complete"
    case deferred = "Deferred"
    case covered = "Already exported"
  }

  struct Group: Equatable, Identifiable, Codable, Sendable {
    let id: UUID
    let title: String
    let settings: ExportSettingsSnapshot
    let state: State
    let scanning: Bool
    let scanIncomplete: Bool
    let admitted: Int
    let processed: Int
    let written: Int
    let adopted: Int
    let unchanged: Int
    let history: Int
    let shared: Int
    let attempts: [FailedAttempt]?
    let failed: Int
    let partial: Int
    let skipped: Int
    let deferred: Int
    var remaining: Int { admitted - processed }

    /// Targeted retries execute one job per file version. Preserve every failed
    /// attempt but report a placement only when all its selected versions settle.
    @MainActor
    init(retries: [ExportRequest], first: ExportRequest, active: UUID?, paused: Bool) {
      id = first.id
      title = first.retryIssue.map { "Retry · \($0.scopeLabel)" } ?? first.title
      settings = first.settings
      scanning = retries.contains(where: \.scanning)
      scanIncomplete = retries.contains(where: \.incompleteScan)
      let stopped = retries.contains(where: \.interrupted)
      let pending = scanning || stopped || retries.contains { $0.remainingCount > 0 }
      let errors = retries.flatMap(\.failedAttempts)
      attempts = errors.isEmpty ? nil : errors
      admitted = retries.contains { $0.admittedCount > 0 } ? 1 : 0
      processed = pending ? 0 : admitted
      history = 0
      shared = 0
      skipped = admitted == 0 && !scanning && retries.contains { $0.skippedCount > 0 } ? 1 : 0
      let wrote = retries.contains { $0.writtenCount > 0 }
      let found = retries.contains { $0.adoptedCount > 0 || $0.alreadyCompleteCount > 0 }
      failed = processed > 0 && retries.contains { $0.failedCount > 0 } ? 1 : 0
      partial =
        failed > 0 && (wrote || found || retries.contains { $0.partialFailureCount > 0 }) ? 1 : 0
      deferred =
        processed > 0 && failed == 0
          && retries.contains { $0.deferredCount > 0 || $0.incompleteScan }
        ? 1 : 0
      let complete = processed - failed - deferred
      written = wrote ? complete : 0
      adopted = !wrote && retries.contains { $0.adoptedCount > 0 } ? complete : 0
      unchanged = complete - written - adopted
      if stopped {
        state = .stopped
      } else if active == id && pending {
        state = paused ? .paused : .exporting
      } else if scanning {
        state = .scanning
      } else if pending {
        state = .queued
      } else if scanIncomplete || failed > 0 {
        state = .incomplete
      } else {
        state = skipped + deferred > 0 ? .deferred : .complete
      }
    }

    @MainActor
    init(_ request: ExportRequest, active: UUID?, paused: Bool) {
      id = request.id
      title = request.title
      settings = request.settings
      scanning = request.scanning
      scanIncomplete = request.incompleteScan
      admitted = request.admittedCount
      processed = request.settledCount
      written = request.writtenCount
      adopted = request.adoptedCount
      history = request.historyCount
      unchanged = request.alreadyCompleteCount - history
      shared = request.sharedCount
      attempts = request.failedAttempts.isEmpty ? nil : request.failedAttempts
      failed = request.failedCount
      partial = request.partialFailureCount
      skipped = request.skippedCount
      deferred = request.deferredCount - skipped
      if request.interrupted {
        state = .stopped
      } else if id == active && admitted > processed {
        state = paused ? .paused : .exporting
      } else if scanning {
        state = .scanning
      } else if admitted > processed {
        state = .queued
      } else if scanIncomplete || failed > 0 {
        state = .incomplete
      } else if deferred + skipped > 0 {
        state = .deferred
      } else if admitted > 0 {
        state = shared > 0 ? .ownComplete : .complete
      } else if shared > 0 {
        state = .shared
      } else if history > 0 {
        state = .covered
      } else {
        state = .empty
      }
    }
  }

  let id: UUID
  let destinationID: String?
  let root: URL?
  let source: ExportRunSource
  private struct RetryKey: Hashable {
    let destination: String
    let source: ExportIssue.Source
    let asset: String

    init(_ issue: ExportIssue) {
      destination = issue.destinationId
      source = issue.id.source
      asset = issue.assetId
    }
  }

  let groups: [Group]
  let combinesRetries: Bool
  let active: UUID?
  var current: Group? { groups.first { $0.id == active } }
  var processed: Int { groups.reduce(0) { $0 + $1.processed } }
  var remaining: Int { groups.reduce(0) { $0 + $1.remaining } }
  var failed: Int { groups.reduce(0) { $0 + $1.failed } }

  @MainActor
  init?(requests: [ExportRequest], active: UUID?, paused: Bool = false) {
    guard let first = requests.first else { return nil }
    id = first.batchID
    destinationID = first.destinationID
    root = first.root
    source = first.source
    let batch = requests.filter { $0.batchID == first.batchID }
    var retries: [RetryKey: [ExportRequest]] = [:]
    var activeGroup = active
    for request in batch {
      guard let issue = request.retryIssue else { continue }
      let key = RetryKey(issue)
      retries[key, default: []].append(request)
      if active == request.id { activeGroup = retries[key]?.first?.id }
    }
    self.active = activeGroup
    groups = batch.compactMap { request in
      if let issue = request.retryIssue,
        let versions = retries[RetryKey(issue)],
        versions.count > 1
      {
        guard versions.first === request else { return nil }
        return Group(retries: versions, first: request, active: activeGroup, paused: paused)
      }
      return Group(request, active: activeGroup, paused: paused)
    }
    combinesRetries = groups.count < batch.count
  }
}

extension ExportManager {
  /// Only inspect the failed variants for this batch, not the entire library.
  func hasIssues(for receipt: QueueReceipt) -> Bool {
    guard receipt.failed > 0, receipt.id == progressState.requests.first?.batchID,
      let destination = receipt.destinationID, receipt.root == exportDestination.selectedFolderURL
    else { return false }
    _ = exportRecordStore.mutationCounter
    _ = collectionExportRecordStore.mutationCounter
    for request in progressState.requests where request.destinationID == destination {
      for key in request.failures {
        let record: ExportVariantRecord?
        switch key.source {
        case .timeline:
          guard exportRecordStore.state == .ready, exportRecordStore.destinationId == destination,
            let variant = ExportVariant(rawValue: key.variantRaw)
          else { continue }
          record = exportRecordStore.recordsById[key.assetId]?.variants[variant]
        case .collection(let placement):
          guard collectionExportRecordStore.state == .ready,
            collectionExportRecordStore.destinationId == destination
          else { continue }
          record =
            collectionExportRecordStore.recordBodies[placement]?[key.assetId]?.variants[
              key.variantRaw]
        }
        if record?.status == .failed && record?.reason != .editedUnavailableOriginalBackedUp
          && record?.reason != .pairedVideoUnavailable
        {
          return true
        }
      }
    }
    return false
  }
}
