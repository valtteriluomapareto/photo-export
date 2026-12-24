#!/usr/bin/env bash
# macOS 15 has no Xcode that builds the app: compile the app's own applyTimestamps source alone.
set -euo pipefail
D="$RUNNER_TEMP/standalone"; mkdir -p "$D"
{ echo 'import Foundation'; echo 'import os'; echo 'enum App {'; echo '  static let logger = Logger(subsystem: "tmp", category: "tmp")'
  awk '/^  static func applyTimestamps/{p=1} p{print} p&&/^  }$/{exit}' photo-export/Export/FileIOService.swift; echo '}'; } > "$D/App.swift"
grep -q 'isHidden = false' "$D/App.swift"
cat > "$D/main.swift" <<'S'
import Foundation
try validateShare(
  URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true),
  move: { try FileManager.default.moveItem(at: $0, to: $1) },
  applyTimestamps: { App.applyTimestamps(creationDate: $0, to: $1) })
S
swiftc -o "$D/run" "$D/App.swift" "$D/main.swift" photo-exportTests/TmpShareValidation.swift
"$D/run" "$1"
