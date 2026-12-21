/// Settings frozen when the user starts an export. Pass this value intact through
/// preparation and planning so later setting changes cannot alter queued work.
struct ExportSettingsSnapshot: Equatable, Sendable, Codable {
  let selection: ExportVersionSelection
  let livePhotosPaired: Bool
  let videoLayout: ExportVideoLayout
  let convertHEICToJPEG: Bool

  init(
    selection: ExportVersionSelection,
    livePhotosPaired: Bool = false,
    videoLayout: ExportVideoLayout = .flat,
    convertHEICToJPEG: Bool = false
  ) {
    self.selection = selection
    self.livePhotosPaired = livePhotosPaired
    self.videoLayout = videoLayout
    self.convertHEICToJPEG = convertHEICToJPEG
  }

  @MainActor
  init(manager: ExportManager, selectionOverride: ExportVersionSelection? = nil) {
    selection = selectionOverride ?? manager.versionSelection
    livePhotosPaired = manager.livePhotosPairedExport
    videoLayout = manager.videoLayout
    convertHEICToJPEG = manager.convertHEICToJPEG
  }
}
