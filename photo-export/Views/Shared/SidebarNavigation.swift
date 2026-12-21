import AppKit
import SwiftUI

/// Owned by one window. Only the mounted list reads its own disclosures.
/// Scroll positions are read on mount, never observed by the window.
@MainActor @Observable
final class SidebarNavigation {
  var expandedYears: Set<Int> = []
  var expandedFolders: Set<String> = []
  let timeline = Position()
  let collections = Position()
  private var revealedInitialYear = false

  func revealInitialYear(_ year: Int?) {
    guard !revealedInitialYear else { return }
    revealedInitialYear = true
    if let year { expandedYears.insert(year) }
  }

  func clearTimeline() {
    expandedYears.removeAll()
    revealedInitialYear = false
    timeline.offset = nil
  }

  final class Position {
    var offset: CGFloat?
  }
}

/// SwiftUI List has native selection and disclosure behavior. Preserve the
/// clip's vertical position without publishing scroll events into SwiftUI.
struct SidebarScroll: NSViewRepresentable {
  let position: SidebarNavigation.Position
  let ready: () -> Bool

  func makeNSView(context: Context) -> Anchor { Anchor(position: position) }

  func updateNSView(_ view: Anchor, context: Context) {
    // Observe loading only here, and only while a saved position needs restoration.
    guard !view.finished else { return }
    view.ready = position.offset == nil || ready()
    view.needsLayout = true
  }

  final class Anchor: NSView {
    let position: SidebarNavigation.Position
    var ready = false
    private(set) var finished = false
    private weak var scroll: NSScrollView?

    init(position: SidebarNavigation.Position) {
      self.position = position
      super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
      super.layout()
      guard !finished, window != nil, !bounds.isEmpty else { return }
      if scroll == nil {
        guard let list = findList() else { return }
        scroll = list
        NotificationCenter.default.addObserver(
          self, selector: #selector(moved), name: NSView.boundsDidChangeNotification,
          object: list.contentView)
        NotificationCenter.default.addObserver(
          self, selector: #selector(userScrolled),
          name: NSScrollView.willStartLiveScrollNotification, object: list)
      }
      guard let scroll, ready else { return }
      finished = true
      guard let offset = position.offset else { return }
      let clip = scroll.contentView
      var target = clip.bounds
      target.origin.y = offset
      clip.scroll(to: clip.constrainBoundsRect(target).origin)
      scroll.reflectScrolledClipView(clip)
      position.offset = scroll.documentVisibleRect.minY
    }

    @objc private func moved() {
      guard let scroll, scroll.window != nil, scroll.documentView != nil,
        !scroll.contentView.bounds.isEmpty
      else { return }
      if !finished, let event = NSApp.currentEvent, event.window === scroll.window,
        [.keyDown, .scrollWheel, .leftMouseDragged].contains(event.type)
      {
        finished = true
      }
      guard finished else { return }
      position.offset = scroll.documentVisibleRect.minY
    }

    @objc private func userScrolled() {
      finished = true
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
      if newWindow == nil {
        NotificationCenter.default.removeObserver(
          self, name: NSView.boundsDidChangeNotification, object: scroll?.contentView)
        NotificationCenter.default.removeObserver(
          self, name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        scroll = nil
        finished = false
      }
      super.viewWillMove(toWindow: newWindow)
    }

    // The background and list share an ancestor. Match only a table covering
    // this sidebar, leaving grids and scroll views in other panes untouched.
    private func findList() -> NSScrollView? {
      let center = NSPoint(x: bounds.midX, y: bounds.midY)
      func match(_ view: NSView) -> NSScrollView? {
        guard view.bounds.contains(view.convert(center, from: self)) else { return nil }
        if let scroll = view as? NSScrollView, scroll.documentView is NSTableView { return scroll }
        for child in view.subviews {
          if let result = match(child) { return result }
        }
        return nil
      }
      var ancestor = superview
      while let view = ancestor {
        if let result = match(view) { return result }
        ancestor = view.superview
      }
      return nil
    }
  }
}
