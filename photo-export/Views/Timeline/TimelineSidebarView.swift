import SwiftUI

/// Timeline years/months sidebar, hosted beside the content pane by `LibraryRootView`.
/// Keeping the sidebar separate lets Timeline and Collections share the split view.
///
/// Per-(year, month) totals are owned by `TimelineSidebarCounts`,
/// which fans out async fetches for every year on appear so that **collapsed years'
/// progress badges populate too**. Selection is bridged out through
/// `selectionSet: Binding<Set<LibrarySelection>>` so the root can preserve multi-selection
/// independently of the item that drives the content pane.
struct TimelineSidebarView: View {
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager

  /// Multi-select state bound from `LibraryRootView`. The binding filter below
  /// strips non-timeline values defensively so the sidebar can never persist a
  /// collection-shaped tag into the timeline state.
  @Binding var selectionSet: Set<LibrarySelection>

  @State private var years: [Int] = []
  let navigation: SidebarNavigation
  @State private var assetCountsByYear: [Int: Int] = [:]
  @State private var counts: TimelineSidebarCounts

  init(
    selectionSet: Binding<Set<LibrarySelection>>, photoLibraryService: any PhotoLibraryService,
    navigation: SidebarNavigation
  ) {
    self.navigation = navigation
    self._selectionSet = selectionSet
    _counts = State(wrappedValue: TimelineSidebarCounts(service: photoLibraryService))
  }

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("timeline-sidebar-body")
    #endif
    List(selection: timelineSelection) {
      Section("Photos by Year") {
        ForEach(years, id: \.self) { year in
          DisclosureGroup(
            isExpanded: Binding(
              get: { navigation.expandedYears.contains(year) },
              set: { newValue in
                if newValue {
                  navigation.expandedYears.insert(year)
                } else {
                  navigation.expandedYears.remove(year)
                }
              }
            )
          ) {
            ForEach(counts.monthsWithAssets(for: year), id: \.self) { month in
              MonthRow(
                year: year,
                month: month,
                count: counts.countsByYearMonth["\(year)-\(month)"]
              )
              .tag(LibrarySelection.timelineMonth(year: year, month: month))
            }
          } label: {
            YearRow(
              year: year,
              totalAssets: assetCountsByYear[year] ?? 0,
              months: counts.months(for: year),
              expanded: navigation.expandedYears.contains(year)
            )
            // Year row is selectable so multi-select can target whole years.
            // The DisclosureGroup chevron continues to drive expansion; this
            // tag only controls List's selection model.
            .tag(LibrarySelection.timelineYear(year: year))
          }
        }
      }
    }
    .background(SidebarScroll(position: navigation.timeline) { rowsReady })
    .navigationTitle("Photo Export")
    .task(id: "\(photoLibraryManager.isAuthorized)|\(photoLibraryManager.libraryRefresh.revision)")
    {
      if photoLibraryManager.isAuthorized {
        await handleAppear()
      } else {
        years = []
        navigation.clearTimeline()
        assetCountsByYear.removeAll()
        counts.endObservation(in: photoLibraryManager)
        counts.reset()
      }
    }
    .task(
      id: LibraryRefreshState.CountRequest(
        subject: years, revision: photoLibraryManager.libraryRefresh.timelineRevision)
    ) {
      guard !years.isEmpty, photoLibraryManager.isAuthorized, !Task.isCancelled else { return }
      await refreshCounts()
    }
    .onDisappear { counts.endObservation(in: photoLibraryManager) }
  }

  // MARK: - Selection bridging

  /// `List(selection:)` accepts a `Set` of the row tag type for multi-select. We
  /// bridge the parent's `selectionSet` and filter writes to only the timeline-shaped
  /// values so the sidebar can never persist a stray collection-shape into the
  /// timeline's last-state slot. Setting the set to empty is allowed (e.g. clicking
  /// a List empty-area) and matches macOS conventions. Cmd+A is wired through the
  /// Edit menu in `photo_exportApp` rather than via a hidden keyboard host here —
  /// see `SelectAllSidebarItemsCommand`.
  private var timelineSelection: Binding<Set<LibrarySelection>> {
    Binding(
      get: { selectionSet.filter(\.isTimeline) },
      set: { newValue in
        let filtered = newValue.filter(\.isTimeline)
        // Preserve any non-timeline values that may live in the parent's set during
        // a section flip transition. In steady state the parent's set is always
        // section-pure, so this union is a no-op.
        let preserved = selectionSet.filter { !$0.isTimeline }
        selectionSet = filtered.union(preserved)
      }
    )
  }

  // MARK: - Helpers

  private var rowsReady: Bool {
    !years.isEmpty
      && navigation.expandedYears.intersection(years).allSatisfy { year in
        (1...12).allSatisfy { counts.countsByYearMonth["\(year)-\($0)"] != nil }
      }
  }

  private func handleAppear() async {
    guard photoLibraryManager.isAuthorized else { return }
    let source = photoLibraryManager.libraryRevision
    await photoLibraryManager.libraryRefresh.loadYears()
    guard source == photoLibraryManager.libraryRevision, !Task.isCancelled,
      photoLibraryManager.isAuthorized
    else { return }
    let inventory = photoLibraryManager.libraryRefresh.years
    navigation.revealInitialYear(preferredYear)
    let freshYears = inventory.map(\.year)
    let freshCounts = Dictionary(uniqueKeysWithValues: inventory.map { ($0.year, $0.count) })
    if years != freshYears { years = freshYears }
    if assetCountsByYear != freshCounts { assetCountsByYear = freshCounts }
  }

  private var preferredYear: Int? {
    for case .timelineMonth(let year, _) in selectionSet { return year }
    return nil
  }

  private func refreshCounts() async {
    let preferredYear = self.preferredYear
    let yearsCopy = years
    let library = photoLibraryManager
    let task = Task { [counts] in
      await counts.loadCounts(forYears: yearsCopy, preferredYear: preferredYear, library: library)
      #if DEBUG
        bodyCounter?.record("timeline-counts-loaded")
      #endif
    }
    #if DEBUG
      bodyCounter?.recordTask(task)
    #endif
    await withTaskCancellationHandler {
      await task.value
    } onCancel: {
      task.cancel()
    }
  }
}
