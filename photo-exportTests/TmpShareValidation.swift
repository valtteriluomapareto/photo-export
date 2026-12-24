import Foundation

/// Temporary (#688): 50 commits per folder while another thread lists it. `control` sets the
/// dates the way the app did before the fix; `fixed` uses the app's own code.
func validateShare(
  _ share: URL, move: (URL, URL) throws -> Void, applyTimestamps: (Date, URL) -> Void
) throws {
  let date = Date(timeIntervalSince1970: 1_595_592_000)
  for folder in ["control", "fixed"] {
    let root = share.appendingPathComponent(folder, isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let stop = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
    Thread.detachNewThread {
      while stop.wait(timeout: .now()) == .timedOut {
        _ = try? FileManager.default.contentsOfDirectory(
          at: root, includingPropertiesForKeys: [.isHiddenKey, .fileSizeKey])
      }
      done.signal()
    }
    defer { stop.signal(); done.wait() }
    var hidden = 0
    for i in 0..<50 {
      let stage = root.appendingPathComponent(".photo-export-\(UUID().uuidString).tmp")
      let final = root.appendingPathComponent("\(i).jpg")
      try Data(repeating: 7, count: 100_000).write(to: stage)
      try move(stage, final)
      if folder == "fixed" { applyTimestamps(date, final) } else {
        var values = URLResourceValues()
        values.creationDate = date
        values.contentModificationDate = date
        var url = final
        try url.setResourceValues(values)
        try FileManager.default.setAttributes(
          [.creationDate: date, .modificationDate: date], ofItemAtPath: final.path)
      }
      var info = stat()
      if lstat(final.path, &info) == 0, info.st_flags & UInt32(UF_HIDDEN) != 0 { hidden += 1 }
    }
    print("SMBPROBE \(folder): Mac shows \(hidden) of 50 hidden right after export")
    if folder == "fixed", hidden > 0 { throw CocoaError(.fileWriteUnknown) }
  }
}
