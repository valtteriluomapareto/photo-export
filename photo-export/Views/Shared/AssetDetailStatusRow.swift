import Foundation
import SwiftUI

/// Formats already-read variant history; the status view retains its keyed store dependency.
struct AssetDetailStatusRow: Equatable {
  let text: String
  let color: Color

  static func rows(
    asset: AssetDescriptor, kind: ExportPlacement.Kind,
    variants: [ExportVariant: ExportVariantRecord],
    settings: ExportSettingsSnapshot = .init(selection: .edited),
    status supplied: AssetExportStatus? = nil
  ) -> [Self] {
    let status =
      supplied
      ?? AssetExportStatus(asset: asset, kind: kind, variants: variants, settings: settings)
    guard status.state != .unavailable else { return [] }
    let variants = variants.current(
      hasAdjustments: asset.hasAdjustments, required: status.required)
    // The headline already describes a missing plain original.
    if status.state == .missing, kind != .sharedAlbum, variants.isEmpty,
      status.required == [.original]
    {
      return []
    }
    let fallback =
      kind != .sharedAlbum
      && ExportCompletionPolicy.satisfiesEditedFallback(
        variants: variants, asset: asset, selection: settings.selection)
    let edited = editedLabel(
      asset, settings: settings, record: variants[.edited], activity: status.activity)
    var labels: [(ExportVariant, String)] = [
      (.original, kind == .sharedAlbum ? "Shared copy" : "Original")
    ]
    if kind != .sharedAlbum {
      labels += [
        (.originalPairedVideo, "Live Photo video"),
        (.edited, edited),
        (.editedPairedVideo, "Edited Live Photo video"),
      ]
    }
    return labels.compactMap { variant, label in
      let record = variants[variant]
      if record?.status == .done, let record {
        return make(record, label: label)
      }
      guard status.required.contains(variant) else { return nil }
      if status.activity.writing == variant {
        return Self(text: "\(label): Exporting", color: .primary)
      }
      if status.activity.queued.contains(variant)
        || (status.activity.active.contains(variant) && record?.status != .failed)
      {
        return Self(text: "\(label): Queued", color: .primary)
      }
      if fallback && variant == .editedPairedVideo { return nil }
      if variant.isPairedVideo && record?.reason == .pairedVideoUnavailable,
        variants[variant == .originalPairedVideo ? .original : .edited]?.status != .done
      {
        return Self(text: "\(label): Unavailable in Photos", color: .secondary)
      }
      guard let record else { return Self(text: "\(label): Not exported", color: .secondary) }
      return make(record, label: label)
    }
  }

  private static func editedLabel(
    _ asset: AssetDescriptor, settings: ExportSettingsSnapshot,
    record: ExportVariantRecord?, activity: AssetQueueActivity.Value
  ) -> String {
    guard asset.isHEICOriginal else { return "Edited" }
    if record?.status == .done {
      let ext = ((record?.filename ?? "") as NSString).pathExtension.lowercased()
      if ["jpg", "jpeg"].contains(ext) { return asset.hasAdjustments ? "Edited JPEG" : "JPEG" }
    } else if settings.convertHEICToJPEG && !activity.active.contains(.edited)
      && !activity.queued.contains(.edited)
    {
      return asset.hasAdjustments ? "Edited JPEG" : "JPEG"
    }
    return "Edited"
  }

  private static func make(_ variant: ExportVariantRecord, label: String) -> Self {
    switch variant.status {
    case .done:
      let suffix = variant.exportDate.map { " " + Self.dateTimeFormatter.string(from: $0) } ?? ""
      let note = variant.location == .missing ? " · Location couldn’t be added" : ""
      return Self(text: "\(label): Exported\(suffix)\(note)", color: .primary)
    case .inProgress:
      return Self(text: "\(label): Pending", color: .primary)
    case .failed:
      if let friendly = ExportVariantRecovery.friendlyCopy(for: variant.reason, label: label) {
        return Self(text: friendly, color: .secondary)
      }
      return Self(
        text: "\(label) failed: \(variant.lastError ?? "Unknown error")", color: .red)
    case .pending:
      return Self(text: "\(label): Pending", color: .primary)
    }
  }

  private static let dateTimeFormatter: DateFormatter = {
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    formatter.timeStyle = .short
    return formatter
  }()
}
