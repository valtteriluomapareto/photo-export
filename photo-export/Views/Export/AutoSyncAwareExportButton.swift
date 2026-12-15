import SwiftUI

struct AutoSyncAwareExportButton: View {
  @Environment(ExportManager.self) private var manager
  @State private var prompt: ExportCommands.Takeover?
  let title: String
  let store: ExportRequest.Store
  let scope: String
  let action: () -> Void

  init(_ title: String, store: ExportRequest.Store, scope: String, action: @escaping () -> Void) {
    self.title = title
    self.store = store
    self.scope = scope
    self.action = action
  }

  var body: some View {
    Button(title) {
      prompt = ExportCommands.request(
        manager, store: store, label: title, scope: scope, perform: action)
    }
    .disabled(!ExportCommands.canStart(manager, store: store))
    .modifier(ExportActionHelp(reason: ExportCommands.unavailableReason(manager, store: store)))
    .keyboardShortcut("e", modifiers: [.command, .option])
    .exportTakeover($prompt, manager: manager)
  }
}

private struct ExportActionHelp: ViewModifier {
  let reason: String?
  func body(content: Content) -> some View {
    if let reason { content.help(reason) } else { content }
  }
}

extension View {
  func exportTakeover(
    _ prompt: Binding<ExportCommands.Takeover?>, manager: ExportManager
  ) -> some View {
    sheet(item: prompt) { item in
      VStack(alignment: .leading, spacing: 16) {
        Text("Replace the current Auto Export?").font(.headline)
        if let scope = item.scope { Text(scope).fixedSize(horizontal: false, vertical: true) }
        Text(
          "“\(item.label)” will stop the automatic queue. Files already saved will stay on disk. Auto Export stays on and can continue after your manual export."
        )
        .fixedSize(horizontal: false, vertical: true)
        HStack {
          Spacer()
          Button("Cancel", role: .cancel) { prompt.wrappedValue = nil }
            .keyboardShortcut(.cancelAction)
          Button(item.label, role: .destructive) {
            prompt.wrappedValue = nil
            item.confirm(manager)
          }
          .disabled(!item.canConfirm(manager))
        }
      }
      .padding(22).frame(width: 416)
    }
  }
}

struct QueueStopConfirmation: View {
  @Environment(ExportManager.self) private var manager
  @EnvironmentObject private var autoSync: AutoSyncManager
  @Environment(\.dismiss) private var dismiss
  let stop: ExportCommands.Stop

  var body: some View {
    let receipt = manager.progressState.presentation.receipt
    let remaining = receipt?.id == stop.id ? stop.remaining(manager) : nil
    VStack(alignment: .leading, spacing: 14) {
      Text("Stop the entire export queue?").font(.headline)
      if let remaining {
        let count = remaining == 1 ? "1 item" : "\(remaining.formatted()) items"
        Text(
          manager.isPreparingExport
            ? "\(count) remaining so far. Stop will also end the scan."
            : "\(count) remaining across the queue.")
        if let receipt = manager.progressState.currentReceipt {
          let pending = receipt.groups.filter { $0.remaining > 0 || $0.scanning }
          ForEach(pending.prefix(3)) { group in
            Text("\(group.title) · \(group.remaining) remaining").lineLimit(2)
          }
          if pending.count > 3 { Text("And \(pending.count - 3) more groups") }
        }
        Text("Files already saved will stay on disk. An item being saved may finish.")
        if manager.canTogglePause && !manager.isPaused {
          Text("Use Pause if you want to resume this queue later.")
        }
        if stop.automatic {
          Text("This also turns off future Auto Exports until you enable them again in Settings.")
        } else if autoSync.isEnabled {
          Text("Auto Export stays on and waits for new Photos changes or Export Now.")
        }
      } else {
        Text("This queue has ended.")
      }
      HStack {
        Spacer()
        Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
        Button(stop.automatic ? "Stop and Turn Off Auto Export" : "Stop Queue", role: .destructive)
        {
          stop.confirm(manager, autoSync: autoSync)
          dismiss()
        }
        .foregroundStyle(.red)
        .disabled(remaining == nil)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(22).frame(width: 440)
  }
}
