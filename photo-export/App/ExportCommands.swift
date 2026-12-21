import Foundation

/// All interactive exports check availability before asking for consent and again at dispatch.
@MainActor
enum ExportCommands {
  static func canStart(_ manager: ExportManager, store: ExportRequest.Store) -> Bool {
    unavailableReason(manager, store: store) == nil
  }

  static func unavailableReason(_ manager: ExportManager, store: ExportRequest.Store) -> String? {
    if manager.recovery.isHolding { return "Resume or stop the paused queue first." }
    if manager.isImporting { return "Wait for the import to finish." }
    if manager.previousBackupMissing || manager.importCoordinator.requiresHistoryCheck {
      return "Check the existing backup before exporting."
    }
    if !manager.photoLibraryService.isAuthorized { return "Allow access to Photos to export." }
    let history =
      store == .timeline
      ? manager.exportRecordStore.state : manager.collectionExportRecordStore.state
    return ManualExportAvailability(
      destinationCanExport: manager.exportDestination.canExportNow, history: history
    ).unavailableHelp(destinationHelp: "Choose an available, writable export folder.")
  }

  @MainActor
  struct Takeover: Identifiable {
    let id: UUID
    let label: String
    let scope: String?
    let store: ExportRequest.Store
    let root: URL?
    let destination: String?
    let perform: () -> Void

    func canConfirm(_ manager: ExportManager) -> Bool {
      manager.manualExportShouldConfirmSupersede && manager.activeRunContext?.runId == id
        && manager.exportDestination.selectedFolderURL == root
        && manager.destinationID(for: store) == destination && canStart(manager, store: store)
    }

    func confirm(_ manager: ExportManager) {
      guard canConfirm(manager) else { return }
      manager.supersedeForManualRun()
      perform()
    }
  }

  static func request(
    _ manager: ExportManager, store: ExportRequest.Store, label: String, scope: String? = nil,
    perform: @escaping () -> Void
  ) -> Takeover? {
    guard canStart(manager, store: store) else { return nil }
    guard manager.manualExportShouldConfirmSupersede, let id = manager.activeRunContext?.runId
    else {
      perform()
      return nil
    }
    return Takeover(
      id: id, label: label, scope: scope, store: store,
      root: manager.exportDestination.selectedFolderURL,
      destination: manager.destinationID(for: store), perform: perform)
  }

  @MainActor
  struct Stop: Identifiable {
    let id: UUID
    let automatic: Bool

    init?(_ manager: ExportManager) {
      guard manager.hasActiveExportWork, let request = manager.exportRequests.first else {
        return nil
      }
      id = request.batchID
      automatic = request.source == .autoSync
    }

    func remaining(_ manager: ExportManager) -> Int? {
      guard manager.hasActiveExportWork, manager.exportRequests.first?.batchID == id else {
        return nil
      }
      return manager.progressState.currentReceipt?.remaining ?? manager.queueCount
    }

    func confirm(_ manager: ExportManager, autoSync: AutoSyncManager) {
      guard remaining(manager) != nil, automatic == manager.manualExportShouldConfirmSupersede
      else { return }
      manager.stopQueue { cancel(manager, autoSync: autoSync) }
    }
  }

  static func cancel(_ manager: ExportManager, autoSync: AutoSyncManager) {
    if manager.manualExportShouldConfirmSupersede {
      autoSync.setEnabled(false)
      return
    }
    guard manager.hasActiveExportWork else { return }
    autoSync.holdAfterManualStop(destination: manager.exportRequests.first?.destinationID)
    manager.cancelAndClear(destinationChanged: false)
  }
}
