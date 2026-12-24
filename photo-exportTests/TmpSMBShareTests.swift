import Foundation
import Testing

@testable import Photo_Export

/// Temporary: runs the real commit on a mounted SMB share. The workflow remounts, then lists flags.
@Suite struct TmpSMBShareTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["SMB_PROBE_DIR"] != nil))
  func commitOnShare() throws {
    let root = URL(
      fileURLWithPath: ProcessInfo.processInfo.environment["SMB_PROBE_DIR"]!, isDirectory: true)
    let service = FileIOService()
    print("SMBPROBE exclusive-rename capability: \(FileIOService.volumeSupportsExclusiveRename(root))")
    for (stage, name, dates) in [
      (".photo-export-app1.tmp", "app-dot-dates.jpg", true),
      (".photo-export-app2.tmp", "app-dot-nodates.jpg", false),
      ("app-plain-dates.jpg.tmp", "app-plain-dates.jpg", true),
    ] {
      let source = root.appendingPathComponent(stage)
      let destination = root.appendingPathComponent(name)
      try Data(repeating: 7, count: 100_000).write(to: source)
      try service.moveItemAtomically(from: source, to: destination)
      if dates {
        service.applyTimestamps(
          creationDate: Date(timeIntervalSince1970: 1_595_592_000), to: destination)
      }
    }
  }
}
