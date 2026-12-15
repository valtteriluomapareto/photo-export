import Foundation

/// A year is a set of months. A folder counts the same photo once per album.
/// Missing counts, incomplete streams or a changing library never imply completion.
@MainActor
struct CoverageGroup {
  struct Result {
    var total: Int?
    var exported: Int?
    var unavailable = false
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
  private let timeline: ExportRecordStore?
  private let collections: CollectionExportRecordStore?

  var demand: [ObjectIdentifier] { parts.compactMap { $0.entry.map(ObjectIdentifier.init) } }
  var placements: [ExportPlacement] { parts.compactMap(\.placement) }

  static func timeline(
    year: Int, counts: [Int: Int], total: Int?, store: ExportRecordStore,
    library: PhotoLibraryManager, unavailable: Bool = false
  ) -> Self {
    _ = library.livePhotoDetectionFallbackEnabled
    let parts = counts.sorted { $0.key < $1.key }.map { month, count in
      let placement = ExportPlacement.timeline(year: year, month: month)
      let needsRead = count > 0 && store.hasSidebarHistory
      let entry =
        needsRead && library.isAuthorized
        ? library.coverageInventory.entry(for: .timeline(year: year, month: month)) : nil
      return Part(count: count, placement: placement, entry: entry)
    }
    return Self(
      library: library, revision: library.libraryRevision, parts: parts, total: total,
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
      let needsRead =
        (count ?? 0) > 0 && placement != nil
        && store.sidebarStatus(for: item).value.exportedCount > 0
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

  func result(selection: ExportVersionSelection = .edited, livePhotosPaired: Bool = false) -> Result
  {
    let state = timeline?.state ?? collections?.state
    guard library.isAuthorized, revision == library.libraryRevision, state == .ready,
      let total, parts.allSatisfy({ $0.count != nil }),
      parts.compactMap(\.count).reduce(0, +) == total
    else {
      return Result(
        total: total,
        unavailable: unavailable || state != .loading && state != .ready || !library.isAuthorized)
    }
    let settings = ExportSettingsSnapshot(
      selection: selection, livePhotosPaired: livePhotosPaired,
      convertHEICToJPEG: timeline?.convertHEICToJPEG ?? collections?.convertHEICToJPEG ?? false)
    var exported = 0
    for part in parts {
      guard let entry = part.entry, let placement = part.placement else { continue }
      guard let members = entry.members else {
        return Result(total: total, unavailable: entry.failed)
      }
      guard members.count == part.count else { return Result(total: total, unavailable: true) }
      if let timeline {
        exported +=
          timeline.coverageIndex.exported(entry: entry, placement: placement, settings: settings) {
            timeline.matchesCoverage($0, settings: settings)
          } ?? 0
      } else if let collections {
        exported +=
          collections.coverageIndex.exported(entry: entry, placement: placement, settings: settings)
        {
          collections.matchesCoverage($0, placement: placement, settings: settings)
        } ?? 0
      }
    }
    return Result(total: total, exported: exported)
  }
}
