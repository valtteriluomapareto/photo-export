import Foundation

/// One accepted start, shared by every job it produces. Retain counts, never the asset list.
/// Generation protects cancellation. Batch identity separates consecutive runs in one generation.
@MainActor
final class ExportRequest: Equatable {
  enum Store { case timeline, collection }

  nonisolated static func == (lhs: ExportRequest, rhs: ExportRequest) -> Bool { lhs === rhs }

  let id = UUID()
  let batchID: UUID
  let submission: Int
  let source: ExportRunSource
  private(set) var generation: Int
  let store: Store
  let destinationID: String?
  private(set) var root: URL?
  nonisolated let settings: ExportSettingsSnapshot

  nonisolated init(
    batchID: UUID, submission: Int = 0, source: ExportRunSource, generation: Int, store: Store,
    destinationID: String?, root: URL?, settings: ExportSettingsSnapshot
  ) {
    self.batchID = batchID
    self.submission = submission
    self.source = source
    self.generation = generation
    self.store = store
    self.destinationID = destinationID
    self.root = root
    self.settings = settings
  }

  func rebind(generation: Int, root: URL) {
    self.generation = generation
    self.root = root
  }

  // A move may commit after the UI has already parked the job. Keep its outcome
  // until that same job settles, including a partially saved Live Photo.
  var committedAsset: String?
  // Only a dispatched writer can prove completion. Its obligations may differ
  // from the reservations made while scanning, e.g. after a new edit.
  var outstandingOutputs: Set<ExportVariant>?
  var retryIssue: ExportIssue?
  var title = "Export"
  var usesPlacementTitle = false

  // Only explicit group requests fold child clocks into a parent. The keys are
  // timeline placement IDs or album local IDs within this request's store.
  var sidebarGroups: [String: LibrarySelection] = [:]

  func includeFolders(in tree: [PhotoCollectionDescriptor], selected: Set<LibrarySelection>?) {
    for folder in tree where folder.kind == .folder {
      guard let id = folder.localIdentifier else { continue }
      let group = LibrarySelection.folder(collectionId: id)
      if let selected, !selected.contains(group) {
        includeFolders(in: folder.children, selected: selected)
      } else {
        for album in PhotoCollectionDescriptor.albumLocalIds(under: folder) {
          sidebarGroups[album] = group
        }
      }
    }
  }
  private(set) var historyCount = 0
  private(set) var skippedCount = 0
  var failedAttempts: [FailedAttempt] = []
  private(set) var failures: Set<ExportIssue.Key> = []

  func captureFailures(_ effects: ExportJobEffects, asset: String, placement: ExportPlacement) {
    for variant in effects.failures {
      failures.insert(
        .init(
          source: placement.kind == .timeline ? .timeline : .collection(placement.id),
          assetId: asset, variantRaw: variant.rawValue))
    }
  }

  private(set) var sharedCount = 0
  private(set) var scanning = true
  private(set) var incompleteScan = false
  private(set) var interrupted = false
  private(set) var admittedCount = 0
  private(set) var writtenCount = 0
  private(set) var adoptedCount = 0
  private(set) var alreadyCompleteCount = 0
  private(set) var deferredCount = 0
  private(set) var failedCount = 0
  private(set) var failedVariantCount = 0
  private(set) var partialFailureCount = 0
  private(set) var settledCount = 0
  private(set) var missingLocationCount = 0

  /// Includes the job removed from the queue while the writer is running.
  var remainingCount: Int { admittedCount - settledCount }

  func admit(jobs: Int, alreadyComplete: Int, deferred: Int, shared: Int = 0) {
    sharedCount += shared
    historyCount += alreadyComplete
    skippedCount += deferred
    admittedCount += jobs
    alreadyCompleteCount += alreadyComplete
    deferredCount += deferred
  }

  func markIncomplete() { incompleteScan = true }

  func finishScan(failed: Bool) {
    scanning = false
    if failed { markIncomplete() }
  }

  func interrupt() {
    guard scanning || remainingCount > 0 else { return }
    interrupted = true
    if scanning { finishScan(failed: true) }
  }

  /// A placement is counted once. Partial failures are a subset of failures.
  func settle(_ effects: ExportJobEffects, historyFailed: Bool = false) {
    committedAsset = nil
    outstandingOutputs = nil
    settledCount += 1
    failedVariantCount += effects.failures.count
    if effects.missingLocation { missingLocationCount += 1 }
    if historyFailed || !effects.failures.isEmpty {
      failedCount += 1
      if effects.wrote || effects.adopted { partialFailureCount += 1 }
    } else if effects.deferred {
      deferredCount += 1
    } else if effects.wrote {
      writtenCount += 1
    } else if effects.adopted {
      adoptedCount += 1
    } else {
      alreadyCompleteCount += 1
    }
  }
}

/// Private to one executing placement. Only the owning job may settle it after flushing history.
@MainActor
final class ExportJobEffects {
  var localSpaceExhausted = false
  var wrote = false
  var adopted = false
  var cancelled = false
  var deferred = false
  /// A file was saved without the location Photos has for the photo.
  var missingLocation = false
  var failures: Set<ExportVariant> = []
}
