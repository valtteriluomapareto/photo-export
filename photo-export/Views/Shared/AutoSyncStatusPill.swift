import SwiftUI

/// Compact main-window Auto Export status. It remains visible when disabled so
/// the user can reopen Settings to enable it. Clicking the pill opens the
/// Auto Export tab, where the user can also review run history.
/// See docs/reference/auto-export-behavior.md#run-ownership-and-presentation.
///
/// Inherit the toolbar button style so the status icon has the same inset
/// as the neighboring controls when macOS groups it with Settings.
struct AutoSyncStatusPill: View {
  let state: AutoSyncState
  var compact = false
  var settingsOpener: (() -> Void)?

  @Environment(\.openSettings) private var openSettings
  @AppStorage(SettingsTab.storageKey) private var selectedSettingsTab: SettingsTab = .autoExport

  var body: some View {
    Button {
      selectedSettingsTab = .autoExport
      if let settingsOpener { settingsOpener() } else { openSettings() }
    } label: {
      HStack(spacing: 5) {
        Image(systemName: iconName)
          .foregroundStyle(iconTint)
          .font(.caption)
        if !compact || !isDisabled {
          Text(label)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
    }
    .help(helpText)
    .accessibilityLabel(accessibilityLabel)
    .accessibilityHint("Opens Auto Export settings")
  }

  private var isDisabled: Bool {
    if case .disabled = state { return true }
    return false
  }

  private var iconName: String {
    switch state {
    case .disabled: return "circle.slash"
    case .idle: return "clock"
    case .scheduled: return "clock.fill"
    case .running: return "arrow.triangle.2.circlepath"
    case .waiting: return "pause.circle.fill"
    case .blocked: return "exclamationmark.triangle.fill"
    }
  }

  private var iconTint: Color {
    switch state {
    case .blocked: return .orange
    case .running, .scheduled: return .blue
    case .waiting: return .secondary
    case .idle: return .secondary
    case .disabled: return .secondary
    }
  }

  private var label: String {
    switch state {
    case .disabled: return "Auto Export off"
    case .idle: return AutoExportPresentation.statusHeadline(state)
    case .scheduled: return "Scheduled"
    case .running: return "Exporting"
    case .waiting: return "Waiting"
    case .blocked(let reason):
      // Inline the reason so the pill is informative at-a-glance. The
      // pill's `.lineLimit(1)` truncates if the toolbar is narrow; for
      // most reasons the label fits comfortably.
      return "Action needed — \(reason.userFacingLabel)"
    }
  }

  private var helpText: String {
    switch state {
    case .disabled: return "Auto Export is off. Click to open settings."
    case .idle: return "Auto Export is idle. Click to open settings."
    case .scheduled(let reason, let fireAt):
      let secs = max(0, Int(fireAt.timeIntervalSinceNow.rounded()))
      return "Run scheduled (\(reason.userFacingLabel)) — fires in \(secs)s"
    case .running(let reason):
      return "Run in progress (\(reason.userFacingLabel))"
    case .waiting(let reason):
      return "Waiting: \(reason.userFacingLabel)"
    case .blocked(let reason):
      return "Blocked: \(reason.userFacingLabel). Click to open settings."
    }
  }

  private var accessibilityLabel: String {
    // Include the "why" for blocked / waiting states so VoiceOver users
    // hear the reason inline, not just the generic "Action needed".
    switch state {
    case .blocked(let reason):
      return "Auto Export blocked: \(reason.userFacingLabel)"
    case .waiting(let reason):
      return "Auto Export waiting: \(reason.userFacingLabel)"
    case .running(let reason):
      return "Auto Export running, \(reason.userFacingLabel)"
    case .scheduled(let reason, _):
      return "Auto Export scheduled, \(reason.userFacingLabel)"
    case .disabled:
      return "Auto Export is off"
    case .idle:
      return "Auto Export idle"
    }
  }
}

// Per-view label extensions removed — surface uses
// `AutoSyncReason.userFacingLabel` / `AutoSyncBlockedReason.userFacingLabel`
// directly. See `AutoSyncReason.swift`.
