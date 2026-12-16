import SwiftUI

struct DriveRecoveryRow: View {
  @Environment(ExportManager.self) private var manager
  @State private var stop: ExportCommands.Stop?
  @FocusState private var detailsFocused: Bool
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

  private var status: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(title).font(.headline).monospacedDigit()
      if reason == .ready, let bytes = drive?.recoveryFolder?.bytes {
        Text(DestinationVolume(name: nil, bytes: bytes).space + ". " + reason.message)
      } else {
        Text(reason.message)
      }
      if !recovery.idleEject {
        if snapshot.receipt?.groups.contains(where: \.scanIncomplete) == true {
          Text("Scan incomplete. Select unscanned items again after this queue ends.")
        }
        Text("Quitting clears this queue. Saved files stay on disk.")
          .font(.caption).foregroundStyle(.secondary)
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

  @ViewBuilder private var controls: some View {
    if !recovery.idleEject {
      Button("Details", action: showDetails).focused($detailsFocused)
    }
    if (reason == .ready && !canResume)
      || (reason == .busy && !manager.canEject && !recovery.idleEject)
    {
      Button("Check Again") { perform(.offline) }.buttonStyle(.borderedProminent)
    } else if let action = reason.action {
      Button(action) { perform(reason) }
        .buttonStyle(.borderedProminent)
        .disabled((reason == .ready && !canResume) || (reason == .busy && !manager.canEject))
    }
    if reason == .offline || reason == .wrongFolder {
      Button("Locate Folder…") { locateFolder() }
    }
    if reason == .full, let drive, drive.canRevealFiles {
      Button("Open Drive") { drive.openRecoveryDrive(recovery.original) }
    }
    if reason == .busy && canResume { Button("Resume", action: resume) }
    if !recovery.idleEject {
      Button("Stop Queue…", action: showStop).disabled(reason == .ejecting)
    } else if reason != .ejecting && reason != .settling {
      Button("Dismiss") {
        manager.retryScheduler?.holdAfterManualStop()
        recovery.release()
      }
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
    .focusedSceneValue(
      \.queueActions,
      recovery.idleEject
        ? nil
        : QueueActions(
          pauseTitle: "Resume", pause: canResume ? { resume() } : nil,
          details: { showDetails() }, stop: { showStop() }))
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
