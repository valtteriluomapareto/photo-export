import Foundation
import Observation

/// Claims belong to a single batch. A request accepted while another item is writing
/// must still see that owner if its scan finishes after the writer (even on failure).
@MainActor
final class ExportReservations {
  struct Key: Hashable {
    let destination: String?
    let root: URL?
    let placement: String
    let asset: String
    let profile: ExportAssetProfile
  }

  private let clock: any AutoSyncClock
  private var refresh: AutoSyncCancellable?
  private var dirty: Set<String> = []
  private var failed: [Key: Set<ExportVariant>] = [:]

  init(clock: (any AutoSyncClock)? = nil) {
    self.clock = clock ?? SystemAutoSyncClock()
  }

  private var active: [Key: Set<ExportVariant>] = [:]
  private var settled: [Key: [ExportVariant: Int]] = [:]

  @Observable
  final class Changes {
    fileprivate(set) var revision = 0
  }

  private var observers: [String: Changes] = [:]

  func observe(_ placement: ExportPlacement) {
    if observers[placement.id] == nil { observers[placement.id] = Changes() }
    _ = observers[placement.id]?.revision
  }

  func changed(_ placements: Set<String>) {
    for id in placements { observers[id]?.revision &+= 1 }
  }

  func clear() {
    refresh?.cancel()
    refresh = nil
    dirty.removeAll()
    failed.removeAll()
    active.removeAll()
    settled.removeAll()
    changed(Set(observers.keys))
  }

  func remount(from previous: URL, to root: URL) {
    // All scans ended at interruption. Restore active claims from the pending
    // jobs, and carry the earlier failed shared owners across mount-point drift.
    active.removeAll()
    failed = Dictionary(
      uniqueKeysWithValues: failed.map { key, variants in
        let next = Key(
          destination: key.destination, root: key.root == previous ? root : key.root,
          placement: key.placement, asset: key.asset, profile: key.profile)
        return (next, variants)
      })
  }

  func finishScanning() { settled.removeAll() }

  func reserved(_ key: Key, at submission: Int = .max) -> Set<ExportVariant> {
    var outputs = active[key] ?? []
    if let earlier = settled[key] {
      for (variant, through) in earlier where submission <= through { outputs.insert(variant) }
    }
    return outputs
  }

  func overlaps(_ asset: AssetDescriptor, at placement: ExportPlacement, request: ExportRequest)
    -> Bool
  {
    guard !active.isEmpty || !settled.isEmpty else { return false }
    let key = Key(
      destination: request.destinationID, root: request.root, placement: placement.id,
      asset: asset.id, profile: ExportAssetProfile(asset))
    let prior = reserved(key, at: request.submission)
    return !prior.isEmpty
      && !prior.isDisjoint(with: request.settings.outputs(for: asset, at: placement))
  }

  func reserve(_ job: ExportManager.ExportJob) {
    active[job.reservationKey, default: []].formUnion(job.outputs)
  }

  // A descriptor may change between discovery and the write. A prior claim alone
  // cannot suppress an output if its owner never attempted it.
  func sharedFailures(for job: ExportManager.ExportJob) -> Set<ExportVariant> {
    guard !job.sharedOutputs.isEmpty else { return [] }
    return job.sharedOutputs.intersection(failed[job.reservationKey] ?? [])
  }

  func settle(
    _ job: ExportManager.ExportJob, failures: Set<ExportVariant>, through submission: Int?
  ) {
    let key = job.reservationKey
    guard var remaining = active[key] else { return }
    failed[key]?.subtract(job.outputs)
    if !failures.isEmpty { failed[key, default: []].formUnion(failures) }
    for output in job.outputs {
      remaining.remove(output)
      if let submission { settled[key, default: [:]][output] = submission }
    }
    active[key] = remaining.isEmpty ? nil : remaining
    guard observers[key.placement] != nil else { return }
    dirty.insert(key.placement)
    guard refresh == nil else { return }
    refresh = clock.schedule(after: 0.2) { [weak self] in
      guard let self else { return }
      let placements = self.dirty
      self.dirty.removeAll()
      self.refresh = nil
      self.changed(placements)
    }
  }
}

/// Two scans of the same identifier can see different edits. A job re-reads
/// metadata at write time, so only matching source requirements can share a claim.
struct ExportAssetProfile: Hashable, Sendable {
  let adjusted: Bool
  let heic: Bool
  let live: Bool

  init(_ asset: AssetDescriptor? = nil) {
    adjusted = asset?.hasAdjustments == true
    heic = asset?.isHEICOriginal == true
    live = asset?.isLivePhoto == true
  }
}

extension ExportManager.ExportJob {
  @MainActor var reservationKey: ExportReservations.Key {
    .init(
      destination: request.destinationID, root: request.root, placement: placement.id,
      asset: assetLocalIdentifier, profile: profile)
  }
}

extension ExportSettingsSnapshot {
  func outputs(for asset: AssetDescriptor, at placement: ExportPlacement) -> Set<ExportVariant> {
    requiredVariants(
      for: asset, selection: selection, policy: placement.kind.variantPolicy,
      convertHEICToJPEG: convertHEICToJPEG, livePhotosPaired: livePhotosPaired)
  }
}
