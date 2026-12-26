import Foundation

enum ImportPresentation {
  struct Row: Identifiable, Equatable {
    let label: String
    let value: String
    let icon: String
    var caption: String?
    var id: String { label }
  }

  static func canRetry(
    destinationCanImport: Bool, timeline: RecordStoreState, collections: RecordStoreState,
    importing: Bool, activeExport: Bool
  ) -> Bool {
    destinationCanImport && timeline == .ready && !collections.needsRecovery
      && !importing && !activeExport
  }

  static func matchedFiles(_ report: ImportReport) -> Int {
    report.matchedCount + report.collectionMatchedCount
  }

  static let collectionsSkippedGuidance =
    "Album and Favorites history wasn’t rebuilt because it isn’t available. Resolve the export history alert, then import again."

  static func rows(_ report: ImportReport) -> [Row] {
    var rows = [
      Row(label: "Timeline files scanned", value: "\(report.totalScanned)", icon: "doc.on.doc"),
      Row(
        label: "Matched to Photos library", value: "\(report.matchedCount)",
        icon: "checkmark.circle"),
    ]
    if report.ambiguousCount > 0 {
      rows.append(
        Row(
          label: "Ambiguous (skipped)", value: "\(report.ambiguousCount)",
          icon: "questionmark.circle"))
    }
    if report.unmatchedCount > 0 {
      rows.append(
        Row(
          label: "No matching asset found", value: "\(report.unmatchedCount)", icon: "xmark.circle")
      )
    }
    if report.collectionFilesScanned > 0 {
      rows += [
        Row(
          label: "Album and Favorites files scanned", value: "\(report.collectionFilesScanned)",
          icon: "rectangle.stack"),
        Row(
          label: "Album and Favorites files matched", value: "\(report.collectionMatchedCount)",
          icon: "checkmark.rectangle.stack"),
      ]
    }
    if !report.unrecognizedCollectionFolders.isEmpty {
      rows.append(
        Row(
          label: "Album folders not linked to an album",
          value: "\(report.unrecognizedCollectionFolders.count)",
          icon: "folder.badge.questionmark",
          caption: unlinkedFoldersCaption(report.unrecognizedCollectionFolders)))
    }
    if report.prunedRecords > 0 || report.prunedVariants > 0 {
      let value =
        report.prunedVariants == report.prunedRecords
        ? "\(report.prunedRecords)"
        : "\(report.prunedRecords) records, \(report.prunedVariants) variants"
      rows.append(Row(label: "Records pruned (file missing)", value: value, icon: "trash"))
    }
    return rows
  }

  /// As Settings → Advanced names it.
  static func name(of setting: DetectedExportSetting.Setting) -> String {
    switch setting {
    case .originals: "Include originals for edited photos"
    case .convertHEIC: "Convert HEIC to JPEG"
    case .livePhotoVideos: "Export Live Photos as paired image + video"
    case .separateVideos: "Separate videos into a subfolder"
    }
  }

  static func evidence(for detected: DetectedExportSetting) -> String {
    let one = detected.onCount == 1
    let oneInTotal = detected.total == 1
    let count = "\(detected.onCount.formatted()) of \(detected.total.formatted())"
    let text =
      switch detected.setting {
      case .originals:
        "\(count) edited or converted \(oneInTotal ? "item" : "items") \(one ? "has its" : "have their") original"
      case .convertHEIC:
        "\(count) HEIC \(oneInTotal ? "photo" : "photos") \(one ? "was" : "were") saved as JPEG"
      case .livePhotoVideos:
        "\(count) Live \(oneInTotal ? "Photo" : "Photos") \(one ? "has its" : "have their") video"
      case .separateVideos:
        "\(count) \(oneInTotal ? "video is" : one ? "videos is" : "videos are") in a “videos” folder"
      }
    return detected.result == .mixed ? text + ". This setting stays off." : text
  }

  static func unlinkedFoldersCaption(_ folders: [String]) -> String {
    let names = folders.prefix(3).map { path in
      let parts = path.split(separator: "/").map(String.init)
      let name = parts.count > 2 ? parts.dropFirst(2).joined(separator: "/") : parts.last ?? path
      return "“\(name)”"
    }
    let more = folders.count > 3 ? " and \(folders.count - 3) more" : ""
    return names.joined(separator: ", ") + more
      + ". These are usually albums renamed, moved or deleted in Photos since they were "
      + "exported. Their files are left as they are."
  }
}
