import Combine
import Foundation
import Observation

/// Independent of the logical history key. A volume name or a path can be reused.
struct RecoveryFolder: Equatable, Sendable {
  let volume: String?
  let file: UInt64?
  let bytes: Int64?
  var device: DriveDevice?

  var verifiable: Bool { matches(self) }

  func matches(_ other: Self?) -> Bool {
    guard let volume, !volume.isEmpty, let file, file != 0 else { return false }
    return other?.volume == volume && other?.file == file
  }

  func verifyPhysicalIdentity(at root: URL) throws {
    guard matches(Self.inspect(root)) else { throw RecoveryScope.ChangedFolder() }
  }
}

/// Only inspect the files belonging to admitted, unfinished requests.
struct RecoveryScope: Sendable {
  var placements: [String: [String: Set<String>]] = [:]
  let original: RecoveryFolder?

  @MainActor init(jobs: ArraySlice<ExportManager.ExportJob>, original: RecoveryFolder?) {
    self.original = original
    for job in jobs {
      placements[job.placement.id, default: [:]][job.assetLocalIdentifier, default: []]
        .formUnion(job.requirements.map(\.rawValue))
    }
  }

  func verify(_ root: URL) throws {
    if let original, !original.matches(RecoveryFolder.inspect(root)) {
      throw ChangedFolder()
    }
  }
  struct ChangedFolder: Error {}
}

@Observable
@MainActor
final class DriveRecovery {
  enum Reason: Equatable {
    case settling, full, localFull, denied, readOnly, offline, checking, wrongFolder, history,
      photos, ready
    case ejecting, busy, ejected
  }

  typealias Eject = @MainActor (RecoveryFolder) async throws -> Void
  #if DRIVE_EJECT_VALIDATION
    var eject: Eject? = DriveDevice.eject
  #else
    var eject: Eject?
  #endif
  var stopRequested = false
  @ObservationIgnored private var announced: UUID?
  func announcement(for state: Reason) -> String? {
    guard reason == state, ticket != announced else { return nil }
    announced = ticket
    return state.title + ". " + state.message
  }

  var idleEject = false
  var original: RecoveryFolder?
  private(set) var reason: Reason?
  private(set) var interruption: Reason?
  private(set) var ticket = UUID()
  var isHolding: Bool { reason != nil }
  let held = CurrentValueSubject<Bool, Never>(false)
  @ObservationIgnored var settlement: Task<Void, Never>?

  func hold(_ cause: Reason) {
    ticket = UUID()
    interruption = cause
    reason = .settling
    held.send(true)
  }

  func show(_ state: Reason) {
    ticket = UUID()
    reason = state
  }

  func release() {
    guard isHolding else { return }
    ticket = UUID()
    reason = nil
    interruption = nil
    idleEject = false
    stopRequested = false
    held.send(false)
  }
}

extension ExportManager {
  /// Only a new explicit action can turn a successful check into writes.
  func checkRecovery(resume: Bool) async {
    guard !recovery.idleEject, let reason = recovery.reason,
      ![.checking, .settling, .ejecting].contains(reason),
      !resume || reason == .ready || reason == .busy,
      let batch = exportRequests.first, let id = batch.destinationID
    else { return }
    recovery.show(.checking)
    let ticket = recovery.ticket
    let drive = exportDestination
    drive.refreshRecoveryFolder()
    let revision = drive.recoveryRevision
    await drive.waitForValidation()
    guard ticket == recovery.ticket else { return }
    guard revision == drive.recoveryRevision, let root = drive.selectedFolderURL else {
      recovery.show(.offline)
      return
    }
    guard drive.canExportNow else {
      switch (drive as? ExportDestinationManager)?.status {
      case .permissionRequired: recovery.show(.denied)
      case .readOnly: recovery.show(.readOnly)
      default: recovery.show(.offline)
      }
      return
    }
    guard recovery.original?.matches(drive.recoveryFolder) == true else {
      recovery.show(.wrongFolder)
      return
    }
    if recovery.interruption == .full, let bytes = drive.recoveryFolder?.bytes,
      bytes == 0
    {
      recovery.show(.full)
      return
    }
    let required = Set(pendingJobs.lazy.map { $0.request.store })
    if required.contains(.timeline) { await exportRecordStore.waitUntilSettled() }
    if required.contains(.collection) { await collectionExportRecordStore.waitUntilSettled() }
    guard ticket == recovery.ticket else { return }
    let current = {
      self.recovery.ticket == ticket && drive.recoveryRevision == revision
        && drive.selectedFolderURL == root && drive.canExportNow
        && self.recovery.original?.matches(drive.recoveryFolder) == true
        && (!required.contains(.timeline)
          || (self.exportRecordStore.isConfigured(for: id) && self.canExportTimeline))
        && (!required.contains(.collection)
          || (self.collectionExportRecordStore.isConfigured(for: id) && self.canExportCollection))
        && !self.isImporting && !self.previousBackupMissing
        && !self.importCoordinator.requiresHistoryCheck
    }
    guard current() else {
      recovery.show(.history)
      return
    }
    guard photoLibraryService.isAuthorized else {
      recovery.show(.photos)
      return
    }
    guard let access = drive.beginScopedAccess() else {
      recovery.show(.denied)
      return
    }
    defer { drive.endScopedAccess(for: access) }
    guard access == root, current() else {
      if ticket == recovery.ticket { recovery.show(.wrongFolder) }
      return
    }
    do {
      try await flushRecoveryHistory(required)
      guard current(), !Task.isCancelled else { throw CancellationError() }
      guard resume else {
        recovery.show(.ready)
        return
      }
      let scope = RecoveryScope(
        jobs: pendingJobs,
        original: drive.verifiesPhysicalFolder ? recovery.original : nil)
      if required.contains(.timeline) {
        _ = try await exportRecordStore.reconcileAgainstFilesystem(
          at: root, recovery: scope, isCurrent: current)
        guard current() else { throw CancellationError() }
      }
      if required.contains(.collection) {
        _ = try await collectionExportRecordStore.reconcileAgainstFilesystem(
          at: root, recovery: scope, isCurrent: current)
        guard current() else { throw CancellationError() }
      }
      try await flushRecoveryHistory(required)
      try await runDetached { try scope.verify(root) }
      guard current(), !Task.isCancelled, photoLibraryService.isAuthorized else {
        throw CancellationError()
      }
      restoreParkedJobs(root: root)
    } catch is RecoveryScope.ChangedFolder {
      if ticket == recovery.ticket { recovery.show(.wrongFolder) }
    } catch {
      if ticket == recovery.ticket { recovery.show(.history) }
    }
  }

  // Eject still requires both stores, including when there are no queued jobs.
  func flushRecoveryHistory(
    _ stores: Set<ExportRequest.Store> = [.timeline, .collection]
  ) async throws {
    if stores.contains(.timeline) { try await exportRecordStore.flush() }
    if stores.contains(.collection) { try await collectionExportRecordStore.flush() }
  }
}
