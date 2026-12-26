import Foundation

/// Manual placement-job outcomes; variant failures within one job count once.
struct ManualExportSummary: Equatable, Sendable {
  let id = UUID()
  let completedCount: Int
  let failedCount: Int
  let failureMessage: String?
  var unchangedCount = 0
  /// Exported photos whose location from Photos couldn't be added to the file.
  var missingLocationCount = 0
  var isDismissed = false

  var exportedCount: Int { max(0, completedCount - failedCount - unchangedCount) }
  var result: ExportRunResult {
    failedCount == 0 && failureMessage == nil ? .completed : .failed
  }
  var message: String {
    let outcome =
      if result == .completed {
        "Export complete"
      } else if failedCount > 0 {
        "\(exportedCount) exported · \(failedCount) failed"
      } else {
        "Export incomplete"
      }
    return [outcome, missingLocations].compactMap { $0 }.joined(separator: " · ")
  }
  var missingLocations: String? {
    switch missingLocationCount {
    case 0: nil
    case 1: "1 location couldn’t be added"
    default: "\(missingLocationCount.formatted()) locations couldn’t be added"
    }
  }
}
