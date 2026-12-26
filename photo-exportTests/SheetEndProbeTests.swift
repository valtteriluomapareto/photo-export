import AppKit
import SwiftUI
import Testing

@testable import Photo_Export

/// Temporary: records which signals a closed sheet gives. Always fails, to print them.
@MainActor
@Suite(.serialized, .timeLimit(.minutes(1)))
struct SheetEndProbeTests {
  @MainActor
  final class Log: ObservableObject {
    @Published var isShown = true
    @Published var presented = true
    var dismiss: (() -> Void)?
    var events: [String] = []
    let start = ContinuousClock().now
    func add(_ event: String) {
      let time = start.duration(to: ContinuousClock().now)
      events.append(
        "\(event)@\(time.components.seconds * 1000 + time.components.attoseconds / 1_000_000_000_000_000)ms"
      )
    }
  }

  final class ProbeView: NSView {
    var log: Log?
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      log?.add(window == nil ? "nsview-left" : "nsview-joined")
    }
  }

  struct Probe: NSViewRepresentable {
    let log: Log
    func makeNSView(context: Context) -> ProbeView {
      let view = ProbeView()
      view.log = log
      return view
    }
    func updateNSView(_ view: ProbeView, context: Context) {}
    static func dismantleNSView(_ view: ProbeView, coordinator: ()) { view.log?.add("dismantled") }
  }

  struct Content: View {
    let log: Log
    @Environment(\.dismiss) private var dismiss
    var body: some View {
      Text("Sheet").padding(40).background(Probe(log: log))
        .onAppear {
          log.dismiss = { dismiss() }
          log.add("onAppear")
        }
        .onDisappear { log.add("onDisappear") }
    }
  }

  struct Host: View {
    @ObservedObject var log: Log
    var body: some View {
      Group {
        if log.isShown {
          Color.clear.sheet(isPresented: $log.presented) {
            log.add("onDismiss")
          } content: {
            Content(log: log)
          }
        } else {
          Color.clear
        }
      }
      .frame(width: 300, height: 200)
    }
  }

  enum End: CaseIterable { case dismiss, presenterRemoved }

  @Test(arguments: End.allCases, [true, false])
  func signals(_ end: End, _ keepsSheet: Bool) async throws {
    let log = Log()
    let window = NSWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 460, height: 600),
      styleMask: [.titled], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = NSHostingView(rootView: Host(log: log))
    window.orderFront(nil)
    let observer = NotificationCenter.default.addObserver(
      forName: NSWindow.didEndSheetNotification, object: window, queue: nil
    ) { _ in MainActor.assumeIsolated { log.add("didEndSheet") } }
    defer {
      NotificationCenter.default.removeObserver(observer)
      window.contentView = nil
      window.close()
    }
    try #require(await observe(in: window) { log.dismiss != nil && window.attachedSheet != nil })
    var kept: NSWindow? = keepsSheet ? window.attachedSheet : nil
    weak var weakSheet = window.attachedSheet
    log.add("END")
    switch end {
    case .dismiss: log.dismiss?()
    case .presenterRemoved: log.isShown = false
    }
    var detached = false
    var freed = false
    for _ in 0..<500 {
      if !detached, window.attachedSheet == nil {
        detached = true
        log.add("detached")
      }
      if !freed, weakSheet == nil {
        freed = true
        log.add("freed")
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    log.add("WAITED")
    window.contentView?.layoutSubtreeIfNeeded()
    try? await Task.sleep(for: .milliseconds(200))
    log.add("LAID-OUT")
    kept = nil
    try? await Task.sleep(for: .milliseconds(500))
    log.add("RELEASED")
    withExtendedLifetime(kept) {}
    Issue.record("PROBE \(end) keeps=\(keepsSheet): \(log.events.joined(separator: " "))")
  }
}
