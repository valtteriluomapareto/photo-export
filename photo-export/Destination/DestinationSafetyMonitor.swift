import Combine
import Foundation
import os

/// Observes the destination identity and detects the
/// "destination has files but no matching records" state. Publishes a `Verdict` naming the
/// stable id it was reached for. `DestinationSnapshotAdapter` folds it into
/// `DestinationSnapshot.safety`: `.checking` until the verdict names the current destination,
/// then `.unsafeNeedsConfirmation` or `.safe`.
///
/// The confirmation is keyed on the **stable logical id**, not `fingerprint?.id`, so a user's
/// confirmation survives a network-share remount that drifts the fingerprint — otherwise the
/// re-keyed lookup would miss and re-prompt on every reconnect.
///
/// Existing files require confirmation when both record stores are empty, so a new
/// destination cannot silently start duplicate exports. Confirmations persist across
/// launches. See docs/reference/auto-export-behavior.md#destination-safety.
///
/// If the destination root contains any non-hidden entry and the record stores are
/// both empty *and* the user hasn't confirmed this destination before, the
/// monitor flags it. Switching to a previously-confirmed destination, or to
/// one with matching records, stays `.safe`.
@MainActor
final class DestinationSafetyMonitor: ObservableObject {
  /// The latest safety decision and the destination it belongs to. A destination whose
  /// stable id differs from `stableId` has not been checked yet.
  struct Verdict: Equatable {
    let stableId: String?
    let needsConfirmation: Bool
  }

  @Published private(set) var verdict = Verdict(stableId: nil, needsConfirmation: false)
  var needsSafetyConfirmation: Bool { verdict.needsConfirmation }
  /// `$verdict` for subscribers outside this type: synchronous, delivered before the value is
  /// stored, and replaying the current value (pinned by `PublisherParityTests`).
  var verdictPublisher: AnyPublisher<Verdict, Never> {
    $verdict.eraseToAnyPublisher()
  }

  private let identityPublisher: AnyPublisher<DestinationIdentity, Never>
  private let exportRecordStore: ExportRecordStore
  private let collectionExportRecordStore: CollectionExportRecordStore
  private let confirmationStore: any DestinationSafetyConfirmationStore
  /// Returns true when the destination directory contains user-visible
  /// files. Closure-based so tests can stub the filesystem walk without
  /// needing a real scoped-access URL. Production wires this from
  /// `ExportDestinationManager.beginScopedAccess` +
  /// `FileManager.contentsOfDirectory`.
  private let scanDirectory: @MainActor () async -> Bool
  private let log: Logger

  /// Cached most-recent identity observed via the publisher. Used by
  /// `confirmCurrentDestination()` so the confirm-action path doesn't need
  /// a separate accessor closure.
  private var currentIdentity: DestinationIdentity = .unavailable
  /// Tracks the most recent evaluation so a late-arriving scan result for a
  /// stale destination doesn't overwrite the current one. Plain Int suffices
  /// because all writes happen on @MainActor.
  private var evaluationGeneration: Int = 0
  private var observation: AnyCancellable?

  init(
    identityPublisher: AnyPublisher<DestinationIdentity, Never>,
    exportRecordStore: ExportRecordStore,
    collectionExportRecordStore: CollectionExportRecordStore,
    confirmationStore: any DestinationSafetyConfirmationStore,
    scanDirectory: @MainActor @escaping () async -> Bool,
    log: Logger = Logger.app(.destinationSafety)
  ) {
    self.identityPublisher = identityPublisher
    self.exportRecordStore = exportRecordStore
    self.collectionExportRecordStore = collectionExportRecordStore
    self.confirmationStore = confirmationStore
    self.scanDirectory = scanDirectory
    self.log = log
  }

  /// Convenience initializer that wires the production scan against
  /// `ExportDestinationManager.beginScopedAccess()` /
  /// `FileManager.contentsOfDirectory`. `AppCore` calls this; tests
  /// use the designated initializer with a stubbed `scanDirectory`.
  convenience init(
    destinationManager: ExportDestinationManager,
    exportRecordStore: ExportRecordStore,
    collectionExportRecordStore: CollectionExportRecordStore,
    confirmationStore: any DestinationSafetyConfirmationStore
  ) {
    let log = Logger.app(.destinationSafety)
    let scan: @MainActor () async -> Bool = { @MainActor [weak destinationManager] in
      guard let dm = destinationManager, let scopedURL = dm.beginScopedAccess() else {
        return false
      }
      defer { dm.endScopedAccess(for: scopedURL) }
      do {
        let contents = try FileManager.default.contentsOfDirectory(
          at: scopedURL, includingPropertiesForKeys: nil,
          options: [.skipsHiddenFiles])
        return !contents.isEmpty
      } catch {
        log.warning(
          "Safety scan failed at \(scopedURL.path, privacy: .private): \(error.localizedDescription, privacy: .private)"
        )
        return false
      }
    }
    self.init(
      identityPublisher: destinationManager.identityPublisher,
      exportRecordStore: exportRecordStore,
      collectionExportRecordStore: collectionExportRecordStore,
      confirmationStore: confirmationStore,
      scanDirectory: scan,
      log: log
    )
  }

  /// Whether `attach()` has subscribed to destination changes.
  var isAttached: Bool { observation != nil }

  /// Subscribe to destination changes. Called from `AppCore.start()` after the lifecycle
  /// coordinator has been attached, so the record stores are configured (or loading) for
  /// the current destination before we read their counts.
  func attach() {
    guard !isAttached else { return }
    observation =
      identityPublisher
      .removeDuplicates(by: { $0.stableId == $1.stableId })
      .receive(on: RunLoop.main)
      .sink { [weak self] identity in
        self?.currentIdentity = identity
        self?.evaluate(for: identity)
      }
  }

  /// User confirmed the destination's existing contents are theirs. Persist
  /// the confirmation and clear the flag.
  func confirmCurrentDestination() {
    // Only a destination that has been checked can be confirmed.
    guard let id = currentIdentity.stableId, verdict.stableId == id else { return }
    do {
      try confirmationStore.confirm(destinationId: id)
      log.info("User confirmed destination \(id, privacy: .private)")
    } catch {
      log.error(
        "Failed to persist safety confirmation for \(id, privacy: .private): \(error.localizedDescription, privacy: .private)"
      )
    }
    verdict = Verdict(stableId: id, needsConfirmation: false)
  }

  // MARK: - Private

  /// Records count only when the store holds this destination's history. A store still
  /// keyed to the previous destination (its switch waits for pending writes) reads as empty.
  private func hasOwnRecords(for id: String) -> Bool {
    (exportRecordStore.destinationId == id && !exportRecordStore.recordsById.isEmpty)
      || (collectionExportRecordStore.destinationId == id
        && !collectionExportRecordStore.placements.isEmpty)
  }

  private func evaluate(for identity: DestinationIdentity) {
    evaluationGeneration += 1
    let gen = evaluationGeneration

    guard let id = identity.stableId else {
      verdict = Verdict(stableId: nil, needsConfirmation: false)
      return
    }

    let confirmed = confirmationStore.isConfirmed(destinationId: id)
    let isLoading =
      !exportRecordStore.state.isSettled || !collectionExportRecordStore.state.isSettled
    if confirmed && !isLoading {
      verdict = Verdict(stableId: id, needsConfirmation: false)
      return
    }

    // Records present → user has used the app with this destination before;
    // no need to prompt. Both checks are O(1) on in-memory data. A store that is
    // still loading reads as empty, so it is judged after the scan instead.
    if !isLoading, hasOwnRecords(for: id) {
      verdict = Verdict(stableId: id, needsConfirmation: false)
      return
    }

    // A rapid A → B → A must not reuse A's previous verdict while the histories
    // are loading again. The adapter treats a missing verdict as unevaluated.
    if verdict.stableId != nil { verdict = Verdict(stableId: nil, needsConfirmation: false) }

    // Records empty — scan the destination directory. Async because the
    // scoped-access dance crosses an actor hop and the filesystem read
    // touches an external drive.
    Task { @MainActor [weak self] in
      guard let self else { return }
      // Confirmation skips the disk scan. Publishing early would consume the
      // automatic trigger while runExport still rejects the loading histories.
      let hasUserFiles = confirmed ? false : await self.scanDirectory()
      // Judge the loaded history, not the empty one a loading store shows.
      repeat {
        await self.exportRecordStore.waitUntilSettled()
        await self.collectionExportRecordStore.waitUntilSettled()
      } while !self.exportRecordStore.state.isSettled
        || !self.collectionExportRecordStore.state.isSettled
      // A newer evaluation owns the verdict. Any other result is written, so a destination
      // never stays unchecked waiting for an evaluation that will not come.
      guard self.evaluationGeneration == gen else { return }
      // Re-check the synchronous gates against the *post-scan* world, with both
      // stores' history loaded: if it has records, the destination is no longer
      // "records empty" and we must not flag it. Same for confirmation:
      // the user might have confirmed via another path while we waited.
      let recordsNowPresent = self.hasOwnRecords(for: id)
      let isConfirmed = self.confirmationStore.isConfirmed(destinationId: id)
      self.verdict = Verdict(
        stableId: id, needsConfirmation: hasUserFiles && !isConfirmed && !recordsNowPresent)
    }
  }
}
