import SwiftUI

struct LastExportSummary: View {
  let result: LastExport
  let manager: ExportManager
  var showIssues: (() -> Void)?
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text(result.caption)
      Divider()
      if let legacy = result.legacy {
        Text(
          "Earlier version · \(legacy.completedCount) jobs processed · \(legacy.failedCount) failed file versions · \(legacy.skippedCount) skipped"
        )
        Text("This version didn’t record separate totals for new files and existing files.")
      } else {
        ViewThatFits(in: .vertical) {
          groups.fixedSize(horizontal: false, vertical: true)
          ScrollView { groups }
        }
        .frame(maxHeight: 260)
        if result.groups.count > 1 {
          Divider()
          Text(result.totals).fontWeight(.medium)
        }
      }
      if manager.lastExport.unsaved.contains(result.destination) {
        Text("Couldn’t save this result. It’s available until you quit.").foregroundStyle(.orange)
      }
      Text("This record doesn’t verify files on disk.")
        .foregroundStyle(.secondary)
      RetryFilesButton(
        manager: manager, destination: result.destination,
        attempts: result.groups.flatMap { $0.attempts ?? [] })
      HStack {
        OpenHistoryFolder(result: result, manager: manager)
        if let showIssues { Button("View Issues", action: showIssues) }
      }
    }
    .monospacedDigit().fixedSize(horizontal: false, vertical: true)
  }

  private var groups: some View {
    VStack(alignment: .leading, spacing: 12) {
      ForEach(result.groups) { group in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          group.symbol.accessibilityHidden(true)
          VStack(alignment: .leading, spacing: 3) {
            Text(group.title).fontWeight(.semibold).lineLimit(2)
            if group.scanIncomplete { Text("Scan incomplete").foregroundStyle(.orange) }
            Text(group.outcomes.isEmpty ? group.state.rawValue : group.outcomes)
              .foregroundStyle(group.hasWarning ? Color.primary : .secondary)
              .fontWeight(group.hasWarning ? .medium : .regular)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .help(group.title + "\n" + group.outputHelp)
        .accessibilityElement(children: .combine)
        .accessibilityValue(group.outputHelp)
        .focusable()
      }
    }
  }
}

extension LastExport {
  var caption: String {
    let source = source == .autoSync ? "Auto Export" : "Manual export"
    return "\(source) · \(endedAt.formatted(date: .abbreviated, time: .shortened))"
  }
  var totals: String {
    guard let written else { return "Earlier result" }
    var parts = ["\(written.formatted()) exported"]
    if alreadyPresent > 0 { parts.append("\(alreadyPresent.formatted()) already present") }
    if failed > 0 { parts.append("\(failed.formatted()) failed") }
    if unfinished > 0 { parts.append("\(unfinished.formatted()) unfinished") }
    return parts.joined(separator: " · ")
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
