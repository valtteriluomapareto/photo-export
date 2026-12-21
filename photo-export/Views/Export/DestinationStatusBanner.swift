import SwiftUI

/// Current destination recovery remains visible above active or terminal export feedback.
struct DestinationStatusBanner: View {
  @EnvironmentObject private var destination: ExportDestinationManager

  @Environment(\.isScreenshotMode) private var screenshot
  @Environment(ExportManager.self) private var manager
  @Environment(\.destinationConflict) private var conflict

  var body: some View {
    let status = DestinationMenuStatus(destination, manager, conflict: conflict)
    let message = screenshot ? nil : status.warning
    let offersFolder =
      status.canChoose && !status.checking && destination.status.offersFolderSelection
    if let message, !manager.recovery.isHolding {
      HStack(spacing: 8) {
        Image(systemName: status.checking ? "hourglass" : "externaldrive.badge.exclamationmark")
          .foregroundStyle(.orange)
        Text(message)
          .fixedSize(horizontal: false, vertical: true)
        Spacer(minLength: 0)
        if offersFolder {
          Button("Choose Folder…") { destination.selectFolder() }
        }
      }
      .font(.caption)
      .padding(.horizontal, 16)
      .padding(.vertical, 6)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(.bar)
      .overlay(alignment: .bottom) { Divider() }
      .accessibilityIdentifier("destination-status-banner")
    }
  }
}
