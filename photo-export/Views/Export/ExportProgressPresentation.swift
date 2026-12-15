import Foundation

/// Pure display rules; the view retains the observed progress owner and real controls.
enum ExportProgressPresentation {
  enum Content: Equatable {
    case hidden
    case summary(ManualExportSummary)
    case active
    case notice(ExportProgressState.Notice)
    case empty(String)
  }

  static func content(for source: ExportProgressState.Presentation) -> Content {
    if let summary = source.manualSummary {
      return summary.isDismissed ? .hidden : .summary(summary)
    }
    if let notice = source.notice { return .notice(notice) }
    if source.phase != .idle { return .active }
    return source.emptyRunMessage.map(Content.empty) ?? .hidden
  }

  static func currentAssetLabel(filename: String?, activity: RenderActivity?) -> String {
    let filename = filename ?? ""
    switch activity {
    case .none:
      return filename.isEmpty ? "" : "Currently exporting \(filename)"
    case .downloading:
      return filename.isEmpty
        ? "Downloading from iCloud" : "Downloading \(filename) from iCloud"
    case .rendering:
      return filename.isEmpty ? "Rendering edited video" : "Rendering edited \(filename)"
    }
  }
}

/// SwiftUI can present the same queue in several windows. Announce transitions once
/// and keep progress milestones monotonic when the user adds more work.
struct QueueAnnouncements {
  private var batch: UUID?
  private var phase: ExportProgressState.Phase?
  private var group: String?
  private var quarter = 0
  private var terminal: UUID?
  private var empty: String?

  mutating func next(_ source: ExportProgressState.Presentation) -> String? {
    switch ExportProgressPresentation.content(for: source) {
    case .summary(let summary):
      guard terminal != summary.id else { return nil }
      terminal = summary.id
      return summary.message
    case .notice(let notice):
      guard terminal != notice.id else { return nil }
      terminal = notice.id
      return notice.message
    case .empty(let message):
      guard empty != message else { return nil }
      empty = message
      return message
    case .hidden:
      empty = nil
      // Successful automatic runs leave no visible summary. Only a settled,
      // nonempty receipt can distinguish completion from dismissal or teardown.
      guard source.manualSummary == nil, source.phase == .idle, source.queue.automatic,
        let receipt = source.receipt, receipt.source == .autoSync,
        receipt.id == source.queue.id, terminal != receipt.id, receipt.processed > 0,
        receipt.remaining == 0, receipt.failed == 0,
        !receipt.groups.contains(where: { $0.scanning || $0.scanIncomplete || $0.state == .stopped }
        )
      else { return nil }
      terminal = receipt.id
      if receipt.groups.contains(where: { $0.skipped > 0 || $0.deferred > 0 }) {
        return "Auto Export finished with unfinished items"
      }
      return "Auto Export complete"
    case .active:
      break
    }

    empty = nil
    if batch != source.queue.id {
      batch = source.queue.id
      phase = nil
      quarter = 0
    }
    let milestone =
      source.queue.preparing
      ? 0
      : Int(4 * Double(source.totalJobsCompleted) / Double(max(1, source.totalJobsEnqueued)))
    let current = source.group
    guard phase != source.phase || group != current || (milestone > quarter && milestone < 4)
    else { return nil }
    phase = source.phase
    group = current
    quarter = max(quarter, milestone)
    return [source.title, current].compactMap { $0 }.joined(separator: ", ")
  }
}
