import SwiftUI

/// Each visible timeline tile owns its record dependency, independently of the grid layout.
struct TimelineAssetTile: View {
  @Environment(ExportRecordStore.self) private var records
  let asset: AssetDescriptor
  let placement: ExportPlacement
  @Environment(ExportManager.self) private var manager: ExportManager?
  let versionSelection: ExportVersionSelection
  let livePhotosPaired: Bool
  @Binding var selectedAsset: AssetDescriptor?
  let onSelect: () -> Void
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var counter
  #endif

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = counter?.record("asset-tile-body:\(asset.id)")
    #endif
    let status = records.tileHistory(assetId: asset.id).status(
      for: asset, placement: placement, kind: .timeline,
      settings: .init(
        selection: versionSelection,
        livePhotosPaired: livePhotosPaired, convertHEICToJPEG: records.convertHEICToJPEG),
      manager: manager)
    AssetGridTile(
      asset: asset, state: status.state,
      selectedAsset: $selectedAsset, onSelect: onSelect)
  }
}

/// Placement-scoped badges observe only their own asset record.
struct CollectionAssetTile: View {
  @Environment(CollectionExportRecordStore.self) private var records
  let asset: AssetDescriptor
  let placement: ExportPlacement?
  var shared = false
  @Environment(ExportManager.self) private var manager: ExportManager?
  let versionSelection: ExportVersionSelection
  let livePhotosPaired: Bool
  @Binding var selectedAsset: AssetDescriptor?
  let onSelect: () -> Void
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var counter
  #endif

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = counter?.record("asset-tile-body:\(asset.id)")
    #endif
    let history =
      placement.map { records.tileHistory(assetId: asset.id, placement: $0) }
      ?? AssetHistory(ready: records.state == .ready)
    let status = history.status(
      for: asset, placement: placement, kind: placement?.kind ?? (shared ? .sharedAlbum : .album),
      settings: .init(
        selection: versionSelection, livePhotosPaired: livePhotosPaired,
        convertHEICToJPEG: records.convertHEICToJPEG), manager: manager)
    AssetGridTile(
      asset: asset, state: status.state, selectedAsset: $selectedAsset, onSelect: onSelect)
  }
}

private struct AssetGridTile: View {
  let asset: AssetDescriptor
  let state: AssetExportStatus.State
  @Binding var selectedAsset: AssetDescriptor?
  let onSelect: () -> Void

  var body: some View {
    ThumbnailView(asset: asset, isSelected: asset.id == selectedAsset?.id, state: state)
      .frame(width: 120, height: 120)
      .onTapGesture {
        selectedAsset = asset
        onSelect()
      }
  }
}
