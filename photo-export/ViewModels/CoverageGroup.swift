import Foundation

/// A year is a set of months. A folder counts the same photo once per album.
/// Missing counts, incomplete streams or a changing library never imply completion.
@MainActor
struct CoverageGroup {
  struct Result {
    var total: Int?
    var exported: Int?
    var unavailable = false
    var hasFailure = false
    var complete: Bool { (total ?? 0) > 0 && exported == total }
  }

  private struct Part {
    let count: Int?
    let placement: ExportPlacement?
    let entry: CoverageInventory.Entry?
    var query: PhotoLibraryQuery?
    var revision: Int?
  }

  private let library: PhotoLibraryManager
  private let parts: [Part]
  private var treeRevision: Int?
  private let total: Int?
  private let unavailable: Bool
  let timeline: ExportRecordStore?
  private let collections: CollectionExportRecordStore?

  var demand: [ObjectIdentifier] { parts.compactMap { $0.entry.map(ObjectIdentifier.init) } }
  var placements: [ExportPlacement] { parts.compactMap(\.placement) }

  static func timeline(
    year: Int, months: [Int: TimelineSidebarCounts.MonthCounts?], total: Int?,
    store: ExportRecordStore, library: PhotoLibraryManager
  ) -> Self {
    _ = library.livePhotoDetectionFallbackEnabled
    var failed = false
    let parts = months.sorted { $0.key < $1.key }.map { month, snapshot in
      // Keep observing the placement even when the displayed total is from an old revision.
      let query = PhotoLibraryQuery(scope: .timeline(year: year, month: month))
      let revision = library.libraryRefresh.sourceRevision(for: query)
      let current = snapshot?.revision == revision
      if current && snapshot?.failed == true { failed = true }
      let count = current && snapshot?.failed == false ? snapshot?.total : nil
      let placement = ExportPlacement.timeline(year: year, month: month)
      let needsRead = (count ?? 0) > 0 && store.hasSidebarHistory
      let entry =
        needsRead && library.isAuthorized
        ? library.coverageInventory.entry(for: .timeline(year: year, month: month)) : nil
      return Part(
        count: count, placement: placement, entry: entry, query: query, revision: revision)
    }
    let unavailable =
      failed
      || (parts.allSatisfy { $0.count != nil }
        && parts.compactMap(\.count).reduce(0, +) != total)
    return Self(
      library: library, parts: parts, total: total,
      unavailable: unavailable, timeline: store, collections: nil)
  }

  static func collection(
    _ descriptor: PhotoCollectionDescriptor, counts: [String: Int],
    store: CollectionExportRecordStore, library: PhotoLibraryManager,
    selecting albumIds: Set<String>? = nil, revisions: [String: Int]? = nil,
    failed: Set<String> = [], treeRevision: Int? = nil
  ) -> Self {
    _ = library.livePhotoDetectionFallbackEnabled
    var unavailable = false
    var parts: [Part] = []
    func append(_ item: PhotoCollectionDescriptor) {
      let selection: LibrarySelection
      let scope: PhotoFetchScope
      switch item.kind {
      case .folder:
        for child in item.children { append(child) }
        return
      case .favorites:
        selection = .favorites
        scope = .favorites
      case .album, .sharedAlbum:
        guard let id = item.localIdentifier else {
          parts.append(Part(count: nil, placement: nil, entry: nil))
          return
        }
        if let albumIds, !albumIds.contains(id) { return }
        selection = item.kind == .album ? .album(collectionId: id) : .sharedAlbum(collectionId: id)
        scope = item.kind == .album ? .album(collectionId: id) : .sharedAlbum(collectionId: id)
      }
      let query = PhotoLibraryQuery(scope: scope)
      let revision = library.libraryRefresh.sourceRevision(for: query)
      let current = revisions == nil || revisions?[item.id] == revision
      if current && failed.contains(item.id) { unavailable = true }
      let count = current && !failed.contains(item.id) ? counts[item.id] : nil
      let placement = store.currentGridPlacement(for: selection, collections: [item])
      let needsRead = (count ?? 0) > 0 && placement.map(store.hasSidebarHistory(for:)) == true
      let entry =
        needsRead && library.isAuthorized ? library.coverageInventory.entry(for: scope) : nil
      parts.append(
        Part(count: count, placement: placement, entry: entry, query: query, revision: revision))
    }
    append(descriptor)
    let total = albumIds == nil ? counts[descriptor.id] : parts.compactMap(\.count).reduce(0, +)
    return Self(
      library: library, parts: parts,
      treeRevision: descriptor.kind == .favorites ? nil : treeRevision,
      total: total, unavailable: unavailable, timeline: nil, collections: store)
  }

  func subscribe(_ demand: CoverageInventory.Demand) {
    demand.update(parts.compactMap(\.entry), library: library)
  }

  #if DEBUG
    func load() async {
      await library.coverageInventory.load(parts.compactMap(\.entry), library: library)
    }

  #endif

  func settings(selection: ExportVersionSelection, livePhotosPaired: Bool) -> ExportSettingsSnapshot
  {
    ExportSettingsSnapshot(
      selection: selection, livePhotosPaired: livePhotosPaired,
      convertHEICToJPEG: timeline?.convertHEICToJPEG ?? collections?.convertHEICToJPEG ?? false)
  }

  func result(selection: ExportVersionSelection = .edited, livePhotosPaired: Bool = false) -> Result
  {
    let state = timeline?.state ?? collections?.state
    guard !unavailable, library.isAuthorized, state == .ready,
      treeRevision == nil || treeRevision == library.libraryRefresh.treeSource,
      let total,
      parts.allSatisfy({ part in
        guard let query = part.query, part.count != nil else { return false }
        return part.revision == library.libraryRefresh.sourceRevision(for: query)
      }),
      parts.compactMap(\.count).reduce(0, +) == total
    else {
      return Result(
        total: total,
        unavailable: unavailable || state != .loading && state != .ready || !library.isAuthorized)
    }
    let settings = settings(selection: selection, livePhotosPaired: livePhotosPaired)
    var exported = 0
    var hasFailure = false
    for part in parts {
      guard let entry = part.entry, let placement = part.placement else { continue }
      guard let members = entry.members else {
        return Result(total: total, unavailable: entry.failed)
      }
      guard members.count == part.count else { return Result(total: total, unavailable: true) }
      let index = timeline?.coverageIndex ?? collections?.coverageIndex
      let summary = index?.coverage(entry: entry, placement: placement, settings: settings) {
        asset in
        if let timeline { return timeline.coverageStatus(asset, settings: settings) }
        return collections?.coverageStatus(asset, placement: placement, settings: settings)
          ?? .missing
      }
      exported += summary?.exported ?? 0
      hasFailure = hasFailure || summary?.hasFailure == true
    }
    return Result(total: total, exported: exported, hasFailure: hasFailure)
  }
}
