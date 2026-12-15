import Foundation
import Photos
import Testing

@testable import Photo_Export

/// Coverage for the toolbar's "already exported" feedback. Verifies the scope-tagged
/// message, the explicit clearing rules, and the auto-clear timer.
@MainActor
@Suite(.timeLimit(.minutes(2)))
struct EmptyRunMessageTests {
  // MARK: - Test harness

  private func makeTestHarness() async -> (
    ExportManager, FakePhotoLibraryService, FakeExportDestination, ExportRecordStore
  ) {
    let h = await ExportManagerHarness(
      label: "EmptyRunTest", userDefaults: TestScratch.defaults("EmptyRun"))
    return (h.manager, h.photoLib, h.dest, h.store)
  }

  @Test func emptyPhotosScansDoNotClaimCompletedHistory() async {
    let (manager, _, destination, _) = await makeTestHarness()
    defer { destination.cleanup() }
    manager.startExportFavorites()
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage == "No photos or videos to export.")
    manager.startExportAll()
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage == "No photos or videos to export.")
    #expect(manager.progressState.presentation.receipt?.groups.first?.state == .empty)
  }

  @Test func selectedEmptyFoldersCannotClaimCompletedHistory() async {
    let (manager, photos, destination, _) = await makeTestHarness()
    defer { destination.cleanup() }
    photos.collectionTree = ["A", "B"].map { id in
      PhotoCollectionDescriptor(
        id: "folder:\(id)", localIdentifier: id, title: id, kind: .folder,
        pathComponents: [], children: [])
    }
    manager.startExportCollectionsSelection(items: [
      .folder(collectionId: "A"), .folder(collectionId: "B"),
    ])
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage == "No photos or videos to export.")
  }

  @Test func noAlbumsAndNoFavoritesIsDifferentFromCompleteHistory() async {
    let (manager, photos, destination, _) = await makeTestHarness()
    defer { destination.cleanup() }
    manager.startExportAllUserCollections()
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage == "No albums to export.")
    photos.favoritesAssets = [TestAssetFactory.makeAsset(id: "favorite")]
    let placement = ExportPlacement.favorites()
    manager.collectionExportRecordStore.upsertPlacement(placement)
    manager.collectionExportRecordStore.markVariantExported(
      assetId: "favorite", placement: placement, variant: .original, filename: "done.JPG",
      exportedAt: Date())
    manager.startExportAllUserCollections()
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage == "Everything in the selection is already exported.")
  }

  @Test func stopConfirmationCannotCancelReplacementBatch() async throws {
    let (manager, photos, destination, _) = await makeTestHarness()
    defer {
      manager.cancelAndClear()
      destination.cleanup()
    }
    photos.favoritesAssets = [TestAssetFactory.makeAsset(id: "first")]
    manager.queueCoordinator.pause()
    manager.startExportFavorites()
    for task in manager.currentPreparationTasks { await task.value }
    let old = try #require(ExportCommands.Stop(manager))
    #expect(old.remaining(manager) == 1)
    photos.favoritesAssets.append(TestAssetFactory.makeAsset(id: "next"))
    manager.startExportFavorites()
    for task in manager.currentPreparationTasks { await task.value }
    #expect(old.remaining(manager) == 2)
    old.confirm(manager, autoSync: AutoSyncManager())
    let receipt = try #require(manager.progressState.presentation.receipt)
    #expect(receipt.remaining == 2)
    #expect(receipt.groups.map(\.shared) == [0, 1])
    #expect(receipt.groups.allSatisfy { $0.state == .stopped })
    manager.queueCoordinator.pause()
    manager.startExportFavorites()
    for task in manager.currentPreparationTasks { await task.value }
    old.confirm(manager, autoSync: AutoSyncManager())
    #expect(manager.isPaused && manager.queueCount == 2)
    #expect(old.remaining(manager) == nil)
    #expect(manager.progressState.presentation.receipt?.id != receipt.id)
  }

  @Test func staleAutomaticConsentCannotReplaceANewRun() async throws {
    let (manager, photos, destination, _) = await makeTestHarness()
    defer {
      manager.cancelAndClear()
      destination.cleanup()
    }
    photos.favoritesAssets = [TestAssetFactory.makeAsset(id: "photo")]
    func launch() async -> Task<ExportRunSummary, Never> {
      manager.queueCoordinator.pause()
      let task = Task {
        await manager.runExport(
          context: .init(
            source: .autoSync, visibility: .background, scope: .favoritesFull, selection: .edited))
      }
      _ = await observe { manager.isPaused && manager.queueCount == 1 }
      return task
    }
    let first = await launch()
    var called = false
    let consent = try #require(
      ExportCommands.request(manager, store: .collection, label: "Export Favorites") {
        called = true
      })
    manager.cancelAutoSyncRun()
    _ = await first.value
    let second = await launch()
    consent.confirm(manager)
    #expect(!called && manager.manualExportShouldConfirmSupersede)
    let current = try #require(
      ExportCommands.request(manager, store: .collection, label: "Export Favorites") {
        called = true
      })
    destination.canExportNow = false
    current.confirm(manager)
    #expect(!called && manager.manualExportShouldConfirmSupersede)
    manager.cancelAutoSyncRun()
    _ = await second.value
  }

  // MARK: - Empty Export Month

  @Test func startExportMonthSetsMessageWhenAllAssetsAreAlreadyDone() async throws {
    let (manager, photoLib, dest, store) = await makeTestHarness()
    defer { dest.cleanup() }

    let asset = TestAssetFactory.makeAsset(
      id: "done-asset",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 3, day: 15))!)
    photoLib.assetsByYearMonth["2025-3"] = [asset]
    photoLib.resourcesByAssetId["done-asset"] = [
      TestAssetFactory.makeResource(originalFilename: "X.JPG")
    ]
    store.markExported(
      assetId: "done-asset", year: 2025, month: 3, relPath: "2025/03/",
      filename: "X.JPG", exportedAt: Date())

    manager.startExportMonth(year: 2025, month: 3)
    await manager.waitForQueueDrained()

    #expect(manager.emptyRunMessage == "This month is already exported.")
    #expect(manager.totalJobsEnqueued == 0)
  }

  @Test func startExportYearSetsYearScopedMessageWhenAlreadyDone() async throws {
    let (manager, photoLib, dest, store) = await makeTestHarness()
    defer { dest.cleanup() }

    let asset = TestAssetFactory.makeAsset(id: "done-y", creationDate: makeDate(2024, 5, 1))
    photoLib.assetsByYearMonth["2024-5"] = [asset]
    photoLib.resourcesByAssetId["done-y"] = [
      TestAssetFactory.makeResource(originalFilename: "Y.JPG")
    ]
    store.markExported(
      assetId: "done-y", year: 2024, month: 5, relPath: "2024/05/",
      filename: "Y.JPG", exportedAt: Date())

    manager.startExportYear(year: 2024)
    await manager.waitForQueueDrained()

    #expect(manager.emptyRunMessage == "This year is already exported.")
  }

  @Test func startExportAllSetsLibraryScopedMessageWhenAlreadyDone() async throws {
    let (manager, photoLib, dest, store) = await makeTestHarness()
    defer { dest.cleanup() }

    let asset = TestAssetFactory.makeAsset(id: "done-all", creationDate: makeDate(2024, 5, 1))
    photoLib.assetsByYearMonth["2024-5"] = [asset]
    photoLib.resourcesByAssetId["done-all"] = [
      TestAssetFactory.makeResource(originalFilename: "Z.JPG")
    ]
    photoLib.yearCounts = [(year: 2024, count: 1)]
    store.markExported(
      assetId: "done-all", year: 2024, month: 5, relPath: "2024/05/",
      filename: "Z.JPG", exportedAt: Date())

    manager.startExportAll()
    await manager.waitForQueueDrained()

    #expect(manager.emptyRunMessage == "Everything in this destination is already exported.")
  }

  // MARK: - Message NOT set when there is real work

  @Test func startExportMonthDoesNotSetMessageWhenWorkRemains() async throws {
    let (manager, photoLib, dest, _) = await makeTestHarness()
    defer { dest.cleanup() }

    let asset = TestAssetFactory.makeAsset(
      id: "todo-asset",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 4, day: 15))!)
    photoLib.assetsByYearMonth["2025-4"] = [asset]
    photoLib.resourcesByAssetId["todo-asset"] = [
      TestAssetFactory.makeResource(originalFilename: "T.JPG")
    ]

    manager.startExportMonth(year: 2025, month: 4)
    await manager.waitForQueueDrained()

    #expect(manager.emptyRunMessage == nil)
  }

  // MARK: - Clearing rules

  @Test func newStartExportClearsPriorMessage() async throws {
    let (manager, photoLib, dest, store) = await makeTestHarness()
    defer { dest.cleanup() }

    let asset = TestAssetFactory.makeAsset(
      id: "done-1",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 5, day: 15))!)
    photoLib.assetsByYearMonth["2025-5"] = [asset]
    photoLib.resourcesByAssetId["done-1"] = [
      TestAssetFactory.makeResource(originalFilename: "A.JPG")
    ]
    store.markExported(
      assetId: "done-1", year: 2025, month: 5, relPath: "2025/05/",
      filename: "A.JPG", exportedAt: Date())

    manager.startExportMonth(year: 2025, month: 5)
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage != nil)

    let workAsset = TestAssetFactory.makeAsset(
      id: "todo-2",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 6, day: 15))!)
    photoLib.assetsByYearMonth["2025-6"] = [workAsset]
    photoLib.resourcesByAssetId["todo-2"] = [
      TestAssetFactory.makeResource(originalFilename: "B.JPG")
    ]
    manager.startExportMonth(year: 2025, month: 6)
    #expect(manager.emptyRunMessage == nil)
    await manager.waitForQueueDrained()
  }

  @Test func versionSelectionChangeClearsMessage() async throws {
    let (manager, photoLib, dest, store) = await makeTestHarness()
    defer { dest.cleanup() }

    let asset = TestAssetFactory.makeAsset(
      id: "done-sel",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 7, day: 15))!)
    photoLib.assetsByYearMonth["2025-7"] = [asset]
    photoLib.resourcesByAssetId["done-sel"] = [
      TestAssetFactory.makeResource(originalFilename: "S.JPG")
    ]
    store.markExported(
      assetId: "done-sel", year: 2025, month: 7, relPath: "2025/07/",
      filename: "S.JPG", exportedAt: Date())

    manager.startExportMonth(year: 2025, month: 7)
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage != nil)

    manager.versionSelection = .editedWithOriginals
    #expect(manager.emptyRunMessage == nil)
  }

  @Test func cancelAndClearClearsMessage() async throws {
    let (manager, photoLib, dest, store) = await makeTestHarness()
    defer { dest.cleanup() }

    let asset = TestAssetFactory.makeAsset(
      id: "done-cancel",
      creationDate: Calendar.current.date(from: DateComponents(year: 2025, month: 8, day: 15))!)
    photoLib.assetsByYearMonth["2025-8"] = [asset]
    photoLib.resourcesByAssetId["done-cancel"] = [
      TestAssetFactory.makeResource(originalFilename: "C.JPG")
    ]
    store.markExported(
      assetId: "done-cancel", year: 2025, month: 8, relPath: "2025/08/",
      filename: "C.JPG", exportedAt: Date())

    manager.startExportMonth(year: 2025, month: 8)
    await manager.waitForQueueDrained()
    #expect(manager.emptyRunMessage != nil)

    manager.cancelAndClear()
    #expect(manager.emptyRunMessage == nil)
  }

  // MARK: - Helpers

  private func makeDate(_ year: Int, _ month: Int, _ day: Int) -> Date {
    var components = DateComponents()
    components.year = year
    components.month = month
    components.day = day
    return Calendar.current.date(from: components) ?? Date()
  }
}
