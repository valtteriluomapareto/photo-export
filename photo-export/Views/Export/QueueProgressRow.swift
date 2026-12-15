import SwiftUI

private struct QueueActions: FocusedValueKey {
  typealias Value = QueueActions
  let pauseTitle: String
  let pause: (() -> Void)?
  let details: (() -> Void)?
  let stop: () -> Void
}

extension FocusedValues {
  fileprivate var queueActions: QueueActions? {
    get { self[QueueActions.self] }
    set { self[QueueActions.self] = newValue }
  }
}

struct QueueMenuCommands: View {
  @FocusedValue(\.queueActions) private var actions

  var body: some View {
    Button("Export Queue Details") { actions?.details?() }.disabled(actions?.details == nil)
    Button(actions?.pauseTitle ?? "Pause") { actions?.pause?() }.disabled(actions?.pause == nil)
    Button("Stop Queue…") { actions?.stop() }.disabled(actions == nil)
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
  @State private var showsDetails = false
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
    guard ownsBatch, !showsDetails else { return }
    stop = ExportCommands.Stop(manager)
  }

  private func showDetails() {
    guard ownsBatch, stop == nil else { return }
    showsDetails = true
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
    .popover(isPresented: $showsDetails) {
      QueueDetails(snapshot: snapshot)
        .onDisappear { detailsFocused = true }
    }
    .focusedSceneValue(\.queueActions, commands)
    .onChange(of: snapshot.queue.id) {
      showsDetails = false
      stop = nil
    }
  }

  private var status: some View {
    VStack(alignment: .leading, spacing: 8) {
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 10) {
          title
          Spacer(minLength: 0)
          secondary
        }
        VStack(alignment: .leading, spacing: 3) {
          title
          secondary
        }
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
    if !subtitle.isEmpty || !snapshot.activity.isEmpty {
      ViewThatFits(in: .horizontal) {
        Text(subtitle.isEmpty ? snapshot.activity : subtitle).fixedSize()
        Text(group.isEmpty ? name : group).lineLimit(1).truncationMode(.middle)
      }
      .accessibilityLabel(
        [group, snapshot.activity].filter { !$0.isEmpty }.joined(separator: ", ")
      )
      .foregroundStyle(.secondary)
    }
  }

  private var details: some View {
    Button(action: showDetails) {
      HStack(spacing: 5) {
        Text("Details")
        Image(systemName: "chevron.down").imageScale(.small).accessibilityHidden(true)
      }
    }
    .fixedSize()
    .focused($detailsFocused)
  }

  @ViewBuilder private var controls: some View {
    if snapshot.phase == .preparing {
      Button("Cancel", action: showStop).help("Review stopping the scan and queue.")
    } else {
      HStack(spacing: 10) {
        Button(action: togglePause) {
          ZStack {
            Text("Keep Exporting").hidden().accessibilityHidden(true)
            Text(snapshot.pauseTitle)
          }
        }
        .accessibilityLabel(
          snapshot.phase == .pausing ? "Keep Exporting" : "\(snapshot.pauseTitle) export"
        )
        .help(snapshot.pauseTitle)
        Button("Stop Queue…", action: showStop).help(
          "Review what will stop across the entire queue.")
      }
      .fixedSize()
    }
  }
}

private struct QueueDetails: View {
  let snapshot: ExportProgressState.Presentation
  var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      Text(snapshot.title).font(.headline)
      if let destination = snapshot.queue.destination {
        Text(destination.path).textSelection(.enabled)
      }
      if let group = snapshot.group { Text(group).fontWeight(.medium) }
      if !snapshot.activity.isEmpty { Text(snapshot.activity) }
      Text(snapshot.remainingText)
      Text(
        "Processed items include failures. A photo or video counts once per export location, even when it produces several files."
      )
      .foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(16).frame(width: 360)
  }
}
