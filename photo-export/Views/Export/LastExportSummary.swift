import SwiftUI

struct LastExportSummary: View {
  let result: LastExport
  let manager: ExportManager
  var showIssues: (() -> Void)?
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(result.title).font(.headline)
        Spacer()
        Button("Close", systemImage: "xmark", action: { dismiss() })
          .labelStyle(.iconOnly).buttonStyle(.borderless)
          .keyboardShortcut(.cancelAction)
      }
      Text(result.caption)
      if let root = result.root {
        Text(root.path).lineLimit(2).truncationMode(.middle).help(root.path)
          .textSelection(.enabled).foregroundStyle(.secondary)
      }
      Divider()
      if let legacy = result.legacy {
        Text(
          "Earlier version · \(legacy.completedCount) jobs processed · \(legacy.failedCount) failed file versions · \(legacy.skippedCount) skipped"
        )
        Text("This version didn’t record separate totals for new files and existing files.")
      } else {
        ScrollView {
          VStack(alignment: .leading, spacing: 10) {
            ForEach(result.groups) { group in
              VStack(alignment: .leading, spacing: 2) {
                Text(group.title).fontWeight(.medium).lineLimit(2).help(group.title)
                Text(group.outcomes.isEmpty ? group.state.rawValue : group.outcomes)
                  .foregroundStyle(.secondary)
                Text(group.options).font(.caption).foregroundStyle(.secondary)
                if group.scanIncomplete {
                  Text("Scan incomplete. Counts include only items found.").foregroundStyle(.orange)
                }
              }.frame(maxWidth: .infinity, alignment: .leading)
            }
          }
        }
        .frame(height: min(250, CGFloat(result.groups.count) * 80))
        Divider()
        SharedAlbumOutputNote()
        Text(result.totals).fontWeight(.medium)
      }
      if manager.lastExport.unsaved.contains(result.destination) {
        Text("Couldn’t save this result. It’s available until you quit.").foregroundStyle(.orange)
      }
      Text("This summary describes that export. It doesn’t check which files are on disk now.")
        .foregroundStyle(.secondary).font(.caption)
      RetryFilesButton(
        manager: manager, destination: result.destination,
        attempts: result.groups.flatMap { $0.attempts ?? [] })
      HStack {
        OpenHistoryFolder(result: result, manager: manager)
        if let showIssues { Button("View Issues", action: showIssues) }
      }
    }
    .monospacedDigit().fixedSize(horizontal: false, vertical: true)
    .padding(16).frame(width: 420)
  }
}

extension LastExport {
  var caption: String {
    let source = source == .autoSync ? "Auto Export" : "Manual export"
    return "\(source) · \(endedAt.formatted(date: .abbreviated, time: .shortened))"
  }
  var totals: String {
    guard let written else { return "Earlier result" }
    return
      "\(written) exported · \(alreadyPresent) already present · \(failed) failed · \(unfinished) unfinished"
  }
}

struct OpenHistoryFolder: View {
  @Environment(\.revealDestination) private var liveID
  let result: LastExport
  let manager: ExportManager
  @State private var missing = false
  @State private var lookup: Task<Void, Never>?

  var body: some View {
    if liveID == result.destination,
      let drive = manager.exportDestination as? ExportDestinationManager,
      result.canOpen(drive, manager: manager)
    {
      let token = DestinationMenuToken(drive)
      Button("Open Backup Folder") {
        lookup?.cancel()
        lookup = Task {
          let opened = await DestinationFolder.backup.show(
            destination: drive,
            current: {
              token == DestinationMenuToken(drive) && result.canOpen(drive, manager: manager)
                ? .backup : nil
            },
            lookup: {
              await DestinationFolder.backup.existing(in: $0, fileSystem: manager.fileSystem)
            }, open: { NSWorkspace.shared.open($0) })
          guard !Task.isCancelled else { return }
          missing = !opened && token == DestinationMenuToken(drive)
          lookup = nil
        }
      }
      .disabled(lookup != nil)
      .onDisappear {
        lookup?.cancel()
        lookup = nil
      }
      .alert("Couldn’t open the backup folder", isPresented: $missing) { Button("OK") {} }
    }
  }
}

extension LastExport {
  @MainActor func canOpen(_ drive: ExportDestinationManager, manager: ExportManager) -> Bool {
    destination == drive.destinationId && root != nil && root == drive.selectedFolderURL
      && DestinationMenuStatus(drive, manager).canBrowse
  }
}

struct RetryFilesButton: View {
  let manager: ExportManager
  let destination: String
  let attempts: [FailedAttempt]
  var inspector = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    if !attempts.isEmpty {
      let targets = attempts.compactMap { $0.target(for: manager, destination: destination) }
      if !targets.isEmpty {
        let unavailable = targets.lazy.compactMap { $0.unavailableReason }.first
        let ready =
          !manager.hasActiveExportWork && manager.activeRunContext == nil
          && targets.allSatisfy { $0.isCurrent() }
        Button(
          targets.count == 1
            ? "Retry \(targets[0].issue.variantLabel)" : "Retry \(targets.count) Failed Files"
        ) {
          if manager.retryFailures(targets), !inspector { dismiss() }
        }
        .disabled(!ready)
        .help(
          unavailable
            ?? (ready
              ? "Retry only the failed files."
              : "Wait for the current export or restore access to the backup."))
        if let unavailable {
          Text(unavailable).font(.caption).foregroundStyle(.secondary).fixedSize(
            horizontal: false, vertical: true)
        }
      }
    }
  }
}
