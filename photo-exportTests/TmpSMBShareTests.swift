import Foundation
import Testing

@testable import Photo_Export

@Suite struct TmpSMBShareTests {
  @Test(.enabled(if: ProcessInfo.processInfo.environment["SMB_PROBE_DIR"] != nil))
  func commitOnShare() throws {
    let share = URL(
      fileURLWithPath: ProcessInfo.processInfo.environment["SMB_PROBE_DIR"]!, isDirectory: true)
    let service = FileIOService()
    try validateShare(
      share, move: { try service.moveItemAtomically(from: $0, to: $1) },
      applyTimestamps: { service.applyTimestamps(creationDate: $0, to: $1) })
  }
}
