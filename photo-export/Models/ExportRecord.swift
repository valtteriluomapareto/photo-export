import Foundation

enum ExportStatus: String, Codable, Equatable {
  case pending
  case inProgress
  case done
  case failed
}

/// Per-variant export state. One of these lives in an `ExportRecord`'s
/// `variants` dictionary for each variant the pipeline has touched for the
/// asset.
///
/// `subfolder` records the path component
/// inside the placement folder where the file actually landed. `nil` means
/// "bare placement path" — what every record written before this field
/// existed decodes to. Today's writer sets it to `"videos"` for variants
/// of a standalone-video asset under `videoLayout = .subfolder`, and `nil`
/// for everything else. Reuse-source and reconcile consult this field
/// rather than recomputing from the current setting, so a mid-life toggle
/// flip cannot mis-probe a file's true location.
struct ExportVariantRecord: Codable, Equatable {
  var filename: String?
  var status: ExportStatus
  var exportDate: Date?
  var lastError: String?
  /// Path component inside the placement folder (e.g. `"videos"`). `nil`
  /// resolves to the bare placement path.
  var subfolder: String?
  var reason: ExportVariantReason?
  /// What the export did about the location from Photos. `nil` when nothing was needed.
  var location: ExportedLocation?

  /// On a completed edited-side variant, whether its file was made while the photo had no
  /// edits, as "Convert HEIC to JPEG" does. Such a file can't stand in for an edit made
  /// later. `nil` when unknown: records from older versions, and every other variant.
  var precedesEdits: Bool?

  init(
    filename: String?, status: ExportStatus, exportDate: Date?, lastError: String?,
    subfolder: String? = nil, reason: ExportVariantReason? = nil, precedesEdits: Bool? = nil,
    location: ExportedLocation? = nil
  ) {
    self.filename = filename
    self.status = status
    self.exportDate = exportDate
    self.lastError = lastError
    self.subfolder = subfolder
    self.reason = reason
    self.precedesEdits = precedesEdits
    self.location = location
  }

  /// Interrupted recovery may retain an earlier success date; its failure time is unknown.
  var failureDate: Date? { status == .failed && reason != .interrupted ? exportDate : nil }

  private enum CodingKeys: String, CodingKey {
    case filename, status, exportDate, lastError, subfolder, reason, precedesEdits, location
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    filename = try container.decodeIfPresent(String.self, forKey: .filename)
    status = try container.decode(ExportStatus.self, forKey: .status)
    exportDate = try container.decodeIfPresent(Date.self, forKey: .exportDate)
    lastError = try container.decodeIfPresent(String.self, forKey: .lastError)
    subfolder = try container.decodeIfPresent(String.self, forKey: .subfolder)
    precedesEdits = try container.decodeIfPresent(Bool.self, forKey: .precedesEdits)
    if container.contains(.reason) {
      reason = try container.decodeIfPresent(ExportVariantReason.self, forKey: .reason)
    } else {
      reason = status == .failed ? ExportVariantReason.decodeLegacy(message: lastError) : nil
    }
    // A value from a newer version must not make the history unreadable.
    let savedLocation = try container.decodeIfPresent(String.self, forKey: .location)
    location = savedLocation.flatMap(ExportedLocation.init)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encodeIfPresent(filename, forKey: .filename)
    try container.encode(status, forKey: .status)
    try container.encodeIfPresent(exportDate, forKey: .exportDate)
    try container.encodeIfPresent(lastError, forKey: .lastError)
    try container.encodeIfPresent(subfolder, forKey: .subfolder)
    // Explicit null distinguishes new ordinary failures from legacy string sentinels.
    try container.encode(reason, forKey: .reason)
    try container.encodeIfPresent(location, forKey: .location)
    try container.encodeIfPresent(precedesEdits, forKey: .precedesEdits)
  }

  /// The value of `precedesEdits` for a file of `variant` made from the photo as it is now.
  static func precedesEdits(_ variant: ExportVariant, hasAdjustments: Bool) -> Bool? {
    ExportVariant.editedSide.contains(variant) ? !hasAdjustments : nil
  }
}

extension [ExportVariant: ExportVariantRecord] {
  /// The records that still describe the photo. Once it has edits, files made before them no
  /// longer count as its edited version. A file with an added location doesn't count as the
  /// original when `required` has both, unless Photos' own bytes were saved with it.
  func current(hasAdjustments: Bool, required: Set<ExportVariant>) -> Self {
    let needsUntouchedOriginal = required.isSuperset(of: [.original, .edited])
    return filter { variant, record in
      guard record.status == .done else { return true }
      if hasAdjustments, record.precedesEdits == true { return false }
      return !(needsUntouchedOriginal && variant == .original && record.location == .embedded)
    }
  }

  /// Completed edited-side variants from versions that didn't save `precedesEdits`.
  var withUnknownEdits: [ExportVariant] {
    ExportVariant.editedSide.filter {
      self[$0]?.status == .done && self[$0]?.precedesEdits == nil
    }
  }
}

/// Display copy for typed recoverable failure reasons. The reason, rather than
/// persisted human-readable text, selects the UI rendering with
/// non-promising but softer copy and `.secondary` color rather than red.
///
/// Add new cases here only when the failure has a clearly recoverable shape;
/// generic `.failed` variants with arbitrary error messages should keep the
/// hard-failure rendering. The promise the UI makes is "future exports will
/// try again," which is true for these named cases because the pipeline
/// retries any non-`.done` variant on the next enqueue.
enum ExportVariantRecovery {
  /// Variant was left as `.inProgress` before the app crashed or was force-
  /// quit. Recovered to `.failed` with this message at load time. Also used
  /// to migrate legacy flat records whose status was `.inProgress`.
  static let interruptedMessage = "Interrupted before completion"

  /// Photos did not provide an edited-side resource for an asset whose
  /// `hasAdjustments == true`. Sometimes transient (an iCloud full-size
  /// render that hasn't materialised) and sometimes persistent (PhotoKit
  /// just doesn't expose one). The export pipeline will attempt a
  /// `_orig` fallback after the main variant loop; on success the
  /// variant's `lastError` is rewritten to
  /// `editedUnavailableOriginalBackedUpMessage` so future runs know the
  /// asset is covered.
  static let editedResourceUnavailableMessage = "Edited resource unavailable"

  /// Terminal state when the edited resource was unavailable
  /// AND the `_orig` fallback successfully wrote the original. The asset
  /// is considered covered under `.edited` selection — `isExported`
  /// returns true and the queue stops re-attempting the edit.
  ///
  /// Disambiguating sentinel rather than a filename-shape check (e.g.
  /// "filename ends in `_orig`") because that shape collides with real
  /// user filenames like `vacation_orig.JPG`. Per-PR review feedback.
  static let editedUnavailableOriginalBackedUpMessage =
    "Edited resource unavailable; original backed up as _orig"

  /// The asset is tagged as a Live Photo (`PHAsset.mediaSubtypes.contains(.photoLive)`)
  /// but PhotoKit's resource enumeration did not deliver a `.pairedVideo` resource at
  /// fetch time. A known iCloud data-availability state — the still side is on disk,
  /// the motion side is genuinely absent in Photos's view.
  ///
  /// ExportCompletionPolicy treats this reason as covered when the still is
  /// exported. A generic resource failure remains retryable.
  ///
  /// The planner also skips re-queueing variants in this state, so re-exports
  /// don't churn against the same missing resource. If Photos later materializes
  /// the motion side, `libraryRevision` bumps and the next fetch re-detects from
  /// scratch.
  static let pairedVideoUnavailableMessage =
    "Photos has no exportable paired video resource for this Live Photo"

  /// Returns true when the reason identifies a known recoverable case the UI
  /// can render with softer copy.
  static func isRecoverable(_ reason: ExportVariantReason?) -> Bool {
    friendlyCopy(for: reason, label: "") != nil
  }

  /// User-facing copy for a recoverable failure. Returns nil when the
  /// reason is not a known case — callers fall back to the raw error.
  static func friendlyCopy(for reason: ExportVariantReason?, label: String) -> String? {
    switch reason {
    case .interrupted:
      return "\(label): Will retry on next export"
    case .editedResourceUnavailable:
      return "\(label) version could not be exported this time. Future exports will try again."
    case .editedUnavailableOriginalBackedUp:
      return "\(label) version was unavailable. The original was saved as a `_orig` companion."
    case .pairedVideoUnavailable:
      return
        "\(label): Photos doesn't currently expose a paired video for this Live Photo. The still was exported."
    default:
      return nil
    }
  }
}

/// Canonical export state for a single Photos asset.
///
/// The current on-disk schema stores per-variant state inside `variants`. The
/// `Codable` implementation decodes both the current schema and the legacy
/// flat shape (single `filename` + `status` + `exportDate` + `lastError`) so
/// existing snapshots and JSONL logs keep working across upgrade. Legacy flat
/// records are synthesized into a single `.original` variant.
///
/// Encoding always emits the new schema. Legacy fields are dropped on the
/// next write/compaction.
struct ExportRecord: Codable, Equatable {
  let id: String  // PHAsset.localIdentifier
  var year: Int
  var month: Int  // 1…12
  var relPath: String  // e.g., "2025/02/"
  var variants: [ExportVariant: ExportVariantRecord]

  init(
    id: String,
    year: Int,
    month: Int,
    relPath: String,
    variants: [ExportVariant: ExportVariantRecord] = [:]
  ) {
    self.id = id
    self.year = year
    self.month = month
    self.relPath = relPath
    self.variants = variants
  }

  // MARK: - Codable

  private enum CodingKeys: String, CodingKey {
    case id, year, month, relPath, variants
    // Legacy flat fields
    case filename, status, exportDate, lastError
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.id = try container.decode(String.self, forKey: .id)
    self.year = try container.decode(Int.self, forKey: .year)
    self.month = try container.decode(Int.self, forKey: .month)
    self.relPath = try container.decode(String.self, forKey: .relPath)

    let decodedVariants = try container.decodeIfPresent(
      [String: ExportVariantRecord].self, forKey: .variants)

    if let decodedVariants, !decodedVariants.isEmpty {
      var map: [ExportVariant: ExportVariantRecord] = [:]
      for (key, value) in decodedVariants {
        guard let variant = ExportVariant(rawValue: key) else { continue }
        map[variant] = value
      }
      self.variants = map
      return
    }

    // Legacy flat record: synthesize a single `.original` variant.
    let legacyFilename = try container.decodeIfPresent(String.self, forKey: .filename)
    let legacyStatus = try container.decodeIfPresent(ExportStatus.self, forKey: .status) ?? .pending
    let legacyExportDate = try container.decodeIfPresent(Date.self, forKey: .exportDate)
    let legacyError = try container.decodeIfPresent(String.self, forKey: .lastError)

    let migratedStatus: ExportStatus
    let migratedError: String?
    if legacyStatus == .inProgress {
      migratedStatus = .failed
      migratedError = ExportVariantRecovery.interruptedMessage
    } else {
      migratedStatus = legacyStatus
      migratedError = legacyError
    }

    self.variants = [
      .original: ExportVariantRecord(
        filename: legacyFilename,
        status: migratedStatus,
        exportDate: legacyExportDate,
        lastError: migratedError,
        reason: legacyStatus == .inProgress
          ? .interrupted
          : (legacyStatus == .failed ? ExportVariantReason.decodeLegacy(message: legacyError) : nil)
      )
    ]
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(year, forKey: .year)
    try container.encode(month, forKey: .month)
    try container.encode(relPath, forKey: .relPath)
    // Encode variants with stable string keys.
    var stringKeyed: [String: ExportVariantRecord] = [:]
    for (variant, record) in variants {
      stringKeyed[variant.rawValue] = record
    }
    try container.encode(stringKeyed, forKey: .variants)
  }
}

struct ExportRecordMutation: Codable, Equatable {
  enum Operation: String, Codable {
    case upsert
    case delete
  }

  let op: Operation
  let id: String
  var record: ExportRecord?

  static func upsert(_ record: ExportRecord) -> ExportRecordMutation {
    ExportRecordMutation(op: .upsert, id: record.id, record: record)
  }

  static func delete(id: String) -> ExportRecordMutation {
    ExportRecordMutation(op: .delete, id: id, record: nil)
  }
}

enum MonthExportStatus: String {
  case notExported
  case partial
  case complete
}

struct MonthStatusSummary: Equatable {
  let year: Int
  let month: Int
  let exportedCount: Int
  let totalCount: Int
  let status: MonthExportStatus
}
