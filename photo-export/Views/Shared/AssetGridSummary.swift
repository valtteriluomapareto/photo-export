import SwiftUI

/// The grid owns selection. Only its header observes aggregate history and queue changes.
struct AssetGridSummary: View, Equatable {
  @Environment(ExportManager.self) private var manager
  let assets: [AssetDescriptor]
  let hasCompleteSnapshot: Bool
  let versionSelection: ExportVersionSelection
  let livePhotosPaired: Bool
  let placement: ExportPlacement?
  let availability: ManualExportAvailability
  let scope: String
  let title: String
  let help: String
  let action: () -> Void
  #if DEBUG
    @Environment(\.bodyInvalidationCounter) private var counter
  #endif

  var body: some View {
    let automatic = manager.manualExportShouldConfirmSupersede
    let appending =
      !automatic && (manager.isRunning || manager.isPaused || manager.isPreparingExport)
    let checking = !hasCompleteSnapshot || (!automatic && manager.isPreparingExport)
    let history =
      placement?.kind == .timeline
      ? manager.exportRecordStore.state : manager.collectionExportRecordStore.state
    let counts = hasCompleteSnapshot && history == .ready ? summary(appending: appending) : nil
    let pending = counts?.pending ?? 0
    let reason: String? = {
      if !availability.canStart { return help }
      if !hasCompleteSnapshot || history != .ready { return "Checking photos and export history…" }
      guard pending == 0 else { return nil }
      if assets.isEmpty { return "No photos to export." }
      return counts?.queued == 0
        ? "All items are already exported." : "All remaining items are queued."
    }()
    let button = appending ? "Add to Queue" : title
    let covered = !checking && !assets.isEmpty && counts?.pending == 0 && availability.canStart
    HStack(spacing: 12) {
      VStack(alignment: .leading, spacing: 5) {
        Text(scope).font(.system(size: 20, weight: .semibold)).lineLimit(1).help(scope)
        if history == .loading {
          Label(ManualExportAvailability.loadingHistoryText, systemImage: "clock")
            .foregroundStyle(.secondary)
        } else if history != .ready {
          Text("Export history unavailable").font(.subheadline).foregroundStyle(.secondary)
        } else if checking && hasCompleteSnapshot {
          Text("Checking queued items…").font(.subheadline).foregroundStyle(.secondary)
        } else if let counts {
          labels(counts)
        } else {
          Text("\(assets.count, format: .number) items").foregroundStyle(.secondary)
        }
      }
      Spacer(minLength: 0)
      AutoSyncAwareExportButton(
        button, store: placement?.kind == .timeline ? .timeline : .collection,
        scope: "\(scope) · \(pending) pending", action: action
      )
      .buttonStyle(.borderedProminent)
      .controlSize(.large)
      .buttonBorderShape(.roundedRectangle(radius: 8))
      .fixedSize()
      // Keep the command and any takeover sheet mounted as the last item settles.
      .opacity(covered ? 0 : 1)
      .accessibilityHidden(covered)
      .allowsHitTesting(!covered)
      .accessibilityIdentifier(
        placement?.kind == .timeline ? "month-export-primary" : "collection-export-primary"
      )
      .disabled(reason != nil)
      .help(
        reason
          ?? (checking
            ? "Add this selection after checking for overlapping items."
            : appending ? "Add \(pending) pending items to the end of the queue." : help)
      )
      .accessibilityHint(reason ?? help)
    }
    .frame(minHeight: 86)
    .padding(.horizontal, 6)
  }

  private func labels(_ counts: Counts) -> some View {
    let total = assets.count
    let singular = total == 1
    let noun =
      counts.videos == 0
      ? (singular ? "photo" : "photos")
      : counts.videos == total ? (singular ? "video" : "videos") : "items"
    return HStack(spacing: 6) {
      if counts.pending > 0 {
        Circle().fill(Color.blue).frame(width: 8, height: 8).accessibilityHidden(true)
      } else if total > 0 && counts.queued == 0 {
        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityHidden(true)
      }
      Text("\(counts.exported, format: .number) of \(total, format: .number) \(noun) exported")
      if counts.queued > 0 {
        Text("·").accessibilityHidden(true)
        Text("\(counts.queued) queued")
      }
    }
    .font(.system(size: 13))
    .foregroundStyle(.secondary)
    .monospacedDigit()
  }

  private struct Counts {
    var videos = 0
    var exported = 0
    var queued = 0
    var pending = 0
  }

  private func summary(appending: Bool) -> Counts {
    #if DEBUG
      counter?.record("summaryScan")
    #endif
    guard let placement else {
      return Counts(videos: assets.count { $0.mediaType == .video }, pending: assets.count)
    }
    let settings = ExportSettingsSnapshot(
      selection: versionSelection, livePhotosPaired: livePhotosPaired,
      convertHEICToJPEG: manager.convertHEICToJPEG)
    let id = manager.recordStoreRouter.destinationId(for: placement)
    let root = manager.exportDestination.selectedFolderURL
    if appending { manager.reservations.observe(placement) }
    var counts = Counts()
    for asset in assets {
      if asset.mediaType == .video { counts.videos += 1 }
      let exported =
        placement.kind == .timeline
        ? manager.exportRecordStore.isExported(asset: asset, settings: settings)
        : manager.collectionExportRecordStore.isExported(
          asset: asset, placement: placement, settings: settings)
      let outputs =
        appending
        ? manager.reservations.reserved(
          .init(
            destination: id, root: root, placement: placement.id, asset: asset.id,
            profile: ExportAssetProfile(asset))) : []
      if !outputs.isEmpty {
        let variants = manager.recordStoreRouter.variants(
          forAssetId: asset.id, placement: placement)
        let required = settings.outputs(for: asset, at: placement)
        let missing = ExportCompletionPolicy.missingVariants(required: required, variants: variants)
        if !required.isDisjoint(with: outputs) && missing.isSubset(of: outputs) {
          counts.queued += 1
          continue
        }
      }
      if exported { counts.exported += 1 } else { counts.pending += 1 }
    }
    return counts
  }

  nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.assets == rhs.assets && lhs.hasCompleteSnapshot == rhs.hasCompleteSnapshot
      && lhs.versionSelection == rhs.versionSelection
      && lhs.livePhotosPaired == rhs.livePhotosPaired
      && lhs.placement == rhs.placement && lhs.availability == rhs.availability
      && lhs.scope == rhs.scope && lhs.title == rhs.title && lhs.help == rhs.help
  }
}
