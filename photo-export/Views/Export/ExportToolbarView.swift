import SwiftUI

struct ExportToolbarView: ViewModifier {
  @Environment(ExportManager.self) private var exportManager
  @EnvironmentObject private var exportDestinationManager: ExportDestinationManager
  @EnvironmentObject private var autoSyncManager: AutoSyncManager
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif

  /// Drives the primary action button's label and target. Timeline shows
  /// "Export All"; Collections shows "Export All Albums" by default and flips to
  /// "Export Folder" or "Export N Items" depending on the multi-selection shape.
  let section: LibrarySection
  /// Current sidebar multi-selection. The toolbar normalizes this into per-section
  /// dispatch buckets at action time. Empty set → the section's "Export All" path.
  let selectionSet: Set<LibrarySelection>
  /// Most-recently-clicked item, surfaced from `LibraryRootView`. Used so the
  /// shared-album single-select case keeps its per-item label and dispatch.
  /// The global Export All Albums action excludes shared albums and would skip it.
  let focusedSelection: LibrarySelection?
  let historyState: RecordStoreState
  var destinationSelection: () -> LibrarySelection? = { nil }
  var importAction: ImportBackupAction?

  /// macOS 14+ environment action for opening the `Settings` scene. Used by
  /// the toolbar cog button so users have an in-app affordance for Settings
  /// → Advanced (Format options) without having to remember Cmd+,.
  @Environment(\.openSettings) private var openSettings

  @State private var compact = true
  @State private var prompt: ExportCommands.Takeover?

  func body(content: Content) -> some View {
    let presentation = self.presentation
    let store: ExportRequest.Store = section == .timeline ? .timeline : .collection
    let reason = ExportCommands.unavailableReason(exportManager, store: store)
    let command = ManualExportCommand(
      title: presentation.label, enabled: presentation.isEnabled && reason == nil
    ) {
      prompt = ExportCommands.request(exportManager, store: store, label: presentation.label) {
        startManualExport(presentation.action)
      }
    }
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("export-toolbar-actions")
    #endif
    return
      content
      .onGeometryChange(for: Bool.self) {
        $0.size.width < 1160
      } action: {
        compact = $0
      }
      .focusedSceneValue(\.toolbarExport, command)
      .exportTakeover($prompt, manager: exportManager)
      .toolbar {
        ToolbarItem(placement: .automatic) { destinationIndicator }
        ToolbarItem(placement: .automatic) {
          AutoSyncStatusPill(state: autoSyncManager.state, compact: compact)
        }
        ToolbarItem(placement: .automatic) { settingsButton }
        ToolbarItem(placement: .primaryAction) {
          Button(command.title, action: command.perform)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(.accentColor)
            .accessibilityIdentifier("manual-export-primary")
            .disabled(!command.enabled)
            .help(
              presentation.availability.canStart ? reason ?? presentation.help : presentation.help
            )
            .modifier(LibraryTreeLoading())
        }
      }
  }

  // MARK: - Settings cog

  /// In-app entry point to the Settings window. Sits between the AutoSync pill
  /// and the primary action — roughly where the now-removed Format menu used to
  /// live, so muscle memory still finds an affordance there. Opens whichever
  /// tab the user last viewed; the user picks Advanced from inside.
  private var settingsButton: some View {
    Button {
      openSettings()
    } label: {
      Label("Settings", systemImage: "gearshape")
    }
    .help("Settings (\u{2318},)")
    .accessibilityLabel("Settings")
  }

  // MARK: - Destination Indicator

  @ViewBuilder
  private var destinationIndicator: some View {
    if exportDestinationManager.selectedFolderURL != nil
      || exportDestinationManager.lastExportID != nil
    {
      DestinationMenu(
        drive: exportDestinationManager, manager: exportManager,
        selection: destinationSelection, importAction: importAction, compact: compact)
    } else {
      Button(
        exportDestinationManager.status == .permissionRequired
          ? "Choose Folder…" : "Select Export Folder…"
      ) {
        exportDestinationManager.selectFolder()
      }
      .buttonStyle(.bordered)
      .help(exportDestinationManager.destinationHelp)
    }
  }

  // MARK: - Primary Actions

  private var presentation: ManualToolbarPresentation {
    ManualToolbarPresentation(
      section: section, selectionSet: selectionSet, focusedSelection: focusedSelection,
      versionSelection: exportManager.versionSelection,
      availability: ManualExportAvailability(
        destinationCanExport: exportDestinationManager.canExportNow, history: historyState),
      destinationHelp: exportDestinationManager.exportUnavailableHelp,
      isImporting: exportManager.isImporting,
      hasActiveExportWork: exportManager.hasActiveExportWork,
      activeRunSource: exportManager.activeRunContext?.source)
  }

  private func startManualExport(_ target: ManualToolbarAction) {
    switch target {
    case .timelineAll:
      exportManager.startExportAll()
    case .timelineSelection(let buckets):
      exportManager.startExportTimelineSelection(years: buckets.years, months: buckets.months)
    case .userCollections:
      exportManager.startExportAllUserCollections()
    case .collectionsSelection(let items):
      exportManager.startExportCollectionsSelection(items: items)
    case .sharedAlbum(let id):
      exportManager.startExportSharedAlbum(collectionId: id)
    }
  }
}
