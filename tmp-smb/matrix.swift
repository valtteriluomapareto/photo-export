import Darwin
import Foundation

// Compare candidate fixes while another reader looks at the folder. Each case has its own
// subfolder, so the listing after a remount can be tallied. argv[1] is the share.
let share = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let n = 20
let date = Date(timeIntervalSince1970: 1_595_592_000)
func isHidden(_ p: String) -> Bool {
  var s = stat()
  return lstat(p, &s) == 0 && s.st_flags & UInt32(UF_HIDDEN) != 0
}
func resourceValues(_ url: URL, _ edit: (inout URLResourceValues) -> Void) throws {
  var v = URLResourceValues()
  edit(&v)
  var u = url
  try u.setResourceValues(v)
}
func setAttributes(_ url: URL) throws {
  try FileManager.default.setAttributes(
    [.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
}
func setDates(_ url: URL, unhide: Bool = false) throws {
  try resourceValues(url) {
    if unhide { $0.isHidden = false }
    $0.creationDate = date
    $0.contentModificationDate = date
  }
  try setAttributes(url)
}
func unhide(_ url: URL) throws { try resourceValues(url) { $0.isHidden = false } }
/// Flags and both dates in one setattr.
func setAll(_ url: URL) throws {
  struct Packed { var created: timespec; var modified: timespec; var flags: UInt32 }
  var list = attrlist()
  list.bitmapcount = UInt16(ATTR_BIT_MAP_COUNT)
  list.commonattr = attrgroup_t(ATTR_CMN_CRTIME) | attrgroup_t(ATTR_CMN_MODTIME) | attrgroup_t(ATTR_CMN_FLAGS)
  let t = timespec(tv_sec: 1_595_592_000, tv_nsec: 0)
  var p = Packed(created: t, modified: t, flags: 0)
  let r = setattrlist(url.path, &list, &p, 2 * MemoryLayout<timespec>.size + 4, 0)
  if r != 0 { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}
let watchers = ["none", "listing", "slowListing", "statting"]
let fixes = ["current", "noDates", "before", "withDates", "after", "both", "oneCall", "plainStage"]
for w in watchers {
  for f in fixes {
    let root = share.appendingPathComponent("\(w)-\(f)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var now = 0, failed = 0
    let began = Date()
    for i in 0..<(w == "none" ? 5 : n) {
      let dst = root.appendingPathComponent("\(i).jpg")
      let src = root.appendingPathComponent(f == "plainStage" ? "\(i).jpg.tmp" : ".photo-export-\(UUID().uuidString).tmp")
      let stop = DispatchSemaphore(value: 0), done = DispatchSemaphore(value: 0)
      if w != "none" {
        Thread.detachNewThread {
          while stop.wait(timeout: .now() + (w == "slowListing" ? 0.1 : 0)) == .timedOut {
            if w == "statting" { _ = isHidden(dst.path) } else {
              _ = try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.isHiddenKey, .fileSizeKey])
            }
          }
          done.signal()
        }
      }
      do {
        try Data(repeating: 7, count: 100_000).write(to: src)
        try FileManager.default.moveItem(at: src, to: dst)
        switch f {
        case "noDates": break
        case "before": try unhide(dst); try setDates(dst)
        case "withDates": try setDates(dst, unhide: true)
        case "after": try setDates(dst); try unhide(dst)
        case "both": try unhide(dst); try setDates(dst); try unhide(dst)
        case "oneCall": try setAll(dst)
        default: try setDates(dst)
        }
      } catch { failed += 1; print("  \(w)-\(f)-\(i): \(error)") }
      if w != "none" { stop.signal(); done.wait() }
      if isHidden(dst.path) { now += 1 }
    }
    print("\(w)-\(f): client says hidden \(now), errors \(failed), \(Int(Date().timeIntervalSince(began)))s")
  }
}
