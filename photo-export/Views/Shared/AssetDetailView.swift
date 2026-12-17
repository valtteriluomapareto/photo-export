import AppKit
import Photos
import SwiftUI

struct AssetDetailScope {
  let kind: ExportPlacement.Kind
  let title: String
}

struct AssetDetailView: View {
  @Environment(PhotoLibraryManager.self) private var photoLibraryManager
  @Environment(\.displayScale) private var displayScale

  let asset: AssetDescriptor?
  let placement: ExportPlacement?
  let scope: AssetDetailScope?
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif

  init(asset: AssetDescriptor?, placement: ExportPlacement?, scope: AssetDetailScope? = nil) {
    self.scope = scope
    self.asset = asset
    self.placement = placement
  }

  @State private var imageLoader = AssetDetailImageLoader()
  @State private var details: AssetDetails?
  @State private var detailsAssetId: String?

  private struct MetadataIdentity: Hashable {
    let assetId: String?
    let libraryRevision: Int
  }

  private struct LoadIdentity: Hashable {
    let assetId: String?
    let contentRevision: Int
    let pixelWidth: Int
    let pixelHeight: Int
  }

  private func loadIdentity(pixelSize: CGSize) -> LoadIdentity {
    LoadIdentity(
      assetId: asset?.id,
      contentRevision: asset.map { photoLibraryManager.thumbnailContentRevision(for: $0.id) } ?? 0,
      pixelWidth: Int(pixelSize.width), pixelHeight: Int(pixelSize.height))
  }

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("asset-detail-body")
    #endif
    GeometryReader { geometry in
      let pixelSize = Self.previewPixelSize(points: geometry.size, scale: displayScale)
      let identity = loadIdentity(pixelSize: pixelSize)
      VStack(spacing: 25) {
        if let asset {
          let preview = imageLoader.state(for: asset.id)
          ZStack {
            if let fullImage = preview.image {
              Image(nsImage: fullImage)
                .resizable()
                .scaledToFit()
            } else if preview.isLoading {
              Rectangle()
                .fill(Color.gray.opacity(0.15))
                .overlay(ProgressView().accessibilityLabel("Loading preview"))
            } else if let errorMessage = preview.errorMessage {
              Rectangle()
                .fill(Color.gray.opacity(0.15))
                .overlay(Text(errorMessage).foregroundColor(.red))
            }
          }
          .frame(maxWidth: .infinity)

          metadataView(for: asset, compact: geometry.size.width < 380)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 26)
            .layoutPriority(1)
        } else {
          VStack(spacing: 8) {
            Spacer()
            Image(systemName: "photo")
              .font(.system(size: 36))
              .foregroundColor(.secondary)
            Text("No image selected")
              .foregroundColor(.secondary)
            Spacer()
          }
          .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
      }
      .padding(.vertical, 18)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
      .task(id: identity) {
        await imageLoader.load(
          for: identity.assetId, using: photoLibraryManager, pixelSize: pixelSize
        ) {
          guard let id = identity.assetId else { return true }
          return photoLibraryManager.thumbnailContentRevision(for: id) == identity.contentRevision
        }
      }
    }
    .task(
      id: MetadataIdentity(assetId: asset?.id, libraryRevision: photoLibraryManager.libraryRevision)
    ) {
      guard !Task.isCancelled else { return }
      details = asset.flatMap { photoLibraryManager.assetDetails(for: $0.id) }
      detailsAssetId = asset?.id
    }
    .onDisappear { imageLoader.clear() }
  }

  private func metadataView(for asset: AssetDescriptor, compact: Bool) -> some View {
    let details = detailsAssetId == asset.id ? details : nil
    return VStack(alignment: .leading, spacing: 5) {
      if let name = details?.originalFilename {
        Text(name)
          .font(.system(size: 15, weight: .semibold))
          .lineLimit(2).truncationMode(.middle).help(name)
      }
      Text(metadata(asset, details: details)).font(.system(size: 12)).foregroundStyle(.secondary)
      Divider().padding(.vertical, 13)
      AssetDetailStatusView(asset: asset, placement: placement, scope: scope, compact: compact)
    }
    .font(.callout)
  }

  private func metadata(_ asset: AssetDescriptor, details: AssetDetails?) -> String {
    var parts: [String] = []
    if let date = asset.creationDate { parts.append(dateFormatter.string(from: date)) }
    parts.append(mediaTypeString(from: asset.mediaType))
    parts.append("\(asset.pixelWidth)\u{00a0}×\u{00a0}\(asset.pixelHeight)")
    if let bytes = details?.fileSize { parts.append(formattedFileSize(bytes)) }
    if asset.mediaType == .video { parts.append(String(format: "%.0fs", asset.duration)) }
    if asset.hasAdjustments { parts.append("Edited in Photos") }
    return parts.joined(separator: " · ")
  }

  private func mediaTypeString(from type: PHAssetMediaType) -> String {
    switch type {
    case .image: return "Photo"
    case .video: return "Video"
    case .audio: return "Audio"
    case .unknown: return "Unknown"
    @unknown default: return "Unknown"
    }
  }

  private func formattedFileSize(_ bytes: Int64) -> String {
    Self.byteCountFormatter.string(fromByteCount: bytes)
  }

  private static let byteCountFormatter: ByteCountFormatter = {
    let f = ByteCountFormatter()
    f.allowedUnits = [.useKB, .useMB, .useGB]
    f.countStyle = .file
    return f
  }()

  private static let dateFormatterMedium: DateFormatter = {
    let f = DateFormatter()
    f.dateStyle = .medium
    return f
  }()

  private var dateFormatter: DateFormatter { Self.dateFormatterMedium }

  static func previewPixelSize(points: CGSize, scale: CGFloat) -> CGSize {
    let width = max(1, points.width * scale)
    let height = max(1, points.height * scale)
    let factor = min(1, 2560 / max(width, height))
    return CGSize(width: max(1, floor(width * factor)), height: max(1, floor(height * factor)))
  }
}

/// History publications invalidate only the status rows, leaving metadata and preview loading alone.
private struct AssetDetailStatusView: View {
  @Environment(ExportRecordStore.self) private var timeline
  @Environment(CollectionExportRecordStore.self) private var collections
  @Environment(ExportManager.self) private var manager: ExportManager?
  @Environment(\.revealDestination) private var revealDestination
  let asset: AssetDescriptor
  let placement: ExportPlacement?
  let scope: AssetDetailScope?
  let compact: Bool

  var body: some View {
    if let kind = placement?.kind ?? scope?.kind {
      let history = history(for: kind)
      let settings = ExportSettingsSnapshot(
        selection: manager?.versionSelection ?? .edited,
        livePhotosPaired: manager?.livePhotosPairedExport ?? false,
        convertHEICToJPEG: kind == .timeline
          ? timeline.convertHEICToJPEG : collections.convertHEICToJPEG)
      let status = history.status(
        for: asset, placement: placement, kind: kind, settings: settings, manager: manager)
      let title = scope?.title ?? placement?.displayName ?? "this location"
      let rows = AssetDetailStatusRow.rows(
        asset: asset, kind: kind, variants: history.variants, settings: settings, status: status)
      let headline = status.headline(title, savedMonth: history.savedMonth)
      let layout =
        compact
        ? AnyLayout(VStackLayout(alignment: .leading, spacing: 6))
        : AnyLayout(HStackLayout(spacing: 8))
      layout {
        Label {
          Text(headline)
        } icon: {
          Image(systemName: status.state.symbol).foregroundStyle(status.state.tint)
        }
        .lineLimit(2)
        .help(headline)
        if !compact { Spacer(minLength: 0) }
        if let manager, let placement, history.ready,
          history.variants.values.contains(where: { $0.status == .done }),
          let revealDestination, revealDestination == history.destination
        {
          RecordedFileButton(manager: manager, assetId: asset.id, placement: placement)
            .id([asset.id, placement.id, placement.relativePath, revealDestination])
            .buttonStyle(.link)
            .fixedSize()
        }
      }
      .font(.body.weight(.medium))
      ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
        Text(row.text).foregroundColor(row.color).lineLimit(3).help(row.text)
      }
      if let manager, let placement, let destination = history.destination,
        destination == revealDestination, history.ready
      {
        let retryPlacement: ExportPlacement = {
          if kind == .timeline, let year = history.recordedYear, let month = history.recordedMonth {
            return .timeline(year: year, month: month)
          }
          return placement
        }()
        let attempts = history.variants.compactMap { variant, record -> FailedAttempt? in
          guard record.status == .failed, record.reason != .editedUnavailableOriginalBackedUp,
            record.reason != .pairedVideoUnavailable
          else { return nil }
          // The current output policy omits disabled versions from outstanding
          // work. Keep those failures visible so Retry can explain the setting.
          guard
            status.outstanding.contains(variant)
              || RetryTarget.unavailableReason(for: variant, at: retryPlacement, settings: settings)
                != nil
          else { return nil }
          return FailedAttempt(
            assetID: asset.id, placement: retryPlacement, variant: variant, record: record)
        }
        RetryFilesButton(
          manager: manager, destination: destination, attempts: attempts, inspector: true
        )
        .buttonStyle(.link)
      }
      if kind == .sharedAlbum {
        Text("Shared Albums provide one reduced-quality copy.").foregroundStyle(.secondary)
      }
    }
  }

  private func history(for kind: ExportPlacement.Kind) -> AssetHistory {
    if kind == .timeline { return timeline.tileHistory(assetId: asset.id) }
    guard let placement else { return AssetHistory(ready: collections.state == .ready) }
    return collections.tileHistory(assetId: asset.id, placement: placement)
  }
}
