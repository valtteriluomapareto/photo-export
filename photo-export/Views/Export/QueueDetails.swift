import SwiftUI

/// Keep the same Close button and keyboard focus when a live queue becomes a report.
struct ExportDetailsPanel<Content: View>: View {
  let title: String
  @ViewBuilder let content: Content
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(title).font(.headline)
        Spacer()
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
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      if let root = receipt.root {
        Text(root.path).lineLimit(2).truncationMode(.middle).help(root.path)
          .textSelection(.enabled).foregroundStyle(.secondary)
      }
      Text("\(receipt.processed) processed · \(receipt.remaining) unfinished")
        .fontWeight(.medium).monospacedDigit()
      if receipt.groups.contains(where: \.scanning) {
        Text("Still scanning. Counts include only items found so far.")
      }
      if !snapshot.activity.isEmpty { Text(snapshot.activity).lineLimit(2).truncationMode(.middle) }
      Divider()
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 12) {
          ForEach(receipt.groups) { group in
            groupRow(group)
            if group.id != receipt.groups.last?.id { Divider() }
          }
        }
        .padding(.trailing, 8)
      }
      .frame(height: min(320, CGFloat(receipt.groups.count) * 100))
      Divider()
      Text(
        "A photo or video counts once per location, even when it produces several files. Processed items include failures."
      )
      .font(.caption).foregroundStyle(.secondary)
      SharedAlbumOutputNote()
      if let showIssues { Button("View Issues", action: showIssues) }
    }
    .fixedSize(horizontal: false, vertical: true)
  }

  private func groupRow(_ group: QueueReceipt.Group) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      HStack(alignment: .firstTextBaseline) {
        Text(group.title).fontWeight(.semibold).lineLimit(2).help(group.title)
        Spacer()
        Text("\(group.processed) of \(group.admitted)").monospacedDigit().fixedSize()
      }
      Text(group.state.rawValue)
        .foregroundStyle(group.scanIncomplete || group.failed > 0 ? Color.orange : .secondary)
      if !group.outcomes.isEmpty { Text(group.outcomes) }
      if group.scanIncomplete { Text("Scan incomplete. Additional items may remain.") }
      Text(group.options).font(.caption).foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
  }
}

extension QueueReceipt.Group {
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
    return "Requested settings · " + parts.joined(separator: " · ")
  }
}

struct SharedAlbumOutputNote: View {
  var body: some View {
    Text("Shared Albums provide one reduced-quality copy per item, regardless of these settings.")
      .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
  }
}
