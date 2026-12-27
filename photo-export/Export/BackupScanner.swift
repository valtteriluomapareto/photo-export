import AVFoundation
import CoreGraphics
import Foundation
import ImageIO
import Photos
import os

/// Scans a backup folder in YYYY/MM/ layout and matches files to Photos library assets. The
/// folders under `Collections/` are scanned and matched in `BackupScanner+Collections.swift`.
///
/// Used by the "Import Existing Backup…" feature to rebuild local export state
/// from an existing backup folder on a fresh install.
struct BackupScanner {

  // MARK: - Types

  /// A file discovered in the backup folder's YYYY/MM/ hierarchy.
  ///
  /// `subfolder` records the subfolder inside the month directory
  /// where the file was found — `nil` for files directly under `YYYY/MM/`,
  /// `"videos"` for files inside the `YYYY/MM/videos/` subfolder that the
  /// videos-in-a-subfolder export layout writes. The matcher classifies the
  /// variant by filename/stem regardless of where the file sits, so a paired
  /// motion `.MOV` that the user manually moved into `videos/` is still
  /// recognised; the subfolder is preserved here so the rebuilt record carries
  /// the file's actual on-disk location for reconcile and reuse-source.
  struct ScannedFile: Equatable {
    let url: URL
    /// The `YYYY/MM` folder the file was found in; `0` for files in a collection folder.
    let year: Int
    let month: Int
    let filename: String
    /// Filename with collision suffix ` (N)` stripped, e.g. "IMG_0001.jpg" from "IMG_0001 (2).jpg"
    let baseFilename: String
    let hasCollisionSuffix: Bool
    let fileExtension: String
    let modificationDate: Date?
    let fileSize: UInt64?
    /// `nil` ⇒ the bare placement path. Currently the scanner only emits
    /// `"videos"` for files discovered inside the `videos/` subfolder.
    let subfolder: String?

    init(
      url: URL,
      year: Int,
      month: Int,
      filename: String,
      baseFilename: String,
      hasCollisionSuffix: Bool,
      fileExtension: String,
      modificationDate: Date?,
      fileSize: UInt64?,
      subfolder: String? = nil
    ) {
      self.url = url
      self.year = year
      self.month = month
      self.filename = filename
      self.baseFilename = baseFilename
      self.hasCollisionSuffix = hasCollisionSuffix
      self.fileExtension = fileExtension
      self.modificationDate = modificationDate
      self.fileSize = fileSize
      self.subfolder = subfolder
    }
  }

  /// The outcome of matching scanned backup files against the Photos library.
  struct MatchResult {
    /// Files that matched exactly one Photos asset with strong confirmation.
    var matched: [MatchedExportFile] = []
    /// Files where multiple Photos assets fit equally well.
    var ambiguous: [ScannedFile] = []
    /// Files with no matching Photos asset found.
    var unmatched: [ScannedFile] = []
  }

  /// A scanned file that has been unambiguously matched to a Photos asset, along with which
  /// variant of that asset the file represents.
  struct MatchedExportFile {
    let file: ScannedFile
    let asset: AssetDescriptor
    var variant: ExportVariant
    let traits: AssetTraits
    /// Photos' own file is next to this one, which has a location added.
    var hasUntouchedOriginal = false

    /// For the imported record. A file found after the photo was edited may be older than the
    /// edit, so only an unedited photo settles it.
    var precedesEdits: Bool? {
      asset.hasAdjustments
        ? nil : ExportVariantRecord.precedesEdits(variant, hasAdjustments: false)
    }
  }

  /// What the asset's resources say about how it exports, for `DetectedExportSetting`.
  struct AssetTraits {
    /// From the resources: `AssetDescriptor.isLivePhoto` can miss Live Photos while the app's
    /// own setting for them is off.
    let isLivePhoto: Bool
    /// "Convert HEIC to JPEG" would convert the photo, or its edit when that is HEIC too.
    let isConvertible: Bool
    /// Edited, and an edit exported alone has the original's filename, so it is matched as
    /// `.original`. Edited videos usually list no edited resource to compare.
    let editLooksLikeOriginal: Bool
  }

  /// Progress updates emitted during scan/match.
  enum ImportStage: Equatable {
    case scanningBackupFolder
    case readingPhotosLibrary
    case matchingAssets(matched: Int, total: Int)
    case rebuildingLocalState
    case reconcilingDiskState
    case done
  }

  static let logger = Logger.app(.backupScanner)

  // MARK: - Collision suffix pattern

  /// Matches the app's collision suffix pattern: ` (N)` before the extension.
  /// e.g., "IMG_0001 (2).jpg" → base "IMG_0001", suffix " (2)"
  private static let collisionSuffixPattern = try! NSRegularExpression(
    pattern: #" \(\d+\)$"#)

  /// Strips the collision suffix from a filename stem (no extension).
  /// Returns the stripped stem and whether a suffix was found.
  static func stripCollisionSuffix(from stem: String) -> (stripped: String, hadSuffix: Bool) {
    let range = NSRange(stem.startIndex..., in: stem)
    if let match = collisionSuffixPattern.firstMatch(in: stem, range: range) {
      let matchRange = Range(match.range, in: stem)!
      let stripped = String(stem[stem.startIndex..<matchRange.lowerBound])
      return (stripped, true)
    }
    return (stem, false)
  }

  // MARK: - Backup folder scanning

  /// Enumerates files in YYYY/MM/ directories under the backup root.
  /// Only considers directories where YYYY is a 4-digit year and MM is 01–12.
  static func scanBackupFolder(
    at rootURL: URL, directoryReader: any BackupDirectoryReading = ProductionBackupDirectoryReader()
  ) throws -> [ScannedFile] {
    var results: [ScannedFile] = []

    let yearEntries = try readDirectory(rootURL, keys: [.isDirectoryKey], reader: directoryReader)

    for yearDir in yearEntries {
      // Each entry checks for cancellation first; a read already in progress completes.
      try Task.checkCancellation()
      guard let year = parseYear(yearDir.lastPathComponent) else { continue }
      guard try isDirectory(yearDir, reader: directoryReader) else { continue }

      let monthEntries = try readDirectory(
        yearDir, keys: [.isDirectoryKey], reader: directoryReader)

      for monthDir in monthEntries {
        try Task.checkCancellation()
        guard let month = parseMonth(monthDir.lastPathComponent) else { continue }
        guard try isDirectory(monthDir, reader: directoryReader) else { continue }

        // Files directly under YYYY/MM/ (subfolder = nil).
        try appendFiles(
          in: monthDir, year: year, month: month, subfolder: nil,
          reader: directoryReader, into: &results)

        // Also descend into YYYY/MM/videos/ (if present) so files written
        // under the subfolder layout are discovered by Import Existing Backup.
        let videosDir = monthDir.appendingPathComponent("videos", isDirectory: true)
        try Task.checkCancellation()
        if try isDirectory(videosDir, reader: directoryReader, optional: true) {
          try appendFiles(
            in: videosDir, year: year, month: month, subfolder: "videos",
            reader: directoryReader, into: &results)
        }
      }
    }

    logger.info("Scanned \(results.count) files in backup folder")
    return results
  }

  /// Enumerates regular files directly inside `directory` and emits a
  /// `ScannedFile` for each into `results`. Used by `scanBackupFolder` to walk
  /// both the bare month directory and its optional `videos/` child.
  /// Caller passes `subfolder = nil` for files at the month root and
  /// `subfolder = "videos"` for files in the subfolder.
  private static func appendFiles(
    in directory: URL,
    year: Int,
    month: Int,
    subfolder: String?,
    reader: any BackupDirectoryReading,
    into results: inout [ScannedFile]
  ) throws {
    let files = try readDirectory(
      directory, keys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
      reader: reader)

    for fileURL in files {
      try Task.checkCancellation()
      let type = try readValues(fileURL, keys: [.isRegularFileKey], reader: reader)
      guard let regular = type.isRegularFile else {
        throw BackupScanReadError(path: fileURL.path, detail: "File type is unavailable")
      }
      guard regular else { continue }

      let filename = fileURL.lastPathComponent
      let ext = fileURL.pathExtension
      let stem = (filename as NSString).deletingPathExtension
      let (baseStem, hadSuffix) = stripCollisionSuffix(from: stem)
      let baseFilename =
        ext.isEmpty ? baseStem : baseStem + "." + ext

      let resourceValues = try? fileURL.resourceValues(forKeys: [
        .contentModificationDateKey, .fileSizeKey,
      ])

      results.append(
        ScannedFile(
          url: fileURL,
          year: year,
          month: month,
          filename: filename,
          baseFilename: baseFilename,
          hasCollisionSuffix: hadSuffix,
          fileExtension: ext.lowercased(),
          modificationDate: resourceValues?.contentModificationDate,
          fileSize: resourceValues?.fileSize.map(UInt64.init),
          subfolder: subfolder
        ))
    }
  }

  // MARK: - Asset fingerprint (cheap, built once per asset)

  /// Per-resource snapshot used by the matcher. Filename + the optional
  /// PhotoKit-reported file size; the size is used as a last-resort
  /// discriminator when otherwise-identical bursts would land in the
  /// "ambiguous" bucket.
  struct ResourceFingerprint: Sendable, Equatable {
    let filename: String
    let fileSize: Int64?
  }

  /// Value-type snapshot of an asset's metadata, built once per asset batch.
  /// Avoids repeated resource lookups during matching.
  struct AssetFingerprint {
    let localIdentifier: String
    let mediaType: PHAssetMediaType
    let creationDate: Date?
    /// Seconds since reference date, truncated — used as hash key for fast lookup
    let creationSecond: Int?
    let pixelWidth: Int
    let pixelHeight: Int
    let duration: TimeInterval
    /// Whether Photos reports this asset as adjusted at fingerprint time.
    let hasAdjustments: Bool
    /// True when the asset is a Live Photo. Used by the classifier to decide whether
    /// `.mov` siblings of an image resource are paired-video variants.
    let isLivePhoto: Bool
    /// Original-side resources (`.photo`, `.video`, `.alternatePhoto`).
    let originalResources: [ResourceFingerprint]
    /// Edited-side resources (`.fullSizePhoto`, `.fullSizeVideo`).
    let editedResources: [ResourceFingerprint]
    /// Live Photo motion file (unedited): `.pairedVideo`. Empty for non-Live-Photo
    /// assets. Kept separate from `originalResources` because the classifier needs to
    /// disambiguate `IMG_0001.mov` (Live Photo paired video) from a same-named
    /// full-length video asset's `.video` resource.
    let pairedVideoResources: [ResourceFingerprint]
    /// Live Photo motion file (rendered): `.fullSizePairedVideo`. Empty when Photos
    /// hasn't materialised an edited motion companion or for non-Live-Photo assets.
    let editedPairedVideoResources: [ResourceFingerprint]
    /// Lowercased stem at which "Convert HEIC to JPEG" writes this asset's `.edited` still as
    /// `<stem>.JPG`. Nil when nothing would be converted, or when the original is itself a
    /// JPEG, so the two can't be told apart by name.
    let convertedStemLowercased: String?

    // Case-folded lookup sets, computed once in `buildFingerprints` (the struct's whole
    // reason to exist is "built once per asset batch" — recomputing these per match would
    // reintroduce the per-asset work the snapshot exists to avoid). PhotoKit reports
    // resource filenames in whatever case the capture device used (e.g. `IMG_0001.HEIC`),
    // while the on-disk export can carry a different case (`IMG_0001.heic` — Photos'
    // edited-render resource is lowercase). Matching folds case on both sides; PhotoKit
    // never reports two resources on one asset differing only by case, and the
    // case-insensitive destination filesystem guarantees the scanned files can't collide
    // by case either, so folding cannot manufacture a false match. Extension comparisons
    // already lowercase both sides.
    let originalResourceFilenamesLowercased: Set<String>
    let originalResourceStemsLowercased: Set<String>
    let pairedVideoResourceFilenamesLowercased: Set<String>
    let pairedVideoResourceStemsLowercased: Set<String>

    /// Filename adapters for the existing classifier code that only needs filenames.
    var originalResourceFilenames: [String] { originalResources.map(\.filename) }
    var editedResourceFilenames: [String] { editedResources.map(\.filename) }
    /// Stems of original-side resources, used for cross-extension edited matching.
    var originalResourceStems: [String] {
      originalResourceFilenames.map { ($0 as NSString).deletingPathExtension }
    }
    var pairedVideoResourceFilenames: [String] { pairedVideoResources.map(\.filename) }
    var pairedVideoResourceStems: [String] {
      pairedVideoResourceFilenames.map { ($0 as NSString).deletingPathExtension }
    }
    /// All resource filenames (kept for backward compatibility with filename-only matching).
    var originalFilenames: [String] {
      originalResourceFilenames + editedResourceFilenames
    }

    var traits: AssetTraits {
      func extensions(_ filenames: [String]) -> Set<String> {
        Set(filenames.map { ($0 as NSString).pathExtension.lowercased() })
      }
      return AssetTraits(
        isLivePhoto: isLivePhoto,
        isConvertible: convertedStemLowercased != nil,
        editLooksLikeOriginal: hasAdjustments
          && (mediaType == .video
            || !extensions(editedResourceFilenames).isDisjoint(
              with: extensions(originalResourceFilenames)))
      )
    }

    /// Lowercases every filename in `resources` and the stem of each, for the case-folded
    /// lookup sets. Centralized so the filename and stem derivations stay in lockstep.
    static func foldedFilenamesAndStems(
      _ resources: [ResourceFingerprint]
    ) -> (filenames: Set<String>, stems: Set<String>) {
      var filenames = Set<String>()
      var stems = Set<String>()
      for resource in resources {
        let lower = resource.filename.lowercased()
        filenames.insert(lower)
        stems.insert((lower as NSString).deletingPathExtension)
      }
      return (filenames, stems)
    }
  }

  /// Builds fingerprints for a batch of AssetDescriptors with resource info from the service.
  @MainActor
  static func buildFingerprints(
    for assets: [AssetDescriptor], using service: any PhotoLibraryService
  ) -> [AssetFingerprint] {
    assets.map { asset in
      let resources = service.resources(for: asset.id)
      let originalResources =
        resources
        .filter {
          ResourceSelection.isOriginalResource(type: $0.type, mediaType: asset.mediaType)
        }
        .map { ResourceFingerprint(filename: $0.originalFilename, fileSize: $0.fileSize) }
      let editedResources =
        resources
        .filter {
          ResourceSelection.isEditedResource(type: $0.type, mediaType: asset.mediaType)
        }
        .map { ResourceFingerprint(filename: $0.originalFilename, fileSize: $0.fileSize) }
      let pairedVideoResources =
        resources
        .filter { $0.type == .pairedVideo }
        .map { ResourceFingerprint(filename: $0.originalFilename, fileSize: $0.fileSize) }
      let editedPairedVideoResources =
        resources
        .filter { $0.type == .fullSizePairedVideo }
        .map { ResourceFingerprint(filename: $0.originalFilename, fileSize: $0.fileSize) }
      // Derive `isLivePhoto` from the resource list rather than mirroring
      // `asset.isLivePhoto`. The descriptor flag is gated behind the user's Settings
      // toggle (so a fresh fetch with the toggle off may return `false` even for true
      // Live Photos on iCloud-synced libraries with a missing `.photoLive` subtype).
      // The scanner already has the full resource list — the presence of a paired-
      // video resource is the canonical signal, and using it here keeps Import
      // Existing Backup classifying `.mov` companions correctly regardless of the
      // toggle. Without this, importing a backup with paired-video files while the
      // toggle is off, then later turning the toggle on, would trip the destination
      // resolver's Code 5 "Paired original filename already exists on disk" on the
      // next export run.
      let scannerDetectedLivePhoto =
        !pairedVideoResources.isEmpty || !editedPairedVideoResources.isEmpty
      let creationSecond: Int? =
        asset.creationDate.map { Int($0.timeIntervalSinceReferenceDate) }
      let originalFolded = AssetFingerprint.foldedFilenamesAndStems(originalResources)
      let pairedFolded = AssetFingerprint.foldedFilenamesAndStems(pairedVideoResources)
      // Ask the export's own selector, so import and export agree on what gets converted.
      var convertedStem: String?
      if case .convertHEIC = ResourceSelection.selectEditedProducer(
        from: resources, mediaType: asset.mediaType, descriptor: asset, convertHEICToJPEG: true),
        let original = ResourceSelection.selectOriginalResource(
          from: resources, mediaType: asset.mediaType)?.originalFilename.lowercased(),
        !["jpg", "jpeg"].contains((original as NSString).pathExtension)
      {
        convertedStem = (original as NSString).deletingPathExtension
      }
      return AssetFingerprint(
        localIdentifier: asset.id,
        mediaType: asset.mediaType,
        creationDate: asset.creationDate,
        creationSecond: creationSecond,
        pixelWidth: asset.pixelWidth,
        pixelHeight: asset.pixelHeight,
        duration: asset.duration,
        hasAdjustments: asset.hasAdjustments,
        isLivePhoto: scannerDetectedLivePhoto,
        originalResources: originalResources,
        editedResources: editedResources,
        pairedVideoResources: pairedVideoResources,
        editedPairedVideoResources: editedPairedVideoResources,
        convertedStemLowercased: convertedStem,
        originalResourceFilenamesLowercased: originalFolded.filenames,
        originalResourceStemsLowercased: originalFolded.stems,
        pairedVideoResourceFilenamesLowercased: pairedFolded.filenames,
        pairedVideoResourceStemsLowercased: pairedFolded.stems
      )
    }
  }

  // MARK: - Matching

  /// Matches scanned backup files against Photos library assets.
  ///
  /// Hybrid matching strategy:
  /// 1. Build AssetFingerprint snapshots once per asset (O(assets) resource calls)
  /// 2. Index fingerprints by (mediaType, creation-second) for fast lookup
  /// 3. For each file, use modification date as primary lookup key
  /// 4. If not unique, intersect with filename matches from cached fingerprints
  /// 5. Only if still ambiguous, lazily read file dimensions/duration (cached per file)
  ///
  /// Adjacent months are included to handle time-zone boundary drift.
  static func matchFiles(
    _ scannedFiles: [ScannedFile],
    photoLibraryService: any PhotoLibraryService,
    fingerprintCache: FingerprintCache? = nil,
    progress: @MainActor @Sendable (ImportStage) -> Void
  ) async throws -> MatchResult {
    var result = MatchResult()
    let cache: FingerprintCache
    if let fingerprintCache { cache = fingerprintCache } else { cache = FingerprintCache() }

    // Group scanned files by year-month for batch fetching
    var filesByYearMonth: [String: [ScannedFile]] = [:]
    for file in scannedFiles {
      let key = "\(file.year)-\(file.month)"
      filesByYearMonth[key, default: []].append(file)
    }

    // Caches: assets and fingerprints per year-month
    var assetsByYearMonth: [String: [AssetDescriptor]] = [:]
    var fingerprintsByYearMonth: [String: [AssetFingerprint]] = [:]

    let totalFiles = scannedFiles.count
    var matchedCount = 0

    for (_, files) in filesByYearMonth {
      let year = files[0].year
      let month = files[0].month

      // Pre-fetch primary month and adjacent months (for time-zone boundary drift)
      let monthsToFetch = adjacentYearMonths(year: year, month: month)
      for (y, m) in monthsToFetch {
        let k = "\(y)-\(m)"
        if assetsByYearMonth[k] == nil {
          try Task.checkCancellation()
          await progress(.readingPhotosLibrary)
          // A missing neighbor could turn an ambiguous match into a false unique match.
          let assets = try await collectAssets(
            in: .timeline(year: y, month: m), from: photoLibraryService)
          assetsByYearMonth[k] = assets
          // Build fingerprints once — this is the only resource call site
          fingerprintsByYearMonth[k] = await cache.fingerprints(
            for: assets, using: photoLibraryService)
        }
      }

      // Combine fingerprints from primary and adjacent months
      var combinedFingerprints: [AssetFingerprint] = []
      for (y, m) in monthsToFetch {
        combinedFingerprints.append(contentsOf: fingerprintsByYearMonth["\(y)-\(m)"] ?? [])
      }

      // Combine assets for result references
      var combinedAssets: [AssetDescriptor] = []
      for (y, m) in monthsToFetch {
        combinedAssets.append(contentsOf: assetsByYearMonth["\(y)-\(m)"] ?? [])
      }
      // Build id → AssetDescriptor lookup
      var assetById: [String: AssetDescriptor] = [:]
      for asset in combinedAssets {
        assetById[asset.id] = asset
      }

      let group = try await matchGroup(
        files, fingerprints: combinedFingerprints, assetById: assetById
      ) { groupMatched in
        matchedCount += 1
        if matchedCount % 50 == 0 {
          await progress(
            .matchingAssets(matched: result.matched.count + groupMatched, total: totalFiles))
          await Task.yield()
        }
      }
      result.matched.append(contentsOf: group.matched)
      result.ambiguous.append(contentsOf: group.ambiguous)
      result.unmatched.append(contentsOf: group.unmatched)
    }

    logger.info(
      "Match complete: \(result.matched.count) matched, \(result.ambiguous.count) ambiguous, \(result.unmatched.count) unmatched"
    )
    return result
  }

  /// Every asset in `scope`, collected from the progressive fetch. The stream finishes
  /// silently when the task is cancelled, so the final check keeps a cancelled read from
  /// passing for the whole scope.
  static func collectAssets(
    in scope: PhotoFetchScope, from photoLibraryService: any PhotoLibraryService
  ) async throws -> [AssetDescriptor] {
    var assets: [AssetDescriptor] = []
    for try await batch in photoLibraryService.fetchAssetsProgressive(
      in: scope, mediaType: nil, batchSize: 200)
    {
      assets.append(contentsOf: batch)
    }
    try Task.checkCancellation()
    return assets
  }

  /// Returns (year, month) tuples for a month and its two neighbors.
  /// Handles year boundaries (e.g., Jan → prev Dec, Dec → next Jan).
  private static func adjacentYearMonths(year: Int, month: Int) -> [(Int, Int)] {
    var results = [(year, month)]
    if month == 1 {
      results.append((year - 1, 12))
    } else {
      results.append((year, month - 1))
    }
    if month == 12 {
      results.append((year + 1, 1))
    } else {
      results.append((year, month + 1))
    }
    return results
  }

  /// Classifies every file of one group (a month, or one collection folder with its
  /// `videos/` files) against the group's candidate fingerprints. Sibling hints — `_orig`
  /// companions and files split between the folder and its `videos/` subfolder — are computed
  /// within the group. `beforeEachFile` runs before each file with the group's matched count
  /// so far.
  static func matchGroup(
    _ files: [ScannedFile],
    fingerprints: [AssetFingerprint],
    assetById: [String: AssetDescriptor],
    collection: Bool = false,
    beforeEachFile: (_ groupMatched: Int) async -> Void = { _ in }
  ) async throws -> MatchResult {
    var result = MatchResult()

    // Pre-compute the set of group stems that have a `_orig` companion sibling in this
    // scope. When a natural-stem file's stem appears here, the file is an `.edited`
    // companion paired with that `_orig` original — even when the file's filename also
    // matches a known original-resource filename (the include-originals same-extension
    // case where the original moved out of the way to the `_orig` sibling).
    // Stems are case-folded so a mixed-case sibling pair (e.g. `IMG_1.heic` next to
    // `IMG_1_orig.HEIC`) still pairs up — case varies in real exports.
    var stemsWithOrigSibling = Set<String>()
    for file in files where file.fileSize != 0 {
      if let parsed = ExportFilenamePolicy.parseOriginalCandidate(filename: file.filename) {
        stemsWithOrigSibling.insert(parsed.groupStem.lowercased())
        stemsWithOrigSibling.insert(parsed.canonicalOriginalStem.lowercased())
      }
    }

    // Pre-compute the set of `baseFilename`s that appear BOTH at the bare
    // placement path AND inside `videos/` in the same group. A mid-life toggle of
    // `videoLayout` produces this pattern for a standalone video that already had
    // `.original` on disk under `.flat` and then got `.edited` written under `.subfolder` —
    // same stem, same extension, different directory, and the two-`_orig`-companion rule
    // doesn't apply because no `_orig` file exists. Without this hint the classifier matches
    // both files as `.original` against the same asset and silently loses the `.edited`
    // variant on import.
    var filenamesAtBare = Set<String>()
    var filenamesInVideos = Set<String>()
    for file in files where file.fileSize != 0 {
      if file.subfolder == nil { filenamesAtBare.insert(file.baseFilename) }
      if file.subfolder == "videos" { filenamesInVideos.insert(file.baseFilename) }
    }
    let filenamesWithSubfolderSplit = filenamesAtBare.intersection(filenamesInVideos)

    for file in files {
      try Task.checkCancellation()
      await beforeEachFile(result.matched.count)

      if file.fileSize == 0 || fingerprints.isEmpty {
        result.unmatched.append(file)
        continue
      }

      let matchOutcome = matchSingleFile(
        file,
        fingerprints: fingerprints,
        assetById: assetById,
        stemsWithOrigSibling: stemsWithOrigSibling,
        filenamesWithSubfolderSplit: filenamesWithSubfolderSplit, collection: collection
      )
      switch matchOutcome {
      case .matched(let matched):
        // Membership may have changed since export. Dimensions or duration cannot
        // establish ownership when the recorded dates disagree, for any variant.
        if collection, let modified = file.modificationDate,
          let created = matched.asset.creationDate,
          abs(modified.timeIntervalSince(created)) > 1
        {
          result.ambiguous.append(file)
        } else {
          result.matched.append(matched)
        }
      case .ambiguous:
        result.ambiguous.append(file)
      case .unmatched:
        result.unmatched.append(file)
      }
    }
    recognizeAddedLocations(&result)
    pairMotionWithStills(&result.matched, files: files)
    return result
  }

  /// An unedited photo exported with a location added has Photos' own file next to it as
  /// `_orig`. After a later edit in Photos, the pair is named like an edit and its original.
  /// Taking it for that would mark an edit as exported that isn't in the backup, so compare
  /// the two files' contents.
  private static func recognizeAddedLocations(_ result: inout MatchResult) {
    func location(of file: ScannedFile, stem: String) -> [String] {
      [file.url.deletingLastPathComponent().path, stem.lowercased()]
    }
    func stem(_ file: ScannedFile) -> String {
      (file.filename as NSString).deletingPathExtension
    }
    func isJPEG(_ file: ScannedFile) -> Bool { ["jpg", "jpeg"].contains(file.fileExtension) }

    let originals = Dictionary(
      result.matched.compactMap { match -> ([String], MatchedExportFile)? in
        guard match.variant == .original, isJPEG(match.file),
          let parsed = ExportFilenamePolicy.parseOriginalCandidate(filename: match.file.filename)
        else { return nil }
        return (location(of: match.file, stem: parsed.groupStem), match)
      }, uniquingKeysWith: { first, _ in first })
    guard !originals.isEmpty else { return }

    var untouched = Set<URL>()
    for (index, match) in result.matched.enumerated()
    where match.variant == .edited && isJPEG(match.file) {
      guard let original = originals[location(of: match.file, stem: stem(match.file))],
        original.asset.id == match.asset.id,
        let size = match.file.fileSize, let originalSize = original.file.fileSize,
        max(size, originalSize) - min(size, originalSize) <= JPEGLocationEditor.maximumGrowth,
        let data = try? Data(contentsOf: match.file.url),
        let originalData = try? Data(contentsOf: original.file.url),
        JPEGLocationEditor.differOnlyInLocation(data, originalData)
      else { continue }
      untouched.insert(original.file.url)
      result.matched[index].variant = .original
      result.matched[index].hasUntouchedOriginal = true
    }
    result.unmatched += result.matched.filter { untouched.contains($0.file.url) }.map(\.file)
    result.matched.removeAll { untouched.contains($0.file.url) }
  }

  /// A motion file belongs to the still it shares a name with. The matcher only knows whether
  /// that name also has an `_orig`, which misreads two cases: an edit or conversion exported
  /// without its original, and an original kept next to its copy with a location added. So
  /// decide from the stills at the same stem, when all of them, apart from other photos' files,
  /// are the same version. An unmatched still may be another version.
  private static func pairMotionWithStills(
    _ matched: inout [MatchedExportFile], files: [ScannedFile]
  ) {
    guard matched.contains(where: { $0.variant.isPairedVideo }) else { return }
    func stem(_ file: ScannedFile) -> String {
      (file.filename as NSString).deletingPathExtension.lowercased()
    }
    let stillsByStem = Dictionary(
      grouping: files.filter { $0.fileSize != 0 && mediaType(for: $0.fileExtension) == .image },
      by: stem)
    let matchByURL = Dictionary(
      matched.map { ($0.file.url, $0) }, uniquingKeysWith: { first, _ in first })
    // Their `_orig` is the original's motion file, whatever the still is.
    let stemsWithOriginalMotion = Set(
      files.filter { $0.fileSize != 0 && $0.fileExtension == "mov" }.compactMap {
        ExportFilenamePolicy.parseOriginalCandidate(filename: $0.filename)?.groupStem.lowercased()
      })
    for (index, match) in matched.enumerated() where match.variant.isPairedVideo {
      let stem = stem(match.file)
      let stills = (stillsByStem[stem] ?? []).map { matchByURL[$0.url] }
        .filter { $0 == nil || $0?.asset.id == match.asset.id }
      guard !stills.isEmpty else { continue }
      if stills.allSatisfy({ $0?.variant == .edited }) {
        matched[index].variant = .editedPairedVideo
      } else if stills.allSatisfy({ $0?.variant == .original }),
        !stemsWithOriginalMotion.contains(stem)
      {
        matched[index].variant = .originalPairedVideo
      }
    }
  }

  // MARK: - Hybrid single-file matching

  private enum SingleMatchOutcome {
    case matched(MatchedExportFile)
    case ambiguous
    case unmatched
  }

  /// Classifies a scanned file's filename as original-variant or edited-variant against the
  /// supplied fingerprints, then narrows the candidate set by date and, if still ambiguous, by
  /// file metadata (dimensions/duration).
  ///
  /// Classification order:
  /// 1. `_orig` companion: filename parses as a `_orig` candidate AND a fingerprint with
  ///    adjustments, or one that converts to JPEG, has matching original-resource stem and
  ///    extension. Fall through to step 2 on miss so a real user filename like
  ///    `vacation_orig.JPG` is not silently lost.
  /// 2. Exact match against a known original resource filename → `.original`, **unless** a
  ///    `_orig` sibling exists in the same scope for the same stem and the candidate is
  ///    adjusted (the include-originals same-extension case where the natural-stem file is
  ///    actually the edit and the original moved out to `_orig`) — in that case classify
  ///    as `.edited`.
  /// 3. Collision-stripped match against a known original resource filename → `.original`
  ///    (with the same `_orig`-sibling override as step 2).
  /// 4. Cross-extension edited: filename's stem (collision-stripped) matches an adjusted
  ///    asset's original-resource stem AND the file extension matches one of that asset's
  ///    edited-resource extensions, or the file is the JPEG converted from a HEIC → `.edited`.
  ///    A `.jpg` dated as such an edit is settled before step 2. Same-extension same-stem
  ///    cases without a `_orig` sibling land in step 2/3 as `.original` (the documented
  ///    default-mode import limitation).
  private static func matchSingleFile(
    _ file: ScannedFile,
    fingerprints: [AssetFingerprint],
    assetById: [String: AssetDescriptor],
    stemsWithOrigSibling: Set<String>,
    filenamesWithSubfolderSplit: Set<String> = [], collection: Bool = false
  ) -> SingleMatchOutcome {
    // Case-folded keys for matching the on-disk filename against PhotoKit-reported resource
    // names (see `AssetFingerprint` for why case must be folded).
    let fileFilenameLower = file.filename.lowercased()
    let fileBaseFilenameLower = file.baseFilename.lowercased()
    func isNamedLikeOriginal(of fp: AssetFingerprint) -> Bool {
      fp.originalResourceFilenamesLowercased.contains(fileFilenameLower)
        || fp.originalResourceFilenamesLowercased.contains(fileBaseFilenameLower)
    }
    /// Whether HEIC→JPEG conversion of `fp` wrote its files at one of `stems`. An unedited
    /// photo has no other sign that a file is its export, so the date must agree: matching
    /// dimensions alone could mark a photo as exported when its file isn't in the backup.
    func isConversion(of fp: AssetFingerprint, atStems stems: [String]) -> Bool {
      guard let stem = fp.convertedStemLowercased, stems.contains(stem) else { return false }
      return datesAlign(file: file, fingerprint: fp)
    }

    // Step 1: `_orig` companion. Filename ends with `_orig` (with optional ` (N)`).
    if let parsed = ExportFilenamePolicy.parseOriginalCandidate(filename: file.filename) {
      let parsedStems = [
        parsed.groupStem.lowercased(), parsed.canonicalOriginalStem.lowercased(),
      ]
      func isEditedOriginal(_ fp: AssetFingerprint) -> Bool {
        guard fp.hasAdjustments else { return false }
        let exts = Set(
          fp.originalResourceFilenames.map { ($0 as NSString).pathExtension.lowercased() }
        )
        guard exts.isEmpty || exts.contains(file.fileExtension) else { return false }
        let stems = fp.originalResourceStemsLowercased
        return parsedStems.contains(where: stems.contains)
      }
      var origCandidates = fingerprints.filter(isEditedOriginal)
      // The HEIC kept next to its conversion. An edited photo with the file's date comes first,
      // since it has an `_orig` without any conversion, and so does an unedited photo whose own
      // filename ends in `_orig`.
      if ["heic", "heif"].contains(file.fileExtension),
        !origCandidates.contains(where: { datesAlign(file: file, fingerprint: $0) }),
        !fingerprints.contains(where: isNamedLikeOriginal)
      {
        origCandidates += fingerprints.filter {
          !$0.hasAdjustments && isConversion(of: $0, atStems: parsedStems)
        }
      }
      if !origCandidates.isEmpty {
        return narrow(
          file: file, candidates: origCandidates,
          assetById: assetById, variant: .original)
      }
      // Fall through: a user filename like `vacation_orig.JPG` whose asset has no adjusted
      // sibling at the `vacation` stem must still classify via step 2.
    }

    let fileStem = (file.filename as NSString).deletingPathExtension
    let (canonicalFileStem, _) = ExportFilenamePolicy.stripTrailingCollisionSuffix(from: fileStem)
    let hasOrigSibling =
      stemsWithOrigSibling.contains(fileStem.lowercased())
      || stemsWithOrigSibling.contains(canonicalFileStem.lowercased())

    // Cross-extension edited (step 4): the file's stem (collision-stripped) matches an
    // adjusted asset's original-resource stem AND the file's extension matches one of that
    // asset's edited-resource extensions, or the file is the JPEG converted from a HEIC.
    let fileStems = [fileStem.lowercased(), canonicalFileStem.lowercased()]
    func isCrossExtensionEdit(of fp: AssetFingerprint) -> Bool {
      if file.fileExtension == "jpg", isConversion(of: fp, atStems: fileStems) { return true }
      guard fp.hasAdjustments else { return false }
      guard fileStems.contains(where: fp.originalResourceStemsLowercased.contains)
      else { return false }
      let editedExts = Set(
        fp.editedResourceFilenames.map { ($0 as NSString).pathExtension.lowercased() }
      )
      let originalExts = Set(
        fp.originalResourceFilenames.map { ($0 as NSString).pathExtension.lowercased() }
      )
      if !editedExts.isEmpty {
        guard editedExts.contains(file.fileExtension) else { return false }
        // Defensive: a same-extension natural-stem file should already have matched in
        // step 2 (exact filename) or step 3 (collision-stripped). The only way this
        // branch fires is the rare alternate-photo edge where a fingerprint has multiple
        // original-side resources with different stems sharing an extension. In that
        // case we cannot tell edit from original by filename alone — leave unmatched.
        if originalExts.contains(file.fileExtension) { return false }
        return true
      }
      // No edited-extension info — only accept when the extension differs from any
      // original-resource extension to avoid over-matching same-extension natural-stem files.
      return !originalExts.contains(file.fileExtension)
    }

    // Before step 2: a JPEG edit or conversion of one photo can have the name of another
    // photo's original. Steps 2 and 3 would accept that photo on dimensions alone and record
    // it as exported when its file may not be in the backup, so let the date decide.
    if file.fileExtension == "jpg" {
      let datedEdits = fingerprints.filter {
        datesAlign(file: file, fingerprint: $0) && isCrossExtensionEdit(of: $0)
      }
      if !datedEdits.isEmpty {
        let editIds = Set(datedEdits.map(\.localIdentifier))
        let datedOriginals = fingerprints.filter {
          isNamedLikeOriginal(of: $0) && datesAlign(file: file, fingerprint: $0)
            && !editIds.contains($0.localIdentifier)
        }
        if datedOriginals.isEmpty {
          return narrow(
            file: file, candidates: datedEdits, assetById: assetById, variant: .edited)
        }
        // The same shot kept as HEIC and as JPEG. Originals and rendered edits are copied byte
        // for byte, so only an exact size shows the file is the JPEG photo's.
        let belongsToJPEG = datedOriginals.contains { fp in
          let resources =
            resourcesCompatible(with: file, in: fp, variant: .original)
            + resourcesCompatible(with: file, in: fp, variant: .edited)
          return resources.contains {
            $0.fileSize != nil && $0.fileSize == file.fileSize.map(Int64.init)
          }
        }
        if !belongsToJPEG { return .ambiguous }
      }
    }

    // A natural collection filename can also be the only rendered edit. After
    // history loss, guessing original here could skip the only copy of the original.
    func naturalMatch(_ candidates: [AssetFingerprint]) -> SingleMatchOutcome {
      let outcome = narrow(
        file: file, candidates: candidates, assetById: assetById, variant: .original)
      guard collection, case .matched(let match) = outcome,
        let owner = candidates.first(where: { $0.localIdentifier == match.asset.id })
      else { return outcome }
      if owner.hasAdjustments, !filenamesWithSubfolderSplit.contains(file.baseFilename),
        owner.editedResources.isEmpty
          || owner.editedResources.contains(where: {
            ($0.filename as NSString).pathExtension.lowercased() == file.fileExtension
          })
      {
        return .ambiguous
      }
      return outcome
    }

    // Step 2: exact match to a known original-resource filename.
    let originalExactCandidates = fingerprints.filter {
      $0.originalResourceFilenamesLowercased.contains(fileFilenameLower)
    }
    if !originalExactCandidates.isEmpty {
      // subfolder-split sibling. A mid-life `videoLayout` flip leaves
      // `.original` at the bare month path and writes `.edited` into `videos/` —
      // same stem, same extension, no `_orig` companion. Disambiguate by location:
      // when this scope has files at BOTH subfolders for the same stem, the one in
      // `videos/` is the `.edited` variant. Falls through to the existing
      // `_orig`-sibling logic for normal include-originals exports.
      if file.subfolder == "videos",
        filenamesWithSubfolderSplit.contains(file.baseFilename)
      {
        let editedFromSplit = originalExactCandidates.filter { $0.hasAdjustments }
        if !editedFromSplit.isEmpty {
          return narrow(
            file: file, candidates: editedFromSplit,
            assetById: assetById, variant: .edited)
        }
      }
      if hasOrigSibling {
        let editedFromPair = originalExactCandidates.filter { fp in
          guard fp.hasAdjustments else { return false }
          let editedExts = Set(
            fp.editedResourceFilenames.map { ($0 as NSString).pathExtension.lowercased() }
          )
          if editedExts.isEmpty { return true }
          return editedExts.contains(file.fileExtension)
        }
        if !editedFromPair.isEmpty {
          return narrow(
            file: file, candidates: editedFromPair,
            assetById: assetById, variant: .edited)
        }
      }
      return naturalMatch(originalExactCandidates)
    }

    // Step 3: collision-stripped match to a known original-resource filename.
    if file.hasCollisionSuffix {
      let baseCandidates = fingerprints.filter {
        $0.originalResourceFilenamesLowercased.contains(fileBaseFilenameLower)
      }
      if !baseCandidates.isEmpty {
        if hasOrigSibling {
          let editedFromPair = baseCandidates.filter { fp in
            guard fp.hasAdjustments else { return false }
            let editedExts = Set(
              fp.editedResourceFilenames.map { ($0 as NSString).pathExtension.lowercased() }
            )
            if editedExts.isEmpty { return true }
            return editedExts.contains(file.fileExtension)
          }
          if !editedFromPair.isEmpty {
            return narrow(
              file: file, candidates: editedFromPair,
              assetById: assetById, variant: .edited)
          }
        }
        return naturalMatch(baseCandidates)
      }
    }

    // Step 4: cross-extension edited.
    let editedCandidates = fingerprints.filter(isCrossExtensionEdit)
    if !editedCandidates.isEmpty {
      return narrow(
        file: file, candidates: editedCandidates, assetById: assetById, variant: .edited)
    }

    // Step 5: Live Photo paired-video classification. Reached when image-side rules
    // didn't match and the file is a `.mov` whose stem matches a Live Photo's
    // paired-video resource. We classify here rather than as part of step 2/3 because
    // the image-side filename matchers compare against `originalResourceFilenames` —
    // a Live Photo's `.pairedVideo` filename lives in a sibling bucket
    // (`pairedVideoResourceFilenames`) so that a `.mov` file isn't misclassified as
    // the `.original` of a separate full-length video asset that happens to share the
    // filename. Disambiguation against the still side is via the `_orig.mov` sibling:
    // its presence promotes the natural-stem motion file to `.editedPairedVideo`.
    if file.fileExtension == "mov" {
      // 5a: `<stem>_orig.mov` → `.originalPairedVideo` against a Live Photo whose
      // paired-video resource stem matches.
      if let parsed = ExportFilenamePolicy.parseOriginalCandidate(filename: file.filename) {
        let pairedOrigCandidates = fingerprints.filter { fp in
          guard fp.isLivePhoto else { return false }
          let stems = fp.pairedVideoResourceStemsLowercased
          return stems.contains(parsed.groupStem.lowercased())
            || stems.contains(parsed.canonicalOriginalStem.lowercased())
        }
        if !pairedOrigCandidates.isEmpty {
          return narrow(
            file: file, candidates: pairedOrigCandidates,
            assetById: assetById, variant: .originalPairedVideo)
        }
      }
      // 5b: natural-stem `.mov` matching a paired-video resource filename. The
      // `_orig.mov` sibling check decides original vs edited paired video.
      let pairedCandidates = fingerprints.filter {
        $0.isLivePhoto && $0.pairedVideoResourceFilenamesLowercased.contains(fileFilenameLower)
      }
      if !pairedCandidates.isEmpty {
        if collection, !hasOrigSibling,
          pairedCandidates.contains(where: {
            $0.hasAdjustments && !$0.editedPairedVideoResources.isEmpty
          })
        {
          return .ambiguous
        }
        let variant: ExportVariant =
          hasOrigSibling ? .editedPairedVideo : .originalPairedVideo
        return narrow(
          file: file, candidates: pairedCandidates,
          assetById: assetById, variant: variant)
      }
    }

    return .unmatched
  }

  /// Narrows a candidate fingerprint set to a single match by date and then by lazy file
  /// metadata.
  private static func narrow(
    file: ScannedFile,
    candidates: [AssetFingerprint],
    assetById: [String: AssetDescriptor],
    variant: ExportVariant
  ) -> SingleMatchOutcome {
    func wrap(_ fp: AssetFingerprint) -> SingleMatchOutcome {
      if let asset = assetById[fp.localIdentifier] {
        return .matched(
          MatchedExportFile(file: file, asset: asset, variant: variant, traits: fp.traits))
      }
      return .unmatched
    }

    if candidates.count == 1 {
      let only = candidates[0]
      if datesAlign(file: file, fingerprint: only) { return wrap(only) }
      // Single filename candidate whose creation date does not align with the file's mod
      // date — require a stronger metadata confirmation before claiming a match, matching the
      // pre-variant behaviour around the filename-only fallback.
      let confirmed = discriminateByFileMetadata(file: file, candidates: [only])
      if confirmed.count == 1 { return wrap(only) }
      return .ambiguous
    }

    if let modDate = file.modificationDate {
      let byDate = candidates.filter { fp in
        guard let created = fp.creationDate else { return false }
        return abs(modDate.timeIntervalSince(created)) <= 1.0
      }
      if byDate.count == 1 { return wrap(byDate[0]) }
      if byDate.count > 1 {
        // Burst photos commonly land here: same filename or near-stem, same
        // creation second, identical dimensions. Resource file size is
        // usually the only metadata that differs.
        if let bySize = narrowByResourceFileSize(
          file: file, candidates: byDate, variant: variant), bySize.count == 1
        {
          return wrap(bySize[0])
        }
        return .ambiguous
      }
    }

    let discriminated = discriminateByFileMetadata(file: file, candidates: candidates)
    if discriminated.count == 1 { return wrap(discriminated[0]) }
    if discriminated.count > 1 { return .ambiguous }
    return .ambiguous
  }

  private static func datesAlign(file: ScannedFile, fingerprint: AssetFingerprint) -> Bool {
    guard let modDate = file.modificationDate, let created = fingerprint.creationDate
    else { return false }
    return abs(modDate.timeIntervalSince(created)) <= 1.0
  }

  /// Narrows by exact byte-for-byte resource file size. Returns nil when the
  /// scanned file's size is missing — the caller should treat that as
  /// "discriminator unavailable" and stay conservative.
  ///
  /// The check is scoped to the resource(s) on each candidate that *could have
  /// admitted the candidate* via the classifier's filename/stem rules — see
  /// `resourcesCompatible(with:in:variant:)`. Without that scoping, an
  /// unrelated resource (e.g. an `.alternatePhoto` on the same asset) of the
  /// right size could rescue a candidate whose named resource doesn't match,
  /// silently mismatching the wrong asset to the wrong file. Filtering to the
  /// admitting resources keeps the discriminator strict.
  ///
  /// Resources with nil size are skipped. Multiple candidates passing the
  /// filter leaves the result ambiguous — the caller's `count == 1` check
  /// enforces conservative behaviour.
  private static func narrowByResourceFileSize(
    file: ScannedFile,
    candidates: [AssetFingerprint],
    variant: ExportVariant
  ) -> [AssetFingerprint]? {
    guard let scannedSize = file.fileSize else { return nil }
    let target = Int64(scannedSize)
    return candidates.filter { fp in
      let resources = resourcesCompatible(with: file, in: fp, variant: variant)
      return resources.contains { $0.fileSize == target }
    }
  }

  /// Returns the resources of `fp` that could have admitted the candidate for
  /// matching `file` under `variant`. The classifier admits candidates by
  /// filename, collision-stripped base filename, `_orig` parsed stem (with
  /// extension), or edited-resource extension; this helper mirrors those
  /// predicates so the size discriminator only considers resources the file
  /// could plausibly correspond to.
  private static func resourcesCompatible(
    with file: ScannedFile,
    in fp: AssetFingerprint,
    variant: ExportVariant
  ) -> [ResourceFingerprint] {
    switch variant {
    case .original:
      // `_orig` companion path: scanned filename parses as `_orig` and the
      // candidate has an original resource at the parsed stem with matching
      // extension. The byte source is that resource.
      if let parsed = ExportFilenamePolicy.parseOriginalCandidate(filename: file.filename) {
        let acceptableStems: Set<String> = [
          parsed.groupStem.lowercased(), parsed.canonicalOriginalStem.lowercased(),
        ]
        let matches = fp.originalResources.filter { res in
          let stem = (res.filename as NSString).deletingPathExtension.lowercased()
          let ext = (res.filename as NSString).pathExtension.lowercased()
          return acceptableStems.contains(stem) && ext == file.fileExtension
        }
        if !matches.isEmpty { return matches }
      }
      // Step 2 / 3: exact filename match (or collision-stripped base).
      let acceptableFilenames: Set<String> = [
        file.filename.lowercased(), file.baseFilename.lowercased(),
      ]
      return fp.originalResources.filter { acceptableFilenames.contains($0.filename.lowercased()) }
    case .edited:
      // Step 2/3 override and step 4 (cross-extension edited): the byte source
      // is an edited-side resource whose extension matches the scanned file.
      return fp.editedResources.filter {
        ($0.filename as NSString).pathExtension.lowercased() == file.fileExtension
      }
    case .originalPairedVideo:
      // Step 5: Live Photo motion file. Either an `_orig.mov` companion classified
      // against the paired-video resource stem, or a natural-stem `.mov` filename
      // match. The byte source is the asset's `.pairedVideo` resource.
      if let parsed = ExportFilenamePolicy.parseOriginalCandidate(filename: file.filename) {
        let acceptableStems: Set<String> = [
          parsed.groupStem.lowercased(), parsed.canonicalOriginalStem.lowercased(),
        ]
        let matches = fp.pairedVideoResources.filter { res in
          let stem = (res.filename as NSString).deletingPathExtension.lowercased()
          return acceptableStems.contains(stem)
        }
        if !matches.isEmpty { return matches }
      }
      return fp.pairedVideoResources.filter {
        $0.filename.lowercased() == file.filename.lowercased()
      }
    case .editedPairedVideo:
      // Natural-stem `.mov` with an `_orig.mov` sibling: the byte source is the
      // edited-side `.fullSizePairedVideo` when present, otherwise it's the same
      // `.pairedVideo` resource the matcher already classified against (Photos
      // elides the rendered companion when the edit doesn't touch motion).
      let editedMatches = fp.editedPairedVideoResources.filter {
        ($0.filename as NSString).pathExtension.lowercased() == file.fileExtension
      }
      if !editedMatches.isEmpty { return editedMatches }
      return fp.pairedVideoResources.filter {
        $0.filename.lowercased() == file.filename.lowercased()
      }
    }
  }

  /// Lazy discriminator: reads file dimensions/duration ONCE and checks all candidates.
  private static func discriminateByFileMetadata(
    file: ScannedFile, candidates: [AssetFingerprint]
  ) -> [AssetFingerprint] {
    // Read file metadata once
    var fileDimensions: (width: Int, height: Int)?
    var fileDuration: TimeInterval?

    let mediaType = mediaType(for: file.fileExtension)
    if mediaType == .image {
      fileDimensions = imagePixelDimensions(at: file.url)
    } else if mediaType == .video {
      fileDuration = videoDuration(at: file.url)
    }

    return candidates.filter { fp in
      // Mod date match
      if let modDate = file.modificationDate, let cd = fp.creationDate {
        if abs(modDate.timeIntervalSince(cd)) <= 1.0 {
          return true
        }
      }

      // Image dimensions match
      if let dims = fileDimensions {
        let widthMatch = dims.width == fp.pixelWidth && dims.height == fp.pixelHeight
        let rotatedMatch = dims.width == fp.pixelHeight && dims.height == fp.pixelWidth
        if widthMatch || rotatedMatch {
          return true
        }
      }

      // Video duration match
      if let dur = fileDuration, dur > 0, abs(dur - fp.duration) <= 1.0 {
        return true
      }

      return false
    }
  }

  // MARK: - Media type inference

  private static let imageExtensions: Set<String> = [
    "jpg", "jpeg", "heic", "heif", "png", "tiff", "tif", "gif", "bmp", "webp", "dng", "raw",
    "cr2", "cr3", "nef", "arw", "orf", "rw2",
  ]

  private static let videoExtensions: Set<String> = [
    "mov", "mp4", "m4v", "avi", "mkv", "3gp", "mts",
  ]

  static func mediaType(for fileExtension: String) -> PHAssetMediaType {
    let ext = fileExtension.lowercased()
    if imageExtensions.contains(ext) { return .image }
    if videoExtensions.contains(ext) { return .video }
    return .unknown
  }

  // MARK: - File metadata helpers

  /// Reads pixel dimensions from an image file without loading the full image.
  private static func imagePixelDimensions(at url: URL) -> (width: Int, height: Int)? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    guard
      let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
    else { return nil }
    guard let width = properties[kCGImagePropertyPixelWidth] as? Int,
      let height = properties[kCGImagePropertyPixelHeight] as? Int
    else { return nil }
    return (width, height)
  }

  /// Reads the duration of a video file.
  /// Uses the legacy synchronous `duration` property since this is only called
  /// for the rare ambiguous-file fallback path, not the hot loop.
  private static func videoDuration(at url: URL) -> TimeInterval {
    let avAsset = AVURLAsset(
      url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
    let duration = (avAsset as any SynchronousDuration).duration
    guard duration.timescale > 0 else { return 0 }
    return CMTimeGetSeconds(duration)
  }

  // MARK: - Filesystem helpers

  static func readDirectory(
    _ url: URL, keys: [URLResourceKey], reader: any BackupDirectoryReading
  ) throws -> [URL] {
    do { return try reader.contentsOfDirectory(at: url, keys: keys) } catch {
      throw BackupScanReadError(path: url.path, detail: error.localizedDescription)
    }
  }

  static func readValues(
    _ url: URL, keys: Set<URLResourceKey>, reader: any BackupDirectoryReading
  ) throws -> URLResourceValues {
    do { return try reader.resourceValues(at: url, keys: keys) } catch {
      throw BackupScanReadError(path: url.path, detail: error.localizedDescription)
    }
  }

  static func isDirectory(
    _ url: URL, reader: any BackupDirectoryReading, optional: Bool = false
  ) throws -> Bool {
    let values: URLResourceValues
    do { values = try reader.resourceValues(at: url, keys: [.isDirectoryKey]) } catch {
      if optional && isMissingFile(error) { return false }
      throw BackupScanReadError(path: url.path, detail: error.localizedDescription)
    }
    guard let directory = values.isDirectory, !optional || directory else {
      throw BackupScanReadError(path: url.path, detail: "Expected a directory")
    }
    return directory
  }

  /// Whether a lookup failed only because nothing is at the path.
  static func isMissingFile(_ error: any Error) -> Bool {
    let error = error as NSError
    let missing =
      error.domain == NSCocoaErrorDomain
      && (error.code == NSFileReadNoSuchFileError || error.code == NSFileNoSuchFileError)
    let missingPOSIX = error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT)
    return missing || missingPOSIX
  }

  private static func parseYear(_ component: String) -> Int? {
    guard component.count == 4, let year = Int(component), year >= 1900, year <= 2100 else {
      return nil
    }
    return year
  }

  private static func parseMonth(_ component: String) -> Int? {
    guard component.count == 2, let month = Int(component), (1...12).contains(month) else {
      return nil
    }
    return month
  }
}

/// Silences the `AVAsset.duration` deprecation (macOS 13) so the warnings-as-errors build passes.
/// The deprecation is real: `duration` is a blocking load, and `videoDuration(at:)` runs it on a
/// cooperative-pool thread during `matchFiles`, on the ambiguous-file path. Keep this
/// synchronous compatibility shim separate from the preferred async duration-loading API.
private protocol SynchronousDuration {
  var duration: CMTime { get }
}

extension AVURLAsset: SynchronousDuration {}
