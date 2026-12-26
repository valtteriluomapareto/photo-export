import SwiftUI

/// Offers the export settings an imported backup was made with, in both sheets that show an
/// import's result. Shows nothing when there is none to turn on.
struct ImportedSettingsView: View {
  @Environment(ExportManager.self) private var exportManager
  @State private var didApply = false

  var body: some View {
    let suggestions = exportManager.suggestedImportSettings
    if !suggestions.isEmpty {
      box { offer(suggestions) }
    } else if didApply {
      box {
        Label {
          Text("Export settings updated. You can change them in Settings → Advanced.")
            .fixedSize(horizontal: false, vertical: true)
        } icon: {
          Image(systemName: "checkmark").foregroundStyle(.green)
        }
      }
    }
  }

  private func offer(_ suggestions: [DetectedExportSetting]) -> some View {
    VStack(alignment: .leading, spacing: 11) {
      Text("This backup seems to use different settings")
        .fontWeight(.semibold)
      ForEach(suggestions, id: \.setting) { suggestion in
        VStack(alignment: .leading, spacing: 2) {
          HStack {
            Text(ImportPresentation.name(of: suggestion.setting))
            Spacer()
            Text(suggestion.result == .on ? "On" : "Mixed")
              .foregroundStyle(suggestion.result == .on ? .primary : .secondary)
          }
          .fontWeight(.medium)
          caption(ImportPresentation.evidence(for: suggestion))
        }
      }
      HStack(spacing: 10) {
        caption(
          "Settings apply to every export folder. Auto Export waits until you choose or close this window."
        )
        Spacer(minLength: 0)
        Button("Use These Settings") {
          exportManager.useSuggestedImportSettings()
          didApply = exportManager.suggestedImportSettings.isEmpty
        }
        .buttonStyle(.borderedProminent)
        .disabled(exportManager.hasActiveExportWork)
        .fixedSize()
      }
    }
  }

  private func caption(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }

  private func box(@ViewBuilder _ content: () -> some View) -> some View {
    content()
      .frame(maxWidth: .infinity, alignment: .leading)
      .padding()
      .background(Color(.controlBackgroundColor))
      .cornerRadius(8)
  }
}

extension View {
  /// Lets Auto Export wait while the sheet this view presents offers an import's settings. Belongs
  /// to the presenter: SwiftUI doesn't reliably call `onDisappear` for a closed sheet's content.
  func holdsAutoExportForImportedSettings(_ manager: ExportManager, while isOpen: Bool) -> some View
  {
    modifier(ImportedSettingsHold(manager: manager, isOpen: isOpen))
  }
}

private struct ImportedSettingsHold: ViewModifier {
  let manager: ExportManager
  let isOpen: Bool
  @State private var id = UUID()

  func body(content: Content) -> some View {
    content
      .onChange(of: isOpen, initial: true) {
        if isOpen {
          manager.importResultSheetOpened(id)
        } else {
          manager.importResultSheetClosed(id)
        }
      }
      .onDisappear { manager.importResultSheetClosed(id) }
  }
}
