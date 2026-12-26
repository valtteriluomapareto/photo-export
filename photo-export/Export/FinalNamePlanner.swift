import Foundation
import OSLog

/// Chooses the name a staged file commits under, from what its folder already holds.
///
/// A `.suffix` slot's candidates are walked in order (`IMG.JPG`, `IMG (1).JPG`, …). The first
/// with nothing at it that no other record names is a move: a record whose file was deleted
/// keeps its name until Import Existing Backup drops it. An earlier candidate is adopted
/// instead when it is a regular file with one link, not empty, the size of the stage, named
/// by no other record, byte-for-byte equal to the stage, and its folder stores it under a
/// spelling of the candidate's name. A `.refuse` slot is always planned as a move to its one
/// name: claims are not checked here (`resolveSlot` checks them before staging), and the
/// commit fails if a file is there.
///
/// Reads go through the `FileSystemService` seam and run off the main actor. No digests are
/// kept: both files are on disk, so a chunked compare that stops at the first difference is
/// cheaper than hashing either.
struct FinalNamePlanner: Sendable {
  enum Plan: Equatable, Sendable {
    case move(URL)
    /// `storedName` is the existing file's name as its folder spells it.
    case adopt(URL, storedName: String, identity: FileItemIdentity)

    var url: URL {
      switch self {
      case .move(let url), .adopt(let url, _, _): url
      }
    }
  }

  /// A main file and the untouched original saved next to it.
  struct PairPlan: Equatable, Sendable {
    let main: Plan
    /// `nil` when the main file has only one possible name and another file holds the
    /// original's.
    let original: Plan?
  }

  /// The head and tail reads, small because most mismatches show in one of them.
  static let defaultEdgeChunkSize = 1 << 20
  /// The reads in between, larger so a long equal file costs fewer round trips.
  static let defaultMiddleChunkSize = 8 << 20
  /// Bytes compared between two `shouldStop` calls, each a hop to the main actor.
  static let defaultStopCheckInterval = 32 << 20

  private static let logger = Logger.app(.finalNamePlanner)

  let fileSystem: any FileSystemService
  let edgeChunkSize: Int
  let middleChunkSize: Int
  let stopCheckInterval: Int

  init(
    fileSystem: any FileSystemService,
    edgeChunkSize: Int = FinalNamePlanner.defaultEdgeChunkSize,
    middleChunkSize: Int = FinalNamePlanner.defaultMiddleChunkSize,
    stopCheckInterval: Int = FinalNamePlanner.defaultStopCheckInterval
  ) {
    self.fileSystem = fileSystem
    self.edgeChunkSize = edgeChunkSize
    self.middleChunkSize = middleChunkSize
    self.stopCheckInterval = stopCheckInterval
  }

  /// With `mayAdopt` false the walk only looks for a free name. `isClaimed` says whether
  /// another record names a candidate; such a candidate is never moved to or adopted. Task
  /// cancellation is checked before every chunk read; `shouldStop` before the first and then
  /// once per `stopCheckInterval` bytes. Either stops planning with `CancellationError`, and
  /// nothing is adopted.
  func plan(
    slot: ExportDestinationResolver.Slot, stagedURL: URL, mayAdopt: Bool = true,
    destinationIO: any DestinationIOExecuting = DestinationIO(),
    isClaimed: @Sendable (String) async -> Bool,
    shouldStop: @Sendable () async -> Bool
  ) async throws -> Plan {
    guard case .suffix = slot.policy else { return .move(slot.naturalURL) }
    let stagedSize = try await size(of: stagedURL, destinationIO)
    var index = 0
    while let candidate = slot.candidate(index) {
      if let plan = try await plan(
        candidate, for: stagedURL, size: stagedSize, mayAdopt: mayAdopt,
        destinationIO: destinationIO, isClaimed: isClaimed, shouldStop: shouldStop)
      {
        return plan
      }
      index += 1
    }
    throw FileIOService.destinationExistsError()
  }

  /// Plans a main file together with the untouched original saved as `_orig` next to it. A
  /// `.suffix` candidate is chosen only when both names can be used.
  func planPair(
    slot: ExportDestinationResolver.Slot, stagedURL: URL, originalURL: URL, mayAdopt: Bool = true,
    destinationIO: any DestinationIOExecuting = DestinationIO(),
    isClaimed: @Sendable (String) async -> Bool,
    shouldStop: @Sendable () async -> Bool
  ) async throws -> PairPlan {
    let stagedSize = try await size(of: stagedURL, destinationIO)
    let originalSize = try await size(of: originalURL, destinationIO)
    func original(nextTo main: URL) async throws -> Plan? {
      let name = ExportFilenamePolicy.originalFilename(
        stem: main.deletingPathExtension().lastPathComponent, ext: main.pathExtension,
        withSuffix: true)
      return try await plan(
        main.deletingLastPathComponent().appendingPathComponent(name), for: originalURL,
        size: originalSize, mayAdopt: true, destinationIO: destinationIO, isClaimed: isClaimed,
        shouldStop: shouldStop)
    }
    guard case .suffix = slot.policy else {
      return PairPlan(
        main: .move(slot.naturalURL), original: try await original(nextTo: slot.naturalURL))
    }
    var index = 0
    while let candidate = slot.candidate(index) {
      if let main = try await plan(
        candidate, for: stagedURL, size: stagedSize, mayAdopt: mayAdopt,
        destinationIO: destinationIO, isClaimed: isClaimed, shouldStop: shouldStop),
        let original = try await original(nextTo: candidate)
      {
        return PairPlan(main: main, original: original)
      }
      index += 1
    }
    throw FileIOService.destinationExistsError()
  }

  private func size(of stagedURL: URL, _ destinationIO: any DestinationIOExecuting) async throws
    -> Int64
  {
    try Task.checkCancellation()
    return try await destinationIO.run { try fileSystem.itemIdentity(at: stagedURL)?.size ?? 0 }
  }

  /// How the staged file can use `candidate`, or `nil` when another file or record holds it.
  private func plan(
    _ candidate: URL, for stagedURL: URL, size stagedSize: Int64, mayAdopt: Bool,
    destinationIO: any DestinationIOExecuting, isClaimed: @Sendable (String) async -> Bool,
    shouldStop: @Sendable () async -> Bool
  ) async throws -> Plan? {
    try Task.checkCancellation()
    let identity = try await destinationIO.run { try fileSystem.itemIdentity(at: candidate) }
    try Task.checkCancellation()
    guard let identity else {
      let claimed = await isClaimed(candidate.lastPathComponent)
      try Task.checkCancellation()
      return claimed ? nil : .move(candidate)
    }
    // A second hard link would leave two names for one file; another record could claim
    // the other.
    guard mayAdopt, identity.isRegularFile, identity.linkCount == 1, identity.size > 0,
      identity.size == stagedSize,
      await !isClaimed(candidate.lastPathComponent),
      try await contentsEqual(
        stagedURL, candidate, size: identity.size, destinationIO: destinationIO,
        shouldStop: shouldStop),
      let storedName = await destinationIO.run({ storedName(of: candidate) })
    else { return nil }
    try Task.checkCancellation()
    return .adopt(candidate, storedName: storedName, identity: identity)
  }

  /// The candidate's name as its folder stores it, or nil when it cannot be read or is not
  /// a spelling of the candidate's own name. Without it the record could name a file the
  /// folder does not list under that name.
  private func storedName(of candidate: URL) -> String? {
    do {
      let storedName = try fileSystem.storedName(at: candidate)
      if FilenameKey.sameName(storedName, candidate.lastPathComponent) { return storedName }
      Self.logger.notice(
        "\(candidate.lastPathComponent, privacy: .private) is stored as \(storedName, privacy: .private); not adopted"
      )
    } catch {
      Self.logger.notice(
        "No stored name for \(candidate.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .private)"
      )
    }
    return nil
  }

  /// Compares the two files chunk by chunk in `chunkRanges` order, through one open handle
  /// per file. A failure to open or read either file means the candidate cannot be proven
  /// equal, so it is not adopted.
  func contentsEqual(
    _ staged: URL, _ candidate: URL, size: Int64,
    destinationIO: any DestinationIOExecuting = DestinationIO(),
    shouldStop: @Sendable () async -> Bool
  ) async throws -> Bool {
    try Task.checkCancellation()
    let handles: (any FileReadHandle, any FileReadHandle)
    do {
      handles = try await destinationIO.run {
        let first = try fileSystem.openForReading(
          at: staged, bypassingCache: false, destinationIO: destinationIO)
        do {
          return (
            first,
            try fileSystem.openForReading(
              at: candidate, bypassingCache: true, destinationIO: destinationIO)
          )
        } catch {
          first.close()
          throw error
        }
      }
    } catch {
      Self.logNotCompared(candidate, error)
      return false
    }
    let result: Result<Bool, Error>
    do {
      result = .success(
        try await compare(
          handles.0, handles.1, candidate: candidate, size: size, shouldStop: shouldStop))
    } catch { result = .failure(error) }
    await destinationIO.run {
      handles.0.close()
      handles.1.close()
    }
    try Task.checkCancellation()
    return try result.get()
  }

  private func compare(
    _ stagedFile: any FileReadHandle, _ candidateFile: any FileReadHandle,
    candidate: URL, size: Int64, shouldStop: @Sendable () async -> Bool
  ) async throws -> Bool {
    var sinceStopCheck = stopCheckInterval
    let ranges = Self.chunkRanges(size: size, edge: edgeChunkSize, middle: middleChunkSize)
    for range in ranges {
      try Task.checkCancellation()
      if sinceStopCheck >= stopCheckInterval {
        if await shouldStop() { throw CancellationError() }
        sinceStopCheck = 0
      }
      let stagedBytes: Data
      let candidateBytes: Data
      do {
        stagedBytes = try await stagedFile.read(offset: range.offset, length: range.length)
        try Task.checkCancellation()
        candidateBytes = try await candidateFile.read(offset: range.offset, length: range.length)
        try Task.checkCancellation()
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        Self.logNotCompared(candidate, error)
        return false
      }
      guard stagedBytes.count == range.length, stagedBytes == candidateBytes else { return false }
      sinceStopCheck += range.length
    }
    return true
  }

  private static func logNotCompared(_ candidate: URL, _ error: Error) {
    logger.notice(
      "Could not compare with \(candidate.lastPathComponent, privacy: .private): \(error.localizedDescription, privacy: .private)"
    )
  }

  /// The head and the tail in `edge`-sized reads, then the rest in order in `middle`-sized
  /// reads. A different photo or a re-encoded file usually differs in its header or trailer,
  /// so most mismatches cost two small reads.
  static func chunkRanges(size: Int64, edge: Int, middle: Int) -> [(offset: Int64, length: Int)] {
    let edgeSize = Int64(edge)
    guard size > 2 * edgeSize else {
      return stride(from: Int64(0), to: size, by: edge).map {
        (offset: $0, length: Int(min(edgeSize, size - $0)))
      }
    }
    let tail = size - edgeSize
    let rest = stride(from: edgeSize, to: tail, by: middle).map {
      (offset: $0, length: Int(min(Int64(middle), tail - $0)))
    }
    return [(offset: 0, length: edge), (offset: tail, length: edge)] + rest
  }
}
