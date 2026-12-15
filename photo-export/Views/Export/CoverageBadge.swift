import SwiftUI

/// Observe inventory arrival inside the badge or tile, independently of navigation.
struct CoverageView<Content: View>: View {
  let group: CoverageGroup
  @ViewBuilder let content: (CoverageGroup.Result) -> Content
  @Environment(ExportManager.self) private var manager

  var body: some View {
    content(
      group.result(
        selection: manager.versionSelection, livePhotosPaired: manager.livePhotosPairedExport)
    )
    .task(id: group.demand) { await group.load() }
  }
}

struct CoverageBadge: View {
  let group: CoverageGroup
  let title: String
  enum Row { case year, folder, item }
  let row: Row
  let queued: Int
  let active: Bool

  init(_ group: CoverageGroup, title: String, manager: ExportManager, row: Row = .item) {
    self.group = group
    self.title = title
    self.row = row
    let states = group.placements.map {
      manager.queueCoordinator.monthState(placementId: $0.id).snapshot
    }
    queued = states.reduce(0) { $0 + $1.queued }
    active = states.contains(where: \.isActive)
  }

  var body: some View {
    CoverageView(group: group) { result in
      badge(result)
        .font(.caption)
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .help(description(result, includeTitle: true))
    }
  }

  @ViewBuilder
  private func badge(_ result: CoverageGroup.Result) -> some View {
    if active {
      Text("Exporting").foregroundStyle(.secondary)
        .accessibilityLabel(description(result))
    } else if queued > 0 {
      Text("\(queued) queued").foregroundStyle(.secondary)
    } else if let total = result.total {
      if result.complete {
        HStack(spacing: 3) {
          Text(verbatim: row == .year ? "Complete" : "\(total)")
          Image(systemName: "checkmark").fontWeight(.semibold).foregroundStyle(.green)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(description(result))
      } else if let exported = result.exported, exported > 0 {
        Text("\(total - exported) pending")
          .foregroundStyle(.secondary)
          .accessibilityLabel(description(result))
      } else if result.unavailable {
        Text("\(total)").foregroundStyle(.secondary).accessibilityLabel(description(result))
      } else {
        Text("\(total)").foregroundStyle(.secondary)
          .accessibilityHint(description(result))
      }
    } else {
      Text("…").foregroundStyle(.secondary).accessibilityLabel(
        result.unavailable ? description(result) : "Counting photos")
    }
  }

  // DisclosureGroup combines the visible year or folder title with its badge.
  // Standalone rows and pointer help still need the full scope.
  private func description(_ result: CoverageGroup.Result, includeTitle: Bool = false) -> String {
    let named = includeTitle || row == .item
    let prefix = named ? "\(title), " : ""
    if active {
      let activity = named ? "Exporting \(title)" : "Exporting"
      return queued == 0 ? activity : "\(activity), \(queued) queued"
    }
    if queued > 0 { return "\(prefix)\(queued) queued" }
    guard let total = result.total, let exported = result.exported else {
      let count = result.total.map { ", \($0) photos" } ?? ""
      let status = result.unavailable ? "Export status unavailable" : "Checking export status"
      return named ? "\(status) for \(title)\(count)" : status + count
    }
    let photos = total == 1 ? "photo" : "photos"
    return "\(prefix)\(exported) of \(total) \(photos) exported"
  }
}
