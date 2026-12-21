import Foundation

/// A native menu may remain open across a validation or even an A → B → A switch.
struct DestinationMenuToken: Equatable, Sendable {
  let root: URL?
  let id: String?
  let generation: Int
  let historyID: String?

  @MainActor init(_ drive: ExportDestinationManager) {
    root = drive.selectedFolderURL
    id = drive.destinationId
    generation = drive.validationGeneration
    historyID = drive.lastExportID
  }

  @MainActor func canImport(_ drive: ExportDestinationManager, _ manager: ExportManager) -> Bool {
    self == Self(drive) && DestinationMenuStatus(drive, manager).importReason == nil
  }

  @MainActor func read<T: Sendable>(
    _ drive: ExportDestinationManager, lookup: (URL) async -> T
  ) async -> T? {
    guard !Task.isCancelled, self == Self(drive), drive.canImportNow,
      let url = drive.beginScopedAccess()
    else { return nil }
    defer { drive.endScopedAccess(for: url) }
    guard url == root else { return nil }
    let value = await lookup(url)
    guard !Task.isCancelled, self == Self(drive), drive.canImportNow else { return nil }
    return value
  }
}

struct DestinationVolume: Sendable {
  let name: String?
  let bytes: Int64?

  // A small fixed reserve is a warning only. Rendered asset sizes are unknown.
  var spaceWarning: String? {
    guard let bytes, (0..<100_000_000).contains(bytes) else { return nil }
    return "Space is low. This export may stop if the drive fills."
  }

  var space: String {
    guard let bytes, bytes >= 0 else { return "Available space unknown" }
    if bytes == 0 { return "0 bytes available" }
    return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) + " available"
  }

  static func inspect(_ url: URL) async -> Self {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .utility).async {
        var url = url
        url.removeAllCachedResourceValues()
        let info = try? url.resourceValues(forKeys: [.volumeNameKey, .volumeAvailableCapacityKey])
        continuation.resume(
          returning: Self(
            name: info?.volumeName, bytes: info?.volumeAvailableCapacity.map(Int64.init)))
      }
    }
  }
}

struct DestinationMenuStatus {
  let warning: String?
  let importReason: String?
  let canBrowse: Bool
  let canChoose: Bool
  let checking: Bool

  @MainActor init(
    _ drive: ExportDestinationManager, _ manager: ExportManager, conflict: Bool = false
  ) {
    let timeline = manager.exportRecordStore
    let albums = manager.collectionExportRecordStore
    let hold =
      manager.previousBackupMissing || manager.importCoordinator.requiresHistoryCheck
      || (drive.canImportNow && !drive.canRevealFiles)
    let id = drive.destinationId
    let matching = timeline.isConfigured(for: id) && albums.isConfigured(for: id)
    let loading = timeline.state == .loading || albums.state == .loading
    canBrowse = drive.canRevealFiles && !manager.isImporting && !hold
    canChoose =
      !manager.isImporting && !manager.previousBackupMissing && !manager.hasActiveExportWork
    checking = drive.isValidating || manager.isImporting || (drive.canImportNow && loading)
    if drive.isValidating || !drive.canImportNow {
      warning = drive.destinationWarning
    } else if manager.isImporting {
      warning = hold ? "Checking the previous backup…" : "Importing existing backup…"
    } else if manager.previousBackupMissing {
      warning = "Previous backup not found. Review the folder in Import Existing Backup…"
    } else if conflict {
      warning = "Export histories conflict. Review the destination in Auto Export settings."
    } else if hold {
      warning = "Choose Import Existing Backup… to verify this folder before exporting."
    } else if let problem = drive.destinationWarning {
      warning = problem
    } else if loading {
      warning = "Opening export history…"
    } else if !matching || timeline.state != .ready || albums.state != .ready {
      warning = "Some export history is unavailable. Check the export history alert."
    } else {
      warning = nil
    }

    // Import reads a read-only backup and waits for loading histories. Only the
    // Timeline store is mandatory, including for a folder containing just albums.
    if !drive.canImportNow {
      importReason = drive.exportUnavailableHelp
    } else if manager.isImporting {
      importReason = "An import is already running."
    } else if manager.hasActiveExportWork {
      importReason = "Finish or stop the export queue before importing."
    } else if !manager.photoLibraryService.isAuthorized {
      importReason = "Allow access to Photos to import."
    } else if !timeline.isConfigured(for: id)
      || (timeline.state.isSettled && timeline.state != .ready)
    {
      importReason = "Timeline history must be available to import."
    } else {
      importReason = nil
    }
  }
}

/// Compare the frozen path explicitly. ExportPlacement equality compares only its ID.
struct DestinationFolder: Equatable, Sendable {
  let selection: LibrarySelection?
  let path: String
  let title: String
  static let backup = Self(selection: nil, path: "", title: "Open Backup Folder")

  @MainActor static func saved(
    _ selection: LibrarySelection?, manager: ExportManager, collections: [PhotoCollectionDescriptor]
  ) -> Self? {
    guard let selection else { return nil }
    let placement: ExportPlacement
    switch selection {
    case let .timelineMonth(year, month):
      guard manager.exportRecordStore.state == .ready,
        manager.exportRecordStore.hasSavedFiles(year: year, month: month)
      else { return nil }
      placement = .timeline(year: year, month: month)
    case .album, .favorites, .sharedAlbum:
      let store = manager.collectionExportRecordStore
      guard store.state == .ready,
        let saved = store.currentGridPlacement(for: selection, collections: collections),
        store.summary(for: saved).exportedCount > 0
      else { return nil }
      placement = saved
    case .folder, .timelineYear: return nil
    }
    return Self(
      selection: selection, path: placement.relativePath,
      title: "Show \(placement.displayName) in Finder")
  }

  func existing(in root: URL, fileSystem: any FileSystemService) async -> URL? {
    await withCheckedContinuation { continuation in
      DispatchQueue.global(qos: .userInitiated).async {
        continuation.resume(returning: checkedDirectory(in: root, fileSystem: fileSystem))
      }
    }
  }

  private func checkedDirectory(in root: URL, fileSystem: any FileSystemService) -> URL? {
    guard (try? fileSystem.directoryIdentity(at: root)) != nil else { return nil }
    if self == .backup { return root }
    guard !path.isEmpty, !path.hasPrefix("/"), !path.contains("\0"), path.hasSuffix("/") else {
      return nil
    }
    var cursor = root
    for part in path.dropLast().split(separator: "/", omittingEmptySubsequences: false) {
      guard !part.isEmpty, part != ".", part != ".." else { return nil }
      cursor.appendPathComponent(String(part), isDirectory: true)
      guard let item = try? fileSystem.itemIdentity(at: cursor),
        let directory = try? fileSystem.directoryIdentity(at: cursor),
        item.device == directory.device, item.inode == directory.inode
      else { return nil }
    }
    return cursor
  }

  @MainActor func show(
    destination: any ExportDestination, current: () -> Self?,
    lookup: (URL) async -> URL?, open: (URL) -> Bool
  ) async -> Bool {
    guard !Task.isCancelled, current() == self, let root = destination.beginScopedAccess() else {
      return false
    }
    defer { destination.endScopedAccess(for: root) }
    guard root == destination.selectedFolderURL, let url = await lookup(root),
      !Task.isCancelled, root == destination.selectedFolderURL, current() == self
    else { return false }
    return open(url)
  }
}
