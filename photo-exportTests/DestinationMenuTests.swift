import Foundation
import SwiftUI
import Testing

@testable import Photo_Export

@MainActor @Suite(.timeLimit(.minutes(2)))
struct DestinationMenuTests {
  @Test func commandRechecksAccessAndSyntheticWindowHasNoFalseHistoryWarning() async throws {
    let drive = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("MenuKey"),
      bookmarkSaver: { _ in true }, volumeNotificationCenter: NotificationCenter(),
      validationScopeAcquirer: { _ in true }, validationScopeReleaser: { _ in })
    let root = TestScratch.directory("MenuKey")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try #require(drive.applyFolderSelection(root, decision: .newDestination))
    await drive.waitForValidation()
    let h = await ExportManagerHarness(
      label: "MenuKey", destinationId: try #require(drive.destinationId))
    let window = HostedViewHarness.makeWindow(
      contentRect: NSRect(x: -10000, y: -10000, width: 600, height: 200), styleMask: [.titled])
    defer {
      window.orderOut(nil)
      window.contentView = nil
      window.close()
      h.manager.cancelAndClear()
      drive.clearSelection()
      h.dest.cleanup()
    }
    var sheets = 0
    let allowed = LockedBox(true)
    let action = try #require(
      ImportBackupAction.available(
        drive: drive, manager: h.manager, allowed: { allowed.value }, present: { sheets += 1 }))
    window.contentView = NSHostingView(
      rootView:
        VStack {
          DestinationStatusBanner()
          ImportBackupButton(action: action).keyboardShortcut("i", modifiers: [.command, .shift])
        }
        .environment(h.manager).environmentObject(drive)
        .environment(\.accessibilityEnabled, true)
        .environment(\.isScreenshotMode, true))
    window.orderFront(nil)
    try #require(
      await observe(in: window) {
        NativeViewAccess.button("Import Existing Backup…", in: window) != nil
      })
    let key = try #require(
      NSEvent.keyEvent(
        with: .keyDown, location: .zero, modifierFlags: [.command, .shift], timestamp: 0,
        windowNumber: window.windowNumber, context: nil, characters: "i",
        charactersIgnoringModifiers: "i",
        isARepeat: false, keyCode: 34))
    allowed.mutate { $0 = false }
    #expect(window.performKeyEquivalent(with: key))
    #expect(sheets == 0)
    allowed.mutate { $0 = true }
    #expect(window.performKeyEquivalent(with: key))
    #expect(sheets == 1)
    await h.manager.waitForImportCompletion()
    drive.configureForScreenshotMode()
    window.contentView?.layoutSubtreeIfNeeded()
    #expect(!NativeViewAccess.texts(in: window).contains { $0.contains("history is unavailable") })
    action.callAsFunction()
    #expect(sheets == 1)
  }

  @Test func unknownAndFullAreDifferent() {
    #expect(DestinationVolume(name: "Drive", bytes: nil).space == "Available space unknown")
    #expect(DestinationVolume(name: "Drive", bytes: 0).space == "0 bytes available")
  }

  @Test func delayedResultsAndActionsBelongToOneSelection() async throws {
    let a = TestScratch.directory("MenuA").appending(path: "Backup")
    let b = TestScratch.directory("MenuB").appending(path: "Backup")
    let drive = ExportDestinationManager(
      skipRestore: true, userDefaults: TestScratch.defaults("MenuABA"),
      bookmarkSaver: { _ in true }, volumeNotificationCenter: NotificationCenter(),
      validationScopeAcquirer: { _ in true }, validationScopeReleaser: { _ in })
    drive.restrictFixtureAccess { _ in true }
    defer { drive.clearSelection() }
    for url in [a, b] {
      try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }
    func select(_ url: URL) async throws -> DestinationMenuToken {
      try #require(drive.applyFolderSelection(url, decision: .newDestination))
      await drive.waitForValidation()
      return DestinationMenuToken(drive)
    }
    let first = try await select(a)
    let h = await ExportManagerHarness(label: "Menu", destinationId: try #require(first.id))
    let state = DestinationMenuStatus(drive, h.manager)
    #expect(state.warning == nil)
    #expect(state.importReason == nil)
    let gate = AsyncCheckpoint()
    let lookup = Task {
      await first.read(drive) { _ in
        await gate.enter()
        return 42
      }
    }
    await gate.waitForEnter(count: 1)
    let next = try await select(b)
    #expect(next.root?.lastPathComponent == first.root?.lastPathComponent)
    #expect(next.root?.path != first.root?.path)
    #expect(await next.read(drive) { _ in 55 } == 55)
    let last = try await select(a)
    #expect(first.id == last.id)
    #expect(first != last)
    await gate.releaseAll()
    #expect(await lookup.value == nil)
    #expect(!first.canImport(drive, h.manager))
    #expect(last.canImport(drive, h.manager))
    drive.revalidate()
    #expect(!last.canImport(drive, h.manager))
    #expect(DestinationMenuStatus(drive, h.manager).warning?.contains("Checking") == true)
    await drive.waitForValidation()
    #expect(!last.canImport(drive, h.manager))
  }

  @Test func finderRequiresRecordedLocationAndRejectsChangedPaneOrLinkedFolder() async throws {
    let h = await ExportManagerHarness(label: "MenuFolders")
    let root = h.dest.rootURL
    let place = ExportPlacement.timeline(year: 2025, month: 8)
    let selected = LibrarySelection.timelineMonth(year: 2025, month: 8)
    func current() -> DestinationFolder? {
      DestinationFolder.saved(selected, manager: h.manager, collections: [])
    }
    #expect(current() == nil)
    h.store.markVariantExported(
      assetId: "id", variant: .original, year: 2025, month: 8, relPath: place.relativePath,
      filename: "done.jpg", exportedAt: Date())
    let folder = try #require(current())
    let target = root.appending(path: place.relativePath)
    let fm = FileManager.default
    let fs = h.fileSystem
    #expect(await folder.existing(in: root, fileSystem: fs) == nil)
    #expect(!fm.fileExists(atPath: target.path))
    try fm.createDirectory(at: target, withIntermediateDirectories: true)
    #expect(await folder.existing(in: root, fileSystem: fs)?.path == target.path)
    let gate = AsyncCheckpoint()
    var active = current()
    var opened = false
    let action = Task {
      await folder.show(
        destination: h.dest, current: { active },
        lookup: { _ in
          await gate.enter()
          return target
        },
        open: { _ in
          opened = true
          return true
        })
    }
    await gate.waitForEnter(count: 1)
    active = nil
    await gate.releaseAll()
    #expect(await !action.value)
    #expect(!opened)
    #expect(h.dest.openedScopeURLs == h.dest.closedScopeURLs)
    try fm.removeItem(at: target)
    try fm.createSymbolicLink(at: target, withDestinationURL: h.storeRoot)
    #expect(await folder.existing(in: root, fileSystem: fs) == nil)
  }
}
