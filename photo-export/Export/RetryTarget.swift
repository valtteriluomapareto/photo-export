import Foundation

/// A retry is tied to a single saved attempt. Keep the failed record intact while
/// staging bytes, so Stop leaves the same actionable issue even after a relaunch.
@MainActor
final class RetryTarget: Equatable {
  nonisolated static func == (lhs: RetryTarget, rhs: RetryTarget) -> Bool { lhs === rhs }
  struct Stale: Error {}
  let issue: ExportIssue
  let variant: ExportVariant
  let placement: ExportPlacement
  let settings: ExportSettingsSnapshot
  private let recovered: Bool
  private let root: URL
  private let token: DestinationMenuToken?
  private let record: ExportVariantRecord
  private let ticket: RecordMutationTicket
  private let expectedRetry: RetryEntry?
  private weak var manager: ExportManager?

  var store: ExportRequest.Store { placement.kind == .timeline ? .timeline : .collection }

  init?(
    _ issue: ExportIssue, manager: ExportManager, recoveredSettings: ExportSettingsSnapshot? = nil
  ) {
    guard issue.showsRetry, let variant = issue.variant,
      let root = manager.exportDestination.selectedFolderURL,
      let placement = Self.placement(for: issue, manager: manager),
      let record = manager.recordStoreRouter.variants(
        forAssetId: issue.assetId, placement: placement)[variant],
      record.status == .failed, record.failureDate == issue.failedAt, record.reason == issue.reason,
      issue.attempt == record, issue.path == placement.relativePath
    else { return nil }
    self.issue = issue
    self.variant = variant
    self.root = root
    self.manager = manager
    self.record = record
    self.placement = placement
    self.settings = recoveredSettings ?? ExportSettingsSnapshot(manager: manager)
    recovered = recoveredSettings != nil
    token = (manager.exportDestination as? ExportDestinationManager).map(DestinationMenuToken.init)
    ticket =
      placement.kind == .timeline
      ? manager.exportRecordStore.mutationTicket
      : manager.collectionExportRecordStore.mutationTicket
    expectedRetry = manager.retryScheduler?.entry(for: issue)
    guard issue.retry == nil || expectedRetry == issue.retry else { return nil }
  }

  private static func placement(for issue: ExportIssue, manager: ExportManager) -> ExportPlacement?
  {
    switch issue.id.source {
    case .timeline:
      guard let saved = manager.exportRecordStore.exportInfo(assetId: issue.assetId),
        (1...9999).contains(saved.year), (1...12).contains(saved.month)
      else { return nil }
      return .timeline(year: saved.year, month: saved.month)
    case .collection(let id):
      return manager.collectionExportRecordStore.placement(id: id)
    }
  }

  func refreshed(for manager: ExportManager) -> RetryTarget? {
    guard manager.retryScheduler?.entry(for: issue) == expectedRetry else { return nil }
    let previous = FailedAttempt(
      assetID: issue.assetId, placement: placement, variant: variant, record: record)
    guard let fresh = previous.target(for: manager, destination: issue.destinationId),
      fresh.placement.relativePath == placement.relativePath, fresh.expectedRetry == expectedRetry
    else { return nil }
    return RetryTarget(fresh.issue, manager: manager, recoveredSettings: settings)
  }

  /// Explain only exclusions known before looking up the current Photos asset.
  var unavailableReason: String? {
    Self.unavailableReason(for: variant, at: placement, settings: settings)
  }

  static func unavailableReason(
    for variant: ExportVariant, at placement: ExportPlacement, settings: ExportSettingsSnapshot
  ) -> String? {
    if placement.kind.variantPolicy == .singleResource && variant != .original {
      return "Shared Albums provide only one copy. This version can’t be retried."
    }
    if variant.isPairedVideo && !settings.livePhotosPaired {
      return
        "To retry the video, turn on “Export Live Photos as paired image + video” in Settings → Advanced."
    }
    return nil
  }

  func isCurrent() -> Bool {
    guard unavailableReason == nil, let manager,
      root == manager.exportDestination.selectedFolderURL,
      manager.destinationID(for: store) == issue.destinationId,
      ExportCommands.canStart(manager, store: store),
      manager.retryScheduler?.entry(for: issue) == expectedRetry,
      recovered || settings == ExportSettingsSnapshot(manager: manager),
      let current = Self.placement(for: issue, manager: manager), current == placement,
      current.kind == placement.kind,
      current.collectionLocalIdentifier == placement.collectionLocalIdentifier,
      current.relativePath == placement.relativePath,
      manager.recordStoreRouter.variants(forAssetId: issue.assetId, placement: placement)[variant]
        == record
    else { return false }
    if let drive = manager.exportDestination as? ExportDestinationManager {
      guard token == DestinationMenuToken(drive), drive.destinationId == issue.destinationId else {
        return false
      }
    }
    return ticket
      == (placement.kind == .timeline
        ? manager.exportRecordStore.mutationTicket
        : manager.collectionExportRecordStore.mutationTicket)
  }

  func isCurrentAlbum() async -> Bool {
    guard placement.kind == .album || placement.kind == .sharedAlbum else { return true }
    guard let manager, let id = placement.collectionLocalIdentifier,
      let tree = try? await manager.photoLibraryService.loadCollectionTree()
    else { return false }
    let selection: LibrarySelection =
      placement.kind == .album
      ? .album(collectionId: id) : .sharedAlbum(collectionId: id)
    let current = manager.collectionExportRecordStore.currentGridPlacement(
      for: selection, collections: tree)
    return current?.id == placement.id && current?.relativePath == placement.relativePath
  }

  /// Either half of a saved Live Photo pins the exact name of the other half,
  /// including any suffix assigned by a previous export.
  static func savedStem(
    for variant: ExportVariant, in variants: [ExportVariant: ExportVariantRecord]
  ) throws -> String? {
    let companion: ExportVariant
    switch variant {
    case .original: companion = .originalPairedVideo
    case .edited: companion = .editedPairedVideo
    case .originalPairedVideo: companion = .original
    case .editedPairedVideo: companion = .edited
    }
    guard let saved = variants[companion], saved.status == .done else { return nil }
    guard let name = saved.filename, !name.contains("/"), !name.contains("\0") else {
      throw Stale()
    }
    let stem = ExportDestinationResolver.splitFilename(name).base
    guard !stem.isEmpty, stem != ".", stem != ".." else { throw Stale() }
    return stem
  }

  func check() throws {
    guard isCurrent() else { throw Stale() }
  }

  func accepts(_ descriptor: AssetDescriptor) -> Bool {
    descriptor.id == issue.assetId
      && settings.outputs(for: descriptor, at: placement).contains(variant)
  }

  func acknowledge() {
    // A failed manual retry updates the record without replacing its older
    // automatic deadline. Acknowledge only the entry captured at submission.
    guard let manager, let scope = issue.scopeKey, let expected = expectedRetry,
      let failure = record.failureDate, expected == issue.retry || expected.lastFailedAt < failure,
      manager.destinationID(for: store) == issue.destinationId,
      manager.recordStoreRouter.variants(forAssetId: issue.assetId, placement: placement)[variant]?
        .status == .done
    else { return }
    manager.retryScheduler?.acknowledgeRetry(
      scope: scope, assetId: issue.assetId, variant: variant,
      expectedDestinationId: issue.destinationId, expectedEntry: expected)
  }
}

/// Keep the specific failed attempt with a result so reopening an older summary
/// cannot retry a newer failure or an unrelated item from the Issues tab.
struct FailedAttempt: Codable, Equatable, Sendable {
  let assetID: String
  let placement: ExportPlacement
  let variant: ExportVariant
  let record: ExportVariantRecord

  @MainActor func target(for manager: ExportManager, destination: String) -> RetryTarget? {
    guard
      let live = manager.recordStoreRouter.variants(forAssetId: assetID, placement: placement)[
        variant]
    else { return nil }
    var archived = record
    if let date = live.exportDate, let original = archived.exportDate,
      ExportIssuesProjection.samePersistedFailureTime(record: date, retry: original)
    {
      archived.exportDate = date
    }
    guard archived == live else { return nil }
    let source: ExportIssue.Source =
      placement.kind == .timeline ? .timeline : .collection(placement.id)
    let scope = AutoSyncManager.retryScopeKey(for: placement)
    let retry = manager.retryScheduler?.currentRetryState.entry(
      scope: scope, assetId: assetID, variant: variant)
    let matching = retry.flatMap { entry -> RetryEntry? in
      guard let date = live.failureDate,
        manager.retryScheduler?.currentRetryDestinationId == destination,
        ExportIssuesProjection.samePersistedFailureTime(record: date, retry: entry.lastFailedAt)
      else { return nil }
      return entry
    }
    let issue = ExportIssue(
      id: .init(source: source, assetId: assetID, variantRaw: variant.rawValue),
      destinationId: destination, scopeLabel: placement.displayName, scopeKey: scope,
      message: record.lastError ?? "Failure details unavailable", reason: record.reason,
      failedAt: live.failureDate, retry: matching, attempt: live, path: placement.relativePath)
    return RetryTarget(issue, manager: manager)
  }
}
