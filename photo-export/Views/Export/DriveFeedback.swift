import Foundation

extension DriveRecovery.Reason {
  var action: String? {
    switch self {
    case .settling, .checking, .ejecting: nil
    case .ready: "Resume"
    case .busy: "Try Ejecting Again"
    case .denied: "Restore Access…"
    default: "Check Again"
    }
  }

  var title: String {
    switch self {
    case .settling: "Finishing file operations…"
    case .full: "Drive full"
    case .localFull: "Mac storage full"
    case .readOnly: "Read-only drive"
    case .denied: "Write access denied"
    case .offline: "Folder unavailable"
    case .checking: "Checking the original folder…"
    case .wrongFolder: "Original folder not verified"
    case .history: "Export history unavailable"
    case .photos: "Photos access needed"
    case .ready: "Folder verified"
    case .ejecting: "Ejecting drive…"
    case .busy: "Drive still in use"
    case .ejected: "Drive ejected"
    }
  }

  var message: String {
    switch self {
    case .settling: "Waiting for writes and export history to finish."
    case .full: "Free up space on the drive, then check again."
    case .localFull: "Free up space on your Mac for a temporary copy, then check again."
    case .readOnly: "Unlock the drive or restore write access, then check again."
    case .denied: "Choose the original backup folder to restore access."
    case .offline: "Reconnect the drive or network share, then check again."
    case .checking: "Checking folder identity, write access and export history."
    case .wrongFolder:
      "Reconnect the original drive. If verification fails, stop and select the folder again."
    case .history: "Resolve any history alert and check the folder again."
    case .photos: "Allow Photos access in System Settings, then check again."
    case .ready: "The original folder is writable. Resume when you’re ready."
    case .ejecting: "Wait for macOS before disconnecting the drive."
    case .busy: "Keep the drive connected. Close any open files and try again."
    case .ejected: "Safe to disconnect. Reconnect the drive to resume."
    }
  }
}
