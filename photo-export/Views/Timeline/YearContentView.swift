import SwiftUI

/// Content pane shown when a year row is the focused selection. Renders a Photos.app-style
/// month-tile grid (12 months, 4-up cover thumbnails per tile) so the year overview reads
/// the same as the Collections folder overview. Clicking a tile navigates into the
/// matching `MonthContentView`; the primary action stays "Export Year".
///
/// Per-month counts come from `TimelineSidebarCounts`, reused here so a tile's "fully
/// exported" badge agrees with the sidebar's `YearRow` / `MonthRow` badges without us
/// having to re-derive the formula.
struct YearContentView: View {
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager
  @Environment(ExportRecordStore.self) private var exportRecordStore
  @Environment(ExportManager.self) private var exportManager
  @EnvironmentObject private var exportDestinationManager: ExportDestinationManager

  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif

  let year: Int
  @Binding var selection: LibrarySelection?
  @Binding var selectedAsset: AssetDescriptor?

  private let photoLibraryService: any PhotoLibraryService
  @State private var counts: TimelineSidebarCounts

  init(
    year: Int,
    selection: Binding<LibrarySelection?>,
    selectedAsset: Binding<AssetDescriptor?>,
    photoLibraryService: any PhotoLibraryService
  ) {
    self.year = year
    self._selection = selection
    self._selectedAsset = selectedAsset
    self.photoLibraryService = photoLibraryService
    _counts = State(wrappedValue: TimelineSidebarCounts(service: photoLibraryService))
  }

  @State private var countSource: Int?
  @State private var countedYear: Int?
  @State private var totalCount: PhotoLibraryYearCount?

  var body: some View {
    let availability = ManualExportAvailability(
      destinationCanExport: exportDestinationManager.canExportNow,
      history: exportRecordStore.state)
    let exportHelp =
      availability.unavailableHelp(
        destinationHelp: exportDestinationManager.exportUnavailableHelp)
      ?? "Export every photo in this year"
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("year-content-body:\(year)")
    #endif
    VStack(alignment: .leading, spacing: 12) {
      // `.title` (heavier than `MonthContentView`'s `.title2`) leans into Photos.app's
      // pattern of giving Years deck-level prominence: the year is a *container* of
      // twelve months, not a peer of a single one.
      Text(String(year))
        .font(.title)
        .fontWeight(.semibold)
        .padding(.top, 8)

      HStack {
        summaryView
        Spacer()
        AutoSyncAwareExportButton(
          "Export Year", store: .timeline,
          scope: totalCount.flatMap {
            $0.year == year ? "\(String(year)) · \($0.count) photos" : nil
          } ?? String(year)
        ) {
          exportManager.startExportYear(year: year)
        }
        .buttonStyle(.bordered)
        .disabled(!availability.canStart)
        .help(exportHelp)
      }

      monthGrid

      Spacer(minLength: 0)
    }
    .task(id: year) { selectedAsset = nil }
    .padding(.horizontal)
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .task(id: "\(year)|\(photoLibraryManager.libraryRefresh.revision)") {
      let source = photoLibraryManager.libraryRevision
      let fresh = try? await photoLibraryManager.countAssets(
        in: .timeline(year: year, month: nil))
      guard source == photoLibraryManager.libraryRevision, !Task.isCancelled else { return }
      totalCount = fresh.map { PhotoLibraryYearCount(year: year, count: $0) }
      await counts.loadCounts(forYears: [year]) { loaded in
        countedYear = loaded
        countSource = source
      }
    }
  }

  private var currentCounts: Bool {
    countedYear == year && countSource == photoLibraryManager.libraryRevision
  }

  private var summaryView: some View {
    HStack(spacing: 8) {
      Image(systemName: "calendar")
      if exportRecordStore.state == .loading {
        Text(ManualExportAvailability.loadingHistoryText)
      } else if let totalCount, totalCount.year == year {
        let total = totalCount.count
        let months = counts.monthsWithAssets(for: year)
        let totals = Dictionary(
          uniqueKeysWithValues: months.compactMap { month -> (Int, Int)? in
            guard currentCounts, let pair = counts.countsByYearMonth["\(year)-\(month)"],
              pair.adjusted != nil
            else { return nil }
            return (month, pair.total)
          })
        CoverageView(
          group: .timeline(
            year: year, counts: totals, total: total, store: exportRecordStore,
            library: photoLibraryManager)
        ) { result in
          let label = total == 1 ? "1 photo" : "\(total) photos"
          if let exported = result.exported, exported > 0 {
            Text(verbatim: "\(exported) of \(label) exported")
          } else {
            Text(verbatim: label)
          }
        }
      } else {
        Text("Counting…")
      }
    }
    .font(.subheadline)
    .foregroundStyle(.secondary)
  }

  // MARK: - Month grid

  @ViewBuilder
  private var monthGrid: some View {
    let months = counts.monthsWithAssets(for: year)
    if months.isEmpty {
      // Either counts haven't landed yet or this year has no photos. The
      // sidebar can only reach `YearContentView` for years that
      // `availableYearsWithCounts()` returned, so the steady-state branch is
      // "loading" rather than "empty year". Labelled `ProgressView` matches
      // `FolderContentView`'s equivalent state.
      VStack {
        Spacer()
        ProgressView("Loading months…").controlSize(.small)
        Spacer()
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    } else {
      ScrollView {
        let columns = [
          GridItem(
            .adaptive(minimum: MonthTileView.tileSide, maximum: MonthTileView.tileSide + 20),
            spacing: 20, alignment: .top)
        ]
        // Symmetric row/column spacing (20pt) and symmetric vertical padding (12pt
        // top/bottom) — earlier asymmetry read as inadvertent.
        LazyVGrid(columns: columns, spacing: 20) {
          ForEach(months, id: \.self) { month in
            Button {
              navigate(toMonth: month)
            } label: {
              let pair = counts.countsByYearMonth["\(year)-\(month)"]
              let current =
                currentCounts && pair?.adjusted != nil
              let group = CoverageGroup.timeline(
                year: year, counts: [month: current ? pair?.total ?? 0 : 0], total: pair?.total,
                store: exportRecordStore, library: photoLibraryManager)
              CoverageView(group: group) { result in
                MonthTileView(
                  year: year, month: month, photoCount: pair?.total,
                  isFullyExported: result.complete, photoLibraryService: photoLibraryService)
              }
            }
            .buttonStyle(.plain)
          }
        }
        .padding(.vertical, 12)
      }
    }
  }

  // MARK: - Navigation

  private func navigate(toMonth month: Int) {
    selection = .timelineMonth(year: year, month: month)
    selectedAsset = nil
  }
}
