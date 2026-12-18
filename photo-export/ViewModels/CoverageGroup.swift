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
  }

  private let library: PhotoLibraryManager
  private let revision: Int
  private let parts: [Part]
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
    let revision = library.libraryRevision
    let current = months.values.allSatisfy { $0?.revision == revision }
    let failed = months.values.contains { $0?.failed == true }
    let parts = months.sorted { $0.key < $1.key }.map { month, snapshot in
      // Keep observing the placement even when the displayed total is from an old revision.
      let count = current && !failed ? snapshot?.total : nil
      let placement = ExportPlacement.timeline(year: year, month: month)
      let needsRead = (count ?? 0) > 0 && store.hasSidebarHistory
      let entry =
        needsRead && library.isAuthorized
        ? library.coverageInventory.entry(for: .timeline(year: year, month: month)) : nil
      return Part(count: count, placement: placement, entry: entry)
    }
    let unavailable = current && (failed || parts.compactMap(\.count).reduce(0, +) != total)
    return Self(
      library: library, revision: revision, parts: parts, total: total,
      unavailable: unavailable, timeline: store, collections: nil)
  }

  static func collection(
    _ descriptor: PhotoCollectionDescriptor, counts: [String: Int],
    store: CollectionExportRecordStore, library: PhotoLibraryManager,
    selecting albumIds: Set<String>? = nil, current: Bool = true, failed: Set<String> = []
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
      if current && failed.contains(item.id) { unavailable = true }
      let count = current && !failed.contains(item.id) ? counts[item.id] : nil
      let placement = store.currentGridPlacement(for: selection, collections: [item])
      let needsRead = (count ?? 0) > 0 && placement.map(store.hasSidebarHistory(for:)) == true
      let entry =
        needsRead && library.isAuthorized ? library.coverageInventory.entry(for: scope) : nil
      parts.append(Part(count: count, placement: placement, entry: entry))
    }
    append(descriptor)
    let total = albumIds == nil ? counts[descriptor.id] : parts.compactMap(\.count).reduce(0, +)
    return Self(
      library: library, revision: library.libraryRevision, parts: parts, total: total,
      unavailable: unavailable, timeline: nil, collections: store)
  }

  func load() async {
    await library.coverageInventory.load(parts.compactMap(\.entry), library: library)
  }

  func settings(selection: ExportVersionSelection, livePhotosPaired: Bool) -> ExportSettingsSnapshot
  {
    ExportSettingsSnapshot(
      selection: selection, livePhotosPaired: livePhotosPaired,
      convertHEICToJPEG: timeline?.convertHEICToJPEG ?? collections?.convertHEICToJPEG ?? false)
  }

  func result(selection: ExportVersionSelection = .edited, livePhotosPaired: Bool = false) -> Result
  {
    let state = timeline?.state ?? collections?.state
    guard !unavailable, library.isAuthorized, revision == library.libraryRevision, state == .ready,
      let total, parts.allSatisfy({ $0.count != nil }),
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
