import AppKit
import SwiftUI
import Testing

@testable import Photo_Export

@MainActor
@Suite(.serialized)
struct AssetDetailPreviewRevisionTests {
  enum Change: CaseIterable { case known, unknown, overflow, coalesced }

  private static func image(_ color: NSColor) -> NSImage {
    let context = CGContext(
      data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 128,
      space: CGColorSpace(name: CGColorSpace.sRGB)!,
      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.setFillColor(color.cgColor)
    context.fill(CGRect(x: 0, y: 0, width: 32, height: 32))
    return NSImage(cgImage: context.makeImage()!, size: NSSize(width: 32, height: 32))
  }

  @MainActor
  private final class Fixture {
    let service = FakePhotoLibraryService()
    let manager: PhotoLibraryManager
    let root = TestScratch.directory("AssetDetailPreviewRevision")
    let timeline: ExportRecordStore
    let collections: CollectionExportRecordStore
    let window: NSWindow
    let replacement = AsyncCheckpoint()
    let counter = BodyInvalidationCounter()
    var requests = 0
    var holdsReplacement = false
    var currentImage = image(.red)

    init() async {
      manager = PhotoLibraryManager(overrideService: service)
      timeline = ExportRecordStore(baseDirectoryURL: root)
      collections = CollectionExportRecordStore(baseDirectoryURL: root)
      await timeline.configureAndWait(for: "test")
      await collections.configureAndWait(for: "test")
      let hosted = NSHostingView(
        rootView: AssetDetailView(
          asset: TestAssetFactory.makeAsset(id: "A"), placement: .timeline(year: 2025, month: 1)
        )
        .environment(manager).environment(timeline).environment(collections)
        .environment(\.accessibilityEnabled, true)
        .environment(\.bodyInvalidationCounter, counter))
      window = NSWindow(
        contentRect: NSRect(x: -10_000, y: -10_000, width: 360, height: 540),
        styleMask: [.borderless], backing: .buffered, defer: false)
      window.isReleasedWhenClosed = false
      window.contentView = hosted
      service.fullImageRequestOverride = { [weak self] _ in
        guard let self else { throw CancellationError() }
        requests += 1
        let image = currentImage
        if holdsReplacement { await replacement.enter() }
        return image
      }
    }

    func show() { window.orderFront(nil) }

    func close() async {
      window.orderOut(nil)
      window.contentView = nil
      window.close()
      await replacement.releaseAll()
      timeline.drainSynchronously()
      collections.drainSynchronously()
      try? FileManager.default.removeItem(at: root)
    }

    var diagnostics: String {
      let rgb = HostedViewHarness.centerColor(of: window).map {
        "RGB=(\($0.redComponent),\($0.greenComponent),\($0.blueComponent))"
      }
      return
        "requests=\(requests), revision=\(manager.thumbnailContentRevision(for: "A")), \(rgb ?? "no pixel")"
    }

    func shows(_ color: NSColor) -> Bool {
      HostedViewHarness.sample(HostedViewHarness.centerColor(of: window), shows: color)
    }

    func invalidate(_ change: Change) {
      switch change {
      case .known: manager.invalidateCache(changedThumbnailAssetIDs: ["A"])
      case .unknown: manager.invalidateCache()
      case .overflow:
        manager.invalidateCache(changedThumbnailAssetIDs: Set((0..<1000).map { "changed-\($0)" }))
      case .coalesced:
        manager.invalidateCache(changedThumbnailAssetIDs: ["A"])
        manager.invalidateCache(changedThumbnailAssetIDs: ["B"])
      }
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: Change.allCases)
  func mountedSameIDEditAndRevertRefreshPixelsWithoutBlanking(change: Change) async throws {
    let f = await Fixture()
    try await withCleanup {
      f.show()
      let initial = await observe { f.shows(.red) }
      try #require(initial, "Initial red preview: \(f.diagnostics)")
      f.currentImage = Self.image(.blue)
      f.holdsReplacement = true
      f.invalidate(change)
      await f.replacement.waitForEnter(count: 1)
      try #require(
        await f.replacement.enteredSoFar > 0,
        "The selected content revision must reach the held replacement: \(f.diagnostics)")
      #expect(f.shows(.red), "Keep the current image while replacement bytes are pending")
      await f.replacement.releaseAll()
      let updated = await observe { f.shows(.blue) }
      try #require(updated, "Edited blue preview after releasing replacement: \(f.diagnostics)")
      let beforeRevert = f.requests
      f.currentImage = Self.image(.red)
      f.manager.invalidateCache(changedThumbnailAssetIDs: ["A"])
      let reverted = await observe { f.requests > beforeRevert && f.shows(.red) }
      #expect(reverted, "Reverted red preview: \(f.diagnostics)")
    } cleanup: {
      await f.close()
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func unrelatedKnownEditRendersWithoutReloadingSelectedImage() async throws {
    let f = await Fixture()
    try await withCleanup {
      f.service.detailsByAssetId["A"] = AssetDetails(
        originalFilename: "Before.JPG", fileSize: 10, resources: [])
      f.show()
      try #require(
        await observe(in: f.window) {
          f.shows(.red) && NativeViewAccess.containsText("Before.JPG", in: f.window)
        })
      let before = f.counter.count(for: "asset-detail-body")
      // Metadata follows the library revision even when the preview's content revision is unchanged.
      f.service.detailsByAssetId["A"] = AssetDetails(
        originalFilename: "After.JPG", fileSize: 10, resources: [])
      f.manager.invalidateCache(changedThumbnailAssetIDs: ["B"])
      try #require(
        await observe(in: f.window) {
          NativeViewAccess.containsText("After.JPG", in: f.window)
        })
      #expect(f.counter.count(for: "asset-detail-body") > before)
      #expect(f.requests == 1)
      #expect(f.shows(.red))
    } cleanup: {
      await f.close()
    }
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true])
  func supersededRevisionCannotPublishBeforeReplacementTaskStarts(fails: Bool) async {
    let loader = AssetDetailImageLoader()
    let service = FakePhotoLibraryService()
    let gate = AsyncCheckpoint()
    var revision = 0
    service.fullImageRequestOverride = { _ in
      await gate.enter()
      if fails { throw CocoaError(.fileReadUnknown) }
      return Self.image(.red)
    }
    let captured = revision
    let old = Task {
      await loader.load(for: "A", using: service, isCurrent: { revision == captured })
    }
    await gate.waitForEnter(count: 1)
    revision += 1
    await gate.releaseAll()
    await old.value  // No new load or Task cancellation to mask a missing revision guard.
    #expect(loader.state.image == nil)
    #expect(loader.state.errorMessage == nil)
    loader.clear()
  }

  @Test(.timeLimit(.minutes(2)))
  func alreadyStaleCallCannotInvalidateAnActiveRequest() async {
    let loader = AssetDetailImageLoader()
    let service = FakePhotoLibraryService()
    let gate = AsyncCheckpoint()
    let red = Self.image(.red)
    var calls = 0
    service.fullImageRequestOverride = { id in
      calls += 1
      if id == "A" { await gate.enter() }
      return red
    }
    let active = Task { await loader.load(for: "A", using: service) }
    await gate.waitForEnter(count: 1)
    await loader.load(for: "stale", using: service, isCurrent: { false })
    #expect(calls == 1)
    #expect(loader.state.assetId == "A")
    #expect(loader.state.isLoading)
    await gate.releaseAll()
    await active.value
    #expect(loader.state.image === red)
  }

  @Test(.timeLimit(.minutes(2)))
  func currentReplacementRetainsImageThenShowsFailureAndCanRecover() async throws {
    let loader = AssetDetailImageLoader()
    let service = FakePhotoLibraryService()
    let gate = AsyncCheckpoint()
    let red = Self.image(.red)
    let blue = Self.image(.blue)
    service.fullImagesByAssetId["A"] = red
    await loader.load(for: "A", using: service)
    service.fullImageRequestOverride = { _ in
      await gate.enter()
      throw NSError(
        domain: "Preview", code: 1, userInfo: [NSLocalizedDescriptionKey: "Preview offline"])
    }
    let replacement = Task { await loader.load(for: "A", using: service) }
    await gate.waitForEnter(count: 1)
    #expect(loader.state.image === red)
    #expect(loader.state.isLoading)
    await gate.releaseAll()
    await replacement.value
    #expect(loader.state.image == nil, "Current error must not be hidden under a retained image")
    #expect(loader.state.errorMessage?.contains("Preview offline") == true)
    #expect(!loader.state.isLoading)
    service.fullImageRequestOverride = { _ in blue }
    await loader.load(for: "A", using: service)
    #expect(loader.state.image === blue)
    #expect(loader.state.errorMessage == nil)
  }
}
