import SwiftUI

/// Keep the same Close button and keyboard focus when a live queue becomes a report.
struct ExportDetailsPanel<Content: View>: View {
  let title: String
  var destination: URL?
  @ViewBuilder let content: Content
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(title).font(.headline)
        Spacer()
        if let destination {
          Text(destination.lastPathComponent).lineLimit(1).truncationMode(.middle)
            .foregroundStyle(.secondary).help(destination.path).accessibilityLabel(destination.path)
        }
        Button("Close", systemImage: "xmark", action: { dismiss() })
          .labelStyle(.iconOnly).buttonStyle(.borderless)
          .keyboardShortcut(.cancelAction)
      }
      content
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(16).frame(width: 420)
  }
}

struct QueueDetails: View {
  let snapshot: ExportProgressState.Presentation
  let receipt: QueueReceipt
  let showIssues: (() -> Void)?

  @State private var following = true

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      ScrollViewReader { reader in
        ScrollView {
          LazyVStack(spacing: 0) {
            ForEach(receipt.groups) { group in
              row(group).id(group.id)
            }
          }
        }
        .scrollBounceBehavior(.basedOnSize)
        .onScrollPhaseChange { _, phase in
          if phase == .interacting { following = false }
        }
        .onChange(of: receipt.active, initial: true) { _, active in
          // Position the active group after two whole rows in a six-row viewport.
          if following, let active { reader.scrollTo(active, anchor: UnitPoint(x: 0, y: 0.4)) }
        }
      }
      .frame(height: CGFloat(min(6, receipt.groups.count)) * 48)
      if let showIssues { Button("View Issues", action: showIssues) }
    }
  }

  private func row(_ group: QueueReceipt.Group) -> some View {
    let activity = group.id == receipt.active ? snapshot.activity : ""
    let scan = group.scanIncomplete ? "Scan incomplete. Additional items may remain." : ""
    let details = [group.title, activity, scan, group.outcomes, group.outputHelp]
      .filter { !$0.isEmpty }.joined(separator: "\n")
    return HStack(spacing: 10) {
      group.symbol.frame(width: 16).accessibilityHidden(true)
      Text(group.title).fontWeight(.medium).lineLimit(1).truncationMode(.middle)
      Spacer(minLength: 0)
      Text(group.status).foregroundStyle(group.hasWarning ? Color.orange : .secondary)
        .lineLimit(1).fixedSize()
      if group.admitted > 0 {
        Text("\(group.processed) of \(group.admitted)").monospacedDigit()
          .frame(minWidth: 74, alignment: .trailing).fixedSize()
      }
    }
    .padding(.trailing, 10)
    .frame(height: 48)
    .contentShape(Rectangle())
    .help(details)
    .accessibilityElement(children: .combine)
    .accessibilityValue(details)
  }
}

// Keep the popover row's conditional view type small on the Debug stack.
private struct QueueActivityIcon: View {
  var body: some View {
    Image(systemName: "arrow.up.circle.fill")
      .symbolRenderingMode(.palette)
      .foregroundStyle(.white, .blue)
      .font(.system(size: 16, weight: .semibold))
  }
}

extension QueueReceipt.Group {
  var hasWarning: Bool { scanIncomplete || failed > 0 || state == .deferred }

  var status: String {
    if state == .exporting || state == .paused || state == .scanning {
      if failed > 0 { return "\(state.rawValue) · \(failed.formatted()) failed" }
      if scanIncomplete { return "\(state.rawValue) · Scan incomplete" }
    }
    if scanIncomplete { return "Scan incomplete" }
    if failed > 0 { return "\(failed.formatted()) failed" }
    if scanning && state != .scanning { return "\(state.rawValue) · Scanning" }
    return state.rawValue
  }

  @ViewBuilder var symbol: some View {
    if hasWarning {
      Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
    } else {
      switch state {
      case .complete, .covered, .ownComplete:
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
      case .exporting, .scanning:
        QueueActivityIcon()
      case .paused:
        Image(systemName: "pause.circle.fill").foregroundStyle(.secondary)
      default:
        Image(systemName: "circle").foregroundStyle(.secondary)
      }
    }
  }

  var outputHelp: String {
    options
      + "\nShared Albums provide one reduced-quality copy per item, regardless of these settings."
  }

  var outcomes: String {
    var parts: [String] = []
    func append(_ count: Int, _ label: String) {
      if count > 0 { parts.append("\(count.formatted()) \(label)") }
    }
    append(written, "exported")
    append(adopted + unchanged, "already present")
    append(failed, "failed")
    append(partial, "of those partially saved")
    append(remaining, "unfinished")
    append(deferred, "deferred after queueing")
    append(skipped, "deferred before queueing")
    append(history, "already in history")
    append(shared, "counted in earlier requests")
    return parts.joined(separator: " · ")
  }

  var options: String {
    var parts = [
      settings.selection == .editedWithOriginals ? "Edited + originals" : "As shown in Photos"
    ]
    if settings.livePhotosPaired { parts.append("Live Photo videos") }
    if settings.convertHEICToJPEG { parts.append("HEIC to JPEG") }
    if settings.videoLayout == .subfolder { parts.append("Videos subfolder") }
    if settings.embedLocation { parts.append("Location") }
    return "Requested settings · " + parts.joined(separator: " · ")
  }
}
