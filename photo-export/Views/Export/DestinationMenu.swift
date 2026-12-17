import SwiftUI

extension EnvironmentValues {
  @Entry var destinationConflict = false
}

struct DestinationMenu: View {
  @Environment(\.isScreenshotMode) private var screenshot
  @Environment(PhotoLibraryManager.self) private var library
  @Environment(\.destinationConflict) private var conflict
  let drive: ExportDestinationManager
  let manager: ExportManager
  let selection: () -> LibrarySelection?
  let importAction: ImportBackupAction?
  var compact = false
  @State private var measured: (DestinationMenuToken, DestinationVolume)?
  @State private var lookup: Task<Void, Never>?
  @State private var missing = false
  @State private var loaded: (DestinationMenuToken, LastExport?)?
  @State private var presented: LastExport?

  var body: some View {
    let token = DestinationMenuToken(drive)
    let historyID = drive.lastExportID
    let report = historyID.flatMap { id in
      manager.lastExport.current(id)
        ?? (loaded?.0 == token && loaded?.1?.destination == id ? loaded?.1 : nil)
    }
    let status = DestinationMenuStatus(drive, manager, conflict: conflict)
    let volume = measured?.0 == token && drive.canImportNow ? measured?.1 : nil
    let folderName = token.root?.lastPathComponent ?? "Export folder"
    let name = volume?.name ?? folderName
    let label = name == folderName ? name : "\(name) · \(folderName)"
    let path = token.root?.path ?? ""
    let issue = manager.recovery.reason
    let warning = screenshot ? nil : (issue?.message ?? status.warning ?? volume?.spaceWarning)
    let message =
      warning
      ?? (drive.status == .bookmarkSaveFailed
        ? "Couldn’t save the new folder. Still using this folder." : "Ready")
    let space = volume?.space ?? "Available space unknown"
    let placement = status.canBrowse ? currentFolder : nil
    Menu {
      Text(name)
      if !path.isEmpty { Text(path) }
      Text(message)
      if drive.canImportNow { Text(space) }
      Divider()
      if volume?.spaceWarning != nil {
        Button("Open Drive", systemImage: "externaldrive") {
          if token == DestinationMenuToken(drive) { drive.openRecoveryDrive(drive.recoveryFolder) }
        }.disabled(!status.canBrowse)
      }
      Button("Open Backup Folder", systemImage: "folder") { show(.backup, token: token) }
        .disabled(!status.canBrowse)
      if let placement {
        Button(placement.title, systemImage: "folder") { show(placement, token: token) }
        Text(placement.path.split(separator: "/").joined(separator: " / "))
      }
      Divider()
      if let report {
        Button("Last Export", systemImage: "clock") {
          guard token == DestinationMenuToken(drive), drive.lastExportID == report.destination,
            (manager.lastExport.current(report.destination) ?? report) == report
          else { return }
          presented = report
        }
        Text("\(report.caption) · \(report.title)")
        Divider()
      } else if historyID != nil {
        Text(loaded?.0 == token ? "No saved export result" : "Loading last export…")
        Divider()
      }
      Button("Choose Export Folder…", systemImage: "folder.badge.plus") {
        guard token == DestinationMenuToken(drive), DestinationMenuStatus(drive, manager).canChoose
        else { return }
        drive.selectFolder()
      }
      .disabled(!status.canChoose)
      if manager.hasActiveExportWork { Text("Finish or stop the queue to change folders.") }
      ImportBackupButton(action: importAction)
      if let reason = status.importReason, reason != message { Text(reason) }
      if manager.recovery.eject != nil {
        Divider()
        if drive.recoveryFolder?.device?.eligible == true {
          Button("Eject \(name)", systemImage: "eject") {
            Task {
              guard token == DestinationMenuToken(drive) else { return }
              await manager.ejectDrive()
            }
          }.disabled(!manager.canEject)
          if !manager.canEject { Text("Pause the queue and wait for file operations to finish.") }
        } else {
          Text(
            "Eject requires a removable drive. Internal disks and network shares aren’t eligible.")
        }
      }
    } label: {
      HStack(spacing: 5) {
        Image(
          systemName: warning == nil ? "externaldrive.fill" : "externaldrive.badge.exclamationmark"
        )
        .foregroundStyle(warning == nil ? Color.green : .orange)
        if !compact || issue != nil || volume?.spaceWarning != nil {
          Text(
            issue == .full
              ? "\(name) · Full" : (volume?.spaceWarning == nil ? label : "\(name) · Low space")
          ).lineLimit(1).truncationMode(.middle).frame(
            maxWidth: compact ? 96 : 180, alignment: .leading)
        }
      }
    }
    .help([name, path, message, space].joined(separator: "\n"))
    .accessibilityLabel("Export destination, \(name)")
    .accessibilityValue([path, message, space].joined(separator: ", "))
    .accessibilityIdentifier("destination-menu")
    .task(id: drive.canImportNow && !screenshot ? token : nil) {
      measured = nil
      guard !screenshot, drive.canImportNow else { return }
      while !Task.isCancelled {
        let info = await token.read(drive, lookup: DestinationVolume.inspect)
        guard !Task.isCancelled, token == DestinationMenuToken(drive), drive.canImportNow else {
          return
        }
        measured = info.map { (token, $0) }
        do { try await Task.sleep(for: .seconds(60)) } catch { return }
      }
    }
    .task(id: token) {
      loaded = nil
      guard let historyID else { return }
      let report = await manager.lastExport.load(historyID)
      guard !Task.isCancelled, token == DestinationMenuToken(drive), drive.lastExportID == historyID
      else { return }
      loaded = (token, report)
    }
    .onChange(of: historyID) { _, _ in presented = nil }
    .popover(item: $presented) { result in
      ExportDetailsPanel(title: result.title, destination: result.root) {
        LastExportSummary(result: result, manager: manager)
      }
      .environment(\.revealDestination, drive.canRevealFiles ? drive.destinationId : nil)
    }
    .onDisappear { lookup?.cancel() }
    .alert("Couldn’t open the folder", isPresented: $missing) {
      Button("OK") {}
    } message: {
      Text("Check the selected export folder and make sure the saved folder is still there.")
    }
  }

  private var currentFolder: DestinationFolder? {
    guard let id = drive.destinationId, let selected = selection() else { return nil }
    let matches =
      selected.isTimeline
      ? manager.exportRecordStore.isConfigured(for: id)
      : manager.collectionExportRecordStore.isConfigured(for: id)
    guard matches else { return nil }
    return DestinationFolder.saved(
      selected, manager: manager, collections: library.libraryRefresh.tree ?? [])
  }

  private func show(_ folder: DestinationFolder, token: DestinationMenuToken) {
    func current() -> DestinationFolder? {
      guard token == DestinationMenuToken(drive), DestinationMenuStatus(drive, manager).canBrowse
      else { return nil }
      return folder == .backup ? .backup : currentFolder
    }
    lookup?.cancel()
    lookup = Task {
      let success = await folder.show(
        destination: drive, current: current,
        lookup: {
          await folder.existing(in: $0, fileSystem: manager.fileSystem)
        },
        open: { url in
          if folder == .backup {
            return NSWorkspace.shared.open(url)
          } else {
            NSWorkspace.shared.activateFileViewerSelecting([url])
            return true
          }
        })
      guard !Task.isCancelled else { return }
      missing = !success && current() == folder
      lookup = nil
    }
  }
}
