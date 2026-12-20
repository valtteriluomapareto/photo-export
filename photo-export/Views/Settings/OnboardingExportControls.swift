import SwiftUI

/// The first-run options keep their bindings in the parent that also owns the action row.
struct OnboardingExportOptions: View {
  @Binding var exportAll: Bool
  @Binding var includeOriginals: Bool
  @Binding var convertHEICToJPEG: Bool
  var body: some View {
    VStack(alignment: .leading, spacing: 10) {
      Picker("", selection: $exportAll) {
        Text("Everything (Recommended)").tag(true)
        Text("Let me pick months").tag(false)
      }
      .pickerStyle(.radioGroup)
      .labelsHidden()

      VStack(alignment: .leading, spacing: 4) {
        Toggle("Include originals for edited photos", isOn: $includeOriginals)
          .toggleStyle(.checkbox)
        Text(
          "Off: one file per photo. On: also keep original copies for photos "
            + "you've edited."
        )
        .font(.caption)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }

      VStack(alignment: .leading, spacing: 4) {
        Toggle("Convert HEIC to JPEG", isOn: $convertHEICToJPEG)
          .toggleStyle(.checkbox)
        Text(
          "Off: HEIC captures keep their format. On: re-encode HEIC captures as "
            + "JPEG on export. Non-HEIC photos are unaffected."
        )
        .font(.caption)
        .foregroundColor(.secondary)
        .fixedSize(horizontal: false, vertical: true)
      }
    }
  }
}

/// The real first-run actions, used inside the scrollable screen.
struct OnboardingExportActions: View {
  @Environment(ExportManager.self) private var exportManager
  /// The parent observes folder readiness. Read the current folder again when starting.
  let exportDestinationManager: ExportDestinationManager
  let destinationCanExport: Bool
  let hasDestination: Bool
  let historyState: RecordStoreState
  let exportAll: Bool
  let includeOriginals: Bool
  let convertHEICToJPEG: Bool
  let onSkip: () -> Void

  private var exportAvailability: ManualExportAvailability {
    ManualExportAvailability(
      destinationCanExport: destinationCanExport, history: historyState)
  }

  @State private var prompt: ExportCommands.Takeover?
  @State private var pendingValidation: Int?

  private var startBlocker: String? {
    guard exportAll, hasDestination else { return nil }
    return exportAvailability.unavailableHelp(
      destinationHelp: exportDestinationManager.exportUnavailableHelp)
      ?? ExportCommands.unavailableReason(exportManager, store: .timeline)
  }

  private func applyOptions() {
    exportManager.versionSelection = includeOriginals ? .editedWithOriginals : .edited
    exportManager.convertHEICToJPEG = convertHEICToJPEG
  }

  private func proceed() {
    if !exportAll {
      pendingValidation = nil
      applyOptions()
      onSkip()
      return
    }
    guard exportDestinationManager.canExportNow, startBlocker == nil else { return }
    // Permissions can change without a volume notification. Use the existing off-main probe.
    exportDestinationManager.revalidate()
    pendingValidation = exportDestinationManager.validationGeneration
  }

  private func startAfterValidation() async {
    guard let check = pendingValidation else { return }
    await exportDestinationManager.waitForValidation()
    guard !Task.isCancelled, check == pendingValidation else { return }
    pendingValidation = nil
    guard check == exportDestinationManager.validationGeneration,
      exportDestinationManager.canExportNow
    else { return }
    prompt = ExportCommands.request(exportManager, store: .timeline, label: "Export All") {
      guard exportDestinationManager.canExportNow else { return }
      applyOptions()
      guard exportManager.startExportAll() != nil else { return }
      onSkip()
    }
  }

  var body: some View {
    let blocker = startBlocker
    let checkingCurrentFolder = pendingValidation == exportDestinationManager.validationGeneration
    VStack(spacing: 10) {
      if let blocker {
        Text(blocker)
          .font(.callout)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 360)
      }
      HStack(spacing: 16) {
        Button("Skip") {
          pendingValidation = nil
          onSkip()
        }
        .buttonStyle(.borderless)

        Button(exportAll ? "Start Export" : "Continue", action: proceed)
          .exportTakeover($prompt, manager: exportManager)
          .buttonStyle(.borderedProminent)
          .accessibilityIdentifier("onboarding-export-primary")
          .disabled(!hasDestination || blocker != nil || checkingCurrentFolder)
          .help(blocker ?? "")
      }
    }
    .onChange(of: [exportAll, includeOriginals, convertHEICToJPEG]) { pendingValidation = nil }
    .task(id: pendingValidation) { await startAfterValidation() }
  }
}
