import Foundation

/// An export setting a backup's files show, detected from Import Existing Backup's Timeline
/// matches. Import doesn't restore settings, so after a reinstall they are at their defaults, all
/// off, and the next export would add files in another format.
struct DetectedExportSetting: Equatable, Sendable {
  /// In the order Settings → Advanced lists them.
  enum Setting: CaseIterable, Sendable {
    case originals, convertHEIC, livePhotoVideos, separateVideos
  }

  enum Result: Sendable {
    /// Nearly every photo that could show the setting does, including the newest.
    case on
    /// Some do. The setting was probably changed partway through.
    case mixed
  }

  let setting: Setting
  let result: Result
  /// How many of `total`, the photos or videos that could show the setting, do.
  let onCount: Int
  let total: Int

  /// The settings at least one photo shows. A setting that no photo shows is left out.
  static func detect(in matched: [BackupScanner.MatchedExportFile]) -> [Self] {
    var evidence: [Setting: [(date: Date, isOn: Bool)]] = [:]
    for files in Dictionary(grouping: matched, by: \.asset.id).values {
      let date = files[0].asset.creationDate ?? .distantPast
      for setting in Setting.allCases {
        if let isOn = isOn(setting, for: files) {
          evidence[setting, default: []].append((date, isOn))
        }
      }
    }
    return Setting.allCases.compactMap { setting in
      guard let photos = evidence[setting] else { return nil }
      let onCount = photos.count(where: \.isOn)
      guard onCount > 0 else { return nil }
      // A few photos can disagree, for example when a motion file wasn't available. The newest
      // must not, or a setting the user has since turned off would be suggested. For photos of
      // the same second, one that disagrees counts as the newer.
      let newest = photos.sorted { ($0.date, $0.isOn ? 0 : 1) < ($1.date, $1.isOn ? 0 : 1) }
        .suffix(5)
      let isConsistent = onCount * 100 >= photos.count * 95 && newest.allSatisfy(\.isOn)
      return Self(
        setting: setting, result: isConsistent ? .on : .mixed, onCount: onCount,
        total: photos.count)
    }
  }

  /// What to suggest: detected settings that aren't `enabled`, and mixed ones only next to a
  /// setting to turn on. All settings are off by default, so one that is on was the user's
  /// choice, and turning a setting off is never suggested.
  static func suggestions(from detected: [Self], enabled: Set<Setting>) -> [Self] {
    let disabled = detected.filter { !enabled.contains($0.setting) }
    return disabled.contains { $0.result == .on } ? disabled : []
  }

  /// Whether one photo's files show that `setting` was on or off; `nil` when they can't tell.
  private static func isOn(
    _ setting: Setting, for files: [BackupScanner.MatchedExportFile]
  ) -> Bool? {
    let traits = files[0].traits
    let edits = files.filter { $0.variant == .edited }
    let originals = files.filter { $0.variant == .original }
    switch setting {
    case .separateVideos:
      guard files[0].asset.mediaType == .video else { return nil }
      let inSubfolder = Set(files.map { $0.file.subfolder != nil })
      return inSubfolder.count == 1 ? inSubfolder.first : nil
    case .livePhotoVideos:
      guard traits.isLivePhoto, !edits.isEmpty || !originals.isEmpty else { return nil }
      return files.contains { $0.variant.isPairedVideo }
    case .originals:
      if files.contains(where: \.hasUntouchedOriginal) { return true }
      let hasCompanion = originals.contains {
        ExportFilenamePolicy.isOrigCompanion(filename: $0.file.filename)
      }
      if edits.isEmpty {
        // Import records an edit it can't tell from the original as the original. An `_orig`
        // alone is also what a photo gets when its edit isn't available.
        return traits.editLooksLikeOriginal && !originals.isEmpty && !hasCompanion ? false : nil
      }
      if hasCompanion { return true }
      // An original under its own name was exported before the edit or the conversion.
      return originals.isEmpty ? false : nil
    case .convertHEIC:
      guard traits.isConvertible, !edits.isEmpty || !originals.isEmpty else { return nil }
      // Photos also renders some edits as HEIC.
      return edits.contains { $0.file.fileExtension == "jpg" }
    }
  }
}
