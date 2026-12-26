import SwiftUI

/// The library window reserves space below all three columns only while showing feedback.
struct ExportProgressBar: View {
  /// Display progress through the owner's coalesced snapshot while actions validate
  /// against the exact current summary identity.
  @Environment(ExportProgressState.self) private var progressState
  @Environment(ExportManager.self) private var manager
  @State private var detailsID: UUID?
  @FocusState private var detailsFocused: Bool

  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var counter
  #endif
  @Environment(\.openSettings) private var openSettings
  @AppStorage(SettingsTab.storageKey) private var selectedSettingsTab: SettingsTab = .autoExport
  private let successDelay: @Sendable () async throws -> Void
  private let announce: @MainActor (String) -> Void
  private let settingsOpener: (@MainActor () -> Void)?

  init(
    successDelay: @escaping @Sendable () async throws -> Void = {
      try await Task.sleep(for: .seconds(5))
    },
    announce: @escaping @MainActor (String) -> Void = {
      AccessibilityNotification.Announcement($0).post()
    },
    settingsOpener: (@MainActor () -> Void)? = nil
  ) {
    self.announce = announce
    self.successDelay = successDelay
    self.settingsOpener = settingsOpener
  }

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = counter?.record("export-progress-body")
    #endif
    VStack(spacing: 0) {
      if let reason = manager.recovery.reason {
        DriveRecoveryRow(
          reason: reason, snapshot: progressState.presentation, detailsID: $detailsID)
      } else {
        switch ExportProgressPresentation.content(for: progressState.presentation) {
        case .hidden:
          EmptyView()
        case .summary(let summary):
          terminalSummary(summary)
        case .active:
          VStack(alignment: .leading, spacing: 0) {
            if let warning = progressState.presentation.queueWarningMessage {
              queueWarningBanner(message: warning)
            }
            QueueProgressRow(detailsID: $detailsID, snapshot: progressState.presentation)
          }
        case .notice(let notice):
          HStack {
            Label(notice.message, systemImage: "stop.circle")
            Spacer()
            detailsButton
            dismissButton {
              if progressState.notice?.id == notice.id { progressState.notice = nil }
            }
          }
          .padding(12)
          .background(.bar)
        case .empty(let message):
          emptyRunBanner(message: message)
        }
      }
    }
    .onChange(of: manager.recovery.reason) { _, reason in
      if let reason, let message = manager.recovery.announcement(for: reason) { announce(message) }
    }
    .transaction { $0.animation = nil }
    .popover(
      isPresented: Binding(
        get: { detailsID != nil && detailsID == progressState.presentation.receipt?.id },
        set: { if !$0 { detailsID = nil } }
      )
    ) {
      if let receipt = progressState.presentation.receipt, receipt.id == detailsID {
        let report = terminalReport
        let title = report?.title ?? (receipt.source == .autoSync ? "Auto Export" : "Export queue")
        ExportDetailsPanel(title: title, destination: report?.root ?? receipt.root) {
          if let report {
            LastExportSummary(
              result: report, manager: manager, showIssues: issueAction(for: receipt))
          } else {
            QueueDetails(
              snapshot: progressState.presentation, receipt: receipt,
              showIssues: issueAction(for: receipt))
          }
        }
        #if DEBUG
          .onAppear { counter?.record("details-open") }
          .onDisappear { counter?.record("details-closed") }
        #endif
      }
    }
    .onChange(of: progressState.presentation) { _, snapshot in
      guard snapshot == progressState.presentation,
        let message = progressState.announcements.next(snapshot)
      else { return }
      announce(message)
    }
    .onChange(of: progressState.presentation.receipt?.id) { _, id in
      if detailsID != id { detailsID = nil }
    }
    .onChange(of: detailsID) { old, new in
      if new == nil && old == progressState.presentation.receipt?.id { detailsFocused = true }
    }
    .task(id: detailsID == nil ? progressState.presentation.manualSummary?.id : nil) {
      guard detailsID == nil else { return }
      guard let summary = progressState.presentation.manualSummary,
        !summary.isDismissed, isSuccess(summary), summary.missingLocations == nil
      else { return }
      do { try await successDelay() } catch { return }
      #if DEBUG
        counter?.record("progress-expiry-finished:\(summary.id)")
      #endif
      guard !Task.isCancelled, detailsID == nil, isSuccess(summary) else { return }
      progressState.dismissManualSummary(id: summary.id)
    }
  }

  private var terminalReport: LastExport? {
    guard let receipt = progressState.presentation.receipt, let id = receipt.destinationID,
      let report = manager.lastExport.current(id), let group = receipt.groups.last,
      report.groups.last?.id == group.id
    else { return nil }
    return report
  }

  @ViewBuilder private var detailsButton: some View {
    if let receipt = progressState.presentation.receipt {
      Button {
        guard progressState.presentation.receipt?.id == receipt.id else { return }
        detailsID = receipt.id
      } label: {
        Text(terminalReport == nil ? "Details" : "View Summary")
          .frame(minHeight: 30).contentShape(Rectangle())
      }
      .buttonStyle(.borderless)
      .focused($detailsFocused)
      if let report = terminalReport { OpenHistoryFolder(result: report, manager: manager) }
    }
  }

  private func issueAction(for receipt: QueueReceipt) -> (() -> Void)? {
    guard manager.hasIssues(for: receipt) else { return nil }
    return {
      guard manager.hasIssues(for: receipt) else { return }
      detailsID = nil
      selectedSettingsTab = .exportIssues
      if let settingsOpener { settingsOpener() } else { openSettings() }
    }
  }

  private func dismissButton(_ action: @escaping () -> Void) -> some View {
    Button(action: action) {
      Label("Dismiss", systemImage: "xmark").labelStyle(.iconOnly)
        .frame(width: 30, height: 30).contentShape(Rectangle())
    }
    .buttonStyle(.borderless)
    .help("Dismiss export summary")
  }

  private func isSuccess(_ summary: ManualExportSummary) -> Bool {
    guard summary.result == .completed else { return false }
    guard let report = terminalReport else { return true }
    return !report.stopped && !report.incomplete && report.unfinished == 0 && report.failed == 0
  }

  private func terminalSummary(_ summary: ManualExportSummary) -> some View {
    let success = isSuccess(summary)
    let dismiss = {
      progressState.dismissManualSummary(id: summary.id)
    }
    let showIssues = progressState.presentation.receipt.flatMap(issueAction)
    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Image(
          systemName: success
            ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
        .foregroundStyle(success ? Color.green : .orange)
        if let report = terminalReport {
          VStack(alignment: .leading, spacing: 2) {
            let showsMessage = summary.failureMessage != nil && report.failed == 0
            Text(showsMessage ? summary.message : report.title).fontWeight(.semibold)
            Text(report.totals).monospacedDigit()
            if !showsMessage, let missing = summary.missingLocations { Text(missing) }
            let folder = report.root?.lastPathComponent
            Text(
              [folder, report.endedAt.formatted(date: .omitted, time: .shortened)]
                .compactMap { $0 }.joined(separator: " · ")
            )
            .lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
          }
        } else {
          Text(summary.message)
        }
        Spacer(minLength: 0)
        detailsButton
        if !success, let showIssues {
          Button("View Issues") {
            if progressState.canShowIssues(for: summary.id) { showIssues() }
          }
        }
        dismissButton(dismiss)
      }
      if let message = summary.failureMessage {
        Text(message).foregroundStyle(.secondary)
      }
    }
    .font(.body)
    .padding(.horizontal, 20)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    // Keep complete wrapped recovery text at its ideal height. A truncating fitted view
    // can otherwise shrink its window again on each layout pass.
    .fixedSize(horizontal: false, vertical: true)
    .background(.bar)
    .overlay(alignment: .top) { Divider() }
  }

  /// Persistent warning rendered above the progress strip when an enqueue partially
  /// failed and the queue is now draining what got through. The progress bar still
  /// shows the subset; this row tells the user *why* the run is partial.
  private func queueWarningBanner(message: String) -> some View {
    HStack(alignment: .center, spacing: 8) {
      Image(systemName: "exclamationmark.triangle.fill")
        .foregroundColor(.orange)
        .font(.caption)
      Text(message)
        .font(.caption)
        .foregroundColor(.secondary)
        .lineLimit(2)
        .truncationMode(.tail)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.bar)
    .overlay(alignment: .top) {
      Divider()
    }
  }

  // MARK: - Empty-run banner

  /// Transient confirmation rendered when the user clicked Export
  /// Month/Year/All against a library that's already complete. Same
  /// shape as the toolbar version it replaced — a checkmark plus the
  /// message — so the click never feels dead.
  private func emptyRunBanner(message: String) -> some View {
    HStack(alignment: .center, spacing: 8) {
      Image(systemName: "checkmark.circle.fill")
        .foregroundColor(.green)
        .font(.caption)
      Text(message)
        .font(.caption)
        .foregroundColor(.secondary)
        .lineLimit(1)
        .truncationMode(.tail)
      Spacer(minLength: 0)
      detailsButton
    }
    .padding(.horizontal, 16)
    .padding(.vertical, 6)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(.bar)
    .overlay(alignment: .top) {
      Divider()
    }
  }
}
