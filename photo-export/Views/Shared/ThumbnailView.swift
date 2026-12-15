import AppKit
import Photos
import SwiftUI

/// Grid thumbnail tile. Cells own their load via `.task(id:)` so SwiftUI
/// cancels the in-flight PhotoKit request when the cell scrolls off-screen
/// or is reused.
struct ThumbnailView: View {
  let asset: AssetDescriptor
  let isSelected: Bool
  let state: AssetExportStatus.State

  @Environment(PhotoLibraryManager.self) private var photoLibraryManager

  @Environment(\.gridThumbnailAssets) private var thumbnailAssets

  @State private var image: CGImage?
  @State private var failed: Bool = false
  @State private var retryToken: Int = 0

  /// Quantized display-pixel target. Single bucket so the cache key stays
  /// stable across grid reuse.
  private static let targetSize = ThumbnailRequestSpec.gridSize

  /// Lingering window before firing the HQ decode. Cells that scroll past
  /// in less than this never issue an HQ request, bounding the worst-case
  /// fanout on flick-scrolls.
  private static let hqLingerDelay: Duration = .milliseconds(150)

  private struct LoadIdentity: Hashable {
    let assetId: String
    let contentRevision: Int
    let retryToken: Int
  }

  private var loadIdentity: LoadIdentity {
    LoadIdentity(
      assetId: asset.id,
      contentRevision: photoLibraryManager.thumbnailContentRevision(for: asset.id),
      retryToken: retryToken)
  }

  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var bodyCounter
  #endif

  var body: some View {
    #if DEBUG
      // swiftlint:disable:next redundant_discardable_let
      let _ = bodyCounter?.record("thumbnail-body:\(asset.id)")
    #endif
    let identity = loadIdentity
    ZStack {
      if let image {
        Image(decorative: image, scale: 1)
          .resizable()
          .scaledToFill()
          .frame(width: 100, height: 100)
          .clipped()
      } else if failed {
        Rectangle()
          .fill(Color.gray.opacity(0.2))
          .frame(width: 100, height: 100)
          .overlay(
            VStack(spacing: 4) {
              Image(systemName: "exclamationmark.triangle")
                .foregroundColor(.secondary)
                .accessibilityHidden(true)
              Button("Retry") { retryToken &+= 1 }
                .font(.caption2)
                .buttonStyle(.borderless)
              // Keep the Retry button independently focusable for VoiceOver — it must
              // not get rolled into the tile's composed accessibility label/element.
            }
          )
      } else {
        Rectangle()
          .fill(Color.gray.opacity(0.3))
          .frame(width: 100, height: 100)
          .accessibilityLabel("Loading thumbnail")
      }

      // Decorations: export badge, selection ring, and a media-kind badge for videos.
      // These are visual-only — the tile's combined accessibility element (below) describes
      // all of these states in a single VoiceOver readout.
      VStack {
        HStack {
          Image(systemName: state.symbol)
            .symbolRenderingMode(.palette)
            .foregroundStyle(badgeColor, Color.black.opacity(0.7))
            .font(.system(size: state == .missing ? 9 : 15, weight: .semibold))
            .background(Circle().fill(.black.opacity(0.6)))
            .overlay(Circle().stroke(.white.opacity(0.9), lineWidth: 1))
            .accessibilityHidden(true)
          Spacer()
        }
        Spacer()
      }
      .padding(7)
      .frame(width: 100, height: 100)
      .allowsHitTesting(false)

      if isSelected {
        RoundedRectangle(cornerRadius: 4)
          .stroke(Color.blue, lineWidth: 3)
          .frame(width: 100, height: 100)
          .accessibilityHidden(true)
      }

      if asset.mediaType == .video {
        VStack {
          Spacer()
          HStack {
            Image(systemName: "video.fill")
              .foregroundColor(.white)
              .padding(4)
              .background(Color.black.opacity(0.6))
              .cornerRadius(4)
              .accessibilityHidden(true)
            Spacer()
          }
          .padding(4)
        }
      }
    }
    .cornerRadius(4)
    .accessibilityElement(children: .contain)
    .help(state.label)
    .accessibilityLabel(accessibilityLabel)
    .accessibilityHint("Open details")
    .accessibilityAddTraits(accessibilityTraits)
    .task(id: identity) {
      await loadThumbnail(for: identity)
    }
  }

  private func ownsLoad(_ identity: LoadIdentity) -> Bool {
    !Task.isCancelled && identity == loadIdentity
  }

  private func loadThumbnail(for identity: LoadIdentity) async {
    guard ownsLoad(identity) else { return }
    failed = false
    var receivedCurrentImage = false
    // Retain the displayed image while replacing it after a same-ID edit.
    // Cached probes first so a re-mount on warm scroll skips PhotoKit.
    if let hq = photoLibraryManager.cachedDecodedThumbnail(
      for: asset.id, quantizedSize: Self.targetSize, deliveryMode: .highQuality)
    {
      image = hq
      return
    }
    if let cachedFast = photoLibraryManager.cachedDecodedThumbnail(
      for: asset.id, quantizedSize: Self.targetSize, deliveryMode: .fast)
    {
      image = cachedFast
      receivedCurrentImage = true
    } else {
      let fast = await decodedThumbnail(for: identity, deliveryMode: .fast)
      guard ownsLoad(identity) else { return }
      if let fast {
        image = fast
        receivedCurrentImage = true
      }
    }
    // Linger so cells that flick past in <150 ms never spend an HQ decode.
    try? await Task.sleep(for: Self.hqLingerDelay)
    guard ownsLoad(identity) else { return }
    let hq = await decodedThumbnail(for: identity, deliveryMode: .highQuality)
    guard ownsLoad(identity) else { return }
    if let hq {
      image = hq
    } else if !receivedCurrentImage {
      // Both fast and HQ legs returned nil; only surface the Retry tile now,
      // so a transient fast-format miss doesn't flash it before HQ rescues.
      image = nil
      failed = true
    }
  }

  private func decodedThumbnail(
    for identity: LoadIdentity, deliveryMode: ThumbnailDeliveryMode
  ) async -> CGImage? {
    if let thumbnailAssets {
      guard
        let asset = await thumbnailAssets.handle(
          for: identity.assetId, revision: identity.contentRevision,
          isCurrent: { ownsLoad(identity) }), ownsLoad(identity)
      else { return nil }
      return await photoLibraryManager.decodedThumbnail(
        for: asset, quantizedSize: Self.targetSize, deliveryMode: deliveryMode)
    }
    return await photoLibraryManager.decodedThumbnail(
      for: identity.assetId, quantizedSize: Self.targetSize, deliveryMode: deliveryMode)
  }

  // MARK: - Accessibility

  /// Composed VoiceOver label that describes the asset and its current backup/selection
  /// state in a single, natural sentence. The decorative ZStack children are hidden so
  /// SwiftUI doesn't read them separately.
  private var badgeColor: Color {
    switch state {
    case .missing: return .accentColor
    case .failed: return .orange
    case .partial: return .yellow
    case .complete: return .green
    case .active, .queued, .unavailable: return .white
    }
  }

  private var accessibilityLabel: String {
    var parts: [String] = []
    parts.append(asset.mediaType == .video ? "Video" : "Photo")
    if let date = asset.creationDate {
      parts.append("from \(Self.dateFormatter.string(from: date))")
    }
    if asset.mediaType == .video, asset.duration > 0 {
      let seconds = Int(asset.duration.rounded())
      parts.append("duration \(seconds) seconds")
    }
    parts.append(state.label)
    if failed { parts.append("thumbnail failed to load") }
    return parts.joined(separator: ", ")
  }

  private var accessibilityTraits: AccessibilityTraits {
    var traits: AccessibilityTraits = .isButton
    if isSelected { traits.formUnion(.isSelected) }
    return traits
  }

  private static let dateFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .long
    formatter.timeStyle = .none
    return formatter
  }()
}
