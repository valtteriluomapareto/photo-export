import SwiftUI

struct DriveRecoveryRow: View {
  @Environment(ExportManager.self) private var manager
  @State private var stop: ExportCommands.Stop?
  @FocusState private var detailsFocused: Bool
  @FocusState private var primaryFocused: Bool
  @State private var restorePrimaryFocus = false
  let reason: DriveRecovery.Reason
  let snapshot: ExportProgressState.Presentation
  @Binding var detailsID: UUID?

  private var recovery: DriveRecovery { manager.recovery }
  private var drive: ExportDestinationManager? {
    manager.exportDestination as? ExportDestinationManager
  }

  private var ownsBatch: Bool {
    !recovery.idleEject && manager.progressState.queue.id == snapshot.queue.id
      && recovery.reason == reason && manager.hasActiveExportWork
  }

  private var canResume: Bool {
    ownsBatch && (reason == .ready || reason == .busy) && manager.exportDestination.canExportNow
      && recovery.original?.matches(manager.exportDestination.recoveryFolder) == true
      && !manager.pendingJobs.isEmpty
  }

  private var title: String {
    let root = recovery.original?.device?.root
    let name =
      root.flatMap { $0.path == "/" ? nil : $0.lastPathComponent }
      ?? snapshot.queue.destination?.lastPathComponent
    let label = [name, reason.title].compactMap { $0 }.joined(separator: " · ")
    guard !recovery.idleEject, let receipt = snapshot.receipt else { return label }
    let count =
      receipt.remaining == 1 ? "1 item remains" : "\(receipt.remaining.formatted()) items remain"
    let failed = receipt.failed > 0 ? " · \(receipt.failed.formatted()) failed" : ""
    let saved = receipt.groups.reduce(0) { $0 + $1.written }
    let written = saved > 0 ? " · \(saved.formatted()) exported" : ""
    return label + written + " · " + count + failed
  }

  @ViewBuilder private var indicator: some View {
    switch reason {
    case .checking, .settling, .ejecting:
      ProgressView().controlSize(.small)
    case .ready, .ejected:
      Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
    case .full, .localFull:
      Image(systemName: "externaldrive.badge.exclamationmark").foregroundStyle(.orange)
    case .busy:
      Image(systemName: "clock.fill").foregroundStyle(.orange)
    case .wrongFolder:
      Image(systemName: "folder.badge.questionmark").foregroundStyle(.orange)
    default:
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    }
  }

  private var status: some View {
    HStack(alignment: .top, spacing: 10) {
      indicator.accessibilityHidden(true)
      messages
    }
  }

  private var messages: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.headline).monospacedDigit()
      if reason == .ready, let bytes = drive?.recoveryFolder?.bytes {
        Text(DestinationVolume(name: nil, bytes: bytes).space + ". " + reason.message)
      } else {
        Text(reason.message)
      }
      if !recovery.idleEject {
        if snapshot.receipt?.groups.contains(where: \.scanIncomplete) == true {
          Text(
            "Scan incomplete. Run the same selection again after this queue ends. Completed items will be skipped."
          )
        }
        Text("Quitting clears this queue. Saved files stay on disk.")
          .foregroundStyle(.secondary)
      }
    }.fixedSize(horizontal: false, vertical: true)
  }

  private func showDetails() {
    guard ownsBatch, stop == nil else { return }
    detailsID = snapshot.receipt?.id
  }

  private func showStop() {
    guard ownsBatch, detailsID == nil, reason != .ejecting else { return }
    stop = ExportCommands.Stop(manager)
  }

  private func locateFolder() {
    perform(.denied)
  }

  private func invokePrimary(_ action: DriveRecovery.Reason) {
    restorePrimaryFocus = primaryFocused
    perform(action)
  }

  private func perform(_ action: DriveRecovery.Reason) {
    let ticket = recovery.ticket
    Task {
      guard ticket == recovery.ticket, recovery.reason == reason else { return }
      switch action {
      case .denied:
        guard let drive, let original = recovery.original else { return }
        guard
          let restored = await drive.restoreAccess(
            to: original, stillCurrent: { recovery.ticket == ticket })
        else { return }
        guard restored else {
          if recovery.ticket == ticket { recovery.show(.wrongFolder) }
          return
        }
        await drive.waitForValidation()
        guard ticket == recovery.ticket else { return }
        await manager.checkRecovery(resume: false)
      case .busy: await manager.ejectDrive()
      case .ready: await manager.checkRecovery(resume: true)
      default: await manager.checkRecovery(resume: false)
      }
    }
  }

  private func resume() {
    guard canResume else { return }
    let ticket = recovery.ticket
    Task {
      if recovery.ticket == ticket { await manager.checkRecovery(resume: true) }
    }
  }

  private var primary: DriveRecovery.Reason? {
    if (reason == .ready && !canResume)
      || (reason == .busy && !manager.canEject && !recovery.idleEject)
    {
      return .offline
    }
    return reason.action == nil ? nil : reason
  }

  private var otherCommands: [QueueActions.Command] {
    var commands: [QueueActions.Command] = []
    if reason == .offline || reason == .wrongFolder {
      commands.append(.init(title: "Locate Folder…", perform: locateFolder))
    }
    if reason == .full, let drive, drive.canRevealFiles {
      commands.append(
        .init(title: "Open Drive") {
          guard ownsBatch else { return }
          drive.openRecoveryDrive(recovery.original)
        })
    }
    if reason == .busy && canResume {
      commands.append(.init(title: "Resume", perform: resume))
    }
    return commands
  }

  private var commands: QueueActions? {
    guard !recovery.idleEject else { return nil }
    let action: (() -> Void)?
    if let primary {
      action = { invokePrimary(primary) }
    } else {
      action = nil
    }
    let stopAction: (() -> Void)? = reason == .ejecting ? nil : { showStop() }
    return QueueActions(
      pauseTitle: primary?.action ?? "Resume", pause: action,
      details: { showDetails() }, stop: stopAction, other: otherCommands
    )
    .boundToRecovery(manager, batch: snapshot.queue.id)
  }

  @ViewBuilder private var controls: some View {
    if !recovery.idleEject {
      QueueDetailsButton(expanded: detailsID != nil, action: showDetails)
        .focused($detailsFocused)
    }
    let prioritizeDrive = reason == .full && !otherCommands.isEmpty
    if let primary, let title = primary.action {
      let button = Button(title) { invokePrimary(primary) }
        .focused($primaryFocused)
        .disabled(primary == .busy && !manager.canEject)
      if prioritizeDrive { button } else { button.buttonStyle(.borderedProminent) }
    }
    ForEach(otherCommands, id: \.title) { command in
      let button = Button(command.title, action: command.perform)
      if prioritizeDrive { button.buttonStyle(.borderedProminent) } else { button }
    }
    if !recovery.idleEject {
      Button("Stop Queue…", action: showStop).disabled(reason == .ejecting)
    } else if reason != .ejecting && reason != .settling {
      Button {
        recovery.release()
      } label: {
        Text("Dismiss").frame(minHeight: 30).contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
    }
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        status.frame(minWidth: 370, alignment: .leading)
        Spacer()
        controls
      }
      VStack(alignment: .leading, spacing: 10) {
        status
        HStack(spacing: 10) { controls }
      }
    }
    .padding(.horizontal, 20).padding(.vertical, 12)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.bar)
    .overlay(alignment: .top) { Divider() }
    .sheet(item: $stop) { QueueStopConfirmation(stop: $0) }
    .onChange(of: detailsID) { old, new in
      if new == nil && old == snapshot.receipt?.id { detailsFocused = true }
    }
    .onChange(of: reason) { _, next in
      guard restorePrimaryFocus, next.action != nil else { return }
      restorePrimaryFocus = false
      if stop == nil, detailsID == nil, !detailsFocused { primaryFocused = true }
    }
    .focusedSceneValue(\.queueActions, commands)
  }
}

extension ExportDestinationManager {
  func openRecoveryDrive(_ expected: RecoveryFolder?) {
    guard canRevealFiles, expected?.matches(recoveryFolder) == true,
      let volume = recoveryFolder?.device?.root, let url = beginScopedAccess()
    else { return }
    defer { endScopedAccess(for: url) }
    NSWorkspace.shared.open(volume)
  }
}
