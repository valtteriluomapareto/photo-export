/// Settings frozen when the user starts an export. Pass this value intact through
/// preparation and planning so later setting changes cannot alter queued work.
struct ExportSettingsSnapshot: Equatable, Sendable, Codable {
  let selection: ExportVersionSelection
  let livePhotosPaired: Bool
  let videoLayout: ExportVideoLayout
  let convertHEICToJPEG: Bool
  let embedLocation: Bool

  init(
    selection: ExportVersionSelection,
    livePhotosPaired: Bool = false,
    videoLayout: ExportVideoLayout = .flat,
    convertHEICToJPEG: Bool = false,
    embedLocation: Bool = false
  ) {
    self.selection = selection
    self.livePhotosPaired = livePhotosPaired
    self.videoLayout = videoLayout
    self.convertHEICToJPEG = convertHEICToJPEG
    self.embedLocation = embedLocation
  }

  @MainActor
  init(manager: ExportManager, selectionOverride: ExportVersionSelection? = nil) {
    selection = selectionOverride ?? manager.versionSelection
    livePhotosPaired = manager.livePhotosPairedExport
    videoLayout = manager.videoLayout
    convertHEICToJPEG = manager.convertHEICToJPEG
    embedLocation = manager.embedLocation
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    selection = try container.decode(ExportVersionSelection.self, forKey: .selection)
    livePhotosPaired = try container.decode(Bool.self, forKey: .livePhotosPaired)
    videoLayout = try container.decode(ExportVideoLayout.self, forKey: .videoLayout)
    convertHEICToJPEG = try container.decode(Bool.self, forKey: .convertHEICToJPEG)
    // Results saved by versions without this setting.
    embedLocation = try container.decodeIfPresent(Bool.self, forKey: .embedLocation) ?? false
  }
}
