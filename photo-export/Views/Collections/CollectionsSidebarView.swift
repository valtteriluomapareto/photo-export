import Photos
import SwiftUI

/// Rendering decision for the "Shared Albums" sidebar section. Extracted from
/// the view so the four-cell truth table — (`hasSharedAlbums`, `hintDismissed`)
/// → which subview, if any — is unit-testable without instantiating SwiftUI.
///
/// The rule: render the actual albums when there are any; render the discovery
/// hint when the section is empty but the user hasn't dismissed the explainer
/// yet; hide the section entirely once they've dismissed it for an empty list.
enum SharedAlbumsSectionMode: Equatable {
  case albums
  case hint
  case hidden

  static func resolve(hasSharedAlbums: Bool, hintDismissed: Bool) -> Self {
    if hasSharedAlbums { return .albums }
    if !hintDismissed { return .hint }
    return .hidden
  }
}

/// The "Shared Albums" section shown when the shared-album fetch returned nothing: the
/// discovery hint, or nothing once the user dismissed it.
///
/// It owns the `@AppStorage` flag so `CollectionsSidebarView` holds none. SwiftUI re-runs
/// the body of a view with an `@AppStorage` property whenever its parent rebuilds it, and
/// `LibraryRootView` rebuilds the sidebar on every export-queue publication.
private struct SharedAlbumsHintSection: View {
  /// Persisted dismissal of the "Where are my shared albums?" hint. We can't read
  /// the Photos.app "Shared Albums" iCloud-sync toggle from a sandboxed app, so
  /// the hint is shown whenever the targeted shared-album fetch returns zero —
  /// which collapses two cases (the toggle is off, OR the user genuinely has no
  /// shared albums). The dismiss button stores the user's intent here so the
  /// hint doesn't return after they've decided they don't need it.
  @AppStorage("photoExport.collections.sharedAlbumsHintDismissed")
  private var sharedAlbumsHintDismissed: Bool = false

  var body: some View {
    if SharedAlbumsSectionMode.resolve(
      hasSharedAlbums: false, hintDismissed: sharedAlbumsHintDismissed) == .hint
    {
      Section("Shared Albums") {
        sharedAlbumsHintRow
      }
    }
  }

  /// Soft hint shown when zero shared albums were returned. We can't tell the user
  /// "your toggle is off" because PhotoKit returns the same zero-result regardless
  /// of whether the toggle is off or the user simply has no shared albums. The
  /// language asks them to check rather than telling them something is wrong, and
  /// "Don't show again" lets users with no shared albums opt out for good.
  ///
  /// The "Open Photos" button drops the user inside Photos.app so they don't have
  /// to hunt for it; the relevant setting is at Photos → Settings → iCloud →
  /// Shared Albums.
  private var sharedAlbumsHintRow: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack(alignment: .firstTextBaseline, spacing: 6) {
        Image(systemName: "person.2.crop.square.stack")
          .foregroundStyle(.secondary)
        Text("Shared albums missing?")
          .font(.callout)
          .fontWeight(.semibold)
      }
      Text(
        "If you have iCloud shared albums, enable Photos → Settings → iCloud → \"Shared Albums\" so Photos syncs them down."
      )
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      HStack {
        Button("Open Photos") {
          NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Photos.app"))
        }
        .controlSize(.small)
        Spacer()
        Button("Don't show again") {
          sharedAlbumsHintDismissed = true
        }
        .controlSize(.small)
      }
    }
    .padding(.vertical, 4)
  }
}

/// Sidebar for the Collections section: a synthetic Favorites entry followed by the
/// user's albums and folders. Selection is bridged out as a `LibrarySelection` so the
/// content area can observe it.
///
/// Tree scans run asynchronously after a coalesced library refresh. Counts land as one
/// coherent batch so the recursive row tree does not rebuild for each arriving album.
struct CollectionsSidebarView: View {
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager

  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif

  /// Multi-select state bound from `LibraryRootView`. Writes are filtered to
  /// collection-shaped values so the sidebar can never persist a stray timeline
  /// tag into the collection state.
  @Binding var selectionSet: Set<LibrarySelection>

  /// Used only by the multi-select export action. A plain reference rather than an
  /// environment object, so queue and progress publications don't re-run this body.
  let exportManager: ExportManager

  // A failed discovery still shows Favorites. Only a successful tree (even
  // an empty one) has enough information to clamp a saved scroll position.
  @State private var loadedTree: [PhotoCollectionDescriptor]?
  private var tree: [PhotoCollectionDescriptor] { loadedTree ?? [] }
  let navigation: SidebarNavigation
  /// Keep initial view inputs value-only. Allocating fresh reference identities
  /// whenever an observing parent rebuilds can invalidate the entire List.
  /// Install the session after the first tree read so Favorites and albums
  /// publish together, including when the library contains no albums.
  private struct Session {
    var batch = CollectionCounts()
    let demand = SidebarQueryDemand()
  }

  @State private var session: Session?

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("collections-sidebar")
    #endif
    @Bindable var navigation = navigation
    let batch = session?.batch ?? CollectionCounts()
    List(selection: collectionSelection) {
      Section("Favorites") {
        CollectionRow(
          descriptor: favoritesDescriptor,
          counts: batch
        )
        .tag(LibrarySelection.favorites)

      }

      if !userCollections.isEmpty {
        Section("Albums") {
          ForEach(userCollections, id: \.id) { node in
            CollectionTreeNode(
              descriptor: node, counts: batch,
              expandedFolders: $navigation.expandedFolders, selectedItems: selectionSet,
              multiSelectionCount: multiSelectionCount,
              runMultiExport: runCurrentCollectionsMultiSelectExport)
          }
        }
      }

      // Always render the "Shared Albums" section header when there's anything
      // to show in it — either the actual shared albums, or the discovery hint
      // for users who don't have them surfaced yet. The header is what teaches
      // new users the feature exists; a hint floating without a header reads
      // as an orphan card. The section is hidden entirely only when both
      // branches go empty (no albums AND the hint has been dismissed). Albums
      // present always show the list; with none, `SharedAlbumsHintSection`
      // resolves the hint half of `SharedAlbumsSectionMode.resolve` and owns the
      // persisted dismissal, so its `@AppStorage` doesn't re-run this body.
      if !sharedAlbums.isEmpty {
        Section("Shared Albums") {
          ForEach(sharedAlbums, id: \.id) { node in
            CollectionTreeNode(
              descriptor: node, counts: batch,
              expandedFolders: $navigation.expandedFolders, selectedItems: selectionSet,
              multiSelectionCount: multiSelectionCount,
              runMultiExport: runCurrentCollectionsMultiSelectExport)
          }
        }
      } else {
        SharedAlbumsHintSection()
      }
    }
    .background(SidebarScroll(position: navigation.collections) { loadedTree != nil })
    .navigationTitle("Photo Export")
    .task(id: photoLibraryManager.libraryRefresh.revision) {
      let source = photoLibraryManager.libraryRefresh.treeSource
      await photoLibraryManager.libraryRefresh.loadTree()
      guard !Task.isCancelled, source == photoLibraryManager.libraryRefresh.treeSource else {
        return
      }
      let freshTree = photoLibraryManager.libraryRefresh.tree
      if loadedTree != freshTree { loadedTree = freshTree }
      if session == nil { session = Session() }
      if let version = session?.batch.treeRevision, version.value != source {
        version.value = source
      }
    }
    .task(
      id: LibraryRefreshState.CountRequest(
        subject: session == nil ? nil : tree,
        revision: photoLibraryManager.libraryRefresh.collectionRevision)
    ) { [session, tree] in
      guard let session, !Task.isCancelled else { return }
      var roots = tree.filter { $0.kind != .favorites }
      roots.append(favoritesDescriptor)
      let next = await session.batch.refreshed(
        roots, demand: session.demand, library: photoLibraryManager
      ) {
        #if DEBUG
          bodyCounter?.record("collection-count-result")
        #endif
      }
      guard let next else {
        #if DEBUG
          bodyCounter?.record("sidebar-folder-count-superseded")
        #endif
        return
      }
      if session.batch != next { self.session?.batch = next }
    }
    .onDisappear { session?.demand.clear(library: photoLibraryManager) }
  }

  /// Icon glyph + tint per descriptor kind. Shared albums use the system "person.2"
  /// glyph to telegraph their multi-owner nature (matching Photos.app's sidebar).
  fileprivate static func iconName(for kind: PhotoCollectionDescriptor.Kind) -> String {
    switch kind {
    case .favorites: return "heart.fill"
    case .sharedAlbum: return "person.2.crop.square.stack"
    case .album, .folder: return "rectangle.stack"
    }
  }

  // MARK: - Selection plumbing

  /// `List(selection:)` accepts a `Set` of the row tag type for multi-select. This
  /// binding filters writes to collection-shaped values so a stray timeline tag
  /// (impossible in steady state, but conceivable during a section-flip transition)
  /// never lands in the collections state. Setting the visible set to empty is
  /// allowed — matches macOS conventions for empty-area clicks.
  private var collectionSelection: Binding<Set<LibrarySelection>> {
    Binding(
      get: { selectionSet.filter(\.isCollection) },
      set: { newValue in
        let filtered = newValue.filter(\.isCollection)
        let preserved = selectionSet.filter { !$0.isCollection }
        selectionSet = filtered.union(preserved)
      }
    )
  }

  // MARK: - Tree fetch

  private var favoritesDescriptor: PhotoCollectionDescriptor {
    tree.first(where: { $0.kind == .favorites })
      ?? PhotoCollectionDescriptor(
        id: "favorites", localIdentifier: nil, title: "Favorites", kind: .favorites,
        pathComponents: [], children: [])
  }

  /// Top-level user albums and folders. Shared albums are partitioned into their own
  /// section below; Favorites is rendered as its own header at the top.
  private var userCollections: [PhotoCollectionDescriptor] {
    tree.filter { $0.kind == .album || $0.kind == .folder }
  }

  /// Top-level shared albums (iCloud-shared). PhotoKit doesn't nest them, so this is a
  /// flat list; the tree scan lists them after the user albums and folders.
  private var sharedAlbums: [PhotoCollectionDescriptor] {
    tree.filter { $0.kind == .sharedAlbum }
  }

  // MARK: - Multi-select context menu plumbing

  /// Number of collection-shaped items in the current selection. Drives the context-menu
  /// label: when ≥2, a right-clicked row that is part of the selection should advertise
  /// "Export N Selections" instead of the row's own per-kind action so the toolbar and menu
  /// don't contradict each other (HIG: predictability).
  fileprivate var multiSelectionCount: Int {
    selectionSet.filter(\.isCollection).count
  }

  /// Triggered from a folder row's context menu when the row is part of a multi-
  /// selection. Mirrors the toolbar's collections-branch dispatch: normalize the set
  /// (expanding folders, deduping, partitioning) and hand to `ExportManager`.
  fileprivate var runCurrentCollectionsMultiSelectExport: () -> Void {
    let items = selectionSet.filter(\.isCollection)
    return { exportManager.startExportCollectionsSelection(items: items) }
  }

}

/// One coherent publication for the sidebar or folder pane, including nested
/// folder totals. Only stale leaves issue count requests.
struct CollectionCounts: Equatable {
  var totals: [String: Int] = [:]
  var failed: Set<String> = []
  var revisions: [String: Int] = [:]
  // Tree evidence can settle while count requests are still outstanding.
  // Subscribe only the placements that require it, preserving atomic count batches.
  @Observable final class TreeVersion: Equatable {
    var value: Int?
    nonisolated static func == (lhs: TreeVersion, rhs: TreeVersion) -> Bool { lhs === rhs }
  }
  var treeRevision = TreeVersion()

  @MainActor
  func refreshed(
    _ tree: [PhotoCollectionDescriptor], demand: SidebarQueryDemand,
    library: PhotoLibraryManager, onResult: () -> Void = {}
  ) async -> Self? {
    var requests: [(String, PhotoFetchScope)] = []
    func append(_ nodes: [PhotoCollectionDescriptor]) {
      for node in nodes {
        switch node.kind {
        case .album:
          if let id = node.localIdentifier { requests.append((node.id, .album(collectionId: id))) }
        case .sharedAlbum:
          if let id = node.localIdentifier {
            requests.append((node.id, .sharedAlbum(collectionId: id)))
          }
        case .folder: append(node.children)
        case .favorites: requests.append((node.id, .favorites))
        }
      }
    }
    append(tree)
    demand.update(Set(requests.map(\.1)), library: library)
    func revision(_ scope: PhotoFetchScope) -> Int {
      library.libraryRefresh.sourceRevision(for: PhotoLibraryQuery(scope: scope))
    }
    var next = Self(treeRevision: treeRevision)
    var pending: [(String, PhotoFetchScope)] = []
    for (id, scope) in requests {
      next.revisions[id] = revision(scope)
      next.totals[id] = totals[id]
      if revisions[id] != next.revisions[id] || failed.contains(id) {
        pending.append((id, scope))
      }
    }
    if !pending.isEmpty {
      await withTaskGroup(of: (String, Int?).self) { group in
        var iterator = pending.makeIterator()
        func enqueue() {
          if let request = iterator.next(), !Task.isCancelled {
            group.addTask { (request.0, try? await library.cachedCountAssets(in: request.1)) }
          }
        }
        for _ in 0..<8 { enqueue() }
        for await (id, value) in group {
          onResult()
          if let value { next.totals[id] = value } else { next.failed.insert(id) }
          enqueue()
        }
      }
    }
    guard !Task.isCancelled else { return nil }
    for (id, scope) in requests where next.revisions[id] != revision(scope) {
      next.revisions[id] = revisions[id]
      next.totals[id] = totals[id]
      next.failed.remove(id)
    }
    func rollUp(_ nodes: [PhotoCollectionDescriptor]) {
      for node in nodes where node.kind == .folder {
        rollUp(node.children)
        next.totals[node.id] = node.children.reduce(0) { $0 + (next.totals[$1.id] ?? 0) }
      }
    }
    rollUp(tree)
    return next
  }

  @MainActor func coverage(
    _ descriptor: PhotoCollectionDescriptor, store: CollectionExportRecordStore,
    library: PhotoLibraryManager
  ) -> CoverageGroup {
    .collection(
      descriptor, counts: totals, store: store, library: library,
      revisions: revisions, failed: failed, treeRevision: treeRevision.value)
  }
}

private struct CollectionTreeNode: View {
  let descriptor: PhotoCollectionDescriptor
  let counts: CollectionCounts
  var ancestors: Set<LibrarySelection> = []
  @Binding var expandedFolders: Set<String>
  let selectedItems: Set<LibrarySelection>
  let multiSelectionCount: Int
  let runMultiExport: () -> Void

  @ViewBuilder var body: some View {
    switch descriptor.kind {
    case .album:
      CollectionRow(descriptor: descriptor, counts: counts)
        .tag(LibrarySelection.album(collectionId: descriptor.localIdentifier ?? ""))
    case .sharedAlbum:
      CollectionRow(descriptor: descriptor, counts: counts)
        .tag(LibrarySelection.sharedAlbum(collectionId: descriptor.localIdentifier ?? ""))
    case .folder:
      DisclosureGroup(
        isExpanded: Binding(
          get: { expandedFolders.contains(descriptor.id) },
          set: { expanded in
            if expanded {
              expandedFolders.insert(descriptor.id)
            } else {
              expandedFolders.remove(descriptor.id)
            }
          })
      ) {
        ForEach(descriptor.children) { child in
          CollectionTreeNode(
            descriptor: child, counts: counts,
            ancestors: ancestors.union([.folder(collectionId: descriptor.localIdentifier ?? "")]),
            expandedFolders: $expandedFolders, selectedItems: selectedItems,
            multiSelectionCount: multiSelectionCount, runMultiExport: runMultiExport)
        }
      } label: {
        FolderRow(
          descriptor: descriptor, expanded: expandedFolders.contains(descriptor.id),
          ancestors: ancestors,
          albumCount: PhotoCollectionDescriptor.albumLocalIds(in: descriptor.children).count,
          counts: counts,
          isInMultiSelection: multiSelectionCount >= 2
            && selectedItems.contains(.folder(collectionId: descriptor.localIdentifier ?? "")),
          multiSelectionCount: multiSelectionCount, runMultiExport: runMultiExport
        )
        .tag(LibrarySelection.folder(collectionId: descriptor.localIdentifier ?? ""))
      }
    case .favorites: EmptyView()
    }
  }
}

// MARK: - Rows

private struct CollectionRow: View {
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @Environment(CollectionExportRecordStore.self) private var collectionExportRecordStore

  let descriptor: PhotoCollectionDescriptor
  @Environment(PhotoLibraryManager.self) private var library
  let counts: CollectionCounts

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("collection-row-body:\(descriptor.id)")
    #endif
    SidebarCoverageRow(
      group: counts.coverage(descriptor, store: collectionExportRecordStore, library: library),
      title: descriptor.title.isEmpty ? "Untitled" : descriptor.title,
      icon: CollectionsSidebarView.iconName(for: descriptor.kind)
    )
    .accessibilityIdentifier("collection-row:\(descriptor.id)")
  }
}

private struct FolderRow: View {
  @State private var prompt: ExportCommands.Takeover?
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif
  @Environment(ExportManager.self) private var exportManager
  @Environment(CollectionExportRecordStore.self) private var collectionExportRecordStore

  let descriptor: PhotoCollectionDescriptor
  let expanded: Bool
  let ancestors: Set<LibrarySelection>
  let albumCount: Int
  @Environment(PhotoLibraryManager.self) private var library
  let counts: CollectionCounts
  /// True when this row is part of a ≥2-item selection. The context menu flips to
  /// the multi-selection action so right-click doesn't contradict the toolbar.
  let isInMultiSelection: Bool
  let multiSelectionCount: Int
  /// Closure that runs the current Collections multi-select export. Owned by
  /// `CollectionsSidebarView` so it can reach the live `selectionSet` + tree.
  let runMultiExport: () -> Void

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("folder-row-body:\(descriptor.id)")
    #endif
    SidebarCoverageRow(
      group: counts.coverage(descriptor, store: collectionExportRecordStore, library: library),
      title: descriptor.title.isEmpty ? "Untitled folder" : descriptor.title,
      parent: .folder(collectionId: descriptor.localIdentifier ?? ""), expanded: expanded,
      icon: "folder", ancestors: ancestors, albumCount: albumCount
    )
    .accessibilityIdentifier("collection-row:\(descriptor.id)")
    .contextMenu {
      if isInMultiSelection {
        // Finder-style: right-click on a row in the multi-selection acts on the
        // whole selection. The toolbar already advertises this action; the menu
        // matches so the two surfaces never contradict.
        let label = "Export \(multiSelectionCount) Selections"
        Button(label) {
          prompt = ExportCommands.request(
            exportManager, store: .collection, label: label, perform: runMultiExport)
        }
        .disabled(!ExportCommands.canStart(exportManager, store: .collection))
      } else {
        Button("Export Folder") {
          if let id = descriptor.localIdentifier {
            prompt = ExportCommands.request(
              exportManager, store: .collection, label: "Export Folder",
              scope: "\(descriptor.title) · \(albumCount) albums"
            ) {
              exportManager.startExportFolder(folderId: id)
            }
          }
        }
        .disabled(
          descriptor.localIdentifier == nil || albumCount == 0
            || !ExportCommands.canStart(exportManager, store: .collection))
      }
    }
    .exportTakeover($prompt, manager: exportManager)
  }
}
