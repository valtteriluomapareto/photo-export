import Combine
import Foundation
import Testing

@testable import Photo_Export

/// Phase 0b: `DestinationSafetyMonitor` decides whether the current
/// destination needs a user-confirmation step before AutoSync can run
/// against it. Rule: flag = `hasUserFiles` AND `record stores empty` AND
/// `not previously confirmed`.
@MainActor
struct DestinationSafetyMonitorTests {

  // MARK: - Harness

  private struct Harness {
    let monitor: DestinationSafetyMonitor
    let identitySubject: CurrentValueSubject<DestinationIdentity, Never>
    let recordStore: ExportRecordStore
    let collectionStore: CollectionExportRecordStore
    let confirmationStore: InMemoryDestinationSafetyConfirmationStore
    let storeRoot: URL

    func cleanup() {
      try? FileManager.default.removeItem(at: storeRoot)
    }

    /// Sends a no-drift identity whose stable id tracks the fingerprint id.
    func send(_ fingerprint: DestinationFingerprint) {
      identitySubject.send(
        DestinationIdentity(stableId: fingerprint.id, fingerprint: fingerprint))
    }
  }

  private func makeHarness(scanResult: Bool = false) -> Harness {
    let storeRoot = TestScratch.directory("SafetyMonitor")
    let recordStore = ExportRecordStore(baseDirectoryURL: storeRoot)
    let collectionStore = CollectionExportRecordStore(baseDirectoryURL: storeRoot)
    let confirmationStore = InMemoryDestinationSafetyConfirmationStore()
    let identitySubject = CurrentValueSubject<DestinationIdentity, Never>(.unavailable)
    let scanResultRef = ScanResultRef(value: scanResult)
    let monitor = DestinationSafetyMonitor(
      identityPublisher: identitySubject.eraseToAnyPublisher(),
      exportRecordStore: recordStore,
      collectionExportRecordStore: collectionStore,
      confirmationStore: confirmationStore,
      scanDirectory: { @MainActor in scanResultRef.value }
    )
    return Harness(
      monitor: monitor,
      identitySubject: identitySubject,
      recordStore: recordStore,
      collectionStore: collectionStore,
      confirmationStore: confirmationStore,
      storeRoot: storeRoot
    )
  }

  @MainActor
  private final class ScanResultRef {
    var value: Bool
    init(value: Bool) { self.value = value }
  }

  private func fingerprint(id: String) -> DestinationFingerprint {
    .makeHigh(
      volumeUUIDString: "uuid-\(id)",
      volumeRootPath: nil,
      relativePathFromVolumeRoot: "/\(id)",
      standardizedPath: "/Volumes/\(id)"
    )
  }

  /// Yield enough times for the async-scan `Task` inside `evaluate(for:)`
  /// to schedule, run the closure, and write back to @Published.
  private func settleAsyncScan() async {
    for _ in 0..<3 { await Task.yield() }
  }

  // MARK: - Tests

  @Test func nilFingerprintLeavesFlagClear() async {
    let harness = makeHarness(scanResult: true)
    defer { harness.cleanup() }

    harness.monitor.attach()
    harness.identitySubject.send(.unavailable)
    await settleAsyncScan()

    #expect(harness.monitor.needsSafetyConfirmation == false)
  }

  @Test(.timeLimit(.minutes(2)), arguments: [false, true], [false, true])
  func confirmedWaitsForBothHistories(collectionLast: Bool, switchDestination: Bool) async throws {
    let root = TestScratch.directory("ConfirmedLoading")
    let io = HeldReadIO()
    let timeline = ExportRecordStore(baseDirectoryURL: root, recordLogIO: io)
    let collections = CollectionExportRecordStore(baseDirectoryURL: root, recordLogIO: io)
    defer {
      io.releaseAll()
      timeline.drainSynchronously()
      collections.drainSynchronously()
      try? FileManager.default.removeItem(at: root)
    }
    let fp = fingerprint(id: "confirmed")
    let confirmations = InMemoryDestinationSafetyConfirmationStore()
    try confirmations.confirm(destinationId: fp.id)
    let subject = CurrentValueSubject<DestinationIdentity, Never>(
      DestinationIdentity(stableId: fp.id, fingerprint: fp))
    let snapshot = root.appendingPathComponent(fp.id).appendingPathComponent(
      collectionLast
        ? CollectionExportRecordStore.Constants.snapshotFileName
        : ExportRecordStore.Constants.snapshotFileName)
    io.hold(snapshot)
    timeline.beginConfigure(for: fp.id)
    collections.beginConfigure(for: fp.id)
    let monitor = DestinationSafetyMonitor(
      identityPublisher: subject.eraseToAnyPublisher(), exportRecordStore: timeline,
      collectionExportRecordStore: collections, confirmationStore: confirmations,
      scanDirectory: { @MainActor in
        Issue.record("A confirmed folder should skip the disk scan")
        return true
      })
    monitor.attach()
    if collectionLast {
      await timeline.waitUntilSettled()
    } else {
      await collections.waitUntilSettled()
    }
    try #require(
      await eventually("confirmation evaluated") {
        monitor.verdict.stableId != nil
          || timeline.pendingSettleWaiterCount + collections.pendingSettleWaiterCount > 0
      })
    #expect(monitor.verdict.stableId == nil)
    if switchDestination {
      subject.send(.unavailable)
      await settleAsyncScan()
    }
    io.release(snapshot)
    await timeline.waitUntilSettled()
    await collections.waitUntilSettled()
    await settleAsyncScan()
    #expect(monitor.verdict.stableId == (switchDestination ? nil : fp.id))
    #expect(!monitor.needsSafetyConfirmation)
  }

  @Test(.timeLimit(.minutes(2)))
  func previousConfirmationCannotBeReusedWhileReturningToLoadingHistory() async throws {
    let root = TestScratch.directory("ConfirmedReturn")
    let io = HeldReadIO()
    let timeline = ExportRecordStore(baseDirectoryURL: root, recordLogIO: io)
    let collections = CollectionExportRecordStore(baseDirectoryURL: root)
    defer {
      io.releaseAll()
      timeline.drainSynchronously()
      collections.drainSynchronously()
      try? FileManager.default.removeItem(at: root)
    }
    let first = fingerprint(id: "first")
    let second = fingerprint(id: "second")
    let confirmations = InMemoryDestinationSafetyConfirmationStore()
    try confirmations.confirm(destinationId: first.id)
    try confirmations.confirm(destinationId: second.id)
    await timeline.configureAndWait(for: first.id)
    await collections.configureAndWait(for: first.id)
    let subject = CurrentValueSubject<DestinationIdentity, Never>(
      DestinationIdentity(stableId: first.id, fingerprint: first))
    let monitor = DestinationSafetyMonitor(
      identityPublisher: subject.eraseToAnyPublisher(), exportRecordStore: timeline,
      collectionExportRecordStore: collections, confirmationStore: confirmations,
      scanDirectory: { false })
    monitor.attach()
    try #require(await eventually("initial confirmation") { monitor.verdict.stableId == first.id })
    let snapshot = root.appendingPathComponent(second.id).appendingPathComponent(
      ExportRecordStore.Constants.snapshotFileName)
    io.hold(snapshot)
    timeline.beginConfigure(for: second.id)
    subject.send(DestinationIdentity(stableId: second.id, fingerprint: second))
    try #require(await eventually("waiting on second") { timeline.pendingSettleWaiterCount > 0 })
    timeline.beginConfigure(for: first.id)
    subject.send(DestinationIdentity(stableId: first.id, fingerprint: first))
    try #require(
      await eventually("waiting on first again") { timeline.pendingSettleWaiterCount > 1 })
    #expect(monitor.verdict.stableId == nil)
    io.releaseAll()
    try #require(await eventually("confirmed again") { monitor.verdict.stableId == first.id })
  }

  @Test func alreadyConfirmedDestinationDoesNotFlag() async {
    let harness = makeHarness(scanResult: true)
    defer { harness.cleanup() }
    let fp = fingerprint(id: "dest-A")
    try? harness.confirmationStore.confirm(destinationId: fp.id)

    harness.monitor.attach()
    harness.send(fp)
    await settleAsyncScan()

    #expect(harness.monitor.verdict == .init(stableId: fp.id, needsConfirmation: false))
  }

  @Test func emptyRecordsAndEmptyDirectoryDoesNotFlag() async {
    let harness = makeHarness(scanResult: false)
    defer { harness.cleanup() }
    let fp = fingerprint(id: "dest-C")

    harness.monitor.attach()
    harness.send(fp)
    await settleAsyncScan()

    #expect(harness.monitor.verdict == .init(stableId: fp.id, needsConfirmation: false))
  }

  @Test func emptyRecordsAndNonEmptyDirectoryFlags() async {
    let harness = makeHarness(scanResult: true)
    defer { harness.cleanup() }
    let fp = fingerprint(id: "dest-D")

    harness.monitor.attach()
    harness.send(fp)
    await settleAsyncScan()

    #expect(harness.monitor.needsSafetyConfirmation == true)
  }

  /// Issue #129 recovery backbone: rebuilding records from the destination is
  /// what resolves the "files but no records" prompt. This pins the invariant
  /// the rebuild relies on — once the record store is non-empty, the monitor
  /// reports safe even though the directory still holds user files (the scan is
  /// short-circuited before it runs).
  @Test func recordsPresentDoesNotFlagEvenWithFiles() async {
    let harness = makeHarness(scanResult: true)
    defer { harness.cleanup() }
    let fp = fingerprint(id: "dest-rebuilt")

    // Simulate the post-rebuild world: the import has repopulated the store.
    await harness.recordStore.configureAndWait(for: fp.id)
    harness.recordStore.markVariantExported(
      assetId: "asset-1", variant: .original, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001.JPG", exportedAt: Date())
    harness.recordStore.drainSynchronously()

    harness.monitor.attach()
    harness.send(fp)
    await settleAsyncScan()

    #expect(harness.monitor.verdict == .init(stableId: fp.id, needsConfirmation: false))
  }

  @Test func confirmingCurrentDestinationClearsTheFlag() async {
    let harness = makeHarness(scanResult: true)
    defer { harness.cleanup() }
    let fp = fingerprint(id: "dest-E")

    harness.monitor.attach()
    harness.send(fp)
    await settleAsyncScan()
    #expect(harness.monitor.needsSafetyConfirmation == true)

    harness.monitor.confirmCurrentDestination()

    #expect(harness.monitor.needsSafetyConfirmation == false)
    #expect(harness.confirmationStore.isConfirmed(destinationId: fp.id))
  }

  @Test(.timeLimit(.minutes(2)))
  func staleScanDoesNotOverwriteNewerEvaluation() async throws {
    let storeRoot = TestScratch.directory("SafetyMonitor-stale")
    let recordStore = ExportRecordStore(baseDirectoryURL: storeRoot)
    let collectionStore = CollectionExportRecordStore(baseDirectoryURL: storeRoot)
    let confirmationStore = InMemoryDestinationSafetyConfirmationStore()
    let identitySubject = CurrentValueSubject<DestinationIdentity, Never>(.unavailable)
    let oldScan = AsyncCheckpoint()
    let scanCallsRef = ScanCallsRef()
    let monitor = DestinationSafetyMonitor(
      identityPublisher: identitySubject.eraseToAnyPublisher(),
      exportRecordStore: recordStore,
      collectionExportRecordStore: collectionStore,
      confirmationStore: confirmationStore,
      scanDirectory: { @MainActor in
        scanCallsRef.callCount += 1
        if scanCallsRef.callCount == 1 {
          await oldScan.enter()
          scanCallsRef.oldScanReturned = true
          return true
        }
        return false
      })
    try await withCleanup {
      monitor.attach()
      let old = fingerprint(id: "old")
      let new = fingerprint(id: "new")
      identitySubject.send(DestinationIdentity(stableId: old.id, fingerprint: old))
      try #require(await oldScan.waitForEnter(count: 1))
      identitySubject.send(DestinationIdentity(stableId: new.id, fingerprint: new))
      try #require(
        await eventually("the newer scan finishes") {
          monitor.verdict == .init(stableId: new.id, needsConfirmation: false)
        })
      await oldScan.releaseAll()
      // Both stores are settled, so each `waitUntilSettled()` returns without suspending and
      // the stale evaluation ends in the main-actor turn in which its scan returns.
      try #require(await eventually("the stale scan returns") { scanCallsRef.oldScanReturned })
      #expect(monitor.verdict == .init(stableId: new.id, needsConfirmation: false))
    } cleanup: {
      await oldScan.releaseAll()
      try? FileManager.default.removeItem(at: storeRoot)
    }
  }

  // MARK: - Stable-id keying (#127)

  /// The confirmation must be keyed on the **stable id**, not `fingerprint?.id`. Here the
  /// stable id deliberately differs from the fingerprint id: a destination already confirmed
  /// under the stable id stays safe even though the fingerprint id is unconfirmed. If the
  /// monitor still keyed on `fingerprint?.id`, the unconfirmed fingerprint id plus files
  /// present would (wrongly) flag.
  @Test func evaluationKeysOnStableIdNotFingerprintId() async {
    let harness = makeHarness(scanResult: true)
    defer { harness.cleanup() }
    let stableId = "stable-S"
    let fp = fingerprint(id: "mountA")  // fp.id != stableId
    #expect(fp.id != stableId)
    try? harness.confirmationStore.confirm(destinationId: stableId)

    harness.monitor.attach()
    harness.identitySubject.send(DestinationIdentity(stableId: stableId, fingerprint: fp))
    await settleAsyncScan()

    #expect(harness.monitor.needsSafetyConfirmation == false)
  }

  /// `confirmCurrentDestination()` persists under the stable id, and that confirmation survives
  /// a network-share remount that drifts the fingerprint — no re-prompt on reconnect.
  @Test func confirmationPersistsAcrossRemountDrift() async {
    let harness = makeHarness(scanResult: true)
    defer { harness.cleanup() }
    let stableId = "stable-S"
    let fpMountA = fingerprint(id: "mountA")
    let fpMountB = fingerprint(id: "mountB")  // drifted fingerprint, same destination

    harness.monitor.attach()
    harness.identitySubject.send(
      DestinationIdentity(stableId: stableId, fingerprint: fpMountA))
    await settleAsyncScan()
    #expect(harness.monitor.needsSafetyConfirmation == true)

    harness.monitor.confirmCurrentDestination()
    #expect(harness.confirmationStore.isConfirmed(destinationId: stableId))
    #expect(harness.monitor.needsSafetyConfirmation == false)

    // Remount under a drifted fingerprint but the same stable id — must not re-prompt.
    harness.identitySubject.send(
      DestinationIdentity(stableId: stableId, fingerprint: fpMountB))
    await settleAsyncScan()
    #expect(harness.monitor.needsSafetyConfirmation == false)
  }

  /// Residual tail (#127 migration / #131 recovery): an upgrader whose path id already drifted
  /// gets a *fresh* stable id with an empty record store. With files present and no prior
  /// confirmation, the monitor flags for recovery (rebuild-from-disk) rather than the app
  /// silently re-exporting. The fresh stable id deliberately differs from the fingerprint id.
  @Test func freshlySeededIdWithFilesButNoRecordsFlagsForRecovery() async {
    let harness = makeHarness(scanResult: true)  // files present on disk
    defer { harness.cleanup() }
    let fp = fingerprint(id: "drifted-mount")
    let freshStableId = "fresh-seed-id"
    #expect(fp.id != freshStableId)

    harness.monitor.attach()
    harness.identitySubject.send(
      DestinationIdentity(stableId: freshStableId, fingerprint: fp))
    await settleAsyncScan()

    #expect(harness.monitor.needsSafetyConfirmation == true)
  }

  /// A destination whose history is still loading when its scan finds files is judged on the
  /// loaded history: an existing backup is not flagged, so Auto Export is not blocked, and a
  /// destination whose loaded history is empty is still flagged.
  @Test(.timeLimit(.minutes(2)), arguments: [true, false])
  func historyLoadingDuringTheScanIsJudgedOnceLoaded(hasHistory: Bool) async throws {
    let storeRoot = TestScratch.directory("SafetyMonitor-loading")
    let io = HeldReadIO()
    let recordStore = ExportRecordStore(baseDirectoryURL: storeRoot, recordLogIO: io)
    let collectionStore = CollectionExportRecordStore(baseDirectoryURL: storeRoot, recordLogIO: io)
    let scan = AsyncCheckpoint()
    defer {
      io.releaseAll()
      recordStore.drainSynchronously()
      collectionStore.drainSynchronously()
      try? FileManager.default.removeItem(at: storeRoot)
    }
    let fp = fingerprint(id: "dest-loading")
    if hasHistory {
      await recordStore.configureAndWait(for: fp.id)
      recordStore.markVariantExported(
        assetId: "asset-1", variant: .original, year: 2025, month: 1,
        relPath: "2025/01/", filename: "IMG_0001.JPG", exportedAt: Date())
      try await recordStore.flush()
      await recordStore.configureAndWait(for: nil)
    }

    // The destination is picked: its history starts loading, held at the snapshot read, and
    // the monitor evaluates it once.
    let snapshot = storeRoot.appendingPathComponent(fp.id)
      .appendingPathComponent(ExportRecordStore.Constants.snapshotFileName)
    io.hold(snapshot)
    recordStore.beginConfigure(for: fp.id)
    collectionStore.beginConfigure(for: fp.id)
    try #require(recordStore.state == .loading)
    let monitor = DestinationSafetyMonitor(
      identityPublisher: CurrentValueSubject<DestinationIdentity, Never>(
        DestinationIdentity(stableId: fp.id, fingerprint: fp)
      ).eraseToAnyPublisher(),
      exportRecordStore: recordStore,
      collectionExportRecordStore: collectionStore,
      confirmationStore: InMemoryDestinationSafetyConfirmationStore(),
      scanDirectory: { @MainActor in
        await scan.enter()
        return true
      })
    monitor.attach()

    // The scan finds files while the history is still held.
    try #require(await scan.waitForEnter(count: 1))
    #expect(monitor.verdict.stableId == nil)
    await scan.release()
    #expect(
      await eventually("the evaluation waits for the history or finishes") {
        recordStore.pendingSettleWaiterCount == 1 || monitor.verdict.stableId == fp.id
      })
    #expect(recordStore.state == .loading)
    io.release(snapshot)
    #expect(await eventually("the evaluation finishes") { monitor.verdict.stableId == fp.id })

    #expect(recordStore.state == .ready)
    #expect(recordStore.recordsById.isEmpty == !hasHistory)
    #expect(monitor.needsSafetyConfirmation == !hasHistory)
  }

  /// The stores may switch to the new destination after its check has started: a switch
  /// waits for the previous destination's pending writes. The check still reaches a verdict,
  /// and the previous destination's history never counts as the new one's.
  @Test(.timeLimit(.minutes(2))) func storesSwitchingDuringTheScanStillReachAVerdict()
    async throws
  {
    let storeRoot = TestScratch.directory("SafetyMonitor-switch")
    let recordStore = ExportRecordStore(baseDirectoryURL: storeRoot)
    let collectionStore = CollectionExportRecordStore(baseDirectoryURL: storeRoot)
    await recordStore.configureAndWait(for: "dest-old")
    await collectionStore.configureAndWait(for: "dest-old")
    recordStore.markVariantExported(
      assetId: "asset-1", variant: .original, year: 2025, month: 1,
      relPath: "2025/01/", filename: "IMG_0001.JPG", exportedAt: Date())
    let scan = AsyncCheckpoint()
    let fp = fingerprint(id: "dest-new")
    let monitor = DestinationSafetyMonitor(
      identityPublisher: CurrentValueSubject<DestinationIdentity, Never>(
        DestinationIdentity(stableId: fp.id, fingerprint: fp)
      ).eraseToAnyPublisher(),
      exportRecordStore: recordStore,
      collectionExportRecordStore: collectionStore,
      confirmationStore: InMemoryDestinationSafetyConfirmationStore(),
      scanDirectory: { @MainActor in
        await scan.enter()
        return true
      })
    try await withCleanup {
      monitor.attach()
      try #require(await scan.waitForEnter(count: 1))
      await recordStore.configureAndWait(for: fp.id)
      await collectionStore.configureAndWait(for: fp.id)
      await scan.releaseAll()

      #expect(await eventually("verdict for the new folder") { monitor.verdict.stableId == fp.id })
      #expect(monitor.verdict.needsConfirmation)
    } cleanup: {
      await scan.releaseAll()
      try? await recordStore.flush()
      try? FileManager.default.removeItem(at: storeRoot)
    }
  }

  @MainActor
  private final class ScanCallsRef {
    var callCount: Int = 0
    var oldScanReturned = false
  }
}
