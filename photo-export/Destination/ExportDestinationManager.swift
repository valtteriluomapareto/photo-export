import AppKit
import Combine
import CryptoKit
import Foundation
import SwiftUI
import os

@MainActor
final class ExportDestinationManager: ObservableObject, EjectDestination {
  let driveAccess = DriveAccess()
  // MARK: - Published State
  @Published private(set) var selectedFolderURL: URL? {
    didSet { if selectedFolderURL != oldValue { clearDirectoryResolutions() } }
  }
  @Published private(set) var isAvailable: Bool = false {
    didSet { if !isAvailable { clearDirectoryResolutions() } }
  }
  /// `$isAvailable` for subscribers outside this type: synchronous, delivered before the
  /// value is stored, and replaying the current value (pinned by `PublisherParityTests`).
  var isAvailablePublisher: AnyPublisher<Bool, Never> { $isAvailable.eraseToAnyPublisher() }
  @Published private(set) var isWritable: Bool = false
  @Published private(set) var status: ExportDestinationStatus = .noSelection
  var statusMessage: String? { status.statusMessage }

  /// The destination's identity — the **stable logical id** plus the volume/path
  /// `DestinationFingerprint` — published as one atomic value. This replaces the former
  /// `destinationId` / `destinationFingerprint` two-`@Published` pair-write: a subscriber can
  /// no longer observe a new fingerprint paired with a stale id. Subscribers that key
  /// per-destination state MUST read `identity.stableId`; the fingerprint is advisory
  /// (identity-confidence) only. See `DestinationIdentity` and
  /// `docs/reference/architecture-conventions.md` §Destination identity.
  @Published private(set) var identity: DestinationIdentity = .unavailable {
    didSet {
      if identity.stableId != oldValue.stableId { clearDirectoryResolutions() }
    }
  }
  /// `$identity` for subscribers outside this type: synchronous, delivered before the
  /// value is stored, and replaying the current value (pinned by `PublisherParityTests`).
  var identityPublisher: AnyPublisher<DestinationIdentity, Never> {
    $identity.eraseToAnyPublisher()
  }

  /// Read-through of `identity.stableId` for synchronous callers (diagnostics, tests). This is
  /// the keying id every per-destination store uses. `nil` while the destination is
  /// unavailable, even when a stable id is persisted for reuse — the published id follows the
  /// unavailable invariant (see `validate`).
  var destinationId: String? { identity.stableId }

  #if DEBUG
    var controlStateChanges: AnyPublisher<Void, Never> {
      Publishers.Merge4(
        $selectedFolderURL.map { _ in () }, $isAvailable.map { _ in () },
        $status.map { _ in () }, $identity.map { _ in () }
      ).eraseToAnyPublisher()
    }
  #endif

  private let fileSystem: any FileSystemService
  private var directoryGeneration: Int?
  private var directoryAccess: DestinationDirectoryAccess?

  private func clearDirectoryResolutions() { directoryAccess = nil }

  func resetDirectoryResolution() { clearDirectoryResolutions() }

  func prepareDirectoryResolution(generation: Int) {
    guard generation != directoryGeneration else { return }
    directoryGeneration = generation
    clearDirectoryResolutions()
  }

  func captureDirectoryAccess(generation: Int) throws -> any ExportDirectoryResolving {
    prepareDirectoryResolution(generation: generation)
    guard let root = selectedFolderURL else { throw ExportDestinationError.noSelection }
    guard isAvailable else { throw ExportDestinationError.notAvailable }
    guard isWritable else { throw ExportDestinationError.notWritable }
    if let directoryAccess { return directoryAccess }
    let access = DestinationDirectoryAccess(root: root, fileSystem: fileSystem)
    directoryAccess = access
    return access
  }

  func revalidateDirectory(_ relativePath: String) throws {
    try currentDirectoryAccess().revalidateDirectory(relativePath)
  }

  private func currentDirectoryAccess() throws -> any ExportDirectoryResolving {
    try captureDirectoryAccess(generation: directoryGeneration ?? 0)
  }

  // MARK: - Keys & Logger
  private let userDefaults: UserDefaults
  private let bookmarkDefaultsKey: String
  /// UserDefaults key for the persisted stable logical destination id, stored beside the
  /// bookmark. Survives across launches so the same destination keeps the same id even when its
  /// fingerprint drifts (network-share remount under a new path).
  private let stableIdDefaultsKey: String
  private let logger = Logger.app(.exportDestination)

  private var volumeObservers: [NSObjectProtocol] = []
  private let volumeNotificationCenter: NotificationCenter
  #if DEBUG
    private var fixtureAccess: ((URL) -> Bool)?

    func restrictFixtureAccess(to permits: @escaping (URL) -> Bool) {
      fixtureAccess = permits
    }
  #endif
  private let validationScopeAcquirer: ((URL) -> Bool)?
  private let validationScopeReleaser: ((URL) -> Void)?

  private let validationProbe: any DestinationValidationProbing
  var onValidatedFolder: ((RecoveryFolder?) -> Void)?
  private(set) var recoveryFolder: RecoveryFolder?
  let verifiesPhysicalFolder = true
  var recoveryRevision: Int { validationGeneration }
  func refreshRecoveryFolder() { revalidate() }

  private(set) var validationGeneration = 0
  private var validationTask: Task<Void, Never>?
  private(set) var isValidating = false {
    willSet { if newValue != isValidating { objectWillChange.send() } }
  }
  private struct ValidationPresentation {
    let available: Bool
    let writable: Bool
    let status: ExportDestinationStatus
    let identity: DestinationIdentity
  }
  private func invalidateValidation() {
    validationGeneration += 1
    validationTask?.cancel()
    validationTask = nil
  }

  private func publishValidation(_ next: ValidationPresentation) {
    isAvailable = next.available
    isWritable = next.writable
    status = next.status
    if identity != next.identity { identity = next.identity }
  }

  /// The **persisted** stable id, kept privately across launches for reuse. Distinct from the
  /// published `identity.stableId` (the *active* id), which is `nil` while the destination is
  /// unavailable. Seeded on first successful validate of a destination that has none, reused
  /// verbatim afterwards, and refreshed only when the user explicitly picks a *different*
  /// folder (`FolderSelectionDecision.newDestination`).
  private var persistedStableId: String?

  /// The last verified destination may be offline. Never use this for writes,
  /// live coverage or Finder. An unverified same-folder claim cannot borrow history.
  var lastExportID: String? {
    guard !isValidating, !needsHistoryCheck else { return nil }
    if let destinationId { return destinationId }
    return selectedFolderURL != nil || status == .permissionRequired ? persistedStableId : nil
  }

  /// Computes the destination fingerprint for a URL. Injectable so the network-share remount
  /// repro is a pure unit test — feed a drifted low-confidence fingerprint for the same folder
  /// and assert the stable id holds. Defaults to the live `URLResourceValues`-backed derivation.
  private let fingerprintProvider: ((URL) -> DestinationFingerprint?)?

  /// Gathers same-vs-different-folder evidence for an explicit pick by resolving the *stored*
  /// bookmark and comparing it against the freshly picked folder. Injectable so the
  /// re-selection rule is testable without round-tripping a real bookmark on a real URL.
  /// `nil` uses `defaultSameFolderEvidence(forPicked:)`.
  private let sameFolderEvidenceProvider: ((URL) -> SameFolderEvidence)?

  /// Resolves the decision for an ambiguous pick (stored bookmark won't resolve). Injectable
  /// so the branch is unit-testable; `nil` presents the production `NSAlert` confirmation
  /// (`resolveAmbiguousSelection(for:)`).
  private let ambiguityResolver: ((URL) -> FolderSelectionDecision)?

  /// Called when the user answers "Same Folder" for a pick that couldn't be compared with the
  /// previous destination, once the selection is saved and the folder is available. The app runs
  /// Import Existing Backup from here so the history is checked against the folder. Called
  /// synchronously after the new identity is published, so the import starts in the same
  /// main-actor turn and AutoSync waits for it instead of running first.
  var onAmbiguousSameFolderChosen: (() -> Void)?
  var onHistoryCheckSuperseded: (() -> Void)?
  // A volume notification replaces the probe, not the user's saved choice. Persist the
  // check beside the bookmark so quitting while unavailable cannot turn it into consent.
  private var verificationKey: String { bookmarkDefaultsKey + ".requiresHistoryCheck" }
  private var needsHistoryCheck = false {
    willSet { if newValue != needsHistoryCheck { objectWillChange.send() } }
  }
  private var verificationDelivered = false

  func historyCheckCompleted() {
    userDefaults.removeObject(forKey: verificationKey)
    if needsHistoryCheck { needsHistoryCheck = false }
    verificationDelivered = false
  }

  private func deliverHistoryCheckIfNeeded() {
    guard identity.stableId != nil, needsHistoryCheck, !verificationDelivered,
      let onAmbiguousSameFolderChosen
    else { return }
    verificationDelivered = true
    onAmbiguousSameFolderChosen()
  }

  /// Persists a security-scoped bookmark for a URL, returning success. Injectable so the
  /// save-failure branch of `applyFolderSelection` (which must NOT drop the prior stable id) is
  /// unit-testable; `nil` uses the production `saveBookmark(for:)`.
  private let bookmarkSaver: ((URL) -> Bool)?

  /// Acquires scoped access to the *stored* bookmark URL during evidence-gathering. Injectable
  /// so the "resolves but can't be scoped" → `.ambiguous` branch is unit-testable; `nil` uses
  /// `startAccessingSecurityScopedResource()`.
  private let storedBookmarkScopeAcquirer: ((URL) -> Bool)?

  /// Reads a URL's same-session file identity during evidence-gathering. Injectable so the
  /// canonical-path fallback (file id unreadable) is unit-testable; `nil` uses
  /// `fileResourceIdentifier(of:)`.
  private let fileIdentifierProvider: ((URL) -> (any NSObjectProtocol)?)?

  /// Evidence about whether an explicitly picked folder is the same destination as the one the
  /// stored bookmark points at. Keyed on **bookmark/file identity, not path** — a network
  /// share's path is exactly the drift-prone signal, so "the path differs" must not mint a new
  /// id (that would re-introduce the duplicate re-export through the picker).
  enum SameFolderEvidence: Equatable, Sendable {
    /// Stored bookmark resolved to the same folder as the pick (e.g. re-granting access to the
    /// same backup folder after a stale-bookmark prompt). Keep the stable id.
    case sameAsStored
    /// Stored bookmark resolved to a genuinely different folder. Mint a fresh stable id.
    case differentFromStored
    /// No bookmark stored yet (first-ever selection). No fork risk; seed a fresh id.
    case noStoredBookmark
    /// The stored bookmark exists but won't resolve, so same-vs-different is unknowable. Surface
    /// a confirmation rather than silently forking.
    case ambiguous
  }

  /// The decision the selection flow applies once evidence is gathered (and any ambiguity is
  /// resolved by the user).
  enum FolderSelectionDecision: Equatable, Sendable {
    /// Re-selecting the same destination: keep the persisted stable id and the stashed legacy id
    /// so records stay keyed identically. This is the picker-path guard against duplicate
    /// re-export.
    case sameDestination
    /// A genuinely different destination (or the first-ever selection): forget the prior stable
    /// id and legacy directory so a fresh id is seeded and the directory coordinator does not
    /// migrate the previous destination's records into the new one.
    case newDestination
  }

  /// Hash of the **original** bookmark bytes captured at restore time, before any stale-bookmark
  /// refresh in `restoreBookmarkIfAvailable()` overwrites the bytes in `userDefaults`. This is
  /// the legacy `<oldId>` an upgraded user's `ExportRecords/<oldId>/` directory was named under.
  /// Without this snapshot, refreshing a stale bookmark would change the bytes in defaults, the
  /// coordinator would hash the new bytes, and the existing legacy directory would silently go
  /// missing.
  private var stashedLegacyDestinationId: String?

  // MARK: - Errors
  /// Case order sets each case's bridged `NSError` code, and so the error signatures stored
  /// in Auto Export retry state. Cases with associated values are numbered first, so adding
  /// one anywhere renumbers every case without associated values. The domain comes from the
  /// type name, so renaming or moving the type also changes every stored signature.
  enum ExportDestinationError: LocalizedError, Equatable {
    static func == (lhs: ExportDestinationError, rhs: ExportDestinationError) -> Bool {
      switch (lhs, rhs) {
      case (.noSelection, .noSelection),
        (.notAvailable, .notAvailable),
        (.notWritable, .notWritable),
        (.invalidYear, .invalidYear),
        (.invalidMonth, .invalidMonth),
        (.scopeAccessDenied, .scopeAccessDenied),
        (.pathTooLong, .pathTooLong):
        return true
      case (.notDirectory(let l), .notDirectory(let r)):
        return l == r
      case (.failedToCreateFolder(let lURL, _), .failedToCreateFolder(let rURL, _)):
        return lURL == rURL
      case (.invalidRelativePath(let l), .invalidRelativePath(let r)):
        return l == r
      default:
        return false
      }
    }
    case noSelection
    case notAvailable
    case notWritable
    case invalidYear
    case invalidMonth
    case scopeAccessDenied
    case pathTooLong
    case notDirectory(URL)
    case failedToCreateFolder(URL, underlying: Error)
    /// The relative path supplied to `urlForRelativeDirectory` was rejected at the
    /// destination boundary. The associated message names the specific failure (absolute
    /// path, `..` segment, escapes root, non-directory intermediate, etc.) so the log
    /// surfaces what to fix.
    case invalidRelativePath(String)

    var errorDescription: String? {
      switch self {
      case .noSelection: return "No export folder selected."
      case .notAvailable: return "Export folder is not reachable (drive unplugged?)."
      case .notWritable: return "Export folder is read-only."
      case .invalidYear: return "Invalid year."
      case .invalidMonth: return "Invalid month."
      case .scopeAccessDenied:
        return "Could not access the selected folder due to sandbox restrictions."
      case .pathTooLong: return "The generated export path is too long."
      case .notDirectory(let url): return "Path exists but is not a folder: \(url.path)"
      case .failedToCreateFolder(let url, let underlying):
        return "Failed to create folder at \(url.path): \(underlying.localizedDescription)"
      case .invalidRelativePath(let message):
        return "Invalid relative path: \(message)"
      }
    }
  }

  // MARK: - Public Computed
  var canExportNow: Bool {
    !needsHistoryCheck && !isValidating && selectedFolderURL != nil && isAvailable && isWritable
  }
  /// Import only reads the backup folder — it does not require write access.
  var canRevealFiles: Bool { canImportNow && !needsHistoryCheck }
  var canImportNow: Bool { !isValidating && selectedFolderURL != nil && isAvailable }

  var exportUnavailableHelp: String {
    if isValidating { return "Checking export folder…" }
    if needsHistoryCheck && canImportNow {
      return "Choose File → Import Existing Backup… to verify this folder before exporting."
    }
    return status.exportHelp
  }

  var destinationWarning: String? {
    if isValidating || (needsHistoryCheck && canImportNow) { return exportUnavailableHelp }
    return canExportNow ? nil : status.warningMessage
  }

  var destinationHelp: String {
    let path = selectedFolderURL.map { "Destination: \($0.path)" }
    return [destinationWarning ?? status.exportHelp, path].compactMap { $0 }.joined(separator: "\n")
  }

  // MARK: - Lifecycle
  init(
    skipRestore: Bool = false,
    userDefaults: UserDefaults,
    bookmarkDefaultsKey: String = "ExportDestinationBookmark",
    stableIdDefaultsKey: String = "ExportDestinationStableId",
    fingerprintProvider: ((URL) -> DestinationFingerprint?)? = nil,
    sameFolderEvidenceProvider: ((URL) -> SameFolderEvidence)? = nil,
    ambiguityResolver: ((URL) -> FolderSelectionDecision)? = nil,
    bookmarkSaver: ((URL) -> Bool)? = nil,
    storedBookmarkScopeAcquirer: ((URL) -> Bool)? = nil,
    fileIdentifierProvider: ((URL) -> (any NSObjectProtocol)?)? = nil,
    volumeNotificationCenter: NotificationCenter? = nil,
    validationScopeAcquirer: ((URL) -> Bool)? = nil,
    validationScopeReleaser: ((URL) -> Void)? = nil,
    fileSystem: any FileSystemService = FileIOService(),
    validationProbe: any DestinationValidationProbing = ProductionDestinationValidationProbe()
  ) {
    precondition(
      (validationScopeAcquirer == nil) == (validationScopeReleaser == nil),
      "Validation scope acquisition and release must be injected together")
    self.volumeNotificationCenter =
      volumeNotificationCenter ?? NSWorkspace.shared.notificationCenter
    self.validationScopeAcquirer = validationScopeAcquirer
    self.validationScopeReleaser = validationScopeReleaser
    self.fileSystem = fileSystem
    self.validationProbe = validationProbe
    self.userDefaults = userDefaults
    self.bookmarkDefaultsKey = bookmarkDefaultsKey
    self.stableIdDefaultsKey = stableIdDefaultsKey
    self.fingerprintProvider = fingerprintProvider
    self.sameFolderEvidenceProvider = sameFolderEvidenceProvider
    self.ambiguityResolver = ambiguityResolver
    self.bookmarkSaver = bookmarkSaver
    self.storedBookmarkScopeAcquirer = storedBookmarkScopeAcquirer
    self.fileIdentifierProvider = fileIdentifierProvider
    self.persistedStableId = userDefaults.string(forKey: stableIdDefaultsKey)
    self.needsHistoryCheck = userDefaults.bool(forKey: verificationKey)
    if !skipRestore {
      restoreBookmarkIfAvailable()
    }
    observeVolumeChanges()
  }

  isolated deinit {
    for observer in volumeObservers {
      volumeNotificationCenter.removeObserver(observer)
    }
  }

  // MARK: - Public API

  /// Marketing-screenshot helper: puts the manager into the "destination
  /// available and writable" state with a synthetic URL whose
  /// `lastPathComponent` is the only piece the toolbar's destination indicator
  /// reads. Never called in production launches — `AppCore` calls it only for a
  /// composition with `isScreenshotMode`. Pair with
  /// `init(skipRestore: true)` so the user's real bookmark doesn't show up
  /// briefly before this override lands.
  ///
  /// The path prefix is junk on purpose: a real folder is not required, the
  /// safety scan and any other consumers of `selectedFolderURL.path` should
  /// treat the destination as empty (no actual files to enumerate). The
  /// destination identity is set to `nil` so the record stores stay
  /// unconfigured — screenshot launches never write export records.
  func configureForScreenshotMode(displayName: String = "Backup Folder") {
    let url = URL(
      fileURLWithPath: "/private/var/photo-export-screenshot-mode/\(displayName)",
      isDirectory: true)
    invalidateValidation()
    isValidating = false
    let generation = validationGeneration
    selectedFolderURL = url
    guard generation == validationGeneration else { return }
    publishValidation(
      ValidationPresentation(
        available: true, writable: true, status: .ready, identity: identity))
  }

  /// A recovery pick must prove physical identity before replacing the bookmark.
  func restoreAccess(to original: RecoveryFolder, stillCurrent: () -> Bool) async -> Bool? {
    let revision = validationGeneration
    guard let url = runFolderPanel() else { return nil }
    guard stillCurrent(), revision == validationGeneration, !needsHistoryCheck,
      driveAccess.enter()
    else { return false }
    defer { driveAccess.leave() }
    guard url.startAccessingSecurityScopedResource()
    else { return false }
    defer { url.stopAccessingSecurityScopedResource() }
    let probe = validationProbe
    let evidence = await runDetached { probe.inspect(url) }
    guard stillCurrent(), revision == validationGeneration, original.matches(evidence.folder),
      evidence.isWritable, !Task.isCancelled
    else { return false }
    return applyFolderSelection(url, decision: .sameDestination)
  }

  func selectFolder() {
    if let url = runFolderPanel() {
      processSelectedFolder(url)
    }
  }

  /// Re-picks the previous backup after the folder chosen with "Same Folder" held none of the
  /// export history's files. The pick keeps the history and is checked again: it is never treated
  /// as a different folder, because the stored bookmark now points at the folder just rejected.
  /// Returns whether the check started: false when the user cancels the panel, or the pick
  /// couldn't be saved or isn't available.
  @discardableResult
  func selectFolderKeepingHistory() async -> Bool {
    guard let url = runFolderPanel() else { return false }
    return await selectFolderKeepingHistory(at: url)
  }

  @discardableResult
  func selectFolderKeepingHistory(at url: URL) async -> Bool {
    guard applySelection(url, decision: .sameDestination, checkHistory: true) else { return false }
    let generation = validationGeneration
    await waitForValidation()
    return generation == validationGeneration && selectedFolderURL == url
      && identity.stableId != nil
  }

  /// Outcome of `useSelectedFolderAsNewDestination()`.
  enum NewDestinationOutcome: Equatable {
    /// A fresh, empty history now belongs to the folder.
    case newHistory
    /// The folder's identity is the one the history already uses, so no new history could start.
    case sameIdentity
    /// The bookmark couldn't be saved; nothing changed.
    case notSaved
  }

  /// Starts a fresh history for the selected folder, leaving the previous history in place for
  /// its own folder.
  func useSelectedFolderAsNewDestination() async -> NewDestinationOutcome {
    guard let url = selectedFolderURL else { return .notSaved }
    let previous = identity.stableId
    guard applyFolderSelection(url, decision: .newDestination, resolvingMismatch: true) else {
      return .notSaved
    }
    let generation = validationGeneration
    await waitForValidation()
    guard generation == validationGeneration, selectedFolderURL == url else { return .notSaved }
    guard let current = identity.stableId, current != previous else { return .sameIdentity }
    return .newHistory
  }

  private func runFolderPanel() -> URL? {
    let panel = NSOpenPanel()
    panel.title = "Choose Export Folder"
    panel.message = "Select a folder where your photos and videos will be exported."
    panel.canChooseFiles = false
    panel.canChooseDirectories = true
    panel.allowsMultipleSelection = false
    panel.canCreateDirectories = true
    panel.prompt = "Choose"
    return panel.runModal() == .OK ? panel.url : nil
  }

  /// Resolves the same-vs-different-folder decision for an explicitly picked folder, then
  /// applies it. Split out from `selectFolder()` (which owns the non-testable `NSOpenPanel`) so
  /// the re-selection rule can be unit-tested via the injected `sameFolderEvidenceProvider`.
  func processSelectedFolder(_ url: URL) {
    let selection = selectionDecision(for: url)
    applySelection(url, decision: selection.decision, checkHistory: selection.checkHistory)
  }

  private func selectionDecision(for url: URL) -> (
    decision: FolderSelectionDecision, checkHistory: Bool
  ) {
    let evidence = sameFolderEvidenceProvider?(url) ?? defaultSameFolderEvidence(forPicked: url)
    let decision: FolderSelectionDecision
    switch evidence {
    case .sameAsStored:
      decision = .sameDestination
    case .differentFromStored, .noStoredBookmark:
      decision = .newDestination
    case .ambiguous:
      decision = ambiguityResolver?(url) ?? resolveAmbiguousSelection(for: url)
    }
    return (decision, evidence == .ambiguous && decision == .sameDestination)
  }

  /// Applies a pick and, when `checkHistory`, asks the app to check the export history against
  /// the folder once the selection is saved and the folder is available.
  /// Returns whether the check was requested.
  @discardableResult
  private func applySelection(
    _ url: URL, decision: FolderSelectionDecision, checkHistory: Bool
  ) -> Bool {
    let applied = applyFolderSelection(url, decision: decision, checkHistory: checkHistory)
    return checkHistory && applied
  }

  /// The stored bookmark won't resolve, so we can't tell whether the user re-picked the same
  /// backup folder or a new one. Ask; the first button ("Same Folder") is the default.
  private func resolveAmbiguousSelection(for url: URL) -> FolderSelectionDecision {
    let prompt = AmbiguousFolderPrompt(folderName: url.lastPathComponent)
    let alert = NSAlert()
    alert.messageText = prompt.title
    alert.informativeText = prompt.message
    alert.alertStyle = .warning
    for title in prompt.buttons { alert.addButton(withTitle: title) }
    let index =
      alert.runModal().rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
    return prompt.decision(forButtonAt: index)
  }

  func clearSelection() {
    historyCheckCompleted()
    onHistoryCheckSuperseded?()
    invalidateValidation()
    let generation = validationGeneration
    isValidating = false
    stashedLegacyDestinationId = nil
    persistedStableId = nil
    userDefaults.removeObject(forKey: stableIdDefaultsKey)
    userDefaults.removeObject(forKey: bookmarkDefaultsKey)
    selectedFolderURL = nil
    guard generation == validationGeneration else { return }
    publishValidation(
      ValidationPresentation(
        available: false, writable: false, status: .noSelection, identity: .unavailable))
    logger.info("Cleared export destination selection")
  }

  /// Call before performing file operations that require access.
  /// Returns the URL that was scoped, or nil if access could not be acquired.
  /// The caller MUST pass the returned URL to `endScopedAccess(for:)` when done.
  func beginScopedAccess() -> URL? {
    guard let url = selectedFolderURL, driveAccess.enter() else { return nil }
    #if DEBUG
      if let fixtureAccess {
        if fixtureAccess(url) { return url }
        driveAccess.leave()
        return nil
      }
    #endif
    guard url.startAccessingSecurityScopedResource() else {
      driveAccess.leave()
      return nil
    }
    return url
  }

  func endScopedAccess(for url: URL) {
    defer { driveAccess.leave() }
    #if DEBUG
      if fixtureAccess != nil { return }
    #endif
    url.stopAccessingSecurityScopedResource()
  }

  /// Returns the URL for the <root>/<year>/<month>/ folder, optionally creating it.
  /// Month is formatted as two digits ("01" … "12").
  ///
  /// Delegates to `urlForRelativeDirectory` so all placements share path validation.
  /// Year/month-specific validation (positive year, month in `1...12`) lives here; the
  /// generic destination-escape validation lives in `urlForRelativeDirectory`.
  func urlForMonth(year: Int, month: Int, createIfNeeded: Bool = true) throws -> URL {
    guard year > 0 else { throw ExportDestinationError.invalidYear }
    guard (1...12).contains(month) else { throw ExportDestinationError.invalidMonth }
    let relativePath = "\(year)/\(String(format: "%02d", month))/"
    return try urlForRelativeDirectory(relativePath, createIfNeeded: createIfNeeded)
  }

  /// Resolves a relative directory under the export root. Rejects any path that escapes
  /// the root, contains `..`/absolute-path segments, lands at or beneath a non-directory
  /// intermediate, or exceeds the platform path length.
  ///
  /// The path is split on `/`, individual components are inspected (no `.`/`..`/empty
  /// components other than a possible trailing slash), and the resolved URL is verified
  /// to lie within the canonical root using `standardizedFileURL`. Symlink escapes are
  /// caught by canonicalizing every parent that already exists on disk and asserting the
  /// canonical path still has the root as a prefix.
  func urlForRelativeDirectory(_ relativePath: String, createIfNeeded: Bool) throws -> URL {
    try currentDirectoryAccess().urlForRelativeDirectory(
      relativePath, createIfNeeded: createIfNeeded)
  }

  // MARK: - Internal Helpers

  /// Applies an explicit folder selection. The `decision` controls stable-id continuity:
  /// `.sameDestination` keeps the persisted stable id and stashed legacy id (re-grant of the
  /// same folder); `.newDestination` forgets both so a fresh id is seeded by `validate`.
  /// Returns false when the bookmark couldn't be saved and nothing changed.
  @discardableResult
  func applyFolderSelection(
    _ url: URL, decision: FolderSelectionDecision,
    checkHistory: Bool = false, resolvingMismatch: Bool = false
  ) -> Bool {
    #if DEBUG
      if fixtureAccess?(url) == false { return false }
    #endif
    guard !driveAccess.closed, saveSelection(url, decision: decision, checkHistory: checkHistory)
    else { return false }
    // Use as New keeps the hold until its caller handles the resulting identity.
    if decision == .newDestination, !resolvingMismatch { onHistoryCheckSuperseded?() }
    validate(url: url)
    return true
  }

  private func saveSelection(_ url: URL, decision: FolderSelectionDecision, checkHistory: Bool)
    -> Bool
  {
    logger.info(
      "User selected export folder: \(url.path, privacy: .private) (decision: \(String(describing: decision), privacy: .private))"
    )
    // Save the new bookmark FIRST. Only once it succeeds do we mutate persisted identity —
    // otherwise a failed save on a `.newDestination` pick would have already dropped the *old*
    // destination's stable id while `selectedFolderURL`/`identity` still point at it, and the
    // next validate/relaunch would reseed the old destination from a possibly-drifted
    // fingerprint and re-key its records.
    guard bookmarkSaver?(url) ?? saveBookmark(for: url) else {
      status = .bookmarkSaveFailed
      return false
    }
    verificationDelivered = false
    if checkHistory {
      userDefaults.set(true, forKey: verificationKey)
      needsHistoryCheck = true
    }
    switch decision {
    case .newDestination:
      historyCheckCompleted()
      // Forget the prior destination's legacy hash and stable id. Otherwise a sequence like
      // "restore folder A → user picks new folder B" would leave A's legacy hash in place; the
      // next `currentLegacyDestinationId()` call would return A's hash and the directory
      // coordinator would migrate A's records into B's `<newId>` directory — mixing
      // destinations and stranding A. Clearing the stable id lets `validate` seed a fresh one
      // for B.
      stashedLegacyDestinationId = nil
      persistedStableId = nil
      userDefaults.removeObject(forKey: stableIdDefaultsKey)
    case .sameDestination:
      // Re-granting access to the SAME folder. Keep the stable id (records stay keyed
      // identically) and the stashed legacy id (so the coordinator can still find the original
      // `ExportRecords/<oldId>/` even though the bytes were just overwritten).
      break
    }
    invalidateValidation()
    let generation = validationGeneration
    isValidating = true
    guard generation == validationGeneration else { return false }
    selectedFolderURL = url
    guard generation == validationGeneration else { return false }
    return true
  }

  /// Legacy destination-id derivation: SHA-256 of the security-scoped bookmark bytes.
  /// Kept around exclusively so `ExportRecordsDirectoryCoordinator` can locate legacy
  /// `ExportRecords/<oldId>/` directories during the lazy migration.
  static func legacyDestinationId(from bookmarkData: Data) -> String {
    let digest = SHA256.hash(data: bookmarkData)
    return digest.map { String(format: "%02x", $0) }.joined()
  }

  /// Returns the legacy `<oldId>` for the currently selected folder, or `nil` if no bookmark
  /// is stored. Used by `ExportRecordsDirectoryCoordinator` during destination configure to
  /// decide whether a legacy `ExportRecords/<oldId>/` directory needs renaming.
  ///
  /// Prefers the `stashedLegacyDestinationId` snapshot captured during
  /// `restoreBookmarkIfAvailable()` — that's the hash of the *original* bookmark bytes, which
  /// is what the upgraded user's existing `ExportRecords/<oldId>/` directory was named under.
  /// Falls back to hashing the current bookmark bytes only when no snapshot exists (e.g. a
  /// brand-new selection via `applyFolderSelection(_:decision:)`, with no legacy directory).
  func currentLegacyDestinationId() -> String? {
    if let stashed = stashedLegacyDestinationId { return stashed }
    guard let data = userDefaults.data(forKey: bookmarkDefaultsKey) else { return nil }
    return Self.legacyDestinationId(from: data)
  }

  /// Publishes the unavailable identity (no active stable id, no fingerprint). The *persisted*
  /// stable id is intentionally left untouched for reuse when the destination returns; only the
  /// published active id is cleared. Publishing the persisted id while unavailable would make
  /// the lifecycle coordinator see an unchanged id on unplug and skip its
  /// destination-unavailable handling.
  private func publishUnavailableIdentity() {
    if identity != .unavailable { identity = .unavailable }
  }

  /// Legacy low-confidence id for the currently selected folder. Returns the
  /// volumeIdentifier-based digest the previous code used as the record-store directory name
  /// for drives without a volume UUID; returns nil for high-confidence drives or when no
  /// folder is selected. `ExportRecordsDirectoryCoordinator` accepts this as a secondary
  /// legacy id so existing low-confidence record stores keep working across the upgrade.
  func currentPreV2LowConfidenceLegacyId() -> String? {
    guard let url = selectedFolderURL else { return nil }
    return DestinationFingerprint.preV2LowConfidenceId(for: url)
  }

  /// Default same-vs-different-folder evidence: resolve the *stored* bookmark and compare it to
  /// the freshly picked folder by **same-session file identity** (`fileResourceIdentifier`), not
  /// path. The path is the drift-prone signal a network share changes across remount, so a
  /// path comparison would re-introduce the picker-path duplicate re-export; the file identity
  /// is stable for the lifetime of the mount regardless of where it mounted. Falls back to a
  /// canonical-path comparison only when file ids are unreadable.
  private func defaultSameFolderEvidence(forPicked pickedURL: URL) -> SameFolderEvidence {
    guard let storedData = userDefaults.data(forKey: bookmarkDefaultsKey) else {
      return .noStoredBookmark
    }
    var isStale = false
    guard
      let storedURL = try? URL(
        resolvingBookmarkData: storedData,
        options: [.withSecurityScope],
        relativeTo: nil,
        bookmarkDataIsStale: &isStale)
    else {
      return .ambiguous
    }
    let acquireScope = storedBookmarkScopeAcquirer ?? { $0.startAccessingSecurityScopedResource() }
    let storedScoped = acquireScope(storedURL)
    // Only balance a real acquire with a real release; an injected acquirer didn't actually scope.
    defer {
      if storedScoped, storedBookmarkScopeAcquirer == nil {
        storedURL.stopAccessingSecurityScopedResource()
      }
    }
    // If scoped access can't be acquired (old drive unplugged / stale bookmark / sandbox-denied
    // — the normal re-grant-after-stale flow), the stored URL is not live: its resource-key and
    // path reads would be unreliable and could block on kernel I/O. Crucially, the canonical-path fallback below would then compare a dead stored
    // path against the fresh pick and, for a network share remounted at a new path, classify the
    // SAME destination as `.differentFromStored` — forking the id and re-exporting. Surface the
    // confirmation instead of guessing.
    guard storedScoped else { return .ambiguous }

    let fileId = fileIdentifierProvider ?? { Self.fileResourceIdentifier(of: $0) }
    if let storedFID = fileId(storedURL), let pickedFID = fileId(pickedURL) {
      return storedFID.isEqual(pickedFID) ? .sameAsStored : .differentFromStored
    }
    // File identity unreadable (rare). An equal canonical path is still strong evidence it's the
    // same folder (two folders can't share a canonical path), so keep `.sameAsStored`. But
    // differing paths are genuinely ambiguous: it could be a genuinely different folder OR the
    // same destination reached through a different path (the drift-prone signal). Minting a new
    // id on a path difference would reintroduce duplicate re-export, so surface the
    // confirmation instead of guessing `.differentFromStored`.
    let storedPath = storedURL.resolvingSymlinksInPath().standardizedFileURL.path
    let pickedPath = pickedURL.resolvingSymlinksInPath().standardizedFileURL.path
    return storedPath == pickedPath ? .sameAsStored : .ambiguous
  }

  /// Same-session-stable file identity for a folder URL, used to compare two URLs for
  /// "same folder" without trusting their paths. Returns `nil` when the resource value can't
  /// be read.
  private static func fileResourceIdentifier(of url: URL) -> (any NSObjectProtocol)? {
    (try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]))?.fileResourceIdentifier
  }

  private func saveBookmark(for url: URL) -> Bool {
    do {
      let data = try url.bookmarkData(
        options: [.withSecurityScope],
        includingResourceValuesForKeys: nil,
        relativeTo: nil
      )
      userDefaults.set(data, forKey: bookmarkDefaultsKey)
      return true
    } catch {
      logger.error(
        "Failed to create bookmark: \(String(describing: error), privacy: .private)")
      return false
    }
  }

  private func restoreBookmarkIfAvailable() {
    guard let data = userDefaults.data(forKey: bookmarkDefaultsKey) else {
      status = .noSelection
      publishUnavailableIdentity()
      return
    }
    // Capture the legacy hash from the *original* bytes before any stale-bookmark refresh.
    // The coordinator relies on this to find existing `ExportRecords/<oldId>/` directories
    // written by previous app versions; refreshing the bookmark would otherwise change the
    // hash and silently orphan those records.
    stashedLegacyDestinationId = Self.legacyDestinationId(from: data)
    do {
      var isStale = false
      let url = try URL(
        resolvingBookmarkData: data,
        options: [.withSecurityScope],
        relativeTo: nil,
        bookmarkDataIsStale: &isStale
      )
      selectedFolderURL = url
      validate(url: url) { [weak self] in
        guard let self, isStale, self.isAvailable else { return }
        self.logger.info("Bookmark data is stale; refreshing now that destination validated")
        _ = self.saveBookmark(for: url)
      }
      // Refresh a stale bookmark only after `validate` confirms the URL is
      // actually accessible. The synchronous `url.bookmarkData(...)` call
      // inside `saveBookmark` blocks on kernel I/O when the underlying path
      // is unreachable or sandbox-denied, which can stall launch.
      // If the destination isn't usable, the user will be prompted
      // to re-select; the refresh happens naturally on their next selection.

    } catch {
      logger.error(
        "Failed to restore bookmark: \(String(describing: error), privacy: .private)")
      invalidateValidation()
      isValidating = false
      selectedFolderURL = nil
      publishValidation(
        ValidationPresentation(
          available: false, writable: false, status: .permissionRequired, identity: .unavailable))
      // Keep `stashedLegacyDestinationId` (set above from the *original* bytes). A failed
      // resolution is exactly when an upgrader will re-select the same folder; clearing the
      // stash here would make `currentLegacyDestinationId()` fall back to hashing the *new*
      // bookmark bytes, so the directory coordinator couldn't find the existing
      // `ExportRecords/<oldBookmarkHash>/` and would orphan the records. It is cleared only on an
      // explicit `.newDestination` selection or `clearSelection()`.
    }
  }

  func didEject() {
    invalidateValidation()
    isValidating = false
    recoveryFolder = nil
    publishValidation(
      ValidationPresentation(
        available: false, writable: false, status: .unreachable, identity: .unavailable))
  }

  func revalidate() {
    guard let url = selectedFolderURL else { return }
    validate(url: url)
  }

  func waitForValidation() async {
    while let task = validationTask {
      let generation = validationGeneration
      await task.value
      if generation == validationGeneration { return }
    }
  }

  private func validate(url: URL, onValidated: @escaping @MainActor () -> Void = {}) {
    guard driveAccess.enter() else { return }
    invalidateValidation()
    let generation = validationGeneration
    isValidating = true
    let started = validationScopeAcquirer?(url) ?? url.startAccessingSecurityScopedResource()
    guard generation == validationGeneration, selectedFolderURL == url else {
      if started { releaseValidationScope(url) }
      driveAccess.leave()
      return
    }
    guard started else {
      driveAccess.leave()
      recoveryFolder = nil
      verificationDelivered = false
      isValidating = false
      publishValidation(
        ValidationPresentation(
          available: false, writable: false, status: .permissionRequired, identity: .unavailable))
      guard generation == validationGeneration, selectedFolderURL == url else { return }
      onValidated()
      return
    }
    let fingerprint = fingerprintProvider.map { $0(url) }
    let probe = validationProbe
    let release = validationScopeReleaser
    validationTask = Task { [weak self, driveAccess] in
      let result = await withCheckedContinuation { continuation in
        DispatchQueue.global(qos: .utility).async {
          continuation.resume(returning: probe.inspect(url))
        }
      }
      if let release { release(url) } else { url.stopAccessingSecurityScopedResource() }
      driveAccess.leave()
      guard let self else { return }
      self.finishValidation(
        result, url: url, generation: generation, fingerprint: fingerprint,
        onValidated: onValidated)
      if self.validationGeneration == generation { self.validationTask = nil }
    }
  }

  private func releaseValidationScope(_ url: URL) {
    if let validationScopeReleaser {
      validationScopeReleaser(url)
    } else {
      url.stopAccessingSecurityScopedResource()
    }
  }

  private func finishValidation(
    _ result: DestinationValidationResult, url: URL, generation: Int,
    fingerprint: DestinationFingerprint??, onValidated: @MainActor () -> Void
  ) {
    guard generation == validationGeneration, selectedFolderURL == url else { return }
    recoveryFolder = result.folder
    onValidatedFolder?(result.folder)
    guard generation == validationGeneration, selectedFolderURL == url else { return }
    var nextIdentity = DestinationIdentity.unavailable
    if result.isAvailable, let fingerprint = fingerprint ?? result.fingerprint {
      if persistedStableId == nil {
        persistedStableId = fingerprint.id  // keying-id-ok: seeds a fresh stable id
        userDefaults.set(persistedStableId, forKey: stableIdDefaultsKey)
      }
      nextIdentity = DestinationIdentity(stableId: persistedStableId, fingerprint: fingerprint)
    }
    isValidating = false
    publishValidation(
      ValidationPresentation(
        available: result.isAvailable, writable: result.isWritable, status: result.status,
        identity: nextIdentity))
    guard generation == validationGeneration, selectedFolderURL == url else { return }
    onValidated()
    guard generation == validationGeneration, selectedFolderURL == url else { return }
    if identity.stableId == nil { verificationDelivered = false }
    deliverHistoryCheckIfNeeded()
  }

  private func observeVolumeChanges() {
    let center = volumeNotificationCenter
    let mountObs = center.addObserver(
      forName: NSWorkspace.didMountNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor in
        self.revalidate()
      }
    }
    let unmountObs = center.addObserver(
      forName: NSWorkspace.didUnmountNotification,
      object: nil,
      queue: .main
    ) { [weak self] _ in
      guard let self else { return }
      Task { @MainActor in
        self.revalidate()
      }
    }
    volumeObservers = [mountObs, unmountObs]
  }
}
