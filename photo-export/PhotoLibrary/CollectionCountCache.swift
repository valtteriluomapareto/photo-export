import Foundation

/// One shared read per key. A slot's identity protects the owner and every
/// joiner if a retired fetch ignores cancellation or completes out of order.
actor CollectionCountCache {
  private final class Slot {
    var value: Int?
    var task: Task<Int, Error>?
  }

  private var slots: [String: Slot] = [:]

  func count(for key: String, fetch: @Sendable @escaping () async throws -> Int) async throws
    -> Int
  {
    let slot = slots[key] ?? Slot()
    if let value = slot.value { return value }
    let task: Task<Int, Error>
    if let existing = slot.task {
      task = existing
    } else {
      task = Task(operation: fetch)
      slot.task = task
      slots[key] = slot
    }
    let result = await task.result
    guard slots[key] === slot else { throw CancellationError() }
    // A previous waiter may already have cleared a failed task for a retry.
    if slot.task == task {
      slot.task = nil
      slot.value = try? result.get()
    }
    return try result.get()
  }

  func invalidateAll(keeping unchanged: Set<String> = []) {
    for key in slots.keys where !unchanged.contains(key) {
      slots.removeValue(forKey: key)?.task?.cancel()
    }
  }
}
