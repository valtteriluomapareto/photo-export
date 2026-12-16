import AppKit

struct DriveDevice: Equatable, Sendable {
  let root: URL
  let local: Bool
  let internalDisk: Bool
  let removable: Bool
  let ejectable: Bool

  var eligible: Bool {
    root.isFileURL && root.standardizedFileURL.path != "/" && local && !internalDisk
      && (removable || ejectable)
  }

  static func inspect(_ url: URL) -> Self? {
    guard
      let info = try? url.resourceValues(forKeys: [
        .volumeURLKey, .volumeIsLocalKey, .volumeIsInternalKey,
        .volumeIsRemovableKey, .volumeIsEjectableKey,
      ]), let root = info.volume
    else { return nil }
    return Self(
      root: root, local: info.volumeIsLocal == true,
      internalDisk: info.volumeIsInternal != false, removable: info.volumeIsRemovable == true,
      ejectable: info.volumeIsEjectable == true)
  }
}

@MainActor
protocol EjectDestination: ExportDestination {
  var driveAccess: DriveAccess { get }
}

/// A scope outlives logical cancellation. Block new readers before waiting
/// for active writers, validation, Finder lookups and import scans to release it.
@Observable
@MainActor
final class DriveAccess {
  private var readers = 0
  private(set) var closed = false
  private var waiter: CheckedContinuation<Void, Never>?

  var isWaiting: Bool { waiter != nil }

  func enter() -> Bool {
    guard !closed else { return false }
    readers += 1
    return true
  }

  func leave() {
    precondition(readers > 0)
    readers -= 1
    if readers == 0 {
      waiter?.resume()
      waiter = nil
    }
  }

  func close() -> Bool {
    guard !closed else { return false }
    closed = true
    return true
  }

  func waitUntilIdle() async {
    guard readers > 0 else { return }
    await withCheckedContinuation { waiter = $0 }
  }

  func reopen() { closed = false }
}

extension ExportManager {
  var canEject: Bool {
    guard recovery.eject != nil, let drive = exportDestination as? any EjectDestination,
      !drive.driveAccess.closed, drive.canExportNow, let folder = drive.recoveryFolder,
      folder.device?.eligible == true, folder.verifiable,
      activeRunContext == nil, !isRunning, !isPreparingExport, !isImporting,
      !previousBackupMissing, !importCoordinator.requiresHistoryCheck,
      exportRecordStore.state == .ready, collectionExportRecordStore.state == .ready
    else { return false }
    if recovery.isHolding { return recovery.reason == .busy || recovery.reason == .ready }
    return isPaused || !hasActiveExportWork
  }

  func ejectDrive() async {
    guard canEject, let eject = recovery.eject,
      let drive = exportDestination as? any EjectDestination,
      let original = drive.recoveryFolder, let device = original.device,
      let root = drive.selectedFolderURL, original.matches(original)
    else { return }
    let idle = recovery.idleEject || !hasActiveExportWork
    if !recovery.isHolding {
      if idle {
        recovery.original = original
        recovery.idleEject = true
        recovery.hold(.ejecting)
      } else {
        guard parkManualQueue(.ejecting) else { return }
      }
    }
    guard recovery.original?.matches(original) == true, drive.driveAccess.close() else {
      recovery.show(.wrongFolder)
      return
    }
    recovery.show(.ejecting)
    let ticket = recovery.ticket
    let revision = drive.recoveryRevision
    defer { drive.driveAccess.reopen() }
    await recovery.settlement?.value
    await drive.driveAccess.waitUntilIdle()
    await variantExporter.waitForFinalCommit(onWait: nil)
    await recordStoreRouter.waitForCancellationCleanup()
    do {
      try await flushRecoveryHistory()
      guard recovery.ticket == ticket else { return }
      guard !Task.isCancelled, root == drive.selectedFolderURL, revision == drive.recoveryRevision,
        drive.canExportNow, !isImporting, !isRunning, !isPreparingExport,
        exportRecordStore.hasDurableRecords && collectionExportRecordStore.hasDurableRecords
      else { throw CancellationError() }
      try await eject(original)
      guard recovery.ticket == ticket else { return }
      recovery.show(.ejected)
      if let destination = drive as? ExportDestinationManager {
        destination.didEject()
      }
      if idle {
        progressState.manualSummary = nil
        progressState.notice = .init(
          message: "\(device.root.lastPathComponent) ejected. You can disconnect the drive.")
        recovery.release()
      }
    } catch {
      if recovery.ticket == ticket { recovery.show(.busy) }
    }
  }
}

#if DRIVE_EJECT_VALIDATION
  /// Enable only in the signed device-validation build until #598 is complete.
  extension DriveDevice {
    static func eject(_ expected: RecoveryFolder) async throws {
      guard let device = expected.device, device.eligible,
        let volume = expected.volume
      else { throw CocoaError(.fileReadUnknown) }
      try await runDetached {
        var fresh = device.root
        fresh.removeAllCachedResourceValues()
        let current = try fresh.resourceValues(forKeys: [.volumeUUIDStringKey])
        guard current.volumeUUIDString == volume, inspect(fresh) == device else {
          throw CocoaError(.fileReadUnknown)
        }
        try NSWorkspace.shared.unmountAndEjectDevice(at: fresh)
      }
    }
  }
#endif
