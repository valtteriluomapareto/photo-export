import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Top-level layout for the authorized state. Hosts the segmented Timeline/Collections
/// selector above a `NavigationSplitView`. The sidebar swaps between
/// `TimelineSidebarView` and `CollectionsSidebarView` based on the active section; the
/// content + detail panes render the selected scope.
struct LibraryRootView: View {
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager
  @Environment(ExportManager.self) private var exportManager
  @EnvironmentObject private var exportDestinationManager: ExportDestinationManager
  @Environment(WhatsNewState.self) private var whatsNewState

  let timelineHistoryState: RecordStoreState

  @State private var libraryWidth: CGFloat = 0
  @State private var stripInset: CGFloat = 0
  @State private var section: LibrarySection
  @State private var sidebarNavigation = SidebarNavigation()

  /// Active multi-select for the current section. Bound into each sidebar via
  /// `List(selection:)`; `focusedSelection` drives the content pane. The pair is
  /// updated atomically in `applySelectionChange` so the content pane never lags
  /// the highlight set.
  @State private var selectionSet: Set<LibrarySelection> = []
  @State private var focusedSelection: LibrarySelection?

  /// Last selection per section so flipping the segmented control returns the user to
  /// where they were — both the highlighted set and which item the content pane was
  /// showing.
  @State private var lastTimeline: PersistedSidebarSelection = .empty
  @State private var lastCollections: PersistedSidebarSelection = .empty

  /// The launch surface can override the normal Timeline / current month landing.
  init(
    screenshotSurfaceKey: String?, timelineHistoryState: RecordStoreState,
    initialSurface: ScreenshotSurfaceResolver.Surface? = nil,
    assetSelection: AssetSelectionModel? = nil
  ) {
    _assetSelection = State(initialValue: assetSelection ?? AssetSelectionModel())
    self.timelineHistoryState = timelineHistoryState
    let surface = initialSurface ?? ScreenshotSurfaceResolver.resolve(key: screenshotSurfaceKey)
    let now = Date()
    let currentYear = Calendar.current.component(.year, from: now)
    let currentMonth = Calendar.current.component(.month, from: now)
    let defaultTimeline: LibrarySelection = .timelineMonth(year: currentYear, month: currentMonth)
    let initialSection = surface?.section ?? .timeline
    let initialSelection = surface?.selection ?? defaultTimeline
    // Multi-select screenshot surfaces ship `additionalSelections` so the
    // sidebar highlights more than one row at launch. Empty for every
    // production launch (resolver returns `nil`) and for single-select keys.
    let initialSet: Set<LibrarySelection> = {
      var items: Set<LibrarySelection> = [initialSelection]
      items.formUnion(surface?.additionalSelections ?? [])
      return items
    }()
    _section = State(initialValue: initialSection)
    _selectionSet = State(initialValue: initialSet)
    _focusedSelection = State(initialValue: initialSelection)
    _lastTimeline = State(
      initialValue: initialSection == .timeline
        ? PersistedSidebarSelection(items: initialSet, focused: initialSelection)
        : PersistedSidebarSelection(items: [defaultTimeline], focused: defaultTimeline)
    )
    _lastCollections = State(
      initialValue: initialSection == .collections
        ? PersistedSidebarSelection(items: initialSet, focused: initialSelection)
        : .empty
    )
  }

  @State private var assetSelection: AssetSelectionModel

  /// Mirrors `ContentView`'s onboarding gate. The new home for it after the refactor.
  @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding: Bool = false
  @Environment(\.isScreenshotMode) private var isScreenshotMode

  // Import sheet
  @State private var isShowingImportSheet: Bool = false
  /// "Choose Another Folder…" was picked on the Import sheet; open the panel once it has closed.
  @State private var choosesFolderAfterImportSheet: Bool = false

  private var importAction: ImportBackupAction? {
    ImportBackupAction.available(
      drive: exportDestinationManager, manager: exportManager,
      allowed: { hasCompletedOnboarding && photoLibraryManager.isAuthorized },
      present: { isShowingImportSheet = true })
  }

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("library-root")
    #endif
    libraryWithSheets
      .onChange(of: selectionSet) { oldSet, newSet in
        applySelectionChange(oldSet: oldSet, newSet: newSet)
      }
      .onChange(of: focusedSelection) { _, newValue in
        assetSelection.asset = nil
        persistLastSelection()
        let kind: String
        switch newValue {
        case .none: kind = "none"
        case .timelineYear: kind = "year"
        case .timelineMonth: kind = "month"
        case .favorites: kind = "favorites"
        case .album: kind = "album"
        case .sharedAlbum: kind = "sharedAlbum"
        case .folder: kind = "folder"
        }
        AppDiagnostics.selectionChanged(kind: kind)
      }
      .focusedSceneValue(\.importBackupAction, importAction)
      .focusedSceneValue(\.selectAllSidebarItemsAction, sidebarSelectAllAction)
      .frame(
        minWidth: Self.minimumWindowSize.width, minHeight: Self.minimumWindowSize.height
      )
      .background(Color(.windowBackgroundColor))
      .modifier(LibraryTreeLoading())
  }

  // `body` is split because Xcode 26.3, which the macOS 15 canary uses, can't type-check it
  // as one expression.
  private var libraryWithSheets: some View {
    libraryLayout
      .sheet(
        isPresented: $isShowingImportSheet,
        onDismiss: {
          guard choosesFolderAfterImportSheet else { return }
          choosesFolderAfterImportSheet = false
          // Cancelling the panel leaves the decision open, so show the sheet again.
          Task { @MainActor in
            if await !exportDestinationManager.selectFolderKeepingHistory() {
              exportManager.requestImportSheet()
            }
          }
        },
        content: {
          ImportView(onChooseAnotherFolder: {
            choosesFolderAfterImportSheet = true
            isShowingImportSheet = false
          })
          .environment(exportManager)
        }
      )
      .holdsAutoExportForImportedSettings(exportManager, while: isShowingImportSheet)
      // An import the app started itself (checking the history after "Same Folder") shows the
      // same sheet, so its progress, result or refusal is visible.
      .onChange(of: exportDestinationManager.destinationId) { previous, current in
        guard previous == nil, current != nil, let reason = exportManager.recovery.reason,
          reason == .offline || reason == .ejected, !exportManager.recovery.idleEject
        else { return }
        Task { await exportManager.checkRecovery(resume: false) }
      }
      .onChange(of: exportManager.importSheetRequest) { _, request in
        if request != nil { isShowingImportSheet = true }
      }
      // First launch on a new app version shows a brief "What's New" sheet
      // explaining new UI surfaces and reassuring the user about file safety.
      // Attached here (not on `ContentView`) so it only renders post-auth /
      // post-onboarding, when the user is in the main library view. The
      // sheet's observed `shouldShow` flips to false on dismiss, so the
      // binding doesn't re-present.
      .sheet(
        isPresented: Binding(
          get: {
            // Suppress the What's New sheet in screenshot mode — it would auto-
            // show on first launch after a version bump and ruin every capture.
            !isScreenshotMode && whatsNewState.shouldShow
          },
          set: { newValue in
            if !newValue { whatsNewState.markAsSeen() }
          }
        )
      ) {
        WhatsNewView(state: whatsNewState)
      }
  }

  private var libraryLayout: some View {
    VStack(spacing: 0) {
      columns
      ExportProgressBar()
        .padding(.leading, libraryWidth - stripInset >= 900 ? stripInset : 0)
        .environment(
          \.revealDestination,
          exportDestinationManager.canRevealFiles ? exportDestinationManager.destinationId : nil)
    }
    .coordinateSpace(name: "library")
    .onGeometryChange(for: CGFloat.self) {
      $0.size.width
    } action: {
      libraryWidth = $0
    }
    .toolbar {
      ToolbarItem(placement: .navigation) {
        sectionPicker
      }
    }
    .modifier(
      LibraryExportToolbar(
        section: section, selectionSet: selectionSet, focusedSelection: focusedSelection,
        timelineHistoryState: timelineHistoryState, destinationSelection: { focusedSelection },
        importAction: importAction)
    )
  }

  private var columns: some View {
    NavigationSplitView(
      sidebar: {
        sidebar
      },
      content: {
        contentArea
          .onGeometryChange(for: CGFloat.self) { proxy in
            max(0, proxy.frame(in: .named("library")).minX)
          } action: {
            stripInset = $0
          }
          .safeAreaInset(edge: .top, spacing: 0) {
            // A zero-width sizing probe can wrap the warning word by word, pushing it
            // above the window. Measure it with the same minimum as the middle column.
            DestinationStatusBanner().frame(minWidth: Self.contentMinWidth)
          }
      },
      detail: {
        SelectedAssetDetailPane(selection: assetSelection, focusedSelection: focusedSelection)
          .environment(photoLibraryManager)
          .environment(
            \.revealDestination,
            exportDestinationManager.canRevealFiles ? exportDestinationManager.destinationId : nil
          )
          .frame(maxWidth: .infinity, maxHeight: .infinity)
      }
    )
  }

  // MARK: - Section picker

  private var sectionPicker: some View {
    Picker("Library section", selection: $section) {
      Text("Timeline").tag(LibrarySection.timeline)
      Text("Collections").tag(LibrarySection.collections)
    }
    .pickerStyle(.segmented)
    .onChange(of: section) { _, newSection in
      restoreSelection(forSection: newSection)
      assetSelection.asset = nil
    }
  }

  /// Restores the highlighted set + focus for the freshly-active section. Falls back to
  /// the section's natural default (current month for timeline, Favorites for
  /// collections) on first visit. Direct assignment to both pieces of state at once so
  /// `applySelectionChange` doesn't churn through a transient half-restored value.
  private func restoreSelection(forSection newSection: LibrarySection) {
    switch newSection {
    case .timeline:
      if !lastTimeline.items.isEmpty {
        selectionSet = lastTimeline.items
        focusedSelection = lastTimeline.focused ?? lastTimeline.items.first
      } else {
        let now = Date()
        let defaultSel: LibrarySelection = .timelineMonth(
          year: Calendar.current.component(.year, from: now),
          month: Calendar.current.component(.month, from: now)
        )
        selectionSet = [defaultSel]
        focusedSelection = defaultSel
      }
    case .collections:
      // First flip to Collections defaults to Favorites. Favorites is always present
      // (synthetic — no underlying PHAssetCollection required) and the most common
      // entry point; landing on a blank "Select a collection" pane on the first
      // switch felt broken to users in review.
      if !lastCollections.items.isEmpty {
        selectionSet = lastCollections.items
        focusedSelection = lastCollections.focused ?? lastCollections.items.first
      } else {
        selectionSet = [.favorites]
        focusedSelection = .favorites
      }
    }
  }

  /// Applies a sidebar selection change: updates `focusedSelection` based on the
  /// diff via `SidebarFocusReducer` and persists the per-section last-state. The
  /// reducer is pure and unit-tested in `SidebarMultiSelectTests`.
  private func applySelectionChange(
    oldSet: Set<LibrarySelection>, newSet: Set<LibrarySelection>
  ) {
    focusedSelection = SidebarFocusReducer.nextFocus(
      oldSet: oldSet, newSet: newSet, currentFocus: focusedSelection)
    persistLastSelection()
  }

  /// Writes the current `selectionSet`/`focusedSelection` into the per-section slot so
  /// the segmented control's restore path can return the user to where they were.
  /// Filters defensively so a cross-shape value (timeline case in the collections slot
  /// or vice versa) is never persisted.
  private func persistLastSelection() {
    switch section {
    case .timeline:
      let filtered = selectionSet.filter(\.isTimeline)
      let focus = (focusedSelection?.isTimeline == true) ? focusedSelection : filtered.first
      lastTimeline = PersistedSidebarSelection(items: filtered, focused: focus)
    case .collections:
      let filtered = selectionSet.filter(\.isCollection)
      let focus = (focusedSelection?.isCollection == true) ? focusedSelection : filtered.first
      lastCollections = PersistedSidebarSelection(items: filtered, focused: focus)
    }
  }

  // MARK: - Sidebar / content branching

  @ViewBuilder
  private var sidebar: some View {
    Group {
      switch section {
      case .timeline:
        TimelineSidebarView(
          selectionSet: $selectionSet, photoLibraryService: photoLibraryManager,
          navigation: sidebarNavigation)
      case .collections:
        CollectionsSidebarView(
          selectionSet: $selectionSet, exportManager: exportManager, navigation: sidebarNavigation)
      }
    }
    // Sidebar shows "Photos by Year" + album titles without truncation at
    // ~240pt. Min ≈ ideal so AppKit's persisted NSSplitView dividers can't
    // collapse the sidebar back to its old narrow default; max caps the
    // runaway resize so the content grid stays primary.
    .navigationSplitViewColumnWidth(min: Self.sidebarMinWidth, ideal: 240, max: 360)
  }

  static let sidebarMinWidth: CGFloat = 220
  static let contentMinWidth: CGFloat = 480
  /// The width the window minimum reserves for the detail pane, enough for a useful asset
  /// preview. Not a column constraint: the detail column takes whatever the other two leave.
  static let detailWidthBudget: CGFloat = 300
  /// The smallest content size. The window around it must fit a 1024×768 display, the smallest
  /// the app runs on (small Macs and CI's hosted runners). The width is the sidebar and content
  /// minimums plus the detail budget. Of the 768pt height, the menu bar takes about 25 and the
  /// title bar and toolbar 52, so 600 leaves about 90 for a Dock at the bottom.
  static let minimumWindowSize = CGSize(
    width: sidebarMinWidth + contentMinWidth + detailWidthBudget, height: 600)

  @ViewBuilder
  private var contentArea: some View {
    AssetSelectionScope(selection: assetSelection) { binding in
      contentSwitch(selectedAsset: binding)
    }
    // ~520pt fits ~4 thumbnail columns at the 100–160pt adaptive tile
    // size. Min is just narrower than 3 columns so the grid never
    // collapses to a single column; max caps so a wide window still
    // leaves room for the detail pane.
    .navigationSplitViewColumnWidth(min: Self.contentMinWidth, ideal: 520, max: 900)
  }

  @ViewBuilder
  private func contentSwitch(selectedAsset: Binding<AssetDescriptor?>) -> some View {
    switch focusedSelection {
    case .timelineYear(let year):
      YearContentView(
        year: year,
        selection: folderNavigationBinding,
        selectedAsset: selectedAsset,
        photoLibraryService: photoLibraryManager
      )
      .environment(photoLibraryManager)
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case .timelineMonth(let year, let month):
      // Pass export settings as value inputs. Equatable comparison keeps the grid
      // stable when another parent dependency changes and creates a fresh action closure.
      MonthContentView(
        year: year, month: month,
        versionSelection: exportManager.versionSelection,
        livePhotosPaired: exportManager.livePhotosPairedExport,
        onExportMonth: { exportManager.startExportMonth(year: year, month: month) },
        selectedAsset: selectedAsset,
        photoLibraryService: photoLibraryManager,
        assetSelection: assetSelection
      )
      .equatable()
      .environment(photoLibraryManager)
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case .favorites:
      CollectionContentView(
        selection: .favorites, title: "Favorites",
        versionSelection: exportManager.versionSelection,
        livePhotosPaired: exportManager.livePhotosPairedExport,
        onExportCollection: { exportManager.startExport(selection: .favorites) },
        selectedAsset: selectedAsset,
        photoLibraryService: photoLibraryManager,
        assetSelection: assetSelection
      )
      .equatable()
      .environment(photoLibraryManager)
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case .album(let collectionId):
      CollectionContentView(
        selection: .album(collectionId: collectionId),
        title: albumTitle(forCollectionId: collectionId),
        versionSelection: exportManager.versionSelection,
        livePhotosPaired: exportManager.livePhotosPairedExport,
        onExportCollection: {
          exportManager.startExport(selection: .album(collectionId: collectionId))
        },
        selectedAsset: selectedAsset,
        photoLibraryService: photoLibraryManager,
        assetSelection: assetSelection
      )
      .equatable()
      .environment(photoLibraryManager)
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case .sharedAlbum(let collectionId):
      CollectionContentView(
        selection: .sharedAlbum(collectionId: collectionId),
        title: sharedAlbumTitle(forCollectionId: collectionId),
        versionSelection: exportManager.versionSelection,
        livePhotosPaired: exportManager.livePhotosPairedExport,
        onExportCollection: {
          exportManager.startExport(selection: .sharedAlbum(collectionId: collectionId))
        },
        selectedAsset: selectedAsset,
        photoLibraryService: photoLibraryManager,
        assetSelection: assetSelection
      )
      .equatable()
      .environment(photoLibraryManager)
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case .folder(let collectionId):
      FolderContentView(
        folderId: collectionId,
        title: folderTitle(forCollectionId: collectionId),
        selection: folderNavigationBinding,
        selectedAsset: selectedAsset,
        photoLibraryService: photoLibraryManager
      )
      .environment(photoLibraryManager)
      .frame(maxWidth: .infinity, maxHeight: .infinity)

    case nil:
      VStack {
        Spacer()
        Text(section == .timeline ? "Select a month" : "Select a collection")
          .foregroundColor(.gray)
        Spacer()
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
  }

  /// Single-selection bridge for `FolderContentView`. The folder pane writes through
  /// this binding to navigate when the user clicks an album or sub-folder tile;
  /// replacing both the set and the focus ensures the sidebar's highlight follows.
  private var folderNavigationBinding: Binding<LibrarySelection?> {
    Binding(
      get: { focusedSelection },
      set: { newValue in
        if let newValue {
          selectionSet = [newValue]
          focusedSelection = newValue
        } else {
          selectionSet = []
          focusedSelection = nil
        }
      }
    )
  }

  // MARK: - Sidebar Select-All wiring

  /// Action published into the focused-scene chain so the Edit menu's "Select All"
  /// command can drive the active sidebar. Label is section-aware so the menu reads
  /// "Select All Years" or "Select All Collections" — discoverability beats
  /// per-sidebar hidden keyboard hosts (HIG: Cmd+A belongs in the Edit menu).
  private var sidebarSelectAllAction: SelectAllSidebarItemsAction {
    switch section {
    case .timeline:
      return SelectAllSidebarItemsAction(label: "Select All Years") {
        selectAllTimelineYears()
      }
    case .collections:
      return SelectAllSidebarItemsAction(label: "Select All Collections") {
        selectAllVisibleCollections()
      }
    }
  }

  /// Selects every year currently in the timeline sidebar. Mirrors the previous
  /// hidden-button host that lived in `TimelineSidebarView`; moved up here so the
  /// Edit menu can drive it without a private sidebar API.
  private func selectAllTimelineYears() {
    let years = photoLibraryManager.libraryRefresh.years.map(\.year)
    let yearItems = Set(years.map { LibrarySelection.timelineYear(year: $0) })
    let preserved = selectionSet.filter { !$0.isTimeline }
    selectionSet = yearItems.union(preserved)
  }

  /// Selects every top-level row currently visible in the Collections sidebar
  /// (Favorites + top-level albums/folders + shared albums). Doesn't auto-expand
  /// folders — matches Finder's "select all" scope, which doesn't reach into
  /// closed disclosure groups.
  private func selectAllVisibleCollections() {
    let tree = photoLibraryManager.libraryRefresh.tree ?? []
    var picked: Set<LibrarySelection> = [.favorites]
    for descriptor in tree {
      guard let localId = descriptor.localIdentifier else { continue }
      switch descriptor.kind {
      case .album: picked.insert(.album(collectionId: localId))
      case .folder: picked.insert(.folder(collectionId: localId))
      case .sharedAlbum: picked.insert(.sharedAlbum(collectionId: localId))
      case .favorites: break
      }
    }
    let preserved = selectionSet.filter { !$0.isCollection }
    selectionSet = picked.union(preserved)
  }

  /// Looks up the album's display title from the cached collection tree. Falls back to
  /// "Album" when the tree hasn't been built yet — the next sidebar fetch will populate
  /// the title via the placement metadata anyway.
  private func albumTitle(forCollectionId id: String) -> String {
    let tree = photoLibraryManager.libraryRefresh.tree ?? []
    return PhotoCollectionDescriptor.findTitle(kind: .album, id: id, in: tree) ?? "Album"
  }

  private func folderTitle(forCollectionId id: String) -> String {
    let tree = photoLibraryManager.libraryRefresh.tree ?? []
    return PhotoCollectionDescriptor.findTitle(kind: .folder, id: id, in: tree) ?? "Folder"
  }

  private func sharedAlbumTitle(forCollectionId id: String) -> String {
    let tree = photoLibraryManager.libraryRefresh.tree ?? []
    return PhotoCollectionDescriptor.findTitle(kind: .sharedAlbum, id: id, in: tree)
      ?? "Shared Album"
  }

}

extension PhotoCollectionDescriptor {
  fileprivate static func findTitle(
    kind: PhotoCollectionDescriptor.Kind, id: String,
    in tree: [PhotoCollectionDescriptor]
  ) -> String? {
    for descriptor in tree {
      if descriptor.kind == kind, descriptor.localIdentifier == id {
        return descriptor.title
      }
      if let found = findTitle(kind: kind, id: id, in: descriptor.children) {
        return found
      }
    }
    return nil
  }

}

/// Reads selection beside the grid rather than in the split-view layout owner.
private struct SelectedAssetDetailPane: View {
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager
  @Environment(CollectionExportRecordStore.self) private var collectionExportRecordStore
  let selection: AssetSelectionModel
  let focusedSelection: LibrarySelection?
  var body: some View {
    AssetDetailView(asset: selection.asset, placement: placement, scope: scope)
  }

  private var scope: AssetDetailScope? {
    switch focusedSelection {
    case let .timelineMonth(year, month):
      return .init(kind: .timeline, title: "\(MonthFormatting.name(for: month)) \(year)")
    case .favorites: return .init(kind: .favorites, title: "Favorites")
    case .album(let id), .sharedAlbum(let id):
      let shared = focusedSelection == .sharedAlbum(collectionId: id)
      guard let tree = photoLibraryManager.libraryRefresh.tree,
        let title = PhotoCollectionDescriptor.findTitle(
          kind: shared ? .sharedAlbum : .album, id: id, in: tree)
      else { return nil }
      return .init(kind: shared ? .sharedAlbum : .album, title: title.isEmpty ? "Untitled" : title)
    default: return nil
    }
  }

  private var placement: ExportPlacement? {
    guard let focusedSelection else { return nil }
    switch focusedSelection {
    case .timelineMonth(let year, let month):
      return .timeline(year: year, month: month)
    case .favorites:
      return collectionExportRecordStore.currentGridPlacement(
        for: focusedSelection, collections: [])
    case .album, .sharedAlbum:
      guard let tree = photoLibraryManager.libraryRefresh.tree else { return nil }
      return collectionExportRecordStore.currentGridPlacement(
        for: focusedSelection, collections: tree)
    case .timelineYear, .folder:
      return nil
    }
  }

}

/// Collection readiness is owned beside the controls that consume it.
private struct LibraryExportToolbar: ViewModifier {
  @Environment(CollectionExportRecordStore.self) private var collectionExportRecordStore
  let section: LibrarySection
  let selectionSet: Set<LibrarySelection>
  let focusedSelection: LibrarySelection?
  let timelineHistoryState: RecordStoreState
  let destinationSelection: () -> LibrarySelection?
  let importAction: ImportBackupAction?
  func body(content: Content) -> some View {
    content.modifier(
      ExportToolbarView(
        section: section, selectionSet: selectionSet, focusedSelection: focusedSelection,
        historyState: section == .timeline
          ? timelineHistoryState : collectionExportRecordStore.state,
        destinationSelection: destinationSelection, importAction: importAction))
  }
}

/// Binding construction reads the value eagerly; keep that read in the content's scope.
private struct AssetSelectionScope<Content: View>: View {
  let selection: AssetSelectionModel
  let content: (Binding<AssetDescriptor?>) -> Content

  var body: some View {
    @Bindable var owner = selection
    content($owner.asset)
  }
}
