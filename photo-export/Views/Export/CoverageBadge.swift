import SwiftUI

/// Observe inventory arrival inside the badge or tile, independently of navigation.
struct CoverageView<Content: View>: View {
  @State private var reads = CoverageInventory.Demand()
  let group: CoverageGroup
  @ViewBuilder let content: (CoverageGroup.Result) -> Content
  @Environment(ExportManager.self) private var manager

  var body: some View {
    content(
      group.result(
        selection: manager.versionSelection, livePhotosPaired: manager.livePhotosPairedExport)
    )
    .onAppear { group.subscribe(reads) }
    .onChange(of: group.demand) { _, _ in group.subscribe(reads) }
    .onDisappear { reads.clear() }
  }
}

struct SidebarCoverageRow: View {
  let group: CoverageGroup
  let title: String
  var scope: String?
  var parent: LibrarySelection?
  var expanded = false
  var icon: String?
  var ancestors: Set<LibrarySelection> = []
  var albumCount: Int?
  @Environment(ExportManager.self) private var manager
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.backgroundProminence) private var prominence
  @State private var previous: Partial?
  @State private var hasDisplayedResult = false
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif

  private var secondaryInk: Color { Color.primary.opacity(0.74) }
  private var exportingInk: Color {
    colorScheme == .dark
      ? Color(red: 0.46, green: 0.74, blue: 1)
      : Color(red: 0.01, green: 0.36, blue: 0.72)
  }

  private struct Partial: Equatable {
    let history: ExportRecordStore.SidebarHistory
    let settings: ExportSettingsSnapshot
    let total: Int
    let exported: Int
  }

  var body: some View {
    let queue = SidebarQueue(
      group.placements, manager: manager, parent: parent, expanded: expanded, ancestors: ancestors)
    CoverageView(group: group) { current in
      let partial = partialCoverage(current, active: queue.activePlacement)
      let display =
        partial.map {
          CoverageGroup.Result(
            total: $0.total, exported: $0.exported, hasFailure: current.hasFailure)
        }
        ?? current
      let status = SidebarStatus(
        display, activity: queue.activity, expanded: expanded,
        initialLoad: !hasDisplayedResult)
      #if DEBUG
        // swiftlint:disable:next redundant_discardable_let
        let _ = bodyCounter?.record(
          "sidebar-status:\(title):\(status.count):\(status.symbol ?? "none")")
      #endif
      let emphasized = prominence == .increased
      let active = status.activity == .active
      HStack(spacing: 0) {
        if let icon {
          Image(systemName: icon).frame(width: 16)
            .foregroundStyle(emphasized ? Color.white : icon == "heart.fill" ? .pink : secondaryInk)
            .padding(.trailing, 6)
            .accessibilityHidden(true)
        }
        Text(verbatim: title)
          .font(.system(size: 13, weight: active ? .bold : parent != nil ? .semibold : .regular))
          .foregroundStyle(emphasized ? Color.white : active ? exportingInk : .primary)
          .lineLimit(1)
          .truncationMode(.tail)
        Spacer(minLength: 4)
        badge(status, emphasized: emphasized)
          .accessibilityElement(children: .ignore)
          .accessibilityLabel(Text(verbatim: description(display, queue: queue)))
          .accessibilityHint(
            Text(
              verbatim: display.exported == nil && !display.unavailable
                ? "Checking export status" : ""))
      }
      // Native sidebar rows add eight points around the content.
      .frame(minHeight: 24)
      .help(description(display, queue: queue, includeTitle: true) + albumHint)
      .onChange(of: current.exported != nil || current.unavailable, initial: true) { _, settled in
        if settled && !hasDisplayedResult { hasDisplayedResult = true }
      }
      .onChange(of: partial, initial: true) { _, value in previous = value }
    }
  }

  /// Keep only a partial label through the count and membership reloads. Tiles
  /// and export decisions always use the current, authoritative result.
  private func partialCoverage(_ result: CoverageGroup.Result, active: ExportPlacement?) -> Partial?
  {
    guard let store = group.timeline, store.state == .ready, !result.unavailable,
      let total = result.total, let exported = result.exported ?? previous?.exported,
      exported > 0, exported < total
    else { return nil }
    let settings = group.settings(
      selection: manager.versionSelection, livePhotosPaired: manager.livePhotosPairedExport)
    let candidate = Partial(
      history: store.sidebarHistory(for: group.placements), settings: settings,
      total: total, exported: exported)
    if result.exported != nil { return candidate }
    guard let previous, candidate.settings == previous.settings, total == previous.total,
      candidate.history.supportsPartial(from: previous.history, active: active)
    else { return nil }
    return candidate
  }

  private func badge(_ status: SidebarStatus, emphasized: Bool) -> some View {
    let active = status.activity == .active
    let tint: Color =
      active
      ? exportingInk
      : status.activity == .paused ? .orange : status.partial ? .primary : secondaryInk
    return HStack(spacing: 0) {
      Text(verbatim: status.count)
        .font(.system(size: 12, weight: active ? .bold : .medium))
        .monospacedDigit()
        .foregroundStyle(emphasized ? .white : tint)
      ZStack {
        if let symbol = status.symbol {
          Image(systemName: symbol)
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(emphasized ? .white : symbolColor(symbol))
        }
      }
      .frame(width: 16, height: 16)
      .padding(.leading, 8)
      .padding(.trailing, 4)
    }
    .fixedSize()
  }

  private func symbolColor(_ symbol: String) -> Color {
    switch symbol {
    case "checkmark": .green
    case "arrow.up.circle": exportingInk
    case "pause.circle", "exclamationmark.circle": .orange
    default: secondaryInk
    }
  }

  private var albumHint: String {
    guard let albumCount else { return "" }
    return albumCount == 1 ? " · 1 album" : " · \(albumCount) albums"
  }

  // DisclosureGroup already speaks the year or folder title.
  private func description(
    _ result: CoverageGroup.Result, queue: SidebarQueue, includeTitle: Bool = false
  ) -> String {
    let named = includeTitle || parent == nil
    let name = scope ?? title
    let prefix = named ? "\(name), " : ""
    if queue.active {
      let activity = named ? "Exporting \(name)" : "Exporting"
      return queue.queued == 0 ? activity : "\(activity), \(queue.queued) queued"
    }
    if queue.paused { return "\(prefix)Paused, \(queue.queued) queued" }
    if queue.queued > 0 { return (includeTitle ? prefix : "") + "\(queue.queued) queued" }
    guard let total = result.total, let exported = result.exported else {
      if !includeTitle, !result.unavailable, let total = result.total { return total.formatted() }
      let count = result.total.map { ", \($0) photos" } ?? ""
      let status = result.unavailable ? "Export status unavailable" : "Checking export status"
      return named ? "\(status) for \(name)\(count)" : status + count
    }
    if exported == 0 && !includeTitle && !result.hasFailure { return total.formatted() }
    let photos = total == 1 ? "photo" : "photos"
    let failure = result.hasFailure ? ", export failed" : ""
    return "\(prefix)\(exported) of \(total) \(photos) exported\(failure)"
  }
}
