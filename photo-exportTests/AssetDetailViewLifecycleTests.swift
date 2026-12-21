import AppKit
import SwiftUI
import Testing

@testable import Photo_Export

/// Exercises SwiftUI's actual task lifecycle with the detail view mounted in a window.
/// The fake holds each image request until the test releases it, so cancellation is
/// observable without depending on a scheduler yield or an image callback race.
@MainActor
struct AssetDetailViewLifecycleTests {
  @MainActor
  private final class Selection: ObservableObject {
    @Published var asset: AssetDescriptor?
    @Published var showsDetail = true

    init(asset: AssetDescriptor) {
      self.asset = asset
    }
  }

  @MainActor
  private struct HostedDetail: View {
    @ObservedObject var selection: Selection
    let photoLibraryManager: PhotoLibraryManager
    let exportRecordStore: ExportRecordStore
    let collectionStore: CollectionExportRecordStore

    var body: some View {
      Group {
        if selection.showsDetail {
          AssetDetailView(asset: selection.asset, placement: .timeline(year: 2025, month: 1))
            .environment(photoLibraryManager)
            .environment(exportRecordStore).environment(collectionStore)
        } else {
          Color.clear
        }
      }
    }
  }

  @Test(.timeLimit(.minutes(2)))
  func switchingSelectionAndRemovingDetailCancelImageRequests() async throws {
    let first = TestAssetFactory.makeAsset(id: "detail-A")
    let second = TestAssetFactory.makeAsset(id: "detail-B")
    let firstGate = AsyncCheckpoint()
    let secondGate = AsyncCheckpoint()
    let cancellations = LockedBox<Set<String>>([])
    let service = FakePhotoLibraryService()
    service.fullImageRequestOverride = { assetId in
      let gate = assetId == first.id ? firstGate : secondGate
      return try await withTaskCancellationHandler {
        await gate.enter()
        try Task.checkCancellation()
        return NSImage(size: NSSize(width: 4, height: 4))
      } onCancel: {
        cancellations.mutate { $0.insert(assetId) }
      }
    }

    let photoLibraryManager = PhotoLibraryManager(overrideService: service)
    let storeRoot = TestScratch.directory("AssetDetailLifecycle")
    let exportRecordStore = ExportRecordStore(baseDirectoryURL: storeRoot)
    await exportRecordStore.configureAndWait(for: "detail-test")
    let collectionStore = CollectionExportRecordStore(baseDirectoryURL: storeRoot)
    await collectionStore.configureAndWait(for: "detail-test")
    let selection = Selection(asset: first)
    let hostingView = NSHostingView(
      rootView: HostedDetail(
        selection: selection, photoLibraryManager: photoLibraryManager,
        exportRecordStore: exportRecordStore, collectionStore: collectionStore))
    let window = NSWindow(
      contentRect: NSRect(x: -10_000, y: -10_000, width: 400, height: 400),
      styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = hostingView
    try await withCleanup {
      window.orderFront(nil)

      try #require(await firstGate.waitForEnter(count: 1))
      selection.asset = second
      try #require(await observe { cancellations.value.contains(first.id) })
      try #require(await secondGate.waitForEnter(count: 1))

      selection.showsDetail = false
      try #require(await observe { cancellations.value.contains(second.id) })
    } cleanup: {
      window.orderOut(nil)
      window.contentView = nil
      window.close()
      exportRecordStore.drainSynchronously()
      collectionStore.drainSynchronously()
      try? FileManager.default.removeItem(at: storeRoot)
      await firstGate.releaseAll()
      await secondGate.releaseAll()
    }
  }
}
