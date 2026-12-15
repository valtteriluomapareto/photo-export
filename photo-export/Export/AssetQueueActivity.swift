import Foundation
import Observation

/// Only jobs still waiting or executing count as activity. Reservations can
/// outlive both while an overlapping scan finishes.
@MainActor @Observable
final class AssetQueueActivity {
  typealias Key = ExportReservations.Key
  struct Value: Equatable {
    var queued: Set<ExportVariant> = []
    var active: Set<ExportVariant> = []
    var writing: ExportVariant?
  }

  @ObservationIgnored private var current: Key?
  @ObservationIgnored private var values: [Key: Value] = [:]
  @ObservationIgnored private var waiting: [Key: [ExportVariant: Int]] = [:]

  func value(for key: Key) -> Value {
    access(keyPath: \.values[key])
    return values[key] ?? Value()
  }

  // Commit before notification. A synchronous observer can stop the queue.
  func enqueue(_ jobs: [ExportManager.ExportJob]) {
    var changed = Set<Key>()
    for job in jobs where !job.outputs.isEmpty {
      let key = job.reservationKey
      for output in job.outputs {
        waiting[key, default: [:]][output, default: 0] += 1
        if values[key, default: Value()].queued.insert(output).inserted { changed.insert(key) }
      }
    }
    for key in changed { withMutation(keyPath: \.values[key]) {} }
  }

  func dispatch(_ job: ExportManager.ExportJob) {
    guard !job.outputs.isEmpty else { return }
    let key = job.reservationKey
    for output in job.outputs {
      if let count = waiting[key]?[output], count > 1 {
        waiting[key]?[output] = count - 1
      } else {
        waiting[key]?[output] = nil
        values[key]?.queued.remove(output)
      }
    }
    if waiting[key]?.isEmpty == true { waiting[key] = nil }
    current = key
    values[key, default: Value()].active = job.outputs
    withMutation(keyPath: \.values[key]) {}
  }

  func writing(_ variant: ExportVariant?) {
    guard let key = current, values[key]?.writing != variant else { return }
    values[key]?.writing = variant
    withMutation(keyPath: \.values[key]) {}
  }

  func finish(_ job: ExportManager.ExportJob) {
    let key = job.reservationKey
    guard values[key] != nil else { return }
    current = nil
    values[key]?.writing = nil
    values[key]?.active = []
    if values[key]?.queued.isEmpty == true { values[key] = nil }
    withMutation(keyPath: \.values[key]) {}
  }

  func clear() {
    current = nil
    let keys = values.keys
    values.removeAll()
    waiting.removeAll()
    for key in keys { withMutation(keyPath: \.values[key]) {} }
  }
}
