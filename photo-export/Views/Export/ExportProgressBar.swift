import SwiftUI

/// The library window reserves space below all three columns only while showing feedback.
struct ExportProgressBar: View {
  /// Display progress through the owner's coalesced snapshot while actions validate
  /// against the exact current summary identity.
  @Environment(ExportProgressState.self) private var progressState

  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var counter
  #endif
  @Environment(\.openSettings) private var openSettings
  @AppStorage(SettingsTab.storageKey) private var selectedSettingsTab: SettingsTab = .autoExport
  private let successDelay: @Sendable () async throws -> Void
  private let settingsOpener: (@MainActor () -> Void)?

  init(
    successDelay: @escaping @Sendable () async throws -> Void = {
      try await Task.sleep(for: .seconds(5))
    },
    settingsOpener: (@MainActor () -> Void)? = nil
  ) {
    self.successDelay = successDelay
    self.settingsOpener = settingsOpener
  }

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = counter?.record("export-progress-body")
    #endif
    Group {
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
          QueueProgressRow(snapshot: progressState.presentation)
        }
      case .notice(let notice):
        HStack {
          Label(notice.message, systemImage: "stop.circle")
          Spacer()
          Button("Dismiss", systemImage: "xmark") {
            if progressState.notice?.id == notice.id { progressState.notice = nil }
          }.labelStyle(.iconOnly)
        }
        .padding(12)
        .background(.bar)
      case .empty(let message):
        emptyRunBanner(message: message)
      }
    }
    .transaction { $0.animation = nil }
    .task(id: progressState.presentation.manualSummary?.id) {
      guard let summary = progressState.presentation.manualSummary,
        !summary.isDismissed, summary.result == .completed
      else { return }
      do { try await successDelay() } catch { return }
      #if DEBUG
        counter?.record("progress-expiry-finished:\(summary.id)")
      #endif
      guard !Task.isCancelled else { return }
      progressState.dismissManualSummary(id: summary.id)
    }
  }

  private func terminalSummary(_ summary: ManualExportSummary) -> some View {
    let dismiss = {
      progressState.dismissManualSummary(id: summary.id)
    }
    let showIssues = {
      guard progressState.canShowIssues(for: summary.id) else { return }
      selectedSettingsTab = .exportIssues
      if let settingsOpener { settingsOpener() } else { openSettings() }
    }
    return VStack(alignment: .leading, spacing: 4) {
      HStack(spacing: 8) {
        Image(
          systemName: summary.result == .completed
            ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
        )
        .foregroundStyle(summary.result == .completed ? Color.green : .orange)
        Text(summary.message)
        Spacer(minLength: 0)
        if summary.result == .failed { Button("View Issues", action: showIssues) }
        Button("Dismiss", systemImage: "xmark", action: dismiss)
          .labelStyle(.iconOnly)
          .help("Dismiss export summary")
      }
      if let message = summary.failureMessage {
        Text(message).foregroundStyle(.secondary)
      }
    }
    .font(.caption)
    .padding(.horizontal, 16)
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
