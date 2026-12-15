import AppKit
import SwiftUI

/// Capture and recheck the record and destination on either side of the
/// filesystem lookup. A Timeline date edit does not move previously saved files.
@MainActor
enum RecordedFileReveal {
  struct Saved: Equatable, Sendable {
    let placement: ExportPlacement
    let records: [ExportVariant: ExportVariantRecord]
    let ticket: RecordMutationTicket
    let destination: String
    let generation: Int?
  }

  static func show(
    assetId: String, placement: ExportPlacement, manager: ExportManager,
    validate: ((URL, Saved) async -> [URL])? = nil,
    open: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
  ) async -> Bool {
    let destination = manager.exportDestination
    guard !Task.isCancelled,
      let snapshot = capture(assetId: assetId, placement: placement, manager: manager),
      let root = destination.beginScopedAccess()
    else { return false }
    defer { destination.endScopedAccess(for: root) }
    guard root == destination.selectedFolderURL else { return false }
    let files: [URL]
    if let validate {
      files = await validate(root, snapshot)
    } else {
      files = await existingFiles(root, snapshot, fileSystem: manager.fileSystem)
    }
    guard !Task.isCancelled, !files.isEmpty, root == destination.selectedFolderURL,
      snapshot == capture(assetId: assetId, placement: placement, manager: manager)
    else { return false }
    open(files)
    return true
  }

  private static func capture(assetId: String, placement: ExportPlacement, manager: ExportManager)
    -> Saved?
  {
    guard !manager.isImporting, !manager.previousBackupMissing,
      !manager.importCoordinator.requiresHistoryCheck,
      manager.exportDestination.canImportNow,
      let id = manager.recordStoreRouter.destinationId(for: placement)
    else { return nil }
    let drive = manager.exportDestination as? ExportDestinationManager
    if let drive, !drive.canRevealFiles || drive.destinationId != id { return nil }
    let ticket: RecordMutationTicket
    let saved: ExportPlacement
    if placement.kind == .timeline {
      guard manager.exportRecordStore.state == .ready,
        let record = manager.exportRecordStore.exportInfo(assetId: assetId),
        (1...9999).contains(record.year), (1...12).contains(record.month)
      else { return nil }
      saved = .timeline(year: record.year, month: record.month)
      ticket = manager.exportRecordStore.mutationTicket
    } else {
      guard manager.collectionExportRecordStore.state == .ready,
        let current = manager.collectionExportRecordStore.placement(id: placement.id),
        current.kind == placement.kind, current.relativePath == placement.relativePath
      else { return nil }
      saved = current
      ticket = manager.collectionExportRecordStore.mutationTicket
    }
    let variants = manager.recordStoreRouter.variants(forAssetId: assetId, placement: placement)
      .filter { $0.value.status == .done }
    guard !variants.isEmpty else { return nil }
    return Saved(
      placement: saved, records: variants, ticket: ticket, destination: id,
      generation: drive?.validationGeneration)
  }

  private static func existingFiles(_ root: URL, _ saved: Saved, fileSystem: any FileSystemService)
    async -> [URL]
  {
    await Task.detached(priority: .userInitiated) {
      saved.records.values.compactMap { record in
        guard
          let path = try? ReconciliationFileChecker.filePath(
            root: root, placement: saved.placement,
            filename: record.filename, subfolder: record.subfolder),
          path.hasPrefix(root.path + "/")
        else { return nil }
        // Reject links at every level beneath the chosen folder, including
        // a symlink to another file inside the backup.
        let file = URL(fileURLWithPath: path, isDirectory: false)
        guard (try? fileSystem.regularFileSize(at: file)) != nil else { return nil }
        var cursor = file.deletingLastPathComponent()
        while cursor.path != root.path {
          guard let entry = try? fileSystem.itemIdentity(at: cursor),
            let directory = try? fileSystem.directoryIdentity(at: cursor),
            entry.device == directory.device, entry.inode == directory.inode
          else { return nil }
          let parent = cursor.deletingLastPathComponent()
          guard parent.path != cursor.path else { return nil }
          cursor = parent
        }
        return file
      }
    }.value
  }
}

extension EnvironmentValues {
  @Entry var revealDestination: String?
}

struct RecordedFileButton: View {
  let manager: ExportManager
  let assetId: String
  let placement: ExportPlacement
  @State private var request: Task<Void, Never>?
  @State private var missing = false

  var body: some View {
    if !manager.isImporting && !manager.previousBackupMissing
      && !manager.importCoordinator.requiresHistoryCheck
    {
      Button(request != nil ? "Checking…" : "Show in Finder") {
        request = Task {
          let shown = await RecordedFileReveal.show(
            assetId: assetId, placement: placement, manager: manager)
          guard !Task.isCancelled else { return }
          request = nil
          missing = !shown
        }
      }
      .disabled(request != nil)
      .onDisappear {
        request?.cancel()
        request = nil
      }
      .alert("Couldn’t locate the exported files", isPresented: $missing) {
        Button("OK") {}
      } message: {
        Text("Check the selected export folder and make sure the files are still there.")
      }
    }
  }
}
