import Darwin
import Foundation

// The app's own call sequence, plus controls and candidate fixes. argv[1] is the folder.
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let date = Date(timeIntervalSince1970: 1_595_592_000)
func hidden(_ p: String) -> String {
  var s = stat()
  return lstat(p, &s) == 0 ? (s.st_flags & UInt32(UF_HIDDEN) != 0 ? "hidden" : "visible") : "errno \(errno)"
}
func setDates(_ url: URL, unhide: Bool = false) throws {
  var v = URLResourceValues()
  if unhide { v.isHidden = false }
  v.creationDate = date
  v.contentModificationDate = date
  var u = url
  try u.setResourceValues(v)
  try FileManager.default.setAttributes(
    [.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
}
func run(_ name: String, stage: String, _ after: (URL) throws -> Void) throws {
  let src = root.appendingPathComponent(stage), dst = root.appendingPathComponent(name)
  try Data(repeating: 7, count: 100_000).write(to: src)
  let before = hidden(src.path)
  let r = renamex_np(src.path, dst.path, UInt32(RENAME_EXCL))
  if r != 0 { print("renamex_np errno \(errno), using moveItem"); try FileManager.default.moveItem(at: src, to: dst) }
  try after(dst)
  print("\(name): stage \(before), client view right after \(hidden(dst.path))")
}
try run("A-dot-dates.jpg", stage: ".photo-export-A.tmp") { try setDates($0) }
try run("B-dot-nodates.jpg", stage: ".photo-export-B.tmp") { _ in }
try run("C-plain-dates.jpg", stage: "C-plain-dates.jpg.tmp") { try setDates($0) }
try run("D-fix-isHidden-with-dates.jpg", stage: ".photo-export-D.tmp") { try setDates($0, unhide: true) }
try run("E-fix-isHidden-first.jpg", stage: ".photo-export-E.tmp") {
  var v = URLResourceValues(); v.isHidden = false
  var u = $0; try u.setResourceValues(v)
  try setDates($0)
}
try run("F-fix-chflags-first.jpg", stage: ".photo-export-F.tmp") {
  var s = stat(); lstat($0.path, &s)
  print("  chflags: \(chflags($0.path, s.st_flags & ~UInt32(UF_HIDDEN)))")
  try setDates($0)
}
