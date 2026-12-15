import Combine
import Foundation

@testable import Photo_Export

@MainActor
extension ExportManager {
  /// Direct queue fixtures bypass preparation. Bind executable jobs to the same
  /// destination and generation that an accepted start would have captured.
  func queuedTestJob(
    _ id: String, placement: ExportPlacement,
    settings: ExportSettingsSnapshot = .init(selection: .edited)
  ) -> ExportJob {
    let request = ExportRequest(
      batchID: UUID(), source: .manual, generation: generation,
      store: placement.kind == .timeline ? .timeline : .collection,
      destinationID: recordStoreRouter.destinationId(for: placement),
      root: exportDestination.selectedFolderURL, settings: settings)
    request.admit(jobs: 1, alreadyComplete: 0, deferred: 0)
    request.finishScan(failed: false)
    return ExportJob(assetLocalIdentifier: id, placement: placement, request: request)
  }

  var currentTask: Task<Void, Never>? { queueCoordinator.currentTask }
  var queuedCountsByPlacementId: [String: Int] { queueCoordinator.queuedCountsByPlacementId }
  var isProcessing: Bool { queueCoordinator.isProcessing }
  var importTask: Task<Void, Never>? { importCoordinator?.importTask }
  var currentPreparationTasks: [Task<Void, Never>] {
    preparationTasks.values.filter { $0.generation == generation }.map(\.task)
  }
  var importStagePublisher: AnyPublisher<BackupScanner.ImportStage?, Never> {
    importCoordinator.$importStage.eraseToAnyPublisher()
  }
  var isImportingFlagOnlyPublisher: AnyPublisher<Bool, Never> {
    importCoordinator.$isImporting.eraseToAnyPublisher()
  }
}

extension ExportRequest {
  nonisolated convenience init(selection: ExportVersionSelection) {
    self.init(settings: ExportSettingsSnapshot(selection: selection))
  }

  nonisolated convenience init(settings: ExportSettingsSnapshot) {
    self.init(
      batchID: UUID(), source: .manual, generation: 0, store: .timeline,
      destinationID: nil, root: nil, settings: settings)
  }
}

extension ExportManager.ExportJob {
  init(assetLocalIdentifier: String, placement: ExportPlacement, settings: ExportSettingsSnapshot) {
    self.init(
      assetLocalIdentifier: assetLocalIdentifier, placement: placement,
      request: ExportRequest(settings: settings))
  }

  init(
    assetLocalIdentifier: String,
    placement: ExportPlacement,
    selection: ExportVersionSelection,
    livePhotosPaired: Bool = false,
    videoLayout: ExportVideoLayout = .flat
  ) {
    self.init(
      assetLocalIdentifier: assetLocalIdentifier, placement: placement,
      settings: .init(
        selection: selection, livePhotosPaired: livePhotosPaired, videoLayout: videoLayout))
  }

}
