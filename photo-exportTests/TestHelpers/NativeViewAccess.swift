import AppKit

/// Reads the host's real accessibility objects, including SwiftUI's virtual nodes.
@MainActor
enum NativeViewAccess {
  static func elements(in root: AnyObject) -> [AnyObject] {
    var seen: Set<ObjectIdentifier> = []
    var result: [AnyObject] = []
    func visit(_ object: AnyObject) {
      guard seen.insert(ObjectIdentifier(object)).inserted else { return }
      result.append(object)
      // Imported public Objective-C methods work for virtual nodes that do not
      // declare nominal conformance to the full NSAccessibilityProtocol.
      if let children = object.accessibilityChildren?() {
        for child in children { visit(child as AnyObject) }
      }
      if let contents = object.accessibilityContents?() {
        for child in contents { visit(child as AnyObject) }
      }
      if let children = object.accessibilityVisibleChildren?() {
        for child in children { visit(child as AnyObject) }
      }
      if let scroll = object as? NSScrollView, let document = scroll.documentView {
        visit(document)
      }
      if let clip = object as? NSClipView, let document = clip.documentView { visit(document) }
      if let collection = object as? NSCollectionView {
        for item in collection.visibleItems() { visit(item.view) }
      }
      if let view = object as? NSView {
        for child in view.subviews { visit(child) }
      }
    }
    visit(root)
    if let window = root as? NSWindow {
      if let content = window.contentView { visit(content) }
      for item in window.toolbar?.items ?? [] {
        if let view = item.view { visit(view) }
      }
    }
    return result
  }

  static func texts(in root: AnyObject) -> [String] {
    elements(in: root).flatMap { element -> [String] in
      guard let node = element as? NSObject else { return [] }
      // SwiftUI can return attributed text even for an accessibility getter
      // imported as NSString. Read the object before bridging the string.
      func text(_ selector: Selector) -> String? {
        guard node.responds(to: selector),
          let raw = node.perform(selector)?.takeUnretainedValue()
        else { return nil }
        return (raw as? NSAttributedString)?.string ?? (raw as? String)
      }
      var result = [
        text(#selector(NSView.accessibilityLabel)),
        text(#selector(NSView.accessibilityTitle)),
      ].compactMap { $0 }
      if element.accessibilityRole?() == .staticText,
        let value = text(#selector(NSView.accessibilityValue))
      {
        result.append(value)
      }
      return result
    }
  }

  static func containsText(_ text: String, in root: AnyObject) -> Bool {
    texts(in: root).contains(text)
  }

  static func selectedTab(_ title: String, in window: NSWindow) -> Bool {
    let candidates = elements(in: window)
    let selectedRadio = candidates.contains { element in
      guard element.accessibilityRole?() == .radioButton,
        element.accessibilityTitle?() == title || element.accessibilityLabel?() == title
      else { return false }
      let value: (() -> NSNumber?)? = element.accessibilityValue
      return value?()?.boolValue == true
    }
    return selectedRadio
      || candidates.contains {
        ($0 as? NSTabView)?.selectedTabViewItem?.label == title
      }
  }

  static func tabDescriptions(in window: NSWindow) -> String {
    elements(in: window).compactMap { $0 as? NSTabView }.map {
      "selected=\($0.selectedTabViewItem?.label ?? "none"); items=\($0.tabViewItems.map(\.label))"
    }.joined(separator: " | ")
  }

  static func element(_ identifier: String, in window: NSWindow) -> AnyObject? {
    identifiedElements(identifier, in: window).first
  }

  static func identifiedElements(_ identifier: String, in window: NSWindow) -> [AnyObject] {
    elements(in: window).filter {
      guard let actual = $0.accessibilityIdentifier?() else { return false }
      // SwiftUI combines a DisclosureGroup's repeated child identifier on its heading.
      return actual == identifier || actual.hasPrefix(identifier + "-" + identifier)
    }
  }

  static func texts(identifiedBy identifier: String, in window: NSWindow) -> [String] {
    identifiedElements(identifier, in: window).flatMap { texts(in: $0) }
  }

  static func button(_ title: String, in window: NSWindow) -> AnyObject? {
    elements(in: window).first { isButton($0, titled: title) }
  }

  /// A scrollable Form does not list its rows as accessibility children, but hit-testing
  /// its hosting view still reaches each row's real control.
  static func hitTestButton(_ title: String, in window: NSWindow) -> AnyObject? {
    hitTest(in: window) { isButton($0, titled: title) }
  }

  /// Matches the label alone. An asset tile is a container with the button trait, which
  /// macOS 15 exposes as a group and macOS 26 and later as a button.
  static func hitTestElement(labeled label: String, in window: NSWindow) -> AnyObject? {
    hitTest(in: window) { $0.accessibilityLabel?() == label }
  }

  private static func hitTest(in window: NSWindow, where matches: (AnyObject) -> Bool)
    -> AnyObject?
  {
    guard let content = window.contentView else { return nil }
    let frame = window.frame
    let step: CGFloat = 10
    for y in stride(from: frame.maxY - step / 2, to: frame.minY, by: -step) {
      for x in stride(from: frame.minX + step / 2, to: frame.maxX, by: step) {
        let hit = content.accessibilityHitTest(NSPoint(x: x, y: y)) as AnyObject?
        if let hit, matches(hit) { return hit }
      }
    }
    return nil
  }

  private static func isButton(_ element: AnyObject, titled title: String) -> Bool {
    element.accessibilityRole?() == .button
      && (element.accessibilityTitle?() == title || element.accessibilityLabel?() == title)
  }
}
