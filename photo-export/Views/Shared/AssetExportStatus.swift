import Foundation

/// A keyed read of the history for a single visible asset.
struct AssetHistory {
  var variants: [ExportVariant: ExportVariantRecord] = [:]
  var destination: String?
  var ready: Bool
  var recordedYear: Int?
  var recordedMonth: Int?
  var savedMonth: String? {
    guard let year = recordedYear, let month = recordedMonth, (1...12).contains(month) else {
      return nil
    }
    return "\(MonthFormatting.name(for: month)) \(year)"
  }

  @MainActor
  func status(
    for asset: AssetDescriptor, placement: ExportPlacement?, kind: ExportPlacement.Kind,
    settings: ExportSettingsSnapshot, manager: ExportManager?
  ) -> AssetExportStatus {
    var activity = AssetQueueActivity.Value()
    if let manager, let placement, ready {
      activity = manager.queueCoordinator.assetActivity.value(
        for: .init(
          destination: destination,
          root: manager.exportDestination.selectedFolderURL, placement: placement.id,
          asset: asset.id,
          profile: ExportAssetProfile(asset)))
    }
    return AssetExportStatus(
      asset: asset, kind: kind, variants: variants, settings: settings, activity: activity,
      ready: ready)
  }
}

/// The grid symbol and the inspector use the same requirements as the writer.
struct AssetExportStatus {
  enum State {
    case unavailable, missing, partial, failed, queued, active, complete

    var label: String {
      switch self {
      case .unavailable: return "export status unavailable"
      case .missing: return "not yet exported"
      case .partial: return "partially exported"
      case .failed: return "export failed"
      case .queued: return "queued"
      case .active: return "exporting"
      case .complete: return "exported"
      }
    }

    var symbol: String {
      switch self {
      case .unavailable: return "questionmark.circle.fill"
      case .missing: return "circle.fill"
      case .partial: return "circle.lefthalf.filled"
      case .failed: return "exclamationmark.triangle.fill"
      case .queued: return "clock.fill"
      case .active: return "arrow.up.circle.fill"
      case .complete: return "checkmark.circle.fill"
      }
    }
  }

  let state: State
  let required: Set<ExportVariant>
  let outstanding: Set<ExportVariant>
  let activity: AssetQueueActivity.Value

  init(
    asset: AssetDescriptor, kind: ExportPlacement.Kind,
    variants: [ExportVariant: ExportVariantRecord],
    settings: ExportSettingsSnapshot, activity: AssetQueueActivity.Value = .init(),
    ready: Bool = true
  ) {
    required = requiredVariants(
      for: asset, selection: settings.selection, policy: kind.variantPolicy,
      convertHEICToJPEG: settings.convertHEICToJPEG, livePhotosPaired: settings.livePhotosPaired)
    let variants = variants.current(hasAdjustments: asset.hasAdjustments, required: required)
    let complete = ExportCompletionPolicy.isComplete(
      variants: variants, asset: asset,
      selection: settings.selection, policy: kind.variantPolicy,
      convertHEICToJPEG: settings.convertHEICToJPEG, livePhotosPaired: settings.livePhotosPaired)
    let missing: Set<ExportVariant> =
      complete
      ? []
      : ExportCompletionPolicy.missingVariants(
        required: required, variants: variants, hasAdjustments: asset.hasAdjustments)
    self.activity = activity
    outstanding = missing.subtracting(activity.active).subtracting(activity.queued)
    if !ready {
      state = .unavailable
    } else if !activity.active.isDisjoint(with: required) {
      state = .active
    } else if !activity.queued.isDisjoint(with: missing) {
      state = .queued
    } else if complete {
      state = .complete
    } else if missing.contains(where: { variants[$0]?.status == .failed }) {
      state = .failed
    } else if required.contains(where: { variants[$0]?.status == .done }) {
      state = .partial
    } else {
      state = .missing
    }
  }

  func headline(_ title: String, savedMonth: String? = nil) -> String {
    switch state {
    case .unavailable: return "Export status unavailable for \(title)"
    case .complete: return "Exported to \(savedMonth ?? title)"
    case .missing: return "Not exported to \(title)"
    case .partial: return "Partially exported to \(savedMonth ?? title)"
    case .queued: return "Queued for \(title)"
    case .active: return "Exporting to \(title)"
    case .failed: return "Export to \(title) failed"
    }
  }
}
