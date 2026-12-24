import Foundation
import UniformTypeIdentifiers

/// Read-only directory/type inspection for backup scanning, with explicit IO failures.
protocol BackupDirectoryReading: Sendable {
  func contentsOfDirectory(at url: URL, keys: [URLResourceKey]) throws -> [URL]
  func resourceValues(at url: URL, keys: Set<URLResourceKey>) throws -> URLResourceValues
}

struct ProductionBackupDirectoryReader: BackupDirectoryReading {
  func contentsOfDirectory(at url: URL, keys: [URLResourceKey]) throws -> [URL] {
    try FileManager.default.contentsOfDirectory(
      at: url, includingPropertiesForKeys: keys + [.isHiddenKey]
    ).filter { entry in
      if entry.lastPathComponent.hasPrefix(".") { return false }
      let isHidden = (try? entry.resourceValues(forKeys: [.isHiddenKey]))?.isHidden ?? false
      return !isHidden || Self.isNamedLikeMedia(entry)
    }
  }

  /// Exports to an SMB share could keep the hidden flag (#688), so hidden photos and videos
  /// still count. Hidden folders and system files such as `Icon\r` do not. The system's types
  /// cover RAW formats that `BackupScanner.mediaType(for:)` doesn't list.
  private static func isNamedLikeMedia(_ url: URL) -> Bool {
    guard let type = UTType(filenameExtension: url.pathExtension) else { return false }
    return type.conforms(to: .image) || type.conforms(to: .audiovisualContent)
  }

  func resourceValues(at url: URL, keys: Set<URLResourceKey>) throws -> URLResourceValues {
    try url.resourceValues(forKeys: keys)
  }
}

struct BackupScanReadError: LocalizedError {
  let path: String
  let detail: String
  var errorDescription: String? { "Could not read backup path \(path): \(detail)" }
}
