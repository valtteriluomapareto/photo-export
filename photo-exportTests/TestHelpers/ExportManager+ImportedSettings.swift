import Combine

@testable import Photo_Export

extension ExportManager {
  /// Whether Auto Export sees an import right now.
  var holdsAutoExport: Bool {
    var holds = false
    isImportingPublisher.sink { holds = $0 }.cancel()
    return holds
  }
}

extension ImportReport {
  /// The result of importing a backup made with Convert HEIC to JPEG on.
  static let suggestingConversion = ImportReport(
    matchedCount: 1, ambiguousCount: 0, unmatchedCount: 0, totalScanned: 1,
    detectedSettings: [
      DetectedExportSetting(setting: .convertHEIC, result: .on, onCount: 1, total: 1)
    ])
}
