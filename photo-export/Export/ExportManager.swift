import AppKit
import Combine
import Foundation
import Observation
import Photos
import SwiftUI
import os

@Observable
@MainActor
final class ExportManager {
  /// User-facing persistence key for the active version selection.
  static let versionSelectionDefaultsKey = "exportVersionSelection"
  /// Persistence key for the Live Photo paired-video export toggle.
  static let livePhotosPairedExportDefaultsKey = "livePhotosPairedExport"
  /// Persistence key for the videos-subfolder layout setting.
  static let videoLayoutDefaultsKey = "exportVideoLayout"
  static let embedLocationDefaultsKey = "exportEmbedLocation"

  /// How long the "already exported" toolbar message stays visible before it auto-clears.
  /// Long enough to read, short enough that subsequent work doesn't show stale state.
  static let emptyRunMessageDuration: TimeInterval = 6

  struct ExportJob: Equatable {
    let assetLocalIdentifier: String
    /// The placement this job is exporting under. Drives:
    /// - Which on-disk folder the asset lands in (`placement.relativePath`).
    /// - Which record store records the result (timeline → `exportRecordStore`,
    ///   collection kinds → `collectionExportRecordStore`), routed by `RecordStoreRouter`.
    let placement: ExportPlacement
    let request: ExportRequest
    let profile: ExportAssetProfile
    var requirements: Set<ExportVariant> = []
    var recovered = false
    var outputs: Set<ExportVariant>
    var sharedOutputs: Set<ExportVariant> = []
    var retry: RetryTarget?
    var settings: ExportSettingsSnapshot { request.settings }
    var selection: ExportVersionSelection { settings.selection }
    var livePhotosPaired: Bool { settings.livePhotosPaired }
    var videoLayout: ExportVideoLayout { settings.videoLayout }

    init(
      assetLocalIdentifier: String, placement: ExportPlacement, request: ExportRequest,
      asset: AssetDescriptor? = nil
    ) {
      self.assetLocalIdentifier = assetLocalIdentifier
      self.placement = placement
      self.request = request
      self.profile = ExportAssetProfile(asset)
      self.outputs = asset.map { request.settings.outputs(for: $0, at: placement) } ?? []
    }

    /// Year derived from the placement. Defined for timeline jobs; returns `0` for
    /// `.favorites`/`.album`/`.sharedAlbum` placements where year/month is not part of
    /// the on-disk path (the destination uses `placement.relativePath` directly).
    var year: Int { placement.timelineYearMonth?.year ?? 0 }
    var month: Int { placement.timelineYearMonth?.month ?? 0 }
  }

  // MARK: - Export state
  // `isRunning`, `queueCount`, `activeRunContext` and `isPreparingExport` feed
  // `exportRunStatePublisher`. Each is held in an `ObservableCombineBridge` so views track
  // them through Observation while AutoSync keeps `@Published` delivery (see `bridgedWrite`).
  private(set) var isRunning: Bool {
    get { bridgedRead(isRunningBridge, \.isRunning) }
    set { bridgedWrite(isRunningBridge, \.isRunning, newValue) }
  }
  private let isRunningBridge = ObservableCombineBridge(false)
  private(set) var queueCount: Int {
    get { bridgedRead(queueCountBridge, \.queueCount) }
    set { bridgedWrite(queueCountBridge, \.queueCount, newValue) }
  }
  private let queueCountBridge = ObservableCombineBridge(0)
  private(set) var isPaused: Bool = false

  /// Per-asset progress has its own observable owner. Views track only the progress
  /// fields they read; the forwarders below preserve the manager's read surface.
  @ObservationIgnored weak var retryScheduler: AutoSyncManager?
  enum RetryFeedback: String {
    case changed =
      "The issue, export settings or destination changed. Check Export Issues before retrying."
    case running = "Retrying selected files…"
    case stopped = "Retry stopped. Check Export Issues for remaining files."
    case skipped =
      "Retry skipped. The file or album changed, is unavailable or no longer needs this export. Check Export Issues."
    case complete = "Retry complete."
    case failed = "Retry didn’t finish. Check Export Issues."
  }
  private var retryDestination: String?
  private(set) var retryFeedback: RetryFeedback?

  func retryFeedback(for destination: String?) -> RetryFeedback? {
    guard let destination, destination == retryDestination else { return nil }
    return retryFeedback
  }
  let lastExport: LastExportHistory
  @ObservationIgnored private var pendingReceipt: UUID?
  let progressState: ExportProgressState

  /// Forwarders to `progressState`. Read-only at the manager surface so callers that
  /// always treated these as `private(set)` continue to compile; internal writes go
  /// through `progressState.foo = …` directly.
  var totalJobsEnqueued: Int { progressState.totalJobsEnqueued }
  var totalJobsCompleted: Int { progressState.totalJobsCompleted }
  var currentAssetFilename: String? { progressState.currentAssetFilename }
  var renderActivity: RenderActivity? { progressState.renderActivity }
  var emptyRunMessage: String? { progressState.emptyRunMessage }
  var queueWarningMessage: String? { progressState.queueWarningMessage }

  @ObservationIgnored private var emptyRunMessageTask: Task<Void, Never>?

  /// Which variants the pipeline writes for each asset. Persisted to `UserDefaults` so the
  /// choice survives restart and stays globally consistent regardless of destination.
  var versionSelection: ExportVersionSelection {
    get { bridgedRead(versionSelectionBridge, \.versionSelection) }
    set {
      bridgedWrite(versionSelectionBridge, \.versionSelection, newValue)
      userDefaults.set(
        versionSelection.rawValue, forKey: Self.versionSelectionDefaultsKey)
      // The "already exported" copy is scoped to the previous selection — under a new
      // selection the user may have new work, so the message would be misleading.
      clearEmptyRunMessage()
      updateImportSettingsHold()
    }
  }
  private let versionSelectionBridge: ObservableCombineBridge<ExportVersionSelection>

  /// When on, the export pipeline writes JPEG `.edited` variants for
  /// HEIC/HEIF assets by re-encoding via `ImageConverter`. Off by default —
  /// backward-compatible for existing users. Persisted to `UserDefaults` the
  /// same shape as `versionSelection`.
  ///
  /// When flipped on, already-exported HEIC assets become "incomplete" under
  /// `requiredVariants` (which now requires `.edited` for HEIC) and will
  /// re-enqueue on the next manual or auto-export action. The record stores
  /// mirror `convertHEICToJPEG` in their own observable state so view-side
  /// `isExported` queries stay accurate without callers having to thread the
  /// flag.
  var convertHEICToJPEG: Bool {
    get { bridgedRead(convertHEICToJPEGBridge, \.convertHEICToJPEG) }
    set {
      bridgedWrite(convertHEICToJPEGBridge, \.convertHEICToJPEG, newValue)
      userDefaults.set(convertHEICToJPEG, forKey: Self.convertHEICToJPEGDefaultsKey)
      exportRecordStore.convertHEICToJPEG = convertHEICToJPEG
      collectionExportRecordStore.convertHEICToJPEG = convertHEICToJPEG
      // Toggling clears any prior empty-run message: a HEIC-bearing month
      // that previously read "already exported" now has work to do.
      clearEmptyRunMessage()
      updateImportSettingsHold()
    }
  }
  private let convertHEICToJPEGBridge: ObservableCombineBridge<Bool>

  static let convertHEICToJPEGDefaultsKey = "exportConvertHEICToJPEG"

  /// Toolbar/onboarding-friendly view of `versionSelection`. Off ↔ `.edited`, on ↔
  /// `.editedWithOriginals`. Mutations route back through `versionSelection` so
  /// Observation and `UserDefaults` persistence flow through one source.
  var includeOriginals: Bool {
    get { versionSelection == .editedWithOriginals }
    set { versionSelection = newValue ? .editedWithOriginals : .edited }
  }

  /// When on, Live Photos export a paired `.MOV` motion file alongside the
  /// still image (e.g. `IMG_0001.HEIC` + `IMG_0001.MOV`). With `.editedWithOriginals`
  /// also on, edited Live Photos additionally write `_orig.HEIC` + `_orig.MOV`.
  /// Default off — most users want stills-only and the paired video roughly doubles
  /// disk usage for Live-Photo-heavy libraries. Persisted to `UserDefaults` so the
  /// choice survives restart and stays globally consistent regardless of destination.
  /// Snapshotted onto each `ExportJob` at enqueue time (alongside `selection`) so a
  /// mid-run toggle change does not corrupt in-flight work or strand orphans.
  var livePhotosPairedExport: Bool {
    get { bridgedRead(livePhotosPairedExportBridge, \.livePhotosPairedExport) }
    set {
      bridgedWrite(livePhotosPairedExportBridge, \.livePhotosPairedExport, newValue)
      userDefaults.set(livePhotosPairedExport, forKey: Self.livePhotosPairedExportDefaultsKey)
      // The "already exported" copy is scoped to the previous setting — under a new
      // setting the user may have new work, so the message would be misleading.
      clearEmptyRunMessage()
      updateImportSettingsHold()
    }
  }
  private let livePhotosPairedExportBridge: ObservableCombineBridge<Bool>

  /// when `.subfolder`, standalone-video assets land in a `videos/` subfolder
  /// inside the placement (`2026/03/videos/IMG_0002.MOV`) instead of the bare placement
  /// path. Image-mediaType assets — including Live Photos and their paired motion — stay
  /// at the bare path so the still + motion pair isn't split across folders. Default
  /// `.flat` preserves today's layout for existing installs. Snapshotted onto each
  /// `ExportJob` at enqueue time (alongside `selection` / `livePhotosPaired`) so a
  /// mid-run toggle change doesn't split an in-flight asset's variants across
  /// directories.
  ///
  /// Unlike `convertHEICToJPEG` — which pushes into both record stores so view-side
  /// `isExported` queries stay accurate — `videoLayout` does NOT widen
  /// `requiredVariants` (no asset becomes "incomplete" when toggled). Reconcile
  /// correctness instead rides on the per-variant `subfolder` field on
  /// `ExportVariantRecord`. Don't add a store push.
  var videoLayout: ExportVideoLayout {
    didSet {
      userDefaults.set(videoLayout.rawValue, forKey: Self.videoLayoutDefaultsKey)
      // Same rationale as the `livePhotosPairedExport` setter: a layout change can make
      // "already exported" misleading for a future re-export attempt on the same scope.
      clearEmptyRunMessage()
      updateImportSettingsHold()
    }
  }

  /// When on, a photo whose location in Photos differs from its file's is saved with the
  /// location from Photos. Applies to new exports only: files already exported stay complete,
  /// so a change here neither queues work nor wakes Auto Export.
  var embedLocation: Bool {
    didSet { userDefaults.set(embedLocation, forKey: Self.embedLocationDefaultsKey) }
  }

  // MARK: - Import state
  private(set) var isImporting: Bool {
    get { bridgedRead(isImportingBridge, \.isImporting) }
    set { bridgedWrite(isImportingBridge, \.isImporting, newValue) }
  }
  private let isImportingBridge = ObservableCombineBridge<Bool>(false)
  private(set) var importStage: BackupScanner.ImportStage?
  private(set) var importError: String?
  private(set) var previousBackupMissing: Bool {
    get { bridgedRead(previousBackupMissingBridge, \.previousBackupMissing) }
    set { bridgedWrite(previousBackupMissingBridge, \.previousBackupMissing, newValue) }
  }
  private let previousBackupMissingBridge = ObservableCombineBridge<Bool>(false)
  var importResult: ImportReport? {
    didSet { updateImportSettingsHold() }
  }
  /// Changes each time the app starts an import the user didn't open the Import sheet for, so the
  /// library window shows the sheet (progress, result, or why it didn't run).
  private(set) var importSheetRequest: UUID?

  // MARK: - Settings suggested by an import

  /// Settings the imported backup was made with that are off now, for the result sheet to offer.
  var suggestedImportSettings: [DetectedExportSetting] {
    var enabled = Set<DetectedExportSetting.Setting>()
    if includeOriginals { enabled.insert(.originals) }
    if convertHEICToJPEG { enabled.insert(.convertHEIC) }
    if livePhotosPairedExport { enabled.insert(.livePhotoVideos) }
    if videoLayout == .subfolder { enabled.insert(.separateVideos) }
    return DetectedExportSetting.suggestions(
      from: importResult?.detectedSettings ?? [], enabled: enabled)
  }

  /// Turns on the suggested settings, except mixed ones. Settings can't change during an export.
  func useSuggestedImportSettings() {
    guard !hasActiveExportWork else { return }
    for suggestion in suggestedImportSettings where suggestion.result == .on {
      switch suggestion.setting {
      case .originals: includeOriginals = true
      case .convertHEIC: convertHEICToJPEG = true
      case .livePhotoVideos: livePhotosPairedExport = true
      case .separateVideos: videoLayout = .subfolder
      }
    }
  }

  /// Open sheets that show an import's result. Only they can end the hold below, so without one
  /// there is no hold.
  @ObservationIgnored private var importResultSheets: Set<UUID> = []
  /// Auto Export waits, as for a running import, while a sheet offers settings the user hasn't
  /// applied. The result is set before the import ends, so there is no gap in between.
  private let importSettingsHoldBridge = ObservableCombineBridge<Bool>(false)

  func importResultSheetOpened(_ id: UUID) {
    importResultSheets.insert(id)
    updateImportSettingsHold()
  }

  func importResultSheetClosed(_ id: UUID) {
    importResultSheets.remove(id)
    updateImportSettingsHold()
  }

  /// Runs after every change to what it reads. While applying several suggestions, the last one
  /// ends the hold, so Auto Export resumes with all of them on.
  private func updateImportSettingsHold() {
    let hold = !importResultSheets.isEmpty && !suggestedImportSettings.isEmpty
    guard hold != importSettingsHoldBridge.value else { return }
    importSettingsHoldBridge.write(hold) { $0() }
  }

  // MARK: - Awaitable run lifecycle

  /// The `ExportRunContext` of the run currently in flight, or `nil` when idle. Set by
  /// `runExport(context:)`; cleared when the run reaches a terminal state. Callers
  /// observing this property see exactly one transition `nil → context → nil` per
  /// awaitable run; no event is emitted for runs started via the existing fire-and-forget
  /// `start*` methods.
  private(set) var activeRunContext: ExportRunContext? {
    get { bridgedRead(activeRunContextBridge, \.activeRunContext) }
    set { bridgedWrite(activeRunContextBridge, \.activeRunContext, newValue) }
  }
  private let activeRunContextBridge = ObservableCombineBridge<ExportRunContext?>(nil)

  /// Composite run-state observable for AutoSync. Republishes whenever the active
  /// context, the running flag, the queue depth, or the preparation flag changes
  /// — so the fire-and-forget `start*` methods (which never set `activeRunContext`)
  /// register as `isManualActive` from the click: while their scan runs, before any job
  /// is queued, and while the queue processes them. Without `isPreparingExport` in the
  /// tuple, AutoSync could observe `.idle` during a scan and start its own run on top
  /// of a user-initiated export.
  /// Subscribe and request demand on the main actor; off-main adapters such as `.values`
  /// or `flatMap` can otherwise trap in the actor-isolated bridge.
  var exportRunStatePublisher: AnyPublisher<ExportRunState, Never> {
    Publishers.CombineLatest4(
      activeRunContextBridge.publisher, isRunningBridge.publisher,
      queueCountBridge.publisher, isPreparingExportBridge.publisher
    )
    .combineLatest(recovery.held)
    .map { state, holding in
      let (context, isRunning, queueCount, isPreparingExport) = state
      let manualFireAndForget =
        context == nil && (holding || isRunning || queueCount > 0 || isPreparingExport)
      return ExportRunState(
        activeContext: context,
        isManualActive: context?.source == .manual || manualFireAndForget,
        isAutoSyncActive: context?.source == .autoSync
      )
    }
    .removeDuplicates()
    .eraseToAnyPublisher()
  }

  /// Combine publisher for `versionSelection` so AutoSync can subscribe to user
  /// changes (Include Originals toggle). Without this, the reducer would default
  /// to `.edited` regardless of the user's actual setting.
  /// Subscribe and request demand on the main actor; off-main adapters such as `.values`
  /// or `flatMap` can otherwise trap in the actor-isolated bridge.
  var versionSelectionPublisher: AnyPublisher<ExportVersionSelection, Never> {
    versionSelectionBridge.publisher
  }

  /// Combine publisher for `convertHEICToJPEG`. AutoSync subscribes
  /// so flipping the toggle re-triggers a debounced evaluation — HEIC assets
  /// previously skipped as "already exported" become eligible once
  /// `requiredVariants` widens to include `.edited`.
  /// Subscribe and request demand on the main actor; off-main adapters such as `.values`
  /// or `flatMap` can otherwise trap in the actor-isolated bridge.
  var convertHEICToJPEGPublisher: AnyPublisher<Bool, Never> {
    convertHEICToJPEGBridge.publisher
  }

  /// Combine publisher for `livePhotosPairedExport`. `PhotoLibraryManager`
  /// subscribes via `bindLivePhotoDetectionFallback(to:)` so the resource-enumeration
  /// fallback runs only when the user has the toggle on.
  /// Subscribe and request demand on the main actor; off-main adapters such as `.values`
  /// or `flatMap` can otherwise trap in the actor-isolated bridge.
  var livePhotosPairedExportPublisher: AnyPublisher<Bool, Never> {
    livePhotosPairedExportBridge.publisher
  }

  /// Combine publisher for the import flag.
  /// Subscribe and request demand on the main actor; off-main adapters such as `.values`
  /// or `flatMap` can otherwise trap in the actor-isolated bridge.
  var isImportingPublisher: AnyPublisher<Bool, Never> {
    // A "previous backup missing" result holds AutoSync like a running import until the user
    // decides, so nothing is exported into the folder they were just told is wrong.
    isImportingBridge.publisher.combineLatest(
      previousBackupMissingBridge.publisher, importCoordinator.verificationPublisher,
      importSettingsHoldBridge.publisher
    )
    .map { $0 || $1 || $2 || $3 }
    .removeDuplicates()
    .eraseToAnyPublisher()
  }

  /// Emits an `ExportRunSummary` whenever a `runExport(context:)` run reaches a
  /// terminal state. Retained for completion-seam characterization. Fire-and-forget
  /// manual UI actions do not build a run context
  /// or summary and therefore do not emit through this publisher. Their terminal
  /// feedback is published separately through `ExportProgressState.manualSummary`.
  private let completedRunsSubject = PassthroughSubject<ExportRunSummary, Never>()
  /// Terminal summaries are sent synchronously on the main actor.
  var completedRunsPublisher: AnyPublisher<ExportRunSummary, Never> {
    completedRunsSubject.eraseToAnyPublisher()
  }

  /// AutoSync retry-eligibility hook. Closure returns `true` when the
  /// `(assetId, placement, variant)` is eligible to attempt at `now`: no retry
  /// entry exists, or `RetryEntry.isEligibleForAutoSync(now:)` holds. Retry
  /// evaluation belongs at enqueue time.
  ///
  /// `nil` means "no AutoSync retry policy installed"; all variants are
  /// eligible. Manual exports use this default — they never gate on the
  /// AutoSync retry store. Wired by `PhotoExportApp` to forward to
  /// `AutoSyncManager.isAutoSyncEligible`.
  ///
  /// `@MainActor` annotation on the closure type makes the isolation
  /// explicit at the type level — the production wiring reads from
  /// `AutoSyncManager.currentRetryState`, which is `@MainActor`-isolated,
  /// so the closure can only be safely invoked on the main actor. The
  /// `ExportManager` enqueue paths that call it are already `@MainActor`,
  /// so this is a no-op at runtime but prevents future off-main callers
  /// from compiling.
  @ObservationIgnored var autoSyncEligibilityCheck:
    (@MainActor (String, ExportPlacement, ExportVariant, Date) -> Bool)?

  private struct ActiveRunBookkeeping {
    let totalJobsEnqueuedAtStart: Int
    let totalJobsCompletedAtStart: Int
    let continuation: CheckedContinuation<ExportRunSummary, Never>
    /// Variant-failure count accumulated during this run. Bumped from
    /// `recordVariantFailed`. Reported as `ExportRunSummary.failedCount`; a non-zero
    /// value also flips a `.completed` queue-drain finalize to `.failed`.
    var failedCount: Int = 0
    /// Structured per-variant failure detail accumulated during this run.
    /// AutoSync reads `ExportRunSummary.failures` to record into
    /// `AutoSyncRetryState`; the Export Issues UI reads it to group by
    /// category. Mirror of `failedCount` but with full context — count
    /// should equal `failures.count` modulo any legacy sentinel paths.
    var failures: [ExportRunFailureDetail] = []
    /// Asset count skipped at enqueue or before execution by the AutoSync retry-eligibility
    /// gate. Reported on the summary;
    /// the per-variant detail is reconstructable from `AutoSyncRetryState`.
    var skippedCount: Int = 0
    /// Set when the run's scan did not cover its whole scope: a bulk enqueue
    /// threw partway through and the catch block elected to drain the partial
    /// queue, or a scan returned `.unauthorized` because Photos access is
    /// missing. Without this, the natural queue-drain finalize would resolve
    /// the run as `.completed` — and `AutoSyncReducer.coveredScopes` would then
    /// clear the scope's dirty flag, hiding the items the scan never reached
    /// from the next reconciliation pass. The flag flips `finalizeActiveRun`'s
    /// `.completed` to `.failed` so the dirty state survives and the next
    /// change-event-driven debounce retries.
    var incompleteScan: Bool = false
  }
  @ObservationIgnored private var activeRunBookkeeping: ActiveRunBookkeeping?

  private struct ManualRunFeedback {
    let generation: Int
    var failureMessage: String?
  }
  @ObservationIgnored private var manualRunFeedback: ManualRunFeedback?

  /// Whether the export queue is active (has pending/in-flight work).
  let recovery = DriveRecovery()

  var hasActiveExportWork: Bool {
    recovery.isHolding || isRunning || queueCount > 0 || isPreparingExport
  }

  /// Whether the pause/resume toolbar control should accept clicks. Pausing is meaningful
  /// whenever there is work that *would* run — both the run-loop case (`isRunning`) and the
  /// "jobs queued, run loop not started yet" window (`queueCount > 0`) that opens between
  /// `enqueue*` appending jobs and `processQueueIfNeeded()` flipping `isRunning` to true.
  /// Without this, the pause button shows up during the second case but `pause()` no-ops,
  /// leaving the user unable to park a partially-enqueued batch.
  var canTogglePause: Bool {
    !recovery.isHolding && (isRunning || queueCount > 0 || (isPaused && isPreparingExport))
  }

  /// `true` when a manual export action (Export Year, Export Month, Export Folder,
  /// Export Album, toolbar Cmd+E) should present the "Auto Export is running"
  /// supersede confirmation instead of dispatching immediately. The toolbar primary
  /// action and the in-pane `AutoSyncAwareExportButton`s both consult this so they
  /// behave consistently.
  var manualExportShouldConfirmSupersede: Bool {
    activeRunContext?.source == .autoSync
  }

  // MARK: - Dependencies
  private let logger = Logger.app(.exportOperations)
  let photoLibraryService: any PhotoLibraryService
  private let photoKitReader: any PhotoKitReading
  /// Seam for dropping `PhotoLibraryManager`'s long-lived PHAsset cache
  /// between bulk-export iterations. See `PHAssetCacheControlling` for the
  /// memory-watermark backstory.
  private let phAssetCacheControl: any PHAssetCacheControlling
  let exportDestination: any ExportDestination
  let exportRecordStore: ExportRecordStore
  let collectionExportRecordStore: CollectionExportRecordStore
  /// Single place that switches on `ExportPlacement.Kind` for record-store dispatch
  /// (reads, writes, cancellation cleanup, reuse-source lookup). Initialised in `init`
  /// once both stores are bound.
  let recordStoreRouter: RecordStoreRouter
  /// Owns destination URL and filename decisions: stem allocation, `_orig` companion
  /// naming, inherited group stem, unique-filename collision suffixing. Initialised in
  /// `init` against the same `fileSystem` the rest of the pipeline uses.
  let destinationResolver: ExportDestinationResolver
  /// Owns single-variant write path (resource selection, temp/move, reuse-source copy,
  /// rendered-media write, timestamps, record write). Initialised at the end of `init`
  /// once all dependencies + `self` are available.
  ///
  /// IUO because of the `host: self` cycle: `VariantExporter` is constructed with
  /// `host: self` so it can call back for the cancellation seam, UI-state mutations, and
  /// bookkeeping-aware failure recording — but `self` isn't usable until every stored
  /// property has a value. The IUO is assigned at the end of `init` (before init exits)
  /// and never reassigned thereafter; it retires whenever the Host protocol shrinks
  /// to zero callbacks that need `self` (a future refactor task — not load-bearing).
  @ObservationIgnored private(set) var variantExporter: VariantExporter!
  let assetResourceWriter: any AssetResourceWriter
  // `var` rather than `let` so we can rebind it at the end of `init` with a
  // callback that captures `self` weakly. Swift forbids referencing `self`
  // (even weakly) before all stored properties are assigned, so the
  // production renderer is wired in two steps: a provisional no-op
  // callback during initialisation, then a live callback once `self` is
  // ready. Functionally a `let`; the `var` is purely for the init order.
  // DO NOT change this back to `let` without re-examining the closure
  // capture in `init` — the rebind is the whole point.
  @ObservationIgnored private(set) var mediaRenderer: any MediaRenderer
  /// Seam for the HEIC→JPEG conversion path. `VariantExporter` invokes
  /// it through this reference. Defaults to `ProductionImageConverter` (a thin
  /// CoreImage wrapper); tests inject `FakeImageConverter`.
  let imageConverter: any ImageConverter
  private let locationEmbedder: any LocationEmbedding
  let fileSystem: any FileSystemService

  /// True when the **timeline** store is ready to accept writes. Timeline `startExport*`
  /// methods short-circuit when false, preventing the silent-false-success case where the
  /// pipeline would write files to disk while the store's `append` silently no-ops because
  /// `state != .ready` (`.unconfigured`, `.loading`, `.failed` or `.persistenceFailed`).
  /// Views read the same rule through `ManualExportAvailability`, so they disable the control
  /// instead of dropping the click.
  ///
  /// Collection start methods use `canExportCollection` instead. The
  /// two are deliberately independent so a `.failed` collection store does not block
  /// timeline export and vice versa — the disjoint-key-spaces rationale (a failed
  /// favorites export can't corrupt timeline records) extends to the start-side guards.
  var canExportTimeline: Bool {
    exportRecordStore.state == .ready
  }

  /// True when the collection store is ready. Used by the
  /// `startExportFavorites`/`startExportAlbum` start methods.
  var canExportCollection: Bool {
    collectionExportRecordStore.state == .ready
  }

  @ObservationIgnored private let runActivity: any ExportRunActivity
  @ObservationIgnored private let exportMeasurements: ExportMeasurements?
  @ObservationIgnored private var holdsRunActivity = false

  private func beginRunActivityIfNeeded() {
    guard !holdsRunActivity else { return }
    holdsRunActivity = true
    queueCoordinator.beginMeasurementRun(
      automatic: activeRunContext?.source == .autoSync, convertHEICToJPEG: convertHEICToJPEG)
    runActivity.begin()
  }

  private func endRunActivity() {
    guard holdsRunActivity else { return }
    holdsRunActivity = false
    queueCoordinator.endMeasurementRun()
    runActivity.end()
  }

  private func endRunActivityIfIdle() {
    guard activeRunContext == nil, !hasActiveExportWork else { return }
    endRunActivity()
  }

  /// Export scans that have not finished queueing; `isPreparingExport` says whether any exist.
  @ObservationIgnored private(set) var preparationTasks:
    [UUID: (generation: Int, task: Task<Void, Never>)] = [:]
  @ObservationIgnored private var preparationTail: Task<Void, Never>?
  let reservations: ExportReservations

  private enum ScanEnd { case finished, failed }

  #if DEBUG
    @ObservationIgnored var controlSettlingWork: ControlSettlingWork?

    private func trackControlSettlement(of tasks: [Task<Void, Never>]) {
      guard !tasks.isEmpty, let controlSettlingWork else { return }
      controlSettlingWork.track {
        [recordStoreRouter, exportRecordStore, collectionExportRecordStore] in
        for task in tasks { await task.value }
        await recordStoreRouter.waitForCancellationCleanup()
        if exportRecordStore.state == .ready, !exportRecordStore.hasDurableRecords {
          try? await exportRecordStore.flush()
        }
        if collectionExportRecordStore.state == .ready,
          !collectionExportRecordStore.hasDurableRecords
        {
          try? await collectionExportRecordStore.flush()
        }
      }
    }
  #endif

  /// Runs one export scan. Its end is handled only after the preparation flag has dropped,
  /// so AutoSync never sees a resolved run as a manual one and an empty queue finalizes
  /// only once no scan is left. A failed scan still exports what it queued, as an
  /// incomplete run; with nothing queued it resolves an active run as `.failed`.
  @discardableResult
  private func trackPreparation(
    request: ExportRequest, priority: TaskPriority? = nil,
    operation: @escaping @MainActor () async -> ScanEnd
  ) -> Task<Void, Never> {
    beginRunActivityIfNeeded()
    progressState.requests = exportRequests
    let gen = request.generation
    let id = request.id
    let previous = preparationTail
    let task = Task(priority: priority) { [weak self] in
      await previous?.value
      guard self?.isCurrent(gen) == true else { return }
      let end = await operation()
      guard let self else { return }
      self.progressState.beginSourceUpdates()
      defer { self.progressState.endSourceUpdates() }
      if self.isCurrent(gen) {
        request.finishScan(failed: end == .failed)
        self.finishRetryIfReady(request)
      }
      self.preparationTasks[id] = nil
      let preparing = !self.preparationTasks.isEmpty
      if !preparing {
        self.preparationTail = nil
        self.reservations.finishScanning()
      }
      if self.isCurrent(gen), !preparing, self.pendingJobs.isEmpty, !self.isRunning {
        self.captureReceipt()
      }
      if self.isPreparingExport != preparing { self.isPreparingExport = preparing }
      if self.isCurrent(gen) { self.progressState.queue.preparing = preparing }
      if self.isCurrent(gen) {
        if end == .failed, self.pendingJobs.isEmpty {
          if self.activeRunContext != nil {
            self.finalizeActiveRun(result: .failed, cancelReason: nil)
          }
          // An earlier writer may have parked while this scan was outstanding.
          // Let the idle queue finish only after preserving the failure above.
          if self.isPaused && !preparing { self.processQueueIfNeeded() }
        } else {
          if end == .failed { self.activeRunBookkeeping?.incompleteScan = true }
          self.processQueueIfNeeded()
        }
      }
      self.progressState.flushPresentation()
      self.finishManualFeedbackIfReady(generation: gen)
      self.endRunActivityIfIdle()
    }
    preparationTail = task
    preparationTasks[id] = (gen, task)
    if !isPreparingExport { isPreparingExport = true }
    if isCurrent(gen) {
      progressState.beginSourceUpdates()
      defer { progressState.endSourceUpdates() }
      progressState.flushPresentation()
      progressState.queue = .init(
        id: request.batchID, destination: request.root, automatic: request.source == .autoSync,
        preparing: true, paused: isPaused, writing: isRunning)
    }
    return task
  }

  // MARK: - Internals

  /// Owns `pendingJobs`, `isProcessing`, `currentTask`, the per-placement queue
  /// counters, and the drain loop. ExportManager forwards `pendingJobs` and the control
  /// calls (`pause`, `resume`, `processQueueIfNeeded`). Synchronous sinks in `init` update the
  /// manager's bridged running/depth values, tracked pause flag and progress-state
  /// counters, preserving the UI reads and AutoSync's named publisher contract.
  ///
  /// IUO for the same `host: self` cycle as `variantExporter` (see that property above)
  /// — `self` must be fully initialized before the coordinator can hold it as Host.
  @ObservationIgnored private(set) var queueCoordinator: ExportQueueCoordinator!

  /// Owns the Import Existing Backup flow. `isImporting`,
  /// `importStage` and `importError` on this manager are sink-driven mirrors of the coordinator's
  /// publishers (same shape as the queue coordinator mirrors). `importResult` stays
  /// writable on the manager because external callers (test code) sometimes reset it
  /// directly; the coordinator writes through `Host.setImportResult`.
  @ObservationIgnored private(set) var importCoordinator: ImportCoordinator!
  @ObservationIgnored private var importCancellables: Set<AnyCancellable> = []
  @ObservationIgnored private var queueCancellables: Set<AnyCancellable> = []

  var pendingJobs: ArraySlice<ExportJob> { queueCoordinator.pendingJobs }

  @ObservationIgnored private(set) var currentJobAssetId: String?
  @ObservationIgnored private(set) var currentJobVariant: ExportVariant?
  /// The placement of the job currently in flight. Set in `processNext()` *before*
  /// `currentJobAssetId` and retained between adjacent jobs, so any
  /// cancellation cleanup that observes `currentJobAssetId` is guaranteed to see the
  /// matching placement. Used by both the `cancelAndClear` and run-loop catch-block
  /// cleanup paths to route the `removeVariant` call to the correct store via
  /// `placement.kind`.
  ///
  /// The observable storage lives on `progressState`. Sidebar activity is published
  /// through the coordinator's month-specific snapshots. This forwarder keeps write sites in
  /// the manager unchanged. `private(set)` preserves the pre-extraction surface —
  /// only the manager (and a `setCurrentJob` / `clearCurrentJobIdentifiers` it
  /// owns) may mutate the in-flight placement.
  private(set) var currentJobPlacement: ExportPlacement? {
    get { progressState.currentJobPlacement }
    set { progressState.currentJobPlacement = newValue }
  }
  /// Forwarder to `queueCoordinator.generation`. Cancellation storage belongs
  /// to the queue coordinator; this computed property
  /// preserves `manager.generation` as a stable read surface for tests and
  /// in-module callers.
  var generation: Int { queueCoordinator.generation }
  /// True while any export scan has not finished queueing, single-scope or bulk. Part of
  /// `hasActiveExportWork` and `exportRunStatePublisher`, so Import and Auto Export wait
  /// from the click, not from the first queued job.
  private(set) var isPreparingExport: Bool {
    get { bridgedRead(isPreparingExportBridge, \.isPreparingExport) }
    set { bridgedWrite(isPreparingExportBridge, \.isPreparingExport, newValue) }
  }
  private let isPreparingExportBridge = ObservableCombineBridge(false)
  /// Backing store for `versionSelection`. Mirrors the injected-`UserDefaults`
  /// pattern used by `ExportDestinationManager` so tests can hand a per-suite
  /// instance and stop sharing `UserDefaults.standard` across concurrently-running
  /// `@MainActor` test suites, avoiding preference races without suite serialization.
  private let userDefaults: UserDefaults

  init(
    photoLibraryService: any PhotoLibraryService,
    photoKitReader: (any PhotoKitReading)? = nil,
    exportDestination: any ExportDestination,
    exportRecordStore: ExportRecordStore,
    collectionExportRecordStore: CollectionExportRecordStore,
    assetResourceWriter: any AssetResourceWriter = ProductionAssetResourceWriter(),
    mediaRenderer: (any MediaRenderer)? = nil,
    imageConverter: any ImageConverter = ProductionImageConverter(),
    locationEmbedder: any LocationEmbedding = ProductionLocationEmbedder(),
    fileSystem: any FileSystemService = FileIOService(),
    phAssetCacheControl: any PHAssetCacheControlling = NoOpPHAssetCacheControl(),
    backupDirectoryReader: any BackupDirectoryReading = ProductionBackupDirectoryReader(),
    runActivity: (any ExportRunActivity)? = nil,
    exportMeasurements: ExportMeasurements? = nil,
    progressClock: (any AutoSyncClock)? = nil,
    lastExport: LastExportHistory? = nil,
    destinationIO: any DestinationIOExecuting = DestinationIO(),
    userDefaults: UserDefaults
  ) {
    self.reservations = ExportReservations(clock: progressClock)
    self.lastExport = lastExport ?? LastExportHistory()
    self.progressState = ExportProgressState(clock: progressClock)
    self.userDefaults = userDefaults
    self.runActivity = runActivity ?? SystemExportRunActivity()
    self.exportMeasurements =
      exportMeasurements ?? ExportMeasurements.fromArguments(ProcessInfo.processInfo.arguments)
    self.photoLibraryService = photoLibraryService
    self.photoKitReader = photoKitReader ?? PhotoLibraryServiceReader(service: photoLibraryService)
    self.exportDestination = exportDestination
    self.exportRecordStore = exportRecordStore
    self.phAssetCacheControl = phAssetCacheControl
    // Required, like `userDefaults`, so no caller falls back to the real
    // `<App Support>/<bundleId>/ExportRecords/` store or `.standard` defaults by omission.
    self.collectionExportRecordStore = collectionExportRecordStore
    self.recordStoreRouter = RecordStoreRouter(
      timelineStore: self.exportRecordStore,
      collectionStore: self.collectionExportRecordStore)
    self.assetResourceWriter = assetResourceWriter
    self.imageConverter = imageConverter
    self.locationEmbedder = locationEmbedder
    self.fileSystem = fileSystem
    self.destinationResolver = ExportDestinationResolver(fileSystem: fileSystem)
    // Provisional renderer — gives `self.mediaRenderer` a value so all
    // stored properties are initialised before we capture `self` below.
    if let mediaRenderer {
      self.mediaRenderer = mediaRenderer
    } else {
      self.mediaRenderer = ProductionMediaRenderer { _ in }
    }
    let versionSelection: ExportVersionSelection
    if let raw = userDefaults.string(forKey: Self.versionSelectionDefaultsKey),
      let saved = ExportVersionSelection(rawValue: raw)
    {
      versionSelection = saved
    } else {
      versionSelection = .edited
    }
    self.versionSelectionBridge = ObservableCombineBridge(versionSelection)
    // Seed the persisted settings without running their setter side effects. The explicit
    // store synchronization below also handles unset boolean defaults, which read as false.
    let livePhotosPairedExport = userDefaults.bool(forKey: Self.livePhotosPairedExportDefaultsKey)
    self.livePhotosPairedExportBridge = ObservableCombineBridge(livePhotosPairedExport)
    if let raw = userDefaults.string(forKey: Self.videoLayoutDefaultsKey),
      let saved = ExportVideoLayout(rawValue: raw)
    {
      self.videoLayout = saved
    } else {
      self.videoLayout = .flat
    }
    self.embedLocation = userDefaults.bool(forKey: Self.embedLocationDefaultsKey)
    let convertHEICToJPEG = userDefaults.bool(forKey: Self.convertHEICToJPEGDefaultsKey)
    self.convertHEICToJPEGBridge = ObservableCombineBridge(convertHEICToJPEG)
    self.exportRecordStore.convertHEICToJPEG = convertHEICToJPEG
    self.collectionExportRecordStore.convertHEICToJPEG = convertHEICToJPEG
    // `self` is fully initialised now — rebind the default renderer with
    // a callback that routes render activity back to `renderActivity`.
    if mediaRenderer == nil {
      self.mediaRenderer = ProductionMediaRenderer { @Sendable [weak self] activity in
        Task { @MainActor [weak self] in
          self?.progressState.renderActivity = activity
        }
      }
    }
    // Coordinator is constructed first so it can be injected into VariantExporter
    // and ImportCoordinator. Both reach the cancellation seam (generation /
    // isCurrent / throwIfCancelledOrStale) through this reference rather than
    // through their Host protocols.
    self.queueCoordinator = ExportQueueCoordinator(
      host: self,
      measurements: self.exportMeasurements,
      watchdogEnabled: ExportRunWatchdog.isEnabled(
        arguments: ProcessInfo.processInfo.arguments,
        preferenceEnabled: userDefaults.bool(forKey: "exportWatchdogEnabled")))
    self.variantExporter = VariantExporter(
      host: self,
      queueCoordinator: self.queueCoordinator,
      destinationResolver: self.destinationResolver,
      recordStoreRouter: self.recordStoreRouter,
      assetResourceWriter: self.assetResourceWriter,
      mediaRenderer: self.mediaRenderer,
      imageConverter: self.imageConverter,
      locationEmbedder: self.locationEmbedder,
      fileSystem: self.fileSystem,
      exportDestination: self.exportDestination, destinationIO: destinationIO)
    // Mirror the coordinator's published queue state onto ExportManager so existing
    // `manager.isRunning` / `.queueCount` / etc. readers and the AutoSync
    // `exportRunStatePublisher` keep emitting from the same source. Sinks fire
    // synchronously on the `@MainActor` since both objects are MainActor-bound.
    self.queueCoordinator.$isRunning
      .sink { [weak self] running in
        guard let self else { return }
        self.isRunning = running
        self.progressState.queue.writing = running
        if !running { self.exportDestination.resetDirectoryResolution() }
        self.progressState.flushPresentation()
      }
      .store(in: &queueCancellables)
    self.queueCoordinator.$isPaused
      .sink { [weak self] in
        self?.isPaused = $0
        self?.progressState.queue.paused = $0
        self?.progressState.flushPresentation()
      }
      .store(in: &queueCancellables)
    self.queueCoordinator.$queueCount
      .sink { [weak self] count in
        guard let self else { return }
        self.queueCount = count
        self.progressState.nextRequestID = count > 0 ? self.pendingJobs.first?.request.id : nil
        self.progressState.nextPlacement = count > 0 ? self.pendingJobs.first?.placement : nil
      }
      .store(in: &queueCancellables)
    self.queueCoordinator.$totalJobsEnqueued
      .sink { [weak self] in self?.progressState.totalJobsEnqueued = $0 }
      .store(in: &queueCancellables)
    self.queueCoordinator.$totalJobsCompleted
      .sink { [weak self] in self?.progressState.totalJobsCompleted = $0 }
      .store(in: &queueCancellables)
    self.importCoordinator = ImportCoordinator(
      host: self, queueCoordinator: self.queueCoordinator,
      backupDirectoryReader: backupDirectoryReader)
    self.importCoordinator.$isImporting
      .sink { [weak self] in self?.isImporting = $0 }
      .store(in: &importCancellables)
    self.importCoordinator.$importStage
      .sink { [weak self] in self?.importStage = $0 }
      .store(in: &importCancellables)
    self.importCoordinator.$importError
      .sink { [weak self] in self?.importError = $0 }
      .store(in: &importCancellables)
    self.importCoordinator.$previousBackupMissing
      .sink { [weak self] in self?.previousBackupMissing = $0 }
      .store(in: &importCancellables)
  }

  // MARK: - Observation bridge
  //
  // Computed bridge properties register with the macro's registrar. A changing write
  // notifies Observation before synchronous Combine delivery and storage. Equal writes
  // still reach Combine subscribers while leaving Observation readers unchanged.

  private func bridgedRead<Value>(
    _ bridge: ObservableCombineBridge<Value>, _ keyPath: KeyPath<ExportManager, Value>
  ) -> Value {
    access(keyPath: keyPath)
    return bridge.value
  }

  private func bridgedWrite<Value>(
    _ bridge: ObservableCombineBridge<Value>, _ keyPath: KeyPath<ExportManager, Value>,
    _ newValue: Value
  ) {
    bridge.write(newValue) { withMutation(keyPath: keyPath, $0) }
  }

  // MARK: - Lifetime contract
  //
  // `AppCore` owns `ExportManager` for the entire
  // app lifetime, so a pending `runExport` continuation effectively cannot outlive the
  // process. Tests must call `cancelAndClear()` (or `interruptForDestinationUnavailable()`)
  // during teardown to resolve any active run before the harness drops its reference —
  // otherwise the `CheckedContinuation` will trap when deallocated unresumed. There is
  // no `deinit`-side cleanup because reaching @MainActor state from a nonisolated
  // deinit would require `MainActor.assumeIsolated`, which itself traps off-main, and
  // resolving the trap with weak references is not possible (continuation is a value
  // type that cannot be `weak`-referenced).

  // MARK: - Public API
  /// UI selection routing only; admission and click-time snapshots stay in start*.
  func startExport(selection: LibrarySelection) {
    switch selection {
    case .timelineYear(let year): startExportYear(year: year)
    case .timelineMonth(let year, let month): startExportMonth(year: year, month: month)
    case .favorites: startExportFavorites()
    case .album(let id): startExportAlbum(collectionId: id)
    case .sharedAlbum(let id): startExportSharedAlbum(collectionId: id)
    case .folder(let id): startExportFolder(folderId: id)
    }
  }

  /// Current or most recently settled batch, in submission order. UI refresh stays
  /// on ExportProgressState's existing coalesced presentation path.
  @ObservationIgnored private(set) var exportRequests: [ExportRequest] = []

  func destinationID(for store: ExportRequest.Store) -> String? {
    store == .timeline ? exportRecordStore.destinationId : collectionExportRecordStore.destinationId
  }

  private func ownsDestination(_ request: ExportRequest) -> Bool {
    (recovery.original?.verifiable != true
      || recovery.original?.matches(exportDestination.recoveryFolder) == true)
      && request.root == exportDestination.selectedFolderURL
      && request.destinationID == destinationID(for: request.store)
  }

  /// Empty and failed scans also need this check. They may never enqueue a job.
  private func ownsRequest(_ request: ExportRequest) -> Bool {
    guard isCurrent(request.generation) else { return false }
    guard ownsDestination(request) else {
      interruptForDestinationUnavailable()
      return false
    }
    return true
  }

  private func checkRequest(_ request: ExportRequest) throws {
    try Task.checkCancellation()
    guard ownsRequest(request) else { throw CancellationError() }
  }

  private func canStartExport(in scope: ExportRequest.Store, logTag: String) -> Bool {
    guard !recovery.isHolding else { return false }
    guard activeRunContext?.source != .autoSync || !hasActiveExportWork else { return false }
    guard !isImporting else {
      logger.warning("\(logTag, privacy: .private) ignored: import in progress")
      return false
    }
    guard !previousBackupMissing, !importCoordinator.requiresHistoryCheck else {
      logger.warning(
        "\(logTag, privacy: .private) ignored: waiting for a decision about the export folder")
      return false
    }
    let ready = scope == .timeline ? canExportTimeline : canExportCollection
    guard ready else {
      let state =
        scope == .timeline
        ? String(describing: exportRecordStore.state)
        : String(describing: collectionExportRecordStore.state)
      logger.error(
        "\(logTag, privacy: .private) ignored: \(String(describing: scope), privacy: .private) store state=\(state, privacy: .private) (need .ready)"
      )
      return false
    }
    return true
  }

  /// Call after entry-specific bulk/empty-input rejection, before the first await.
  private func prepareExport(
    in store: ExportRequest.Store, selectionOverride: ExportVersionSelection?
  ) -> ExportRequest {
    if !hasActiveExportWork && !queueCoordinator.isProcessing && pendingJobs.isEmpty {
      // A synchronous idle observer can submit work before didDrainQueue.
      captureReceipt()
      if retryFeedback != .running { retryFeedback = nil }
      exportRequests.removeAll()
      recovery.original = exportDestination.recoveryFolder
      clearQueueWarningMessage()
    }
    let request = ExportRequest(
      batchID: exportRequests.first?.batchID ?? activeRunContext?.runId ?? UUID(),
      submission: exportRequests.count, source: activeRunContext?.source ?? .manual,
      generation: generation, store: store,
      destinationID: destinationID(for: store), root: exportDestination.selectedFolderURL,
      settings: ExportSettingsSnapshot(manager: self, selectionOverride: selectionOverride))
    exportRequests.append(request)
    pendingReceipt = request.batchID
    clearEmptyRunMessage()
    // A previous scan can still own the batch with an empty queue.
    if !isPreparingExport && !isRunning && !queueCoordinator.isProcessing && pendingJobs.isEmpty {
      resetProgressCounters()
    }
    return request
  }

  @discardableResult
  func retryFailures(_ targets: [RetryTarget]) -> Bool {
    retryDestination = targets.first?.issue.destinationId
    guard !targets.isEmpty, !hasActiveExportWork, activeRunContext == nil,
      targets.allSatisfy({ $0.isCurrent() })
    else {
      retryFeedback = .changed
      return false
    }
    retryFeedback = .running
    var seen: Set<ExportIssue.Key> = []
    for target in targets where seen.insert(target.issue.id).inserted {
      startSingleScopeExport(
        in: target.store, scope: "retry",
        title: "Retry · \(target.issue.scopeLabel) · \(target.issue.variantLabel)",
        alreadyDoneMessage: "This file is already saved.",
        failureMessage: "Couldn’t retry this file.", retryIssue: target.issue
      ) { manager, request in
        let asset = await manager.photoKitReader.readAsset(
          id: target.issue.assetId, livePhotosPaired: request.settings.livePhotosPaired)
        try manager.checkRequest(request)
        guard let asset, target.isCurrent(), target.accepts(asset.descriptor) else {
          manager.skipRetry()
          request.admit(jobs: 0, alreadyComplete: 0, deferred: 1)
          return .alreadyComplete
        }
        var job = ExportJob(
          assetLocalIdentifier: target.issue.assetId, placement: target.placement,
          request: request, asset: asset.descriptor)
        job.outputs = [target.variant]
        job.retry = target
        manager.admit([job], request: request, scanned: 1, deferred: 0, previouslyShared: 0)
        return .enqueued(1)
      }
    }
    return true
  }

  private func skipRetry() {
    noteManualPreparationFailure(RetryFeedback.skipped.rawValue)
  }

  /// Settings describes only the selected retries. Appended exports share the
  /// queue summary but cannot delay or change the result of those attempts.
  private func finishRetryIfReady(_ request: ExportRequest) {
    guard retryFeedback == .running, request.retryIssue != nil,
      request.destinationID == retryDestination, request.batchID == exportRequests.first?.batchID
    else { return }
    let targets = exportRequests.lazy.filter { $0.retryIssue != nil }
    guard targets.allSatisfy({ !$0.scanning && $0.remainingCount == 0 && !$0.interrupted })
    else { return }
    if targets.contains(where: { $0.failedCount > 0 || $0.incompleteScan }) {
      retryFeedback = .failed
    } else {
      retryFeedback = targets.contains(where: { $0.deferredCount > 0 }) ? .skipped : .complete
    }
  }

  func startExportMonth(year: Int, month: Int) {
    guard canStartExport(in: .timeline, logTag: "startExportMonth") else { return }
    startSingleScopeExport(
      in: .timeline, scope: "month", title: "\(MonthFormatting.name(for: month)) \(String(year))",
      alreadyDoneMessage: "This month is already exported.",
      failureMessage: "Could not scan this month. Try exporting again."
    ) { manager, request in
      try await manager.enqueueMonth(year: year, month: month, request: request)
    }
  }

  func startExportYear(year: Int) {
    guard canStartExport(in: .timeline, logTag: "startExportYear") else { return }
    startSingleScopeExport(
      in: .timeline, scope: "year", title: String(year),
      alreadyDoneMessage: "This year is already exported.",
      failureMessage: "Could not scan this year. Try exporting again."
    ) { manager, request in
      try await manager.enqueueYear(year: year, request: request)
    }
  }

  /// Admission and Month's queued-resume path run before this shared preparation.
  /// Wrapper closures capture scope identifiers; only the owned task promotes the manager.
  private func startSingleScopeExport(
    in store: ExportRequest.Store,
    selectionOverride: ExportVersionSelection? = nil,
    scope: String, title: String, alreadyDoneMessage: String, failureMessage: String,
    retryIssue: ExportIssue? = nil,
    enqueue:
      @escaping @MainActor (ExportManager, ExportRequest) async throws
      -> EnqueueOutcome
  ) {
    let request = prepareExport(in: store, selectionOverride: selectionOverride)
    request.title = title
    request.retryIssue = retryIssue
    request.usesPlacementTitle = scope == "album" || scope == "shared-album"
    trackPreparation(request: request) { [weak self] in
      guard let self, self.ownsRequest(request) else { return .finished }
      do {
        let outcome = try await enqueue(self, request)
        guard self.ownsRequest(request) else { return .finished }
        if outcome == .alreadyComplete && request.deferredCount == 0 && request.sharedCount == 0
          && !request.incompleteScan
        {
          self.setEmptyRunMessage(
            request.historyCount == 0 ? "No photos or videos to export." : alreadyDoneMessage)
        }
        return .finished
      } catch {
        guard self.ownsRequest(request) else { return .finished }
        self.handleScanFailure(failureMessage, scope: scope, error: error)
        return .failed
      }
    }
  }

  /// Returns the enqueue task so callers can await its completion independently
  /// of the queue drain. Ignoring the handle preserves fire-and-forget dispatch.
  @discardableResult
  func startExportAll(selectionOverride: ExportVersionSelection? = nil) -> Task<Void, Never>? {
    guard canStartExport(in: .timeline, logTag: "startExportAll") else { return nil }
    let request = prepareExport(in: .timeline, selectionOverride: selectionOverride)
    request.title = "Timeline"
    let gen = request.generation
    return runBulkExportTask(
      request: request,
      logTag: "startExportAll",
      partialScanWarning: "Couldn't list every year. Continuing with the photos already queued.",
      body: { [weak self] in
        guard let self else { return .stale }
        let allYears = try self.photoLibraryService.availableYears()
        let result = try await self.runBulkEnqueueLoop(items: allYears, generation: gen) { year in
          try await self.enqueueYear(
            year: year, request: request)
        }
        return result.completed
          ? .completed(
            result.totals,
            zeroEnqueueMessage: request.historyCount == 0
              ? "No photos or videos to export."
              : "Everything in this destination is already exported."
          )
          : .stale
      }
    )
  }

  /// Outcome of an enqueue scan over a month, year, or library. Either real work was
  /// queued, every asset in scope is already done, or the Photos library is not
  /// accessible and we cannot scan at all (the latter is a defensive case — the export
  /// button is gated on `isAuthorized` in the UI, so users should not reach this path).
  private enum EnqueueOutcome: Equatable {
    case enqueued(Int)
    case alreadyComplete
    case unauthorized
  }

  /// Multi-select bulk export across an arbitrary mix of years and months on the
  /// timeline. Caller supplies the normalized buckets from `TimelineSelectionBuckets`
  /// — year supersedes month-in-same-year is already applied. Each item runs through
  /// the existing `enqueueYear` / `enqueueMonth` helper so dedup against the record
  /// store is shared with the single-select paths.
  func startExportTimelineSelection(
    years: [Int],
    months: [TimelineSelectionBuckets.TimelineMonth],
    selectionOverride: ExportVersionSelection? = nil
  ) {
    guard canStartExport(in: .timeline, logTag: "startExportTimelineSelection") else { return }
    if years.isEmpty && months.isEmpty {
      setEmptyRunMessage("No timeline items selected.")
      return
    }
    let request = prepareExport(in: .timeline, selectionOverride: selectionOverride)
    let count = years.count + months.count
    request.title =
      count > 2
      ? "\(count) Timeline selections"
      : (years.map(String.init)
        + months.map {
          "\(MonthFormatting.name(for: $0.month)) \(String($0.year))"
        }).joined(separator: ", ")
    let gen = request.generation
    runBulkExportTask(
      request: request,
      logTag: "startExportTimelineSelection",
      partialScanWarning:
        "Couldn't scan every item in the selection. Continuing with the photos already queued.",
      body: { [weak self] in
        guard let self else { return .stale }
        let yearsResult = try await self.runBulkEnqueueLoop(items: years, generation: gen) { year in
          try await self.enqueueYear(
            year: year, request: request)
        }
        guard yearsResult.completed else { return .stale }
        let monthsResult = try await self.runBulkEnqueueLoop(
          items: months, generation: gen, startingFrom: yearsResult.totals
        ) { m in
          try await self.enqueueMonth(
            year: m.year, month: m.month, request: request)
        }
        return monthsResult.completed
          ? .completed(
            monthsResult.totals,
            zeroEnqueueMessage: request.historyCount == 0
              ? "No photos or videos to export."
              : "Everything in the selection is already exported.")
          : .stale
      }
    )
  }

  // MARK: - Collection start methods

  /// Starts an export of the user's Favorites. Routes through the resolver so the
  /// placement is the canonical `collections:favorites`. Gated on
  /// `canExportCollection`; the timeline store's state is not consulted (collection and
  /// timeline exports are independent under the disjoint-key-spaces rationale).
  func startExportFavorites(selectionOverride: ExportVersionSelection? = nil) {
    guard canStartExport(in: .collection, logTag: "startExportFavorites") else { return }
    startSingleScopeExport(
      in: .collection, selectionOverride: selectionOverride,
      scope: "favorites", title: "Favorites", alreadyDoneMessage: "Favorites are already exported.",
      failureMessage: "Could not scan Favorites. Try exporting again."
    ) { manager, request in
      try await manager.enqueueCollection(
        selection: .favorites, request: request)
    }
  }

  /// Collections sidebar surfaces. AutoSync passes `selectionOverride` so a scheduled
  /// run honours the AutoSync version selection regardless of the current UI toggle.
  func startExportAllAlbums(selectionOverride: ExportVersionSelection? = nil) {
    startCollectionBulkExport(
      .allAlbums, logTag: "startExportAllAlbums", emptyMessage: "No albums to export.",
      allDoneMessage: "All albums in this destination are already exported.",
      partialScanWarning: "Couldn't list every album. Continuing with the photos already queued.",
      selectionOverride: selectionOverride)
  }

  /// Batch action for every iCloud shared album. Used by Auto Export's
  /// `.sharedAlbums` scope and any future "Export All Shared Albums" UI surface.
  /// Mirrors `startExportAllAlbums` but routes through the `.sharedAlbum` placement
  /// kind so each batch member writes to `Collections/Shared Albums/<title>/` at
  /// reduced fidelity (one downscaled JPEG per asset).
  func startExportAllSharedAlbums(selectionOverride: ExportVersionSelection? = nil) {
    startCollectionBulkExport(
      .allSharedAlbums, logTag: "startExportAllSharedAlbums",
      emptyMessage: "No shared albums to export.",
      allDoneMessage: "All shared albums in this destination are already exported.",
      partialScanWarning: "Couldn't list every album. Continuing with the photos already queued.",
      selectionOverride: selectionOverride)
  }

  /// Starts an export of every user album under a single folder, recursively. Each
  /// descendant album resolves to its own `ExportPlacement` exactly as if the user had
  /// opened the album individually and clicked Export Album — folders are not their own
  /// placements, they only group children, and `pathComponents` on each album already
  /// encodes the parent folder hierarchy in the on-disk path.
  func startExportFolder(folderId: String) {
    startCollectionBulkExport(
      .folder(folderId: folderId), logTag: "startExportFolder",
      emptyMessage: "This folder has no albums to export.",
      allDoneMessage: "All albums in this folder are already exported.",
      partialScanWarning: "Couldn't list every album. Continuing with the photos already queued.")
  }

  /// Starts an export of an explicit list of user albums by `collectionLocalIdentifier`.
  /// Drives the multi-select tile flow in `FolderContentView`: the caller computes the
  /// union of selected album ids (expanding any selected subfolders to their descendant
  /// albums) and passes the deduplicated list here.
  func startExportAlbums(collectionIds: [String], folders: [PhotoCollectionDescriptor] = []) {
    var seen = Set<String>()
    let deduped = collectionIds.filter { seen.insert($0).inserted }
    startCollectionBulkExport(
      .explicitIds(deduped, folders), logTag: "startExportAlbums",
      emptyMessage: "No albums in selection.",
      allDoneMessage: "All selected albums are already exported.",
      partialScanWarning: "Couldn't list every album. Continuing with the photos already queued.")
  }

  /// Resolves folder membership inside the owned preparation, independently of display caches.
  func startExportCollectionsSelection(items: Set<LibrarySelection>) {
    startCollectionBulkExport(
      .selection(items), logTag: "startExportCollectionsSelection",
      emptyMessage: "No photos or videos to export.",
      allDoneMessage: "Everything in the selection is already exported.",
      partialScanWarning:
        "Couldn't scan every item in the selection. Continuing with the photos already queued.")
  }

  /// Includes Favorites and every current user album, leaving shared albums explicit.
  func startExportAllUserCollections() {
    startCollectionBulkExport(
      .allUserCollections, logTag: "startExportCollectionsSelection",
      emptyMessage: "Everything in the selection is already exported.",
      allDoneMessage: "Everything in the selection is already exported.",
      partialScanWarning:
        "Couldn't scan every item in the selection. Continuing with the photos already queued.")
  }

  /// Accumulates the result of one or more `runBulkEnqueueLoop` passes so the
  /// outer `runBulkExportTask` can decide whether to surface an "already done"
  /// message after a clean run. `sawUnauthorized` is sticky — once any iteration
  /// reports it, suppress the empty-run message because the user genuinely
  /// can't tell whether all their items are done or simply unreachable.
  private struct BulkExportTotals: Equatable {
    var totalEnqueued: Int = 0
    var sawUnauthorized: Bool = false
  }

  /// A completed body carries its zero-work feedback; the shared task publishes it
  /// only when no jobs were enqueued and no scope was unauthorized. Stale bodies do
  /// not publish. `trackPreparation` retains queue/finalization ownership.
  private enum BulkExportOutcome {
    case completed(BulkExportTotals, zeroEnqueueMessage: String)
    case stale
  }

  /// Owns task scaffolding for timeline bulk starts and the collection bulk driver:
  /// the preparation task, the zero-work message, and the failure
  /// handling on throw (a queue warning when jobs already landed; `trackPreparation`
  /// then drains them as an incomplete run, or resolves an empty run as failed). An
  /// unauthorized item does not throw; its scan sets `incompleteScan` itself,
  /// so the drain after a completed body still resolves `.failed`.
  ///
  /// Callers supply just (a) the bulk-loop body that does the enqueue work
  /// and returns `BulkExportOutcome`, and (b) the partial-scan warning used
  /// when the body throws after partial progress.
  ///
  /// The body checks `gen` after each await to protect its enqueue work.
  /// This wrapper independently checks ownership before starting and after the
  /// body returns or throws. Stale tasks must not clean up a replacement run;
  /// the cancellation/supersession path has already cleared their old state.
  @discardableResult
  private func runBulkExportTask(
    request: ExportRequest,
    logTag: String,
    partialScanWarning: String,
    body: @escaping @MainActor () async throws -> BulkExportOutcome
  ) -> Task<Void, Never> {
    return trackPreparation(request: request, priority: .utility) { [weak self] in
      guard let self, self.ownsRequest(request) else { return .finished }
      do {
        let outcome = try await body()
        guard self.ownsRequest(request) else { return .finished }
        if case .completed(let totals, let zeroEnqueueMessage) = outcome,
          totals.totalEnqueued == 0 && !totals.sawUnauthorized && request.deferredCount == 0
            && request.sharedCount == 0
            && !request.incompleteScan
        {
          self.setEmptyRunMessage(zeroEnqueueMessage)
        }
        return .finished
      } catch {
        guard self.ownsRequest(request) else { return .finished }
        self.logger.error(
          "\(logTag, privacy: .private) failed: \(String(describing: error), privacy: .private)"
        )
        self.noteManualPreparationFailure(
          "Some requested photos could not be scanned. Try exporting again.")
        // Jobs already queued still export, under a warning.
        if !self.pendingJobs.isEmpty { self.setQueueWarningMessage(partialScanWarning) }
        return .failed
      }
    }
  }

  /// Drives one homogeneous enqueue loop with generation-aware cancellation.
  /// Each iteration calls `enqueue(item)` and merges the result into the
  /// returned totals. `completed == false` means the loop bailed early on a
  /// stale `isCurrent(gen)` check; the caller should propagate as
  /// `BulkExportOutcome.stale`. Multi-bucket dispatchers chain multiple
  /// passes by feeding the prior pass's totals into `startingFrom`.
  private func runBulkEnqueueLoop<Item>(
    items: [Item],
    generation gen: Int,
    startingFrom seed: BulkExportTotals = .init(),
    enqueue: @MainActor (Item) async throws -> EnqueueOutcome
  ) async throws -> (totals: BulkExportTotals, completed: Bool) {
    var totals = seed
    for item in items {
      // Drop the previous iteration's PHAsset cache before starting the
      // next. Bounds peak cache footprint at one iteration's fetch rather
      // than the cumulative timeline/album sweep.
      phAssetCacheControl.forgetPHAssetCache()
      // Yield so WindowServer pings interleave during long bulk enqueues;
      // without it a 282-album fan-out registers as unresponsive.
      await Task.yield()
      let outcome = try await enqueue(item)
      guard isCurrent(gen) else { return (totals, false) }
      switch outcome {
      case .enqueued(let count): totals.totalEnqueued += count
      case .alreadyComplete: break
      case .unauthorized: totals.sawUnauthorized = true
      }
    }
    return (totals, true)
  }

  /// All collection bulk entry points resolve into the same ordered target loop.
  private enum CollectionBulkSource {
    case selection(Set<LibrarySelection>)
    case allUserCollections
    case allAlbums
    case allSharedAlbums
    case folder(folderId: String)
    case explicitIds([String], [PhotoCollectionDescriptor])
  }

  private func startCollectionBulkExport(
    _ source: CollectionBulkSource, logTag: String, emptyMessage: String,
    allDoneMessage: String, partialScanWarning: String,
    selectionOverride: ExportVersionSelection? = nil
  ) {
    guard canStartExport(in: .collection, logTag: logTag) else { return }
    if case .selection(let items) = source, items.isEmpty, isPreparingExport { return }
    let request = prepareExport(in: .collection, selectionOverride: selectionOverride)
    switch source {
    case .allUserCollections: request.title = "Favorites and Albums"
    case .allAlbums: request.title = "Albums"
    case .allSharedAlbums: request.title = "Shared Albums"
    case .selection(let items): request.title = "\(items.count) selected collections"
    case .folder: request.title = "Folder"
    case .explicitIds(let ids, _):
      request.title = ids.count == 1 ? "Album" : "\(ids.count) selected albums"
      request.usesPlacementTitle = ids.count == 1
    }
    let gen = request.generation
    runBulkExportTask(
      request: request, logTag: logTag, partialScanWarning: partialScanWarning,
      body: { [weak self] in
        guard let self else { return .stale }
        let tree: [PhotoCollectionDescriptor]
        if case .explicitIds = source {
          tree = []
        } else {
          tree = try await self.photoLibraryService.loadCollectionTree()
          try self.checkRequest(request)
        }
        switch source {
        case .folder(let id):
          request.includeFolders(in: tree, selected: [.folder(collectionId: id)])
        case .selection(let items): request.includeFolders(in: tree, selected: items)
        case .allUserCollections, .allAlbums: request.includeFolders(in: tree, selected: nil)
        case .explicitIds(_, let folders): request.includeFolders(in: folders, selected: nil)
        case .allSharedAlbums: break
        }
        let targets: [LibrarySelection]
        switch source {
        case .selection(let items):
          let buckets = CollectionsSelectionBuckets.normalize(items) { folderId in
            guard let folder = PhotoCollectionDescriptor.findFolder(id: folderId, in: tree)
            else {
              request.markIncomplete()
              self.noteManualPreparationFailure("A selected folder no longer exists.")
              return []
            }
            return PhotoCollectionDescriptor.albumLocalIds(under: folder)
          }
          targets =
            (buckets.includesFavorites ? [.favorites] : [])
            + buckets.albumIds.map { .album(collectionId: $0) }
            + buckets.sharedAlbumIds.map { .sharedAlbum(collectionId: $0) }
        case .allUserCollections:
          targets =
            [.favorites]
            + PhotoCollectionDescriptor.albumLocalIds(in: tree).map { .album(collectionId: $0) }
        case .allAlbums:
          targets = PhotoCollectionDescriptor.albumLocalIds(in: tree).map {
            .album(collectionId: $0)
          }
        case .allSharedAlbums:
          targets = PhotoCollectionDescriptor.sharedAlbumLocalIds(in: tree).map {
            .sharedAlbum(collectionId: $0)
          }
        case .folder(let folderId):
          guard let folder = PhotoCollectionDescriptor.findFolder(id: folderId, in: tree) else {
            request.markIncomplete()
            self.noteManualPreparationFailure("That folder no longer exists.")
            self.setEmptyRunMessage("That folder no longer exists.")
            return .completed(.init(), zeroEnqueueMessage: emptyMessage)
          }
          request.title = folder.title.isEmpty ? "Untitled folder" : folder.title
          targets = PhotoCollectionDescriptor.albumLocalIds(under: folder).map {
            .album(collectionId: $0)
          }
        case .explicitIds(let ids, _):
          targets = ids.map { .album(collectionId: $0) }
        }
        let result = try await self.runBulkEnqueueLoop(items: targets, generation: gen) { target in
          try await self.enqueueCollection(selection: target, request: request)
        }
        if case .allUserCollections = source, targets == [.favorites],
          request.admittedCount == 0, request.alreadyCompleteCount == 0, result.completed
        {
          return .completed(result.totals, zeroEnqueueMessage: "No albums to export.")
        }
        return result.completed
          ? .completed(
            result.totals,
            zeroEnqueueMessage: targets.isEmpty
              ? emptyMessage
              : (request.historyCount == 0 ? "No photos or videos to export." : allDoneMessage))
          : .stale
      }
    )
  }

  /// Starts an export of a single iCloud shared album. Mirrors `startExportAlbum` but
  /// drives the `.sharedAlbum` enqueue branch so the resolved placement lands under
  /// `Collections/Shared Albums/`. Shared albums are excluded from "Export All Albums"
  /// and have their own single and batch entry points.
  func startExportSharedAlbum(collectionId: String) {
    guard canStartExport(in: .collection, logTag: "startExportSharedAlbum") else { return }
    startSingleScopeExport(
      in: .collection, scope: "shared-album", title: "Shared Album",
      alreadyDoneMessage: "This shared album is already exported.",
      failureMessage: "Could not scan this shared album. Try exporting again."
    ) { manager, request in
      try await manager.enqueueCollection(
        selection: .sharedAlbum(collectionId: collectionId), request: request)
    }
  }

  /// Starts an export of a single user album by `collectionLocalIdentifier`.
  func startExportAlbum(collectionId: String) {
    guard canStartExport(in: .collection, logTag: "startExportAlbum") else { return }
    startSingleScopeExport(
      in: .collection, scope: "album", title: "Album",
      alreadyDoneMessage: "This album is already exported.",
      failureMessage: "Could not scan this album. Try exporting again."
    ) { manager, request in
      try await manager.enqueueCollection(
        selection: .album(collectionId: collectionId), request: request)
    }
  }

  /// Resolves the placement for a collection selection and enqueues every asset that
  /// isn't already `.done` for that placement. Mirrors `enqueueMonth` on the timeline
  /// side; the only differences are the placement source (resolver vs synthetic
  /// `.timeline(...)`), the fetch scope, and the record-store the existence check
  /// reads from.
  @discardableResult
  private func enqueueCollection(
    selection: LibrarySelection,
    request: ExportRequest
  ) async throws -> EnqueueOutcome {
    let gen = request.generation
    let settings = request.settings
    try checkRequest(request)
    guard photoLibraryService.isAuthorized else {
      request.markIncomplete()
      return unauthorizedScan()
    }

    // Resolve the placement. For `.album` and `.sharedAlbum`, the resolver needs the
    // collection tree to find the descriptor and any colliding siblings; for
    // `.favorites` the resolver returns a fixed placement.
    let collections: [PhotoCollectionDescriptor]
    let scope: PhotoFetchScope
    switch selection {
    case .favorites:
      collections = []
      scope = .favorites
    case .album(let id):
      collections = try await photoLibraryService.loadCollectionTree()
      try throwIfCancelledOrStale(gen)
      scope = .album(collectionId: id)
    case .sharedAlbum(let id):
      collections = try await photoLibraryService.loadCollectionTree()
      try throwIfCancelledOrStale(gen)
      scope = .sharedAlbum(collectionId: id)
    case .timelineYear(let year), .timelineMonth(let year, _):
      throw ExportPlacementResolver.ResolutionError.timelineYearNotResolvable(year: year)
    case .folder(let id):
      throw ExportPlacementResolver.ResolutionError.folderNotResolvable(collectionId: id)
    }
    let existingPlacements = collectionExportRecordStore.placements
      .values.map { $0 }
    let resolver = ExportPlacementResolver()
    let placement = try resolver.placement(
      for: selection,
      collections: collections,
      existingPlacements: Array(existingPlacements)
    )

    if request.usesPlacementTitle { request.title = placement.displayName }
    var skippedCount = 0
    var shared = 0
    let (newJobs, scannedCount) = try await planAssetsProgressively(
      in: scope, placement: placement, request: request
    ) { assets in
      ExportJobPlanner.plan(
        assets: assets, placement: placement, request: request,
        onComplete: { asset, placement in
          if reservations.overlaps(asset, at: placement, request: request) { shared += 1 }
        },
        isExported: {
          collectionExportRecordStore.isExported(
            asset: $0, placement: placement, settings: settings)
        },
        shouldSkipForRetry: { asset, placement, _ in
          skipForAutoSyncRetry(
            asset: asset, placement: placement, settings: settings, skippedCount: &skippedCount)
        })
    }
    try checkRequest(request)
    // Placement metadata is needed only when writing records. Avoid an unacknowledged
    // metadata append on the empty-queue completion path; real jobs flush it before IO.
    if !newJobs.isEmpty {
      try await collectionExportRecordStore.withMutationAdmission {
        try checkRequest(request)
        collectionExportRecordStore.upsertPlacement(placement)
      }
      try checkRequest(request)
    }
    admit(
      newJobs, request: request, scanned: scannedCount, deferred: skippedCount,
      previouslyShared: shared)
    try throwIfCancelledOrStale(gen)
    logger.info(
      "Enqueued \(newJobs.count) assets for export to \(placement.relativePath, privacy: .private)"
    )
    return newJobs.isEmpty ? .alreadyComplete : .enqueued(newJobs.count)
  }

  func cancelAndClear(destinationChanged: Bool = true) {
    if !destinationChanged && recovery.reason == .settling {
      recovery.stopRequested = true
      return
    }
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    logger.info(
      "Cancelling current export and clearing queue (destination changed: \(destinationChanged))")
    if destinationChanged {
      retryFeedback = nil
      retryDestination = nil
      importCoordinator.clearPreviousBackupMissing()
    }
    teardownActiveWork()
    finalizeActiveRun(result: .cancelled, cancelReason: .userCancelled)
  }

  /// After manual-export confirmation, supersede the automatic run so the manual
  /// action owns the queue. The incomplete run must not clear dirty work; AutoSync
  /// re-evaluates after manual work drains.
  /// See docs/reference/auto-export-behavior.md#run-ownership-and-presentation.
  func supersedeForManualRun() {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    logger.info("Superseding active auto-sync run for manual export")
    teardownActiveWork()
    finalizeActiveRun(result: .superseded, cancelReason: .supersededByManualRun)
  }

  /// The user turned Auto Export off: stop the AutoSync run in progress through the same
  /// teardown as Cancel. Synchronous and idempotent. Manual exports and legacy `start*`
  /// work are left alone, so the guard is on the run's source, not on AutoSync's fan-out:
  /// after `supersedeForManualRun()` a manual export can already be active while the old
  /// fan-out task still exists, and `cancelAndClear()` would stop that manual export.
  func cancelAutoSyncRun() {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    guard activeRunContext?.source == .autoSync else { return }
    logger.info("Auto Export turned off; cancelling the automatic run")
    teardownActiveWork()
    finalizeActiveRun(result: .cancelled, cancelReason: .userCancelled)
  }

  /// Drive-unmount equivalent of `cancelAndClear()`. Stops starting new jobs and clears
  /// in-memory pending work, but resolves the active run as transient
  /// (`cancelReason: .destinationUnavailable`) rather than user-cancelled. AutoSync keeps
  /// the run's pending work because the result is not `.completed`; it resumes when the
  /// destination snapshot reports the drive available again, not from the cancel reason.
  ///
  /// Same cleanup as `cancelAndClear` apart from the cancel reason, with one difference:
  /// when nothing is running, the last manual summary stays. A run that stopped because
  /// the destination couldn't be reached is often followed by the unmount notification,
  /// and that must not erase the explanation. During active work the feedback is cleared
  /// as before. The summary has no `stoppedBy`: this path is the unmount, not a failure
  /// the export stopped on. An in-flight `PHAssetResourceManager.writeData` may still
  /// complete or fail because there is no cancellation plumbing for that path — the
  /// in-flight write will surface as a transient failure on the next reconciliation.
  func interruptForDestinationUnavailable() {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    logger.info("Interrupting current export — destination unavailable")
    if recovery.isHolding {
      if recovery.reason != .settling && recovery.reason != .ejecting && recovery.reason != .ejected
      {
        recovery.show(.offline)
      }
      return
    }
    if parkManualQueue(.offline) { return }
    let isIdle = activeRunContext == nil && !hasActiveExportWork && manualRunFeedback == nil
    let keptSummary = isIdle ? progressState.manualSummary : nil
    let notice =
      isIdle ? progressState.notice : stopNotice("Export interrupted · Folder unavailable")
    teardownActiveWork(keepDetails: true)
    progressState.manualSummary = keptSummary
    progressState.notice = notice
    finalizeActiveRun(result: .interrupted, cancelReason: .destinationUnavailable)
  }

  private var canParkManualQueue: Bool {
    activeRunContext == nil && recovery.original != nil && !recovery.isHolding
      && exportRequests.first?.destinationID != nil && hasActiveExportWork
  }

  @discardableResult
  func parkManualQueue(_ reason: DriveRecovery.Reason) -> Bool {
    guard canParkManualQueue else { return false }
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    recovery.hold(reason)
    let ticket = recovery.ticket
    var tasks = preparationTasks.values.map(\.task)
    if let currentTask = queueCoordinator.currentTask { tasks.append(currentTask) }
    for task in tasks { task.cancel() }
    queueCoordinator.park()
    if let id = currentJobAssetId, let placement = currentJobPlacement,
      let variant = currentJobVariant
    {
      recordStoreRouter.removeInProgressVariant(assetId: id, placement: placement, variant: variant)
    }
    clearCurrentJobIdentifiers()
    clearRenderActivity()
    for request in exportRequests where request.scanning { request.finishScan(failed: true) }
    preparationTasks.removeAll()
    preparationTail = nil
    isPreparingExport = false
    progressState.queue.preparing = false
    progressState.queue.held = true
    reservations.finishScanning()
    endRunActivity()
    recovery.settlement = Task { [weak self] in
      for task in tasks { await task.value }
      guard let self else { return }
      await self.variantExporter.waitForFinalCommit(onWait: nil)
      await self.recordStoreRouter.waitForCancellationCleanup()
      guard self.recovery.ticket == ticket else { return }
      // Include completed requests here. Their writes must settle before parking.
      let stores = Set(self.exportRequests.map(\.store)).filter {
        $0 == .timeline ? self.canExportTimeline : self.canExportCollection
      }
      do {
        try await self.flushRecoveryHistory(stores)
      } catch {
        guard self.recovery.ticket == ticket else { return }
        self.finishParking(.history)
        return
      }
      guard self.recovery.ticket == ticket else { return }
      self.finishParking(reason)
    }
    return true
  }

  private func finishParking(_ reason: DriveRecovery.Reason) {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    if reason != .history, let job = pendingJobs.first,
      job.request.outstandingOutputs?.isEmpty == true
    {
      let effects = ExportJobEffects()
      effects.wrote = job.request.committedAsset == job.assetLocalIdentifier
      effects.adopted = !effects.wrote
      job.request.settle(effects)
      reservations.settle(job, failures: [], through: nil)
      queueCoordinator.completeParkedHead()
      job.retry?.acknowledge()
      finishRetryIfReady(job.request)
    }
    recovery.show(reason)
    if recovery.stopRequested || pendingJobs.isEmpty {
      let incomplete = exportRequests.contains(where: \.incompleteScan)
      let message =
        incomplete ? "Scan incomplete. Select the items again to finish." : "Queue stopped"
      if !recovery.stopRequested && !incomplete && pendingJobs.isEmpty {
        resumeSettledQueue()
        return
      }
      // ExportCommands installs a hold at the moment of confirmed Stop only.
      let notice = incomplete ? ExportProgressState.Notice(message: message) : stopNotice(message)
      cancelAndClear(destinationChanged: false)
      progressState.requests = exportRequests
      progressState.notice = notice
    }
  }

  func restoreParkedJobs(root: URL) {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    let jobs = pendingJobs.map { job in
      var copy = job
      copy.recovered = true
      copy.request.outstandingOutputs = nil
      let variants = recordStoreRouter.variants(
        forAssetId: job.assetLocalIdentifier, placement: job.placement)
      copy.outputs = ExportCompletionPolicy.missingVariants(
        required: job.requirements, variants: variants, hasAdjustments: job.profile.adjusted
      )
      .subtracting(job.sharedOutputs)
      if let target = job.retry {
        copy.retry = target.refreshed(for: self) ?? target
      }
      return copy
    }
    if let previous = exportRequests.first?.root, previous != root {
      reservations.remount(from: previous, to: root)
    }
    for request in exportRequests { request.rebind(generation: generation, root: root) }
    for job in jobs { reservations.reserve(job) }
    queueCoordinator.restore(jobs)
    progressState.queue.destination = root
    resumeSettledQueue()
  }

  private func resumeSettledQueue() {
    progressState.queue.held = false
    manualRunFeedback = ManualRunFeedback(
      generation: generation,
      failureMessage: manualRunFeedback?.failureMessage
        ?? (exportRequests.contains(where: \.incompleteScan)
          ? "Scan incomplete. Run the same selection again. Completed items will be skipped." : nil)
    )
    beginRunActivityIfNeeded()
    recovery.release()
    queueCoordinator.resume()
  }

  private func stopNotice(_ message: String) -> ExportProgressState.Notice {
    let count = progressState.currentReceipt?.remaining ?? queueCount
    let incomplete = isPreparingExport || exportRequests.contains(where: \.incompleteScan)
    let detail = incomplete ? "Scan incomplete" : "\(count) unfinished"
    return .init(message: "\(message) · \(detail)")
  }

  /// User-confirmed Stop has feedback distinct from supersession and destination changes.
  func stopQueue(cancel: () -> Void) {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    let notice = stopNotice(
      manualExportShouldConfirmSupersede ? "Auto Export turned off" : "Queue stopped")
    cancel()
    if !hasActiveExportWork {
      progressState.requests = exportRequests
      progressState.notice = notice
    }
  }

  /// Common in-memory teardown shared by `cancelAndClear` and
  /// `interruptForDestinationUnavailable`. Removes any in-progress variant from the
  /// correct record store, then zeros queue + run + counter state. The call sites differ
  /// only in their log line and the `finalizeActiveRun` arguments.
  private func teardownActiveWork(keepDetails: Bool = false) {
    if !keepDetails { progressState.requests = [] }
    progressState.activeRequestID = nil
    progressState.nextRequestID = nil
    progressState.queue = .init()
    progressState.notice = nil
    if retryFeedback == .running { retryFeedback = .stopped }
    for request in exportRequests { request.interrupt() }
    captureReceipt()
    #if DEBUG
      if controlSettlingWork != nil {
        var tasks = preparationTasks.values.map(\.task)
        if queueCoordinator.isProcessing, let job = queueCoordinator.currentTask {
          tasks.append(job)
        }
        trackControlSettlement(of: tasks)
      }
    #endif
    if let inFlightId = currentJobAssetId, let inFlightVariant = currentJobVariant,
      let inFlightPlacement = currentJobPlacement
    {
      // The router's removeInProgressVariant is a no-op when the variant is not
      // `.inProgress`, so the cross-store check that used to live here is baked into
      // the dispatch.
      recordStoreRouter.removeInProgressVariant(
        assetId: inFlightId, placement: inFlightPlacement, variant: inFlightVariant)
    }
    currentJobAssetId = nil
    currentJobVariant = nil
    currentJobPlacement = nil
    manualRunFeedback = nil
    progressState.manualSummary = nil
    queueCoordinator.bumpGeneration()
    preparationTasks.removeAll()
    preparationTail = nil
    reservations.clear()
    queueCoordinator.teardownQueue()
    recovery.release()
    queueCoordinator.resetProgressCounters()
    isPreparingExport = false
    setCurrentAssetFilename(nil)
    clearRenderActivity()
    clearEmptyRunMessage()
    clearQueueWarningMessage()
    endRunActivity()
    flushRecordNotifications()
  }

  private func flushRecordNotifications() {
    exportRecordStore.flushPendingNotifications()
    collectionExportRecordStore.flushPendingNotifications()
  }

  // MARK: - Empty-run message

  /// Shows a transient message in the toolbar's progress slot for `emptyRunMessageDuration`.
  /// Replaces any previously-shown message and resets the auto-clear timer.
  ///
  /// Background runs leave manual toolbar feedback alone. Their user-visible surface is
  /// AutoSyncManager.lastRunSummary, rendered in Settings → Auto Export.
  private func setEmptyRunMessage(_ message: String) {
    if activeRunContext?.visibility == .background {
      return
    }
    progressState.emptyRunMessage = message
    emptyRunMessageTask?.cancel()
    let duration = Self.emptyRunMessageDuration
    emptyRunMessageTask = Task { [weak self] in
      try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
      guard !Task.isCancelled else { return }
      await MainActor.run { [weak self] in
        self?.progressState.emptyRunMessage = nil
        self?.emptyRunMessageTask = nil
      }
    }
  }

  /// Clears the empty-run message immediately. Called by every code path that invalidates
  /// it: any new `startExport*`, version-selection change, `cancelAndClear`.
  private func clearEmptyRunMessage() {
    progressState.emptyRunMessage = nil
    emptyRunMessageTask?.cancel()
    emptyRunMessageTask = nil
  }

  /// Clears the queue-warning message. Called from every path that invalidates it: a fresh
  /// `startExport*` (the new run owns the warning slot) and `cancelAndClear`. The message
  /// itself is not auto-expiring — it persists until the queue it describes drains or the
  /// user kicks off something new.
  private func clearQueueWarningMessage() {
    progressState.queueWarningMessage = nil
  }

  private func setQueueWarningMessage(_ message: String) {
    progressState.queueWarningMessage = message
  }

  func pause() {
    guard canTogglePause else { return }
    queueCoordinator.pause()
  }

  func resume() {
    guard !recovery.isHolding else { return }
    queueCoordinator.resume()
  }

  // MARK: - Queue Handling

  /// Shared by the enqueue scans when Photos access is missing. The scan covers nothing,
  /// so the active run, if any, is marked incomplete: its drain resolves `.failed`
  /// and AutoSync keeps the scope's pending work for the next run.
  private func unauthorizedScan() -> EnqueueOutcome {
    noteManualPreparationFailure(PhotosAccessGuidance.message)
    activeRunBookkeeping?.incompleteScan = true
    return .unauthorized
  }

  /// Scans the month and returns the enqueue outcome. Callers use the outcome to decide
  /// whether to surface the "already exported" toolbar message.
  @discardableResult
  // Per-placement queue-counter mutation belongs to
  // `ExportQueueCoordinator.enqueue`. The three enqueue methods retain only the
  // PhotoKit fetch + `ExportJobPlanner.plan` call.
  private func enqueueMonth(
    year: Int, month: Int, request: ExportRequest
  ) async throws -> EnqueueOutcome {
    let gen = request.generation
    let settings = request.settings
    try checkRequest(request)
    guard photoLibraryService.isAuthorized else {
      request.markIncomplete()
      return unauthorizedScan()
    }
    let placement = ExportPlacement.timeline(year: year, month: month)
    var skippedCount = 0
    var shared = 0
    let (newJobs, scannedCount) = try await planAssetsProgressively(
      in: .timeline(year: year, month: month), placement: placement, request: request
    ) { assets in
      ExportJobPlanner.plan(
        assets: assets, placement: placement, request: request,
        onComplete: { asset, placement in
          if reservations.overlaps(asset, at: placement, request: request) { shared += 1 }
        },
        isExported: { exportRecordStore.isExported(asset: $0, settings: settings) },
        shouldSkipForRetry: { asset, placement, _ in
          skipForAutoSyncRetry(
            asset: asset, placement: placement, settings: settings, skippedCount: &skippedCount)
        })
    }
    try checkRequest(request)
    admit(
      newJobs, request: request, scanned: scannedCount, deferred: skippedCount,
      previouslyShared: shared)
    try throwIfCancelledOrStale(gen)
    logger.info("Enqueued \(newJobs.count) assets for export for \(year)-\(month)")
    return newJobs.isEmpty ? .alreadyComplete : .enqueued(newJobs.count)
  }

  @discardableResult
  private func enqueueYear(
    year: Int, request: ExportRequest
  ) async throws -> EnqueueOutcome {
    let gen = request.generation
    let settings = request.settings
    try checkRequest(request)
    guard photoLibraryService.isAuthorized else {
      request.markIncomplete()
      return unauthorizedScan()
    }
    var skippedCount = 0
    for month in 1...12 {
      request.sidebarGroups[ExportPlacement.timeline(year: year, month: month).id] =
        .timelineYear(year: year)
    }
    var undated = 0
    var shared = 0
    let (newJobs, scannedCount) = try await planAssetsProgressively(
      in: .timeline(year: year, month: nil), placement: .timeline(year: year, month: 1),
      request: request
    ) { assets in
      ExportJobPlanner.planTimelineYear(
        assets: assets, year: year, request: request, onUndated: { undated += 1 },
        onComplete: { asset, placement in
          if reservations.overlaps(asset, at: placement, request: request) { shared += 1 }
        },
        isExported: { exportRecordStore.isExported(asset: $0, settings: settings) },
        shouldSkipForRetry: { asset, placement, _ in
          skipForAutoSyncRetry(
            asset: asset, placement: placement, settings: settings, skippedCount: &skippedCount)
        })
    }
    try checkRequest(request)
    if undated > 0 {
      request.markIncomplete()
      activeRunBookkeeping?.incompleteScan = true
      noteManualPreparationFailure("Some photos have no date and could not be placed in a month.")
    }
    admit(
      newJobs, request: request, scanned: scannedCount - undated, deferred: skippedCount,
      previouslyShared: shared)
    try throwIfCancelledOrStale(gen)
    logger.info("Enqueued \(newJobs.count) assets for export for year \(year)")
    return newJobs.isEmpty ? .alreadyComplete : .enqueued(newJobs.count)
  }

  private func admit(
    _ jobs: [ExportJob], request: ExportRequest, scanned: Int, deferred: Int, previouslyShared: Int
  ) {
    var accepted: [ExportJob] = []
    var placements: Set<String> = []
    for var job in jobs {
      let prior = reservations.reserved(job.reservationKey, at: request.submission)
      let variants = recordStoreRouter.variants(
        forAssetId: job.assetLocalIdentifier, placement: job.placement)
      let missing = ExportCompletionPolicy.missingVariants(
        required: job.outputs, variants: variants, hasAdjustments: job.profile.adjusted)
      job.requirements = job.outputs
      job.sharedOutputs = prior.intersection(missing)
      job.outputs = missing.subtracting(prior)
      if job.outputs.isEmpty { continue }
      reservations.reserve(job)
      placements.insert(job.placement.id)
      accepted.append(job)
    }
    request.admit(
      jobs: accepted.count, alreadyComplete: scanned - jobs.count - deferred - previouslyShared,
      deferred: deferred,
      shared: previouslyShared + jobs.count - accepted.count)
    activeRunBookkeeping?.skippedCount += deferred
    queueCoordinator.enqueue(accepted)
    reservations.changed(placements)
  }

  /// Preserve scope-atomic enqueue while keeping each planning turn small. Buffers
  /// and staged jobs remain lossless and can still grow to the size of the scope.
  ///
  /// The scan also settles older records of photos without edits, exported or not.
  /// `placement` picks their store; Timeline finds records by photo, whatever the month.
  private func planAssetsProgressively(
    in scope: PhotoFetchScope, placement: ExportPlacement, request: ExportRequest,
    plan: ([AssetDescriptor]) -> [ExportJob]
  ) async throws -> (jobs: [ExportJob], scanned: Int) {
    let gen = request.generation
    try throwIfCancelledOrStale(gen)
    var unsettled: [String] = []
    var jobs: [ExportJob] = []
    var scanned = 0
    for try await batch in photoLibraryService.fetchAssetsProgressive(
      in: scope, mediaType: nil, batchSize: 200)
    {
      try throwIfCancelledOrStale(gen)
      scanned += batch.count
      var index = 0
      while index < batch.count {
        let end = min(index + 200, batch.count)
        let assets = Array(batch[index..<end])
        jobs.append(contentsOf: plan(assets))
        for asset in assets where !asset.hasAdjustments {
          let variants = recordStoreRouter.variants(forAssetId: asset.id, placement: placement)
          if !variants.withUnknownEdits.isEmpty { unsettled.append(asset.id) }
        }
        await Task.yield()
        try throwIfCancelledOrStale(gen)
        index = end
      }
    }
    if !unsettled.isEmpty {
      // Planning can overlap history maintenance, so write once here, admitted. A failure
      // leaves the records for the next scan and doesn't stop this export.
      do {
        try await recordStoreRouter.withMutationAdmission(placement: placement) {
          try checkRequest(request)
          recordStoreRouter.markPrecedingEdits(assetIds: unsettled, placement: placement)
        }
      } catch {
        logger.notice(
          "Older records left for the next scan: \(String(describing: error), privacy: .private)")
      }
    }
    try throwIfCancelledOrStale(gen)
    return (jobs, scanned)
  }

  /// Runs an export and returns its terminal summary. Wraps the existing fire-and-forget
  /// `start*` methods with single-active-run ownership: at most one `runExport` is in
  /// flight per `ExportManager` (a second call is rejected with `.failed`), and the await
  /// resolves when the run reaches a terminal state — completed, cancelled, or failed.
  ///
  /// Full timeline, Favorites, albums, and shared-album scopes map to the existing
  /// manual-export entry points. Targeted asset-id scopes and the umbrella
  /// `.autoExport` scope resolve immediately with `.failed`; AutoSync expands its
  /// umbrella scope into supported full-scope runs before calling this method.
  ///
  /// **Awaiter behavior under pause**: `pause()` while a `runExport` is active leaves
  /// the queue parked and the awaitable suspended until either `resume()` drains the
  /// queue or `cancelAndClear()` / `interruptForDestinationUnavailable()` /
  /// `cancelAutoSyncRun()` resolves the run. Callers that pause mid-run are responsible
  /// for unblocking the awaiter.
  func runExport(context: ExportRunContext) async -> ExportRunSummary {
    if recovery.isHolding {
      return ExportRunSummary(
        context: context, endedAt: Date(), enqueuedCount: 0,
        completedCount: 0, failedCount: 0, skippedCount: 0, cancelReason: nil, result: .failed)
    }
    if let active = activeRunContext {
      // The AutoSync reducer never starts a run while one is active. If that breaks, leave
      // the active run alone; AutoSync records this as a failed run but keeps pending work.
      logger.fault(
        "runExport \(context.runId, privacy: .private) rejected: run \(active.runId, privacy: .private) is active; AutoSync may report a failed run but keeps pending work"
      )
      return ExportRunSummary(
        context: context, endedAt: Date(),
        enqueuedCount: 0, completedCount: 0, failedCount: 0, skippedCount: 0,
        cancelReason: nil, result: .failed)
    }
    return await withCheckedContinuation {
      (continuation: CheckedContinuation<ExportRunSummary, Never>) in
      activeRunContext = context

      let didDispatch = dispatchFullScopeRun(context)

      // start* resets progress counters synchronously. Capture their new baseline
      // before its Task can enqueue work; do not move this ahead of dispatch.
      activeRunBookkeeping = ActiveRunBookkeeping(
        totalJobsEnqueuedAtStart: totalJobsEnqueued,
        totalJobsCompletedAtStart: totalJobsCompleted,
        continuation: continuation
      )
      if !didDispatch {
        finalizeActiveRun(result: .failed, cancelReason: nil)
      }
    }
  }

  /// Synchronous dispatch keeps counter reset, bookkeeping, and task launch in one
  /// MainActor turn. A rejected or unsupported scope must still resolve its awaiter.
  private func dispatchFullScopeRun(_ context: ExportRunContext) -> Bool {
    // Legacy fire-and-forget work has no run context. Without this busy guard a
    // start* could silently return, leaving the awaitable run suspended forever.
    guard !isImporting, !previousBackupMissing, !importCoordinator.requiresHistoryCheck,
      !hasActiveExportWork
    else { return false }
    switch context.scope {
    case .timelineFullLibrary:
      guard canExportTimeline else { return false }
      startExportAll(selectionOverride: context.selection)
    case .favoritesFull:
      guard canExportCollection else { return false }
      startExportFavorites(selectionOverride: context.selection)
    case .allAlbumsFull:
      guard canExportCollection else { return false }
      startExportAllAlbums(selectionOverride: context.selection)
    case .allSharedAlbumsFull:
      guard canExportCollection else { return false }
      startExportAllSharedAlbums(selectionOverride: context.selection)
    case .timelineAssets, .favoritesAssets, .allAlbumsAssets,
      .allSharedAlbumsAssets, .autoExport:
      return false
    }
    return true
  }

  /// Resolves the awaitable run's continuation if one is active. Idempotent — second
  /// and later calls are no-ops, so existing run-terminal paths can call this without
  /// worrying about whether they're the first to detect the end. Pending record UI
  /// changes are also flushed for legacy fire-and-forget `start*` runs; their
  /// `activeRunContext` is nil, so they do not produce an awaitable summary.
  private func finalizeActiveRun(
    result: ExportRunResult,
    cancelReason: ExportCancelReason?,
    jobTotals: (enqueued: Int, completed: Int)? = nil,
    stoppedBy: AutoSyncFailureCategory? = nil
  ) {
    exportRecordStore.requestHistoryCheckpoint()
    collectionExportRecordStore.requestHistoryCheckpoint()
    flushRecordNotifications()
    guard let context = activeRunContext, let bookkeeping = activeRunBookkeeping else {
      return
    }
    // A natural queue-drain finalize comes in as `.completed`. Two conditions
    // demote it to `.failed`:
    //   1. Any variants failed during this run — callers (AutoSync's retry path,
    //      Export Issues UI) need to distinguish a clean run from one that needs
    //      retry-store inspection.
    //   2. The scan did not cover its whole scope — the bulk-enqueue catch block
    //      elected to drain a partial queue, or a scan found Photos access
    //      missing. The unreached items never got a chance to enqueue, so a
    //      `.completed` summary would over-report what the run actually covered
    //      and `AutoSyncReducer` would clear dirty state for items that weren't
    //      reconciled.
    // Explicit cancel/interrupt paths keep their incoming result untouched.
    let effectiveResult: ExportRunResult
    if result == .completed
      && (bookkeeping.failedCount > 0 || bookkeeping.incompleteScan)
    {
      effectiveResult = .failed
    } else {
      effectiveResult = result
    }
    let summary = ExportRunSummary(
      context: context,
      endedAt: Date(),
      enqueuedCount: max(
        0, (jobTotals?.enqueued ?? totalJobsEnqueued) - bookkeeping.totalJobsEnqueuedAtStart),
      completedCount: max(
        0, (jobTotals?.completed ?? totalJobsCompleted) - bookkeeping.totalJobsCompletedAtStart),
      failedCount: bookkeeping.failedCount,
      skippedCount: bookkeeping.skippedCount,
      cancelReason: cancelReason,
      result: effectiveResult,
      failures: bookkeeping.failures,
      stoppedBy: stoppedBy
    )
    if context.source == .autoSync, exportRequests.first?.batchID == context.runId,
      progressState.notice == nil
    {
      if let stoppedBy {
        progressState.notice = .init(message: Self.destinationStopMessage(for: stoppedBy))
      } else if effectiveResult == .failed {
        // AutoSync keeps variant failures. Queue feedback counts each placement only once.
        let failed = exportRequests.reduce(0) { $0 + $1.failedCount }
        let message: String
        if bookkeeping.incompleteScan || failed == 0 {
          message = "Auto Export could not scan the full selection."
        } else {
          message = "Auto Export finished with \(failed) failed \(failed == 1 ? "item" : "items")."
        }
        progressState.notice = .init(message: message)
      }
    }
    activeRunContext = nil
    activeRunBookkeeping = nil
    // Keep completion-seam subscribers ahead of the awaiter, which dispatches the
    // AutoSync completion event after the terminal run state has been published.
    completedRunsSubject.send(summary)
    bookkeeping.continuation.resume(returning: summary)
  }

  /// Forwarder onto the coordinator. Kept as a public method on ExportManager because
  /// existing call sites (`startExport*`, the bulk-album finalize paths, `resume()`)
  /// invoke it by name.
  func processQueueIfNeeded() {
    queueCoordinator.processQueueIfNeeded()
  }

  // The drain loop body (`processNext`) and `updateQueueCount` have moved to
  // `ExportQueueCoordinator`. The manager keeps `queuedCount(year:month:)` because it
  // wraps placement-id resolution.

  /// Reads the queue depth for `(year, month)` by resolving the synthetic timeline
  /// placement id and looking it up in the placement-keyed dict. Existing call sites use
  /// `(year, month)` and stay unchanged.
  func queuedCount(year: Int, month: Int) -> Int {
    let placementId = ExportPlacement.timeline(year: year, month: month).id
    return queueCoordinator.queuedCount(placementId: placementId)
  }

  private func resetProgressCounters() {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    progressState.manualSummary = nil
    progressState.notice = nil
    if activeRunContext?.source == .autoSync {
      manualRunFeedback = nil
    } else if manualRunFeedback?.generation != generation || !isPreparingExport {
      // A temporarily empty queue can still have another accepted scan outstanding.
      // Keep feedback totals across those scans without changing legacy counters.
      manualRunFeedback = ManualRunFeedback(generation: generation)
    }
    queueCoordinator.resetProgressCounters()
    setCurrentAssetFilename(nil)
  }

  /// Scan failure in a single-scope `start*` (month, year, Favorites, album, shared album).
  /// Notes the failure for manual feedback and logs it. The scan then returns `.failed`, and
  /// `trackPreparation` resolves an active run once the scan has ended.
  private func handleScanFailure(_ message: String, scope: String, error: Error) {
    noteManualPreparationFailure(message)
    logger.error(
      "Failed to enqueue \(scope, privacy: .private) export: \(String(describing: error), privacy: .private)"
    )
  }

  private func noteManualPreparationFailure(_ message: String) {
    guard manualRunFeedback?.generation == generation else { return }
    if manualRunFeedback?.failureMessage == nil { manualRunFeedback?.failureMessage = message }
  }

  private func finishManualFeedbackIfReady(generation gen: Int) {
    guard isCurrent(gen), !hasActiveExportWork, manualRunFeedback?.generation == gen
    else { return }
    flushRecordNotifications()
    // Notification subscribers can synchronously start another preparation.
    guard isCurrent(gen), !hasActiveExportWork, let feedback = manualRunFeedback,
      feedback.generation == gen
    else { return }
    let summary = manualSummary(failureMessage: feedback.failureMessage)
    manualRunFeedback = nil
    progressState.manualSummary = summary
  }

  /// Roll up the same placement outcomes used by request details. Pre-scan history
  /// matches never entered the queue, so they don't inflate its processed count.
  private func manualSummary(failureMessage: String?) -> ManualExportSummary? {
    guard manualRunFeedback != nil else { return nil }
    let requests = exportRequests.filter { $0.source == .manual }
    let receipt = QueueReceipt(requests: requests, active: nil)
    let completed = receipt?.processed ?? 0
    let failed = receipt?.failed ?? 0
    let written = receipt?.groups.reduce(0) { $0 + $1.written } ?? 0
    guard completed > 0 || failureMessage != nil else { return nil }
    return ManualExportSummary(
      completedCount: completed, failedCount: failed, failureMessage: failureMessage,
      unchangedCount: completed - failed - written,
      missingLocationCount: requests.reduce(0) { $0 + $1.missingLocationCount })
  }

  // MARK: - Export Logic

  /// Non-throwing companion to `throwIfCancelledOrStale(_:)`. Returns `true` when the
  /// captured generation is still the active one, i.e. the work has not been superseded
  /// by `bumpGeneration`-equivalent transitions (`cancelAndClear`,
  /// `interruptForDestinationUnavailable`, `supersedeForManualRun`, `cancelImport`).
  /// Use this
  /// helper at non-throwing checkpoints — typically inside escaping closures that
  /// `return` early when the run is stale. Per
  /// docs/reference/architecture-conventions.md#1-cancellation-contract, these helpers
  /// forward to `ExportQueueCoordinator` so the
  /// in-module call sites (`guard self.isCurrent(gen)`, `try throwIfCancelledOrStale`)
  /// remain stable.
  func isCurrent(_ gen: Int) -> Bool {
    queueCoordinator.isCurrent(gen)
  }

  func throwIfCancelledOrStale(_ gen: Int) throws {
    try queueCoordinator.throwIfCancelledOrStale(gen)
  }

  private func export(job: ExportJob, generation gen: Int, effects: ExportJobEffects) async
    -> ExportFailureSignal?
  {
    var inFlight: (assetId: String, variant: ExportVariant)?
    var intendedVariant: ExportVariant = job.retry?.variant ?? .original
    do {
      try throwIfCancelledOrStale(gen)
      let root = exportDestination.selectedFolderURL
      let destinationId = recordStoreRouter.destinationId(for: job.placement)
      await exportDestination.waitForValidation()
      try throwIfCancelledOrStale(gen)
      guard exportDestination.selectedFolderURL == root,
        recordStoreRouter.destinationId(for: job.placement) == destinationId
      else { throw CancellationError() }
      // Claims are kept per month, so without one every name would read as claimed and
      // each walk would try all 10,000 suffixes before failing.
      if job.placement.kind == .timeline, job.placement.timelineYearMonth == nil {
        assertionFailure("Timeline placement \(job.placement.id) has no year and month")
        throw NSError(
          domain: "Export", code: ExportErrorCode.invalidTimelinePlacement.rawValue,
          userInfo: [NSLocalizedDescriptionKey: "Timeline placement has no year and month"])
      }

      let metadata = await photoKitReader.readAsset(
        id: job.assetLocalIdentifier, livePhotosPaired: job.livePhotosPaired)
      try throwIfCancelledOrStale(gen)
      guard exportDestination.selectedFolderURL == root,
        recordStoreRouter.destinationId(for: job.placement) == destinationId
      else { throw CancellationError() }
      if let retry = job.retry {
        guard let metadata, retry.accepts(metadata.descriptor),
          await photoKitReader.contains(id: retry.issue.assetId, in: job.placement),
          await retry.isCurrentAlbum()
        else { throw RetryTarget.Stale() }
        try throwIfCancelledOrStale(gen)
        try retry.check()
      }
      guard let metadata else {
        try throwIfCancelledOrStale(gen)
        if job.recovered {
          effects.deferred = true
          noteManualPreparationFailure(
            "A queued item is no longer available in Photos. Check the library before exporting it again."
          )
          return nil
        }
        effects.failures.insert(.original)
        await recordVariantFailed(
          assetId: job.assetLocalIdentifier, placement: job.placement, variant: .original,
          sentinelMessage: "Asset not found", reason: nil, category: .assetMissing, at: Date())
        logger.error(
          "Asset not found for id: \(job.assetLocalIdentifier, privacy: .private)")
        return nil
      }
      let descriptor = metadata.descriptor
      if job.recovered && ExportAssetProfile(descriptor) != job.profile {
        effects.deferred = true
        noteManualPreparationFailure(
          "A photo changed while the queue was paused. Select it again to export the current version."
        )
        return nil
      }
      let required =
        job.recovered && job.retry == nil
        ? job.requirements
        : requiredVariants(
          for: descriptor, selection: job.selection,
          policy: job.placement.kind.variantPolicy,
          convertHEICToJPEG: job.settings.convertHEICToJPEG,
          livePhotosPaired: job.livePhotosPaired)
      // Look up the existing record for the *current placement* (not cross-placement).
      // Timeline jobs read from the timeline store; collection jobs read from the
      // collection store; the router selects the right one. The reuse-source copy path
      // consults other placements separately to avoid re-fetching from
      // PhotoKit when an asset is already exported elsewhere.
      let existingVariants = recordStoreRouter.variants(
        forAssetId: descriptor.id, placement: job.placement
      ).current(hasAdjustments: descriptor.hasAdjustments, required: required)
      var missing = ExportCompletionPolicy.missingVariants(
        required: required, variants: existingVariants, hasAdjustments: descriptor.hasAdjustments
      ).subtracting(reservations.sharedFailures(for: job))
      if let retry = job.retry {
        guard missing.contains(retry.variant) else { throw RetryTarget.Stale() }
        missing = [retry.variant]
      }
      if missing.isEmpty {
        logger.debug(
          "All required variants already .done for id: \(descriptor.id, privacy: .private)")
        return nil
      }

      job.request.outstandingOutputs = missing
      guard
        let firstEligibleVariant =
          [.original, .originalPairedVideo, .edited, .editedPairedVideo]
          .first(where: {
            missing.contains($0)
              && isAutoSyncVariantEligible(
                assetId: descriptor.id, placement: job.placement, variant: $0)
          })
      else {
        effects.deferred = true
        activeRunBookkeeping?.skippedCount += 1
        return nil
      }
      intendedVariant = firstEligibleVariant
      logger.debug(
        "Export begin id: \(descriptor.id, privacy: .private) type: \(descriptor.mediaType.rawValue) hasAdjustments: \(descriptor.hasAdjustments) dims: \(descriptor.pixelWidth)x\(descriptor.pixelHeight)"
      )

      guard let scopedURL = exportDestination.beginScopedAccess() else {
        throw ExportDestinationManager.ExportDestinationError.scopeAccessDenied
      }
      logger.debug("Begin scoped access for: \(scopedURL.path, privacy: .private)")
      defer { exportDestination.endScopedAccess(for: scopedURL) }

      // Every job's placement carries its
      // own relativePath (e.g. "2025/02/" for timeline, "Collections/Albums/Trip/" for
      // an album). The destination resolver applies escape-protection regardless of
      // kind, so timeline and collection jobs flow through one path.
      //
      // the *effective* relative path additionally folds in the videos-
      // subfolder rule. When the user has `videoLayout = .subfolder` AND this asset
      // is a standalone video (mediaType `.video`), the helper appends `videos/` to
      // the placement path. Live Photo paired motion (image asset, paired-video
      // variant) deliberately stays at the base so on-disk pairing isn't broken —
      // the rule keys on the asset's mediaType, not the variant kind. Every variant
      // of this asset shares the same `destDir`; the helper preserves the per-asset
      // invariant `export(job:generation:)` relies on (`allocatePairedGroupStem` probes a
      // single dir, paired-stem inheritance reads one synthesized record).
      let subfolder = ExportMediaPathPolicy.subfolder(
        for: descriptor.mediaType, layout: job.videoLayout)
      let effectiveRelPath = ExportMediaPathPolicy.relativePath(
        placement: job.placement, subfolder: subfolder)
      let destinationContext = try variantExporter.captureDestinationContext(
        placement: job.placement, generation: gen, recovered: job.recovered)
      let destDir = try await destinationContext.io.run {
        try destinationContext.physicalFolder?.verifyPhysicalIdentity(at: destinationContext.root)
        return try destinationContext.directories.urlForRelativeDirectory(
          effectiveRelPath, createIfNeeded: true)
      }
      try variantExporter.checkOwnership(destinationContext, placement: job.placement)
      let relPath = effectiveRelPath

      let resources = metadata.resources
      let resourceSummary = resources.map { "\($0.type.rawValue):\($0.originalFilename)" }.joined(
        separator: ", ")
      logger.debug("Asset resources: \(resourceSummary, privacy: .private)")

      // Synthesize an `ExportRecord` shape for the existing-stem inheritance logic below
      // (which today only accepts `ExportRecord?`). Collection placements don't have
      // year/month, so we use the placement's relPath directly.
      //
      // feed `effectiveRelPath` (current target layout's path) rather than
      // `placement.relativePath`. Under mid-life toggle this can differ from where
      // some already-written variants live — `inheritedGroupStem` probes the
      // *current target* directory because that's where the next write lands and
      // therefore where stem inheritance matters. A stale stem mismatch with an
      // other-layout file already on disk is acceptable: that file remains self-
      // describing via its own record's `subfolder`, and any future re-export of
      // that variant will use its own stored subfolder for reuse/reconcile.
      let existingRecord: ExportRecord?
      if !existingVariants.isEmpty {
        let (yr, mo) = job.placement.timelineYearMonth ?? (0, 0)
        existingRecord = ExportRecord(
          id: descriptor.id, year: yr, month: mo, relPath: effectiveRelPath,
          variants: existingVariants)
      } else {
        existingRecord = nil
      }
      // Variant order: image side first within each pairing group so the motion file inherits
      // the anchored stem. For non-Live-Photo assets the paired-video filters fall away and
      // this collapses to the legacy `[.original, .edited]` order.
      let orderedVariants: [ExportVariant] =
        [.original, .originalPairedVideo, .edited, .editedPairedVideo]
        .filter { missing.contains($0) }

      // Whether the original-side variants are paired with their edited counterparts for this
      // asset. When true, `.original` is written at `<stem>_orig.<origExt>` and
      // `.originalPairedVideo` (if present) at `<stem>_orig.mov`; otherwise both land at the
      // bare stem. The image-side `.edited` flag is sufficient: a Live Photo whose still side
      // is edited always has its motion side considered edited too.
      let pairOriginalWithSuffix = required.contains(.edited)
      // A stem chosen for the whole group skips names another asset's records hold, so no
      // member is later written at a name another record claims, or pushed alone onto
      // another stem.

      var groupStem = ExportDestinationResolver.inheritedGroupStem(
        from: existingRecord, descriptor: descriptor, resources: resources)

      // Pre-allocate a paired stem when we will write multiple files at the same stem in
      // this run with no inherited stem to anchor them. This guarantees every member of
      // the group — including the Live Photo motion file — lands on the same stem instead
      // of splitting via per-file uniqueFileURL collisions, and reserves the `.mov` slot
      // so an unrelated motion file already on disk can't claim the group stem.
      //
      // Three trigger shapes:
      // - Edited asset (4-slot): `.original` + `.edited` both in `required`. Reserves
      //   natural + `_orig` slots on both image and motion sides.
      // - Unedited Live Photo (2-slot): `.original` + `.originalPairedVideo` in
      //   `required`, `.edited` absent. Reserves natural-stem image (original) + motion
      //   slots. Without this case, two unedited Live Photos sharing a base stem but
      //   different image extensions (e.g. `IMG_7399.heic` + `IMG_7399.jpeg`) coexist
      //   on the image side but collide on the shared `.MOV`.
      // - Adjusted Live Photo under `selection = .edited` (2-slot edited-only):
      //   `.edited` + `.editedPairedVideo` in `required`, `.original` absent. Reserves
      //   natural-stem image (edited) + motion slots. Same collision shape as the
      //   unedited case but with the edited image side at the natural stem.
      let editedInRequired = required.contains(.edited)
      let originalInRequired = required.contains(.original)
      let unEditedLivePhoto =
        !editedInRequired && originalInRequired && required.contains(.originalPairedVideo)
      let editedLivePhotoOnly =
        !originalInRequired && editedInRequired && required.contains(.editedPairedVideo)
      let triggerAllocator =
        (editedInRequired && originalInRequired) || unEditedLivePhoto || editedLivePhotoOnly
      if groupStem == nil, triggerAllocator,
        let originalRes = ResourceSelection.selectOriginalResource(
          from: resources, mediaType: descriptor.mediaType)
      {
        let baseStem = ExportDestinationResolver.splitFilename(originalRes.originalFilename).base
        let originalExt = (originalRes.originalFilename as NSString).pathExtension
        let pairedVideoExt: String? = {
          guard required.contains(where: { $0.isPairedVideo }) else { return nil }
          // Read the paired-video resource's extension directly; no need to route
          // through the variant-dispatch seam just to surface a filename.
          guard
            let pairedResource = resources.first(where: { $0.type == .pairedVideo })
          else { return nil }
          let ext = (pairedResource.originalFilename as NSString).pathExtension
          return ext.isEmpty ? nil : ext
        }()
        if editedInRequired && originalInRequired {
          // 4-slot edited path: needs both edited's ext (natural stem) and original's
          // ext (the `_orig` companion via `imageExt`).
          let editedProducer = ResourceSelection.selectEditedProducer(
            from: resources, mediaType: descriptor.mediaType, descriptor: descriptor,
            convertHEICToJPEG: job.settings.convertHEICToJPEG)
          if let editedFilename = editedProducer.originalFilename {
            let editedExt = (editedFilename as NSString).pathExtension
            groupStem = try await variantExporter.allocatePairedGroupStem(
              baseStem: baseStem,
              imageExt: originalExt,
              editedExt: editedExt,
              destDir: destDir,
              pairOriginalWithSuffix: true,
              pairedVideoExt: pairedVideoExt,
              job: job, subfolder: subfolder, assetId: descriptor.id,
              context: destinationContext)
          }
        } else if editedLivePhotoOnly {
          // 2-slot edited-only path: the only image side written is the edited variant.
          // Pass its extension as `imageExt` so the allocator checks
          // `<stem>.<editedExt>` against the destination.
          let editedProducer = ResourceSelection.selectEditedProducer(
            from: resources, mediaType: descriptor.mediaType, descriptor: descriptor,
            convertHEICToJPEG: job.settings.convertHEICToJPEG)
          if let editedFilename = editedProducer.originalFilename {
            let editedExt = (editedFilename as NSString).pathExtension
            groupStem = try await variantExporter.allocatePairedGroupStem(
              baseStem: baseStem,
              imageExt: editedExt,
              editedExt: nil,
              destDir: destDir,
              pairOriginalWithSuffix: false,
              pairedVideoExt: pairedVideoExt,
              job: job, subfolder: subfolder, assetId: descriptor.id,
              context: destinationContext)
          }
        } else {
          // 2-slot unedited path: the only image side written is the original.
          groupStem = try await variantExporter.allocatePairedGroupStem(
            baseStem: baseStem,
            imageExt: originalExt,
            editedExt: nil,
            destDir: destDir,
            pairOriginalWithSuffix: false,
            pairedVideoExt: pairedVideoExt,
            job: job, subfolder: subfolder, assetId: descriptor.id,
            context: destinationContext)
        }
      }

      var attemptedVariant = false
      for variant in orderedVariants {
        guard
          isAutoSyncVariantEligible(
            assetId: descriptor.id, placement: job.placement, variant: variant)
        else {
          effects.deferred = true
          continue
        }
        attemptedVariant = true
        do {
          try throwIfCancelledOrStale(gen)
          try job.retry?.check()
          let nextGroupStem = try await variantExporter.exportSingleVariant(
            variant: variant,
            descriptor: descriptor,
            resources: resources,
            destDir: destDir,
            relPath: relPath,
            job: job,
            groupStem: groupStem,
            pairOriginalWithSuffix: pairOriginalWithSuffix,
            generation: gen,
            inFlight: &inFlight,
            subfolder: subfolder,
            mayAdoptExisting: !Self.pairedVideoFollows(variant, in: orderedVariants),
            location: metadata.location, effects: effects, context: destinationContext
          )
          try throwIfCancelledOrStale(gen)
          if let nextGroupStem { groupStem = nextGroupStem }
        } catch is RecoveryScope.ChangedFolder {
          throw CancellationError()
        } catch {
          // Photos can cancel one resource while the task and destination are still
          // valid. Only an actual loss of ownership should interrupt the queue.
          try variantExporter.checkOwnership(destinationContext, placement: job.placement)
          try job.retry?.check()
          logger.error(
            "Variant \(variant.rawValue, privacy: .private) failed for id: \(descriptor.id, privacy: .private) error: \(String(describing: error), privacy: .private)"
          )
          effects.failures.insert(variant)
          let failure = await recordVariantFailed(
            assetId: descriptor.id, placement: job.placement, variant: variant,
            error: error, at: Date(), retry: job.retry)
          inFlight = nil
          if failure.category.stopsCurrentExportRun { return failure }
        }
      }

      if !attemptedVariant {
        effects.deferred = true
        activeRunBookkeeping?.skippedCount += 1
        return nil
      }

      // Fallback: when the user asked for `.edited` only (no
      // `_orig` companion), but Photos refused the edited resource, write the
      // original to the `_orig` path. The natural-stem slot stays free, so a
      // future run can still write the edited file if Photos' state changes.
      // `isExported(asset:selection:)` recognises this pair and stops
      // re-queueing the asset every run.
      let currentVariantsForFallback = recordStoreRouter.variants(
        forAssetId: descriptor.id, placement: job.placement)
      if job.retry == nil,
        ExportCompletionPolicy.shouldRunEditedFallback(
          variants: currentVariantsForFallback, required: required)
      {
        return await runEditedFallbackOriginal(
          descriptor: descriptor, resources: resources, destDir: destDir,
          relPath: relPath, job: job, generation: gen, inFlight: &inFlight,
          subfolder: subfolder, effects: effects, context: destinationContext)
      }
    } catch is RetryTarget.Stale {
      guard isCurrent(gen) else { return nil }
      effects.deferred = true
      skipRetry()
    } catch let error where error is CancellationError || error is RecoveryScope.ChangedFolder {
      effects.cancelled = true
      logger.info(
        "Export cancelled for id: \(job.assetLocalIdentifier, privacy: .private)")
      if let inFlight, self.isCurrent(gen),
        recordStoreRouter.destinationId(for: job.placement) == job.request.destinationID
      {
        recordStoreRouter.removeInProgressVariant(
          assetId: inFlight.assetId, placement: job.placement, variant: inFlight.variant)
      }
    } catch {
      guard self.isCurrent(gen) else { return nil }
      logger.error(
        "Export failed for id: \(job.assetLocalIdentifier, privacy: .private) error: \(String(describing: error), privacy: .private)"
      )
      // Prefer the actual in-flight variant. Directory/access failures can precede
      // byte production; attribute those to the intended required variant rather
      // than inventing original history for an edited-only job.
      if let retry = job.retry, !retry.isCurrent() {
        effects.deferred = true
        skipRetry()
        return nil
      }
      let failedVariant = inFlight?.variant ?? intendedVariant
      effects.failures.insert(failedVariant)
      let failure = await recordVariantFailed(
        assetId: job.assetLocalIdentifier, placement: job.placement, variant: failedVariant,
        error: error, at: Date(), retry: job.retry)
      if failure.category.stopsCurrentExportRun { return failure }
    }
    return nil
  }

  // Destination resolution (URL + filename allocation, paired-stem allocation, collision
  // suffixing, inherited group stem) lives on `ExportDestinationResolver`. Callers go
  // through `self.destinationResolver` or the static helpers
  // `ExportDestinationResolver.splitFilename` / `ExportDestinationResolver.inheritedGroupStem`.

  /// Whether `variant` is an image whose paired video this job writes after it, at its stem.
  static func pairedVideoFollows(_ variant: ExportVariant, in variants: [ExportVariant]) -> Bool {
    switch variant {
    case .original: return variants.contains(.originalPairedVideo)
    case .edited: return variants.contains(.editedPairedVideo)
    case .originalPairedVideo, .editedPairedVideo: return false
    }
  }

  // MARK: - Edited-unavailable fallback

  /// The decision logic for running this fallback now lives in
  /// `ExportCompletionPolicy.shouldRunEditedFallback`. The call site at the end of the
  /// variant loop (above) reads the current variants once and hands them to the policy.

  /// Writes the original variant to a `<stem>_orig.<originalExt>` slot. Used
  /// when the edited variant was unavailable so the user still gets the bytes
  /// for this asset. Reuses the same `_orig` naming the include-originals
  /// feature uses, so a future run that successfully retrieves the edit can
  /// write `<stem>.<editedExt>` without colliding.
  ///
  /// Errors here are logged but do not propagate or rewrite the
  /// `editedResourceUnavailable` failure — the user keeps the original
  /// failure context in the diagnostic report.
  private func runEditedFallbackOriginal(
    descriptor: AssetDescriptor,
    resources: [ResourceDescriptor],
    destDir: URL,
    relPath: String,
    job: ExportJob,
    generation gen: Int,
    inFlight: inout (assetId: String, variant: ExportVariant)?,
    subfolder: String? = nil, effects: ExportJobEffects, context: ExportDestinationContext
  ) async -> ExportFailureSignal? {
    guard
      isAutoSyncVariantEligible(
        assetId: descriptor.id, placement: job.placement, variant: .original)
    else { return nil }
    guard
      let originalRes = ResourceSelection.selectOriginalResource(
        from: resources, mediaType: descriptor.mediaType)
    else {
      logger.info(
        "Edited fallback skipped: no original-side resource for id: \(descriptor.id, privacy: .private)"
      )
      return nil
    }
    let baseStem = ExportDestinationResolver.splitFilename(originalRes.originalFilename).base
    let originalExt = (originalRes.originalFilename as NSString).pathExtension
    do {
      let stem = try await variantExporter.allocateUnusedOrigStem(
        baseStem: baseStem, originalExt: originalExt, destDir: destDir,
        job: job, subfolder: subfolder, assetId: descriptor.id, context: context)
      try variantExporter.checkOwnership(context, placement: job.placement)
      _ = try await variantExporter.exportSingleVariant(
        variant: .original,
        descriptor: descriptor,
        resources: resources,
        destDir: destDir,
        relPath: relPath,
        job: job,
        groupStem: stem,
        pairOriginalWithSuffix: true,
        generation: gen,
        inFlight: &inFlight,
        subfolder: subfolder,
        acceptsEditedFallback: true, effects: effects, context: context
      )
      try throwIfCancelledOrStale(gen)
      // Mark `.edited` with the explicit fallback sentinel so future runs
      // recognise the asset as covered without relying on the ambiguous
      // `_orig` filename shape. Overwrites the generic
      // `editedResourceUnavailableMessage` the variant loop recorded.
      await recordVariantFailed(
        assetId: descriptor.id, placement: job.placement, variant: .edited,
        sentinelMessage: ExportVariantRecovery.editedUnavailableOriginalBackedUpMessage,
        reason: .editedUnavailableOriginalBackedUp,
        category: .resourceMissing, at: Date())
      logger.info(
        "Edited fallback wrote original for id: \(descriptor.id, privacy: .private) stem: \(stem, privacy: .private)"
      )
    } catch {
      guard !(error is RecoveryScope.ChangedFolder), isCurrent(gen), !Task.isCancelled,
        ownsDestination(job.request)
      else {
        effects.cancelled = true
        return nil
      }
      logger.error(
        "Edited fallback failed for id: \(descriptor.id, privacy: .private) error: \(String(describing: error), privacy: .private)"
      )
      // `exportSingleVariant` records `.inProgress` for `.original` before the
      // atomic move; if the move (or any later step) throws, that
      // `.inProgress` is still in the store. Without this transition, the
      // record lies about work in flight for the rest of the session — the
      // diagnostic report shows a phantom "in-progress" row, the sidebar
      // counters skew, and only the next launch's record load finally
      // rewrites it to `.failed`. Record the failure here so the
      // store reflects what actually happened. The asset is still re-queued
      // on the next run because `.original` is now `.failed` (not `.done`).
      effects.failures.insert(.original)
      let failure = await recordVariantFailed(
        assetId: descriptor.id, placement: job.placement, variant: .original,
        error: error, at: Date())
      inFlight = nil
      if failure.category.stopsCurrentExportRun { return failure }
    }
    return nil
  }

  // `allocateUnusedOrigStem` and `inheritedGroupStem` moved to ExportDestinationResolver.

  // MARK: - Helpers

  // Reuse-source copy and source-side fallback stay together in `VariantExporter`.

  // MARK: - VariantExporter.Host conformance

  // The sentinel-message `recordVariantFailed` overload is declared above.
  // Cancellation goes directly through the exporter's queue coordinator.

  func setCurrentAssetFilename(_ name: String?) {
    progressState.currentAssetFilename = name
  }

  func setCurrentJobVariant(_ variant: ExportVariant?) {
    currentJobVariant = variant
    queueCoordinator.assetActivity.writing(variant)
  }

  func clearRenderActivity() {
    progressState.renderActivity = nil
  }

  // `VariantExporter` invokes the renderer; the manager constructs it to wire activity.

  // MARK: - ExportQueueCoordinator.Host conformance

  // `isPreparingExport` supplies the coordinator's preparation guard.

  func beginProgressUpdates() { progressState.beginSourceUpdates() }
  func endProgressUpdates() { progressState.endSourceUpdates() }

  /// After a cancellation: waits for its record cleanup and for a final commit admitted
  /// before it to finish recording its file. Quitting waits for this before exiting.
  func waitForAdmittedFinalCommit() async {
    await recordStoreRouter.waitForCancellationCleanup()
    await variantExporter.waitForFinalCommit(onWait: nil)
  }

  /// Internal observation seam for deterministic tests of final-commit admission.
  @ObservationIgnored var finalCommitWaitObserver: (() -> Void)?

  /// Drives the per-job export pipeline on behalf of the coordinator. Wraps the
  /// existing `export(job:generation:)` body so the coordinator's drain loop doesn't need to
  /// know about it.
  func performExport(job: ExportJob, generation gen: Int) async {
    let effects = ExportJobEffects()
    let request = job.request
    effects.wrote = request.committedAsset == job.assetLocalIdentifier
    guard gen == request.generation, ownsRequest(request) else { return }
    do {
      await recordStoreRouter.waitForCancellationCleanup()
      try throwIfCancelledOrStale(gen)
      await variantExporter.waitForFinalCommit(onWait: finalCommitWaitObserver)
      try throwIfCancelledOrStale(gen)
      try await recordStoreRouter.flush(placement: job.placement)
      guard ownsRequest(request) else { return }
      let committedRetry =
        effects.wrote
        && job.retry.map {
          recordStoreRouter.variants(
            forAssetId: job.assetLocalIdentifier, placement: job.placement)[$0.variant]?.status
            == .done
        } == true
      let stop = committedRetry ? nil : await export(job: job, generation: gen, effects: effects)
      guard ownsRequest(request) else { return }
      try await recordStoreRouter.flush(placement: job.placement)
      // Selection precedes async validation. The old identity can still be active
      // when a writer rejects its stale root, or when a completed commit is flushed.
      guard ownsRequest(request) else { return }
      if effects.cancelled {
        interruptForDestinationUnavailable()
        return
      }
      if let stop {
        let cause: DriveRecovery.Reason =
          switch stop.category {
          case .destinationNoSpace: effects.localSpaceExhausted ? .localFull : .full
          case .destinationPermission: stop.readOnly ? .readOnly : .denied
          default: .offline
          }
        if parkManualQueue(cause) { return }
      }
      request.captureFailures(effects, asset: job.assetLocalIdentifier, placement: job.placement)
      if !effects.failures.isEmpty {
        let variants = recordStoreRouter.variants(
          forAssetId: job.assetLocalIdentifier, placement: job.placement)
        for variant in effects.failures {
          if let record = variants[variant], record.status == .failed {
            request.failedAttempts.append(
              FailedAttempt(
                assetID: job.assetLocalIdentifier, placement: job.placement,
                variant: variant, record: record))
          }
        }
      }
      request.settle(effects)
      queueCoordinator.markDispatchedSettled()
      if effects.failures.isEmpty && !effects.deferred { job.retry?.acknowledge() }
      guard ownsRequest(request) else { return }
      reservations.settle(
        job, failures: effects.failures,
        through: isPreparingExport ? exportRequests.last?.submission : nil)
      finishRetryIfReady(request)
      if let stop {
        stopForDestinationFailure(stop)
        return
      }
    } catch {
      progressState.beginSourceUpdates()
      defer { progressState.endSourceUpdates() }
      guard isCurrent(gen) else { return }
      logger.error(
        "Stopping export because progress could not be saved: \(error.localizedDescription, privacy: .private)"
      )
      guard ownsRequest(request) else { return }
      request.captureFailures(effects, asset: job.assetLocalIdentifier, placement: job.placement)
      request.settle(effects, historyFailed: true)
      finishRetryIfReady(request)
      // Preserve feedback before teardown clears counters and ownership. This
      // synchronous publication cannot be overtaken by a replacement generation.
      let message =
        "Export stopped because progress could not be saved. Resolve the export history alert before retrying."
      let stopped = manualSummary(failureMessage: message)
      // Preserve final-file records retained by the store for non-destructive Retry.
      let totals = (enqueued: totalJobsEnqueued, completed: totalJobsCompleted + 1)
      teardownActiveWork(keepDetails: true)
      progressState.manualSummary = stopped
      if stopped == nil { progressState.notice = .init(message: message) }
      finalizeActiveRun(result: .failed, cancelReason: nil, jobTotals: totals)
    }
  }

  private func stopForDestinationFailure(_ failure: ExportFailureSignal) {
    progressState.beginSourceUpdates()
    defer { progressState.endSourceUpdates() }
    let message =
      failure.readOnly
      ? "Export stopped: the destination is read-only. Choose a writable drive or unlock this one."
      : Self.destinationStopMessage(for: failure.category)
    // This job will not receive the coordinator's normal completion increment.
    let totals = (enqueued: totalJobsEnqueued, completed: totalJobsCompleted + 1)
    let stopped = manualSummary(failureMessage: message)
    teardownActiveWork(keepDetails: true)
    progressState.manualSummary = stopped
    // An unreachable destination is transient, like an unmount; the other stops need the
    // user to fix the destination.
    let unreachable = failure.category == .destinationUnavailable
    finalizeActiveRun(
      result: unreachable ? .interrupted : .failed,
      cancelReason: unreachable ? .destinationUnavailable : nil, jobTotals: totals,
      stoppedBy: failure.category)
  }

  static func destinationStopMessage(for category: AutoSyncFailureCategory) -> String {
    switch category {
    case .destinationNoSpace:
      return "Export stopped: the destination is full. Free up space, then start a new export."
    case .destinationPermission:
      return
        "Export stopped: write access to the destination was denied. Restore access, then start a new export."
    case .destinationUnavailable:
      return
        "Export stopped: the destination can't be reached. Check that the drive or network share is connected and the folder still exists, then start a new export."
    case .destinationCollision, .assetMissing, .resourceMissing, .photoKitTransient,
      .iCloudTransient, .unknown:
      // Not stop categories; kept so a future stop category still explains itself.
      assertionFailure("\(category) does not stop an export run")
      return "Export stopped. Check the destination, then start a new export."
    }
  }

  private func captureReceipt() {
    guard let pendingReceipt, exportRequests.first?.batchID == pendingReceipt else { return }
    self.pendingReceipt = nil
    lastExport.finish(exportRequests)
  }

  /// Called by the coordinator's drain loop on the "queue empty after a job ran" edge.
  /// Manual feedback waits separately for preparation still building the queue.
  func didDrainQueue() {
    logger.info("Export queue drained")
    guard !isPreparingExport else { return }
    captureReceipt()
    reservations.clear()
    finalizeActiveRun(result: .completed, cancelReason: nil)
    finishManualFeedbackIfReady(generation: generation)
    endRunActivityIfIdle()
  }

  /// Set placement before assetId so any cancellation
  /// cleanup that observes `currentJobAssetId` must also see the matching
  /// `currentJobPlacement`. Reset `currentJobVariant` because the variant write hasn't
  /// started yet.
  func setCurrentJob(_ job: ExportJob) {
    progressState.activeRequestID = job.request.id
    setCurrentAssetFilename(nil)
    clearRenderActivity()
    if currentJobPlacement != job.placement { currentJobPlacement = job.placement }
    currentJobAssetId = job.assetLocalIdentifier
    currentJobVariant = nil
    queueCoordinator.setActivePlacement(job.placement.id)
  }

  func clearCurrentJobIdentifiers(keepingPlacement: Bool = false) {
    currentJobAssetId = nil
    currentJobVariant = nil
    if !keepingPlacement {
      progressState.activeRequestID = nil
      if currentJobPlacement != nil { currentJobPlacement = nil }
      queueCoordinator.setActivePlacement(nil)
    }
    if !keepingPlacement { setCurrentAssetFilename(nil) }
  }

  // MARK: Record-mutation routing

  /// AutoSync retry-eligibility gate: returns `true` when the enqueue path
  /// should *skip* this asset because all required variants are currently
  /// in retry backoff (or hard-blocked needing user action). Called from
  /// each of the three enqueue helpers; stages `skippedCount` as a side
  /// effect so the call site can simply `if skipForAutoSync(...) { continue }`.
  /// No-op for manual runs (`activeRunContext?.source != .autoSync`) and
  /// when the closure isn't installed.
  private func skipForAutoSyncRetry(
    asset: AssetDescriptor, placement: ExportPlacement,
    settings: ExportSettingsSnapshot, skippedCount: inout Int
  ) -> Bool {
    guard activeRunContext?.source == .autoSync,
      let check = autoSyncEligibilityCheck
    else { return false }
    let required = requiredVariants(
      for: asset, selection: settings.selection, policy: placement.kind.variantPolicy,
      convertHEICToJPEG: settings.convertHEICToJPEG,
      livePhotosPaired: settings.livePhotosPaired)
    let now = Date()
    let missing = ExportCompletionPolicy.missingVariants(
      required: required,
      variants: recordStoreRouter.variants(forAssetId: asset.id, placement: placement),
      hasAdjustments: asset.hasAdjustments)
    let hasEligible = missing.contains { variant in
      check(asset.id, placement, variant, now)
    }
    if !hasEligible {
      skippedCount += 1
    }
    return !hasEligible
  }

  /// Recheck at each attempt so a job waiting in the queue cannot bypass a new backoff.
  /// Manual exports remain the explicit override of Auto Export retry policy.
  private func isAutoSyncVariantEligible(
    assetId: String, placement: ExportPlacement, variant: ExportVariant
  ) -> Bool {
    guard activeRunContext?.source == .autoSync, let check = autoSyncEligibilityCheck else {
      return true
    }
    return check(assetId, placement, variant, Date())
  }

  func isRetryVariantDone(scope: AutoSyncRetryScopeKey, assetId: String, variant: ExportVariant)
    -> Bool
  {
    // Targeted requests acknowledge the specific entry after flush. Manual-idle
    // pruning must not clear an unrelated or newer attempt on their behalf.
    if exportRequests.allSatisfy({ $0.retryIssue != nil }) && !exportRequests.isEmpty {
      return false
    }
    if exportRequests.contains(where: { request in
      guard let target = request.retryIssue else { return false }
      return target.scopeKey == scope && target.assetId == assetId && target.variant == variant
    }) {
      return false
    }
    return recordStoreRouter.isRetryVariantDone(scope: scope, assetId: assetId, variant: variant)
  }

  private func recordVariantFailed(
    assetId: String, placement: ExportPlacement, variant: ExportVariant,
    failure: ExportFailureSignal, reason: ExportVariantReason? = nil, at date: Date,
    retry: RetryTarget? = nil
  ) async {
    let owner = generation
    guard isCurrent(owner), !Task.isCancelled else { return }
    activeRunBookkeeping?.failedCount += 1
    activeRunBookkeeping?.failures.append(
      ExportRunFailureDetail(
        assetId: assetId,
        placement: placement,
        variant: variant,
        category: failure.category,
        errorSignature: failure.errorSignature,
        localizedDescription: failure.localizedDescription,
        failedAt: date
      ))
    do {
      try await recordStoreRouter.withMutationAdmission(placement: placement) {
        try throwIfCancelledOrStale(owner)
        try retry?.check()
        recordStoreRouter.markVariantFailed(
          assetId: assetId, placement: placement, variant: variant,
          error: failure.localizedDescription, reason: reason, at: date)
      }
    } catch { return }
  }

  /// Backwards-compatible overload — call sites that already have an
  /// `Error` instance route through here. The classifier extracts the
  /// `(category, signature, message)` triple.
  @discardableResult
  private func recordVariantFailed(
    assetId: String, placement: ExportPlacement, variant: ExportVariant,
    error: Error, at date: Date, retry: RetryTarget? = nil
  ) async -> ExportFailureSignal {
    let failure = AutoSyncFailureCategory.classify(error)
    if failure.category.stopsCurrentExportRun && canParkManualQueue {
      recordStoreRouter.removeInProgressVariant(
        assetId: assetId, placement: placement, variant: variant)
      return failure
    }
    await recordVariantFailed(
      assetId: assetId, placement: placement, variant: variant, failure: failure,
      reason: error is EditedResourceUnavailableError ? .editedResourceUnavailable : nil, at: date,
      retry: retry)
    return failure
  }

  /// Sentinel-message overload — call sites that synthesize a failure
  /// string with no underlying `Error` (e.g., "Asset not found"). The
  /// caller declares the intended `category` so retry routing is
  /// deterministic. Known reasons retain their frozen legacy retry signature;
  /// ordinary failures use the message as their signature.
  ///
  /// Declared `internal` (not `private`) so `VariantExporter.Host` can witness this
  /// method. The other two `recordVariantFailed` overloads remain `private` because
  /// they are not part of the Host protocol surface.
  func recordVariantFailed(
    assetId: String, placement: ExportPlacement, variant: ExportVariant,
    sentinelMessage: String, reason: ExportVariantReason?, category: AutoSyncFailureCategory,
    at date: Date, retry: RetryTarget? = nil
  ) async {
    await recordVariantFailed(
      assetId: assetId, placement: placement, variant: variant,
      failure: AutoSyncFailureCategory.sentinel(
        category: category, signature: reason?.legacySignature ?? sentinelMessage,
        message: sentinelMessage),
      reason: reason, at: date, retry: retry)
  }

  // VariantExporter records in-progress state through the router and acknowledges
  // completed files through the destination owner retained by captureFinalCommit.
  // Removed in the post-refactor cleanup.

  // `splitFilename` and `uniqueFileURL` moved to ExportDestinationResolver
  // (static + instance respectively).

  // MARK: - Import Existing Backup

  /// Starts the "Import Existing Backup…" flow. Forwarder to the `ImportCoordinator`.
  @discardableResult
  func startImport() -> ImportCoordinator.StartRefusal? {
    importCoordinator.startImport()
  }

  /// Checks the export history against a folder the user just said is their previous backup:
  /// runs Import Existing Backup, which keeps the history untouched when none of its files are
  /// there, and asks the library window to show the Import sheet.
  func startImportForConfirmedSameFolder() {
    importCoordinator.startImport(requiringPreviousBackup: true)
    requestImportSheet()
  }

  /// Asks the library window to show the Import sheet.
  func requestImportSheet() {
    importSheetRequest = UUID()
  }

  /// Ends the wait after a "previous backup missing" result. Forwarder.
  func clearPreviousBackupMissing() {
    importCoordinator.clearPreviousBackupMissing()
  }

  /// Follows up "Use as New Folder" after a "previous backup missing" result. Returns a message
  /// to show when nothing changed.
  /// - `.newHistory`: the wait ends; the fresh history starts empty.
  /// - `.sameIdentity`: the folder is the one the history was created for, so make the history
  ///   match what's in it (a plain import, which re-exports what's missing). The import ends the
  ///   wait itself once it is running, so exports stay held throughout.
  /// - `.notSaved`: nothing changed and the wait continues.
  func continueAfterUsingFolderAsNew(
    _ outcome: ExportDestinationManager.NewDestinationOutcome
  ) -> String? {
    switch outcome {
    case .newHistory:
      clearPreviousBackupMissing()
      return nil
    case .sameIdentity:
      importCoordinator.startImport(requiringPreviousBackup: false)
      return previousBackupMissing
        ? "Photo Export couldn\u{2019}t read this folder right now. Check that it\u{2019}s connected, then try again."
        : nil
    case .notSaved:
      return
        "Photo Export couldn\u{2019}t save access to this folder. Choose it again, or choose another folder."
    }
  }

  /// Cancels an in-progress import. Forwarder to the `ImportCoordinator`.
  func cancelImport() {
    #if DEBUG
      if isImporting, let task = importCoordinator.importTask {
        trackControlSettlement(of: [task])
      }
    #endif
    importCoordinator.cancelImport()
  }

  // MARK: - ImportCoordinator.Host conformance

  /// Writes the import report back to the manager's tracked state. Kept as a Host
  /// method (not a sink) because `importResult` is intentionally writable on the
  /// manager — test code resets it directly between consecutive imports.
  func setImportResult(_ result: ImportReport?) {
    importResult = result
  }
}

/// Summary report shown after the import completes.
struct ImportReport: Equatable {
  let matchedCount: Int
  let ambiguousCount: Int
  let unmatchedCount: Int
  let totalScanned: Int
  /// Variants pruned from records because their backing file was missing on disk
  /// (proven by a successful verification batch). Counts both stores together.
  let prunedVariants: Int
  /// Records removed entirely after their last variant was pruned. Counts the
  /// timeline and collection stores together.
  let prunedRecords: Int
  /// Files found in album, shared-album and Favorites folders under `Collections/`.
  let collectionFilesScanned: Int
  /// Collection files the album history records as exported after the import's reconcile.
  let collectionMatchedCount: Int
  /// Folders under `Collections/` with files that no current album, shared album or Favorites
  /// was matched to, as destination-relative paths.
  let unrecognizedCollectionFolders: [String]
  /// The album history wasn't ready, so collection folders were not imported.
  let collectionsSkipped: Bool
  /// Export settings the Timeline files show.
  let detectedSettings: [DetectedExportSetting]

  init(
    matchedCount: Int, ambiguousCount: Int, unmatchedCount: Int, totalScanned: Int,
    prunedVariants: Int = 0, prunedRecords: Int = 0,
    collectionFilesScanned: Int = 0, collectionMatchedCount: Int = 0,
    unrecognizedCollectionFolders: [String] = [], collectionsSkipped: Bool = false,
    detectedSettings: [DetectedExportSetting] = []
  ) {
    self.matchedCount = matchedCount
    self.ambiguousCount = ambiguousCount
    self.unmatchedCount = unmatchedCount
    self.totalScanned = totalScanned
    self.prunedVariants = prunedVariants
    self.prunedRecords = prunedRecords
    self.collectionFilesScanned = collectionFilesScanned
    self.collectionMatchedCount = collectionMatchedCount
    self.unrecognizedCollectionFolders = unrecognizedCollectionFolders
    self.collectionsSkipped = collectionsSkipped
    self.detectedSettings = detectedSettings
  }
}
