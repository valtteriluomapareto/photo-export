import Testing

@testable import Photo_Export

struct SidebarStatusTests {
  @MainActor
  @Test func activeWriteCannotCarryProgressAcrossHistoryLossOrOtherMonths() {
    let active = ExportPlacement.timeline(year: 2026, month: 8)
    let other = ExportPlacement.timeline(year: 2026, month: 9)
    func history(done: Int, failed: Int = 0, reset: Int = 0) -> ExportRecordStore.SidebarHistory {
      let counts = ExportRecordStore.MonthCounters(
        variantStatus: [.original: [.done: done, .failed: failed]])
      return .init(
        generation: 1, reset: reset,
        months: [
          .init(year: 2026, month: 8): counts,
          .init(year: 2026, month: 9): .zero,
        ])
    }
    let previous = history(done: 2)
    #expect(history(done: 3).supportsPartial(from: previous, active: active))
    #expect(!history(done: 3).supportsPartial(from: previous, active: other))
    #expect(!history(done: 1).supportsPartial(from: previous, active: active))
    #expect(!history(done: 2, failed: 1).supportsPartial(from: previous, active: active))
    #expect(!history(done: 3, reset: 1).supportsPartial(from: previous, active: active))
  }

  @Test func countsOnlyCreditConfirmedExports() {
    #expect(SidebarStatus(.init()).count == "…")
    #expect(SidebarStatus(.init(total: 0, exported: 0)).symbol == nil)
    #expect(SidebarStatus(.init(total: 21, exported: 0)).count == "21")
    #expect(SidebarStatus(.init(total: 21, exported: 21)).count == "21")
    #expect(SidebarStatus(.init(total: 21, exported: 21)).symbol == "checkmark")
    #expect(SidebarStatus(.init(total: 21, unavailable: true)).symbol == "questionmark.circle")
    #expect(SidebarStatus(.init(total: 21)).symbol == "progress.indicator")
    #expect(SidebarStatus(.init(total: 21), initialLoad: false).symbol == nil)
    #expect(
      SidebarStatus(.init(total: 21), activity: .active, initialLoad: false).symbol
        == "arrow.up.circle")
    let failed = CoverageGroup.Result(total: 21, exported: 4, hasFailure: true)
    #expect(SidebarStatus(failed).symbol == "exclamationmark.circle")
    #expect(SidebarStatus(failed, expanded: true).symbol == nil)
    #expect(SidebarStatus(failed, activity: .queued).symbol == "clock")
    let partial = CoverageGroup.Result(total: 21, exported: 7)
    #expect(SidebarStatus(partial).count == "7 / 21")
    #expect(SidebarStatus(partial).symbol == nil)
    #expect(SidebarStatus(partial, activity: .active).count == "7 / 21")
    #expect(SidebarStatus(partial, activity: .paused).symbol == "pause.circle")
    #expect(SidebarStatus(partial, activity: .queued).symbol == "clock")
    #expect(SidebarStatus(partial, activity: .active).symbol == "arrow.up.circle")
  }
}
