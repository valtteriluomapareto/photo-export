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
    HStack {
      if history == .loading {
        Label(ManualExportAvailability.loadingHistoryText, systemImage: "clock")
          .foregroundStyle(.secondary)
      } else if history != .ready {
        Text("Export history unavailable").font(.subheadline).foregroundStyle(.secondary)
      } else if checking && hasCompleteSnapshot {
        Text("Checking queued items…").font(.subheadline).foregroundStyle(.secondary)
      } else if let counts {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 8) { labels(counts, appending: appending) }
          VStack(alignment: .leading, spacing: 2) { labels(counts, appending: appending) }
        }
        .font(.subheadline)
      } else {
        Text(hasCompleteSnapshot ? "Checking queue…" : "\(assets.count) photos")
          .font(.subheadline).foregroundStyle(.secondary)
      }
      Spacer()
      AutoSyncAwareExportButton(
        button, store: placement?.kind == .timeline ? .timeline : .collection,
        scope: "\(scope) · \(pending) pending", action: action
      )
      .buttonStyle(.bordered)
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
  }

  @ViewBuilder private func labels(_ counts: Counts, appending: Bool) -> some View {
    let all = counts.exported == assets.count && !assets.isEmpty
    let symbol =
      all ? "checkmark.circle.fill" : (counts.exported == 0 ? "circle" : "circle.lefthalf.filled")
    Label("\(counts.exported)/\(assets.count) exported", systemImage: symbol)
      .foregroundColor(all ? .green : (counts.exported == 0 ? .secondary : .orange))
    if counts.queued > 0 { Text("\(counts.queued) queued").foregroundStyle(.secondary) }
    if appending && counts.pending > 0 {
      Text("\(counts.pending) pending").foregroundStyle(.secondary)
    }
  }

  private struct Counts {
    var exported = 0
    var queued = 0
    var pending = 0
  }

  private func summary(appending: Bool) -> Counts {
    #if DEBUG
      counter?.record("summaryScan")
    #endif
    guard let placement else { return Counts(pending: assets.count) }
    let settings = ExportSettingsSnapshot(
      selection: versionSelection, livePhotosPaired: livePhotosPaired,
      convertHEICToJPEG: manager.convertHEICToJPEG)
    let id = manager.recordStoreRouter.destinationId(for: placement)
    let root = manager.exportDestination.selectedFolderURL
    if appending { manager.reservations.observe(placement) }
    var counts = Counts()
    for asset in assets {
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
