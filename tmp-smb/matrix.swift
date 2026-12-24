import Darwin
import Foundation

// For each condition and each candidate fix, how many of N finished files end up hidden?
// Names encode the case so the listing after a remount can be tallied. argv[1] folder.
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let n = 6
let date = Date(timeIntervalSince1970: 1_595_592_000)
func isHidden(_ p: String) -> Bool {
  var s = stat()
  return lstat(p, &s) == 0 && s.st_flags & UInt32(UF_HIDDEN) != 0
}
func setDates(_ url: URL) throws {
  var v = URLResourceValues()
  v.creationDate = date
  v.contentModificationDate = date
  var u = url
  try u.setResourceValues(v)
  try FileManager.default.setAttributes(
    [.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
}
func unhide(_ url: URL) throws {
  var v = URLResourceValues()
  v.isHidden = false
  var u = url
  try u.setResourceValues(v)
}
func quarantine(_ p: String) {
  let q = "0086;5f1ab000;Photo Export;"
  _ = setxattr(p, "com.apple.quarantine", q, q.utf8.count, 0, 0)
}
let conditions = ["base", "quarantine", "heldRead", "heldWrite", "hashed", "pause", "big", "otherProcess", "listing", "statting"]
let fixes = ["none", "before", "after", "plainStage"]
for c in conditions {
  for f in fixes {
    var now = 0
    var failed = 0
    for i in 0..<(c == "pause" ? 2 : n) {
      let name = "\(c)-\(f)-\(i).jpg"
      let dst = root.appendingPathComponent(name)
      let src = root.appendingPathComponent(f == "plainStage" ? name + ".tmp" : ".photo-export-\(UUID().uuidString).tmp")
      let stop = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
      if c == "listing" || c == "statting" {
        Thread.detachNewThread {
          while stop.wait(timeout: .now()) == .timedOut {
            if c == "listing" {
              _ = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isHiddenKey, .fileSizeKey])
            } else {
              _ = isHidden(dst.path)
            }
          }
          done.signal()
        }
      }
      do {
        if c == "otherProcess" {
          let p = Process()
          p.executableURL = URL(fileURLWithPath: "/bin/cp")
          p.arguments = ["/etc/services", src.path]
          try p.run()
          p.waitUntilExit()
        } else {
          try Data(repeating: 7, count: c == "big" ? 12_000_000 : 100_000).write(to: src)
        }
        if c == "quarantine" { quarantine(src.path) }
        _ = isHidden(src.path)
        var fd: Int32 = -1
        if c == "heldRead" { fd = open(src.path, O_RDONLY) }
        if c == "heldWrite" { fd = open(src.path, O_RDWR) }
        if c == "hashed" { _ = try Data(contentsOf: src) }
        try FileManager.default.moveItem(at: src, to: dst)
        if c == "pause" { sleep(3) }
        if f == "before" { try unhide(dst) }
        try setDates(dst)
        if f == "after" { try unhide(dst) }
        if fd >= 0 { close(fd) }
      } catch { failed += 1; print("  \(name): \(error)") }
      if c == "listing" || c == "statting" { stop.signal(); done.wait() }
      if isHidden(dst.path) { now += 1 }
    }
    if now > 0 || failed > 0 || f == "none" { print("\(c)/\(f): hidden right after \(now), errors \(failed)") }
  }
}
