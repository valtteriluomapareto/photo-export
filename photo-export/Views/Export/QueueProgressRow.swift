import SwiftUI

struct QueueActions: FocusedValueKey {
  typealias Value = QueueActions
  let pauseTitle: String
  let pause: (() -> Void)?
  let details: (() -> Void)?
  let stop: (() -> Void)?
  struct Command {
    let title: String
    let perform: () -> Void
  }
  var other: [Command] = []

  /// A menu may outlive the queue or a single folder verification.
  @MainActor
  func boundToRecovery(_ manager: ExportManager, batch: UUID?) -> Self {
    let ticket = manager.recovery.ticket
    func bind(_ action: @escaping () -> Void) -> () -> Void {
      { [weak manager] in
        guard let manager, manager.recovery.ticket == ticket,
          manager.progressState.queue.id == batch, manager.recovery.isHolding
        else { return }
        action()
      }
    }
    return Self(
      pauseTitle: pauseTitle, pause: pause.map(bind), details: details.map(bind),
      stop: stop.map(bind), other: other.map { Command(title: $0.title, perform: bind($0.perform)) }
    )
  }
}

extension FocusedValues {
  var queueActions: QueueActions? {
    get { self[QueueActions.self] }
    set { self[QueueActions.self] = newValue }
  }
}

struct QueueMenuCommands: View {
  @FocusedValue(\.queueActions) private var actions

  var body: some View {
    Button("Export Queue Details") { actions?.details?() }.disabled(actions?.details == nil)
    Button(actions?.pauseTitle ?? "Pause") { actions?.pause?() }.disabled(actions?.pause == nil)
    ForEach(actions?.other ?? [], id: \.title) { command in
      Button(command.title, action: command.perform)
    }
    Button("Stop Queue…") { actions?.stop?() }.disabled(actions?.stop == nil)
  }
}

extension ExportProgressState.Presentation {
  var pauseTitle: String {
    switch phase {
    case .pausing: "Keep Exporting"
    case .paused: "Resume"
    default: "Pause"
    }
  }

  var title: String {
    let label: String
    switch phase {
    case .idle: return "Queue ended"
    case .preparing: return "Preparing export…"
    case .pausing: label = "Pausing queue"
    case .paused: label = "Queue paused"
    case .exporting: label = queue.automatic ? "Auto Export" : "Export queue"
    }
    let count = totalJobsCompleted.formatted()
    if queue.preparing { return "\(label) · \(count) processed · Scanning…" }
    let noun = totalJobsEnqueued == 1 ? "item" : "items"
    return "\(label) · \(count) of \(totalJobsEnqueued.formatted()) \(noun)"
  }

  var activity: String {
    ExportProgressPresentation.currentAssetLabel(
      filename: currentAssetFilename, activity: renderActivity)
  }

  var remainingText: String {
    let count = remaining == 1 ? "1 item remaining" : "\(remaining.formatted()) items remaining"
    return queue.preparing ? "\(count) so far. Still scanning." : count
  }
}

struct QueueProgressRow: View {
  @Environment(ExportManager.self) private var manager
  @State private var stop: ExportCommands.Stop?
  @Binding var detailsID: UUID?
  @FocusState private var detailsFocused: Bool
  let snapshot: ExportProgressState.Presentation

  private var ownsBatch: Bool {
    manager.progressState.queue.id == snapshot.queue.id && manager.hasActiveExportWork
  }

  private func togglePause() {
    guard ownsBatch, manager.canTogglePause, manager.isPaused == snapshot.queue.paused else {
      return
    }
    if manager.isPaused { manager.resume() } else { manager.pause() }
  }

  private func showStop() {
    guard ownsBatch, detailsID == nil else { return }
    manager.progressState.flushPresentation()
    guard ownsBatch else { return }
    stop = ExportCommands.Stop(manager)
  }

  private func showDetails() {
    guard ownsBatch, stop == nil else { return }
    manager.progressState.flushPresentation()
    guard ownsBatch else { return }
    detailsID = snapshot.receipt?.id
  }

  private var commands: QueueActions {
    let pause: (() -> Void)? = snapshot.phase == .preparing ? nil : { togglePause() }
    return QueueActions(
      pauseTitle: snapshot.pauseTitle, pause: pause,
      details: { showDetails() }, stop: { showStop() })
  }

  var body: some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 20) {
        status.frame(minWidth: 280, maxWidth: 480)
        if snapshot.phase != .preparing { details }
        Spacer(minLength: 0)
        controls
      }
      VStack(alignment: .leading, spacing: 10) {
        status
        HStack {
          if snapshot.phase != .preparing { details }
          Spacer(minLength: 0)
          controls
        }
      }
    }
    .padding(.horizontal, 20)
    .padding(.vertical, 12)
    .frame(maxWidth: .infinity, minHeight: 72)
    .background(.bar)
    .overlay(alignment: .top) { Divider() }
    .sheet(item: $stop) { QueueStopConfirmation(stop: $0) }
    .onChange(of: detailsID) { old, new in
      if new == nil && old == snapshot.receipt?.id { detailsFocused = true }
    }
    .focusedSceneValue(\.queueActions, commands)
    .onChange(of: snapshot.queue.id) {
      stop = nil
    }
  }

  private var status: some View {
    VStack(alignment: .leading, spacing: 8) {
      // Let a changing filename give up space before it can move the whole library.
      HStack(spacing: 10) {
        title.layoutPriority(1)
        Spacer(minLength: 0)
        secondary
      }
      Group {
        if snapshot.queue.preparing {
          ProgressView()
        } else {
          ProgressView(
            value: Double(snapshot.totalJobsCompleted),
            total: Double(max(1, snapshot.totalJobsEnqueued)))
        }
      }
      .progressViewStyle(.linear)
      .tint(snapshot.phase == .paused ? Color.secondary : .accentColor)
      .accessibilityHidden(true)
    }
    .help(
      snapshot.remainingText
        + " Each photo or video counts once per export location, including any companion files.")
  }

  private var title: some View {
    Text(snapshot.title).accessibilityLabel(snapshot.title).accessibilityValue(
      snapshot.remainingText
    ).font(
      .system(size: 14, weight: .semibold)
    ).monospacedDigit()
      .fixedSize(horizontal: false, vertical: true)
  }

  @ViewBuilder private var secondary: some View {
    let group = snapshot.group ?? ""
    let file = snapshot.currentAssetFilename ?? ""
    let name =
      snapshot.phase == .paused ? snapshot.queue.destination?.lastPathComponent ?? "" : file
    let subtitle = [group, name].filter { !$0.isEmpty }.joined(separator: " · ")
    if snapshot.phase == .exporting || snapshot.phase == .pausing,
      let activity = snapshot.renderActivity
    {
      HStack(spacing: 5) {
        Text(activity == .downloading ? "Downloading" : "Rendering").fixedSize()
        ViewThatFits(in: .horizontal) {
          Text(subtitle).fixedSize()
          Text(group.isEmpty ? name : group).lineLimit(1).truncationMode(.middle)
        }
        .accessibilityLabel(subtitle)
      }
      .foregroundStyle(.secondary)
    } else if !subtitle.isEmpty || !snapshot.activity.isEmpty {
      let text = subtitle.isEmpty ? snapshot.activity : subtitle
      Group {
        if snapshot.phase == .paused {
          ViewThatFits(in: .horizontal) {
            Text(text).fixedSize()
            Text(group.isEmpty ? name : group).lineLimit(1).truncationMode(.middle)
          }
        } else {
          // Keep the group first without measuring two alternatives on every file change.
          Text(text)
            .lineLimit(1)
            .truncationMode(group.isEmpty || name.isEmpty ? .middle : .tail)
        }
      }
      .accessibilityLabel(
        [group, snapshot.activity].filter { !$0.isEmpty }.joined(separator: ", ")
      )
      .foregroundStyle(.secondary)
    }
  }

  private var details: some View {
    QueueDetailsButton(expanded: detailsID != nil, action: showDetails)
      .focused($detailsFocused)
  }

  @ViewBuilder private var controls: some View {
    if snapshot.phase == .preparing {
      Button("Cancel", action: showStop).help("Review stopping the scan and queue.")
    } else {
      HStack(spacing: 10) {
        let pause = Button(action: togglePause) {
          ZStack {
            Text("Keep Exporting").hidden().accessibilityHidden(true)
            Text(snapshot.pauseTitle)
          }
        }
        .accessibilityLabel(
          snapshot.phase == .pausing ? "Keep Exporting" : "\(snapshot.pauseTitle) export"
        )
        .help(snapshot.pauseTitle)
        if snapshot.phase == .paused {
          pause.buttonStyle(.borderedProminent)
        } else {
          pause
        }
        Button("Stop Queue…", action: showStop).help(
          "Review what will stop across the entire queue.")
      }
      .fixedSize()
    }
  }
}

struct QueueDetailsButton: View {
  let expanded: Bool
  let action: () -> Void
  var body: some View {
    Button(action: action) {
      HStack(spacing: 5) {
        Text("Details")
        Image(systemName: expanded ? "chevron.up" : "chevron.down").imageScale(.small)
          .accessibilityHidden(true)
      }
      .frame(minHeight: 30)
      .contentShape(Rectangle())
    }
    .fixedSize()
    .buttonStyle(.borderless)
    .accessibilityLabel("Details")
  }
}
