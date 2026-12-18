import Foundation

/// Status describes activity independently of confirmed coverage at the destination.
struct SidebarStatus {
  enum Activity { case idle, active, paused, queued }
  let count: String
  let symbol: String?
  let activity: Activity
  let partial: Bool

  init(
    _ result: CoverageGroup.Result, activity: Activity = .idle, expanded: Bool = false,
    initialLoad: Bool = true
  ) {
    self.activity = activity
    if let total = result.total, let exported = result.exported, exported > 0, exported < total {
      count = "\(exported.formatted()) / \(total.formatted())"
      partial = true
    } else {
      count = result.total?.formatted() ?? "…"
      partial = false
    }
    switch activity {
    case .active: symbol = "arrow.up.circle"
    case .paused: symbol = "pause.circle"
    case .queued: symbol = "clock"
    case .idle:
      if result.unavailable {
        symbol = "questionmark.circle"
      } else if result.hasFailure && !expanded {
        symbol = "exclamationmark.circle"
      } else if result.complete {
        symbol = "checkmark"
      } else if initialLoad && result.total != nil && result.exported == nil {
        symbol = "progress.indicator"
      } else {
        symbol = nil
      }
    }
  }
}

/// Reads only this row's placement snapshots. A collapsed group represents hidden children.
struct SidebarQueue {
  var queued = 0
  private(set) var activePlacement: ExportPlacement?
  var active: Bool { activePlacement != nil }
  var expanded: Bool
  var paused = false
  var showsClock = false

  var activity: SidebarStatus.Activity {
    if active && !expanded { return .active }
    if paused { return .paused }
    return showsClock ? .queued : .idle
  }

  @MainActor
  init(
    _ placements: [ExportPlacement], manager: ExportManager, parent: LibrarySelection?,
    expanded: Bool, ancestors: Set<LibrarySelection> = []
  ) {
    self.expanded = expanded
    for placement in placements {
      let state = manager.queueCoordinator.monthState(placementId: placement.id).snapshot
      queued += state.queued
      if state.isActive { activePlacement = placement }
      guard state.queued > 0 else { continue }
      if let parent {
        // An expanded ancestor already marks its own request. A collapsed
        // folder still represents independent requests hidden inside it.
        if expanded {
          if state.groups[parent] != nil { showsClock = true }
        } else if state.individuallyQueued
          || state.groups.keys.contains(where: { !ancestors.contains($0) })
        {
          showsClock = true
        }
      } else if state.individuallyQueued {
        showsClock = true
      }
      // A requested pause takes effect after the current write. Only the next
      // placement is paused, even if several requests are waiting behind it.
      if !expanded && manager.isPaused && !manager.isRunning
        && manager.progressState.nextPlacement?.id == placement.id
      {
        paused = true
      }
    }
  }
}
