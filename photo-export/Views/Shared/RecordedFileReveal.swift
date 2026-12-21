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

  enum Result: Equatable {
    case unavailable
    case partial(found: Int, recorded: Int)
    case complete
  }

  static func show(
    assetId: String, placement: ExportPlacement, manager: ExportManager,
    validate: ((URL, Saved) async -> [URL])? = nil,
    open: ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
  ) async -> Result {
    let destination = manager.exportDestination
    guard !Task.isCancelled,
      let snapshot = capture(assetId: assetId, placement: placement, manager: manager),
      let root = destination.beginScopedAccess()
    else { return .unavailable }
    defer { destination.endScopedAccess(for: root) }
    guard root == destination.selectedFolderURL else { return .unavailable }
    let files: [URL]
    if let validate {
      files = await validate(root, snapshot)
    } else {
      files = await existingFiles(root, snapshot, fileSystem: manager.fileSystem)
    }
    guard !Task.isCancelled, !files.isEmpty, root == destination.selectedFolderURL,
      snapshot == capture(assetId: assetId, placement: placement, manager: manager)
    else { return .unavailable }
    open(files)
    return files.count == snapshot.records.count
      ? .complete : .partial(found: files.count, recorded: snapshot.records.count)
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
  @State private var notice: String?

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
          switch shown {
          case .complete: notice = nil
          case .unavailable: notice = "Couldn’t locate the exported files"
          case .partial(let found, let recorded):
            notice = "Found \(found) of \(recorded) recorded files"
          }
        }
      }
      .disabled(request != nil)
      .onDisappear {
        request?.cancel()
        request = nil
      }
      .alert(
        notice ?? "",
        isPresented: Binding(
          get: { notice != nil }, set: { if !$0 { notice = nil } })
      ) {
        Button("OK") {}
      } message: {
        Text("Check the backup folder. Some files may be missing or inaccessible.")
      }
    }
  }
}
