import Foundation

/// Short-lived successful reads only. Custom URL sessions keep separate caches,
/// and a cancelled consumer cancels the shared request only once no consumers remain.
actor BluemojiReadCache<Key: Hashable & Sendable, Value: Sendable> {
  private struct Pending {
    let id: UInt64
    let task: Task<Void, Never>
    var waiters: [UInt64: CheckedContinuation<Value, Error>]
  }

  private var entries: BoundedCache<Key, (expires: ContinuousClock.Instant?, value: Value)>
  private var pending: [Key: Pending] = [:]
  private var nextID: UInt64 = 0
  private let lifetime: Duration?

  init(limit: Int, lifetime: Duration? = nil) {
    self.entries = BoundedCache(limit: limit)
    self.lifetime = lifetime
  }

  func insert(_ value: Value, for key: Key) {
    entries.set((lifetime.map { .now + $0 }, value), forKey: key)
  }

  func value(for key: Key, load: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try Task.checkCancellation()
    if let entry = entries.value(forKey: key), entry.expires.map({ $0 > .now }) ?? true {
      return entry.value
    }

    let waiterID = allocateID()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        enqueue(key: key, waiterID: waiterID, continuation: continuation, load: load)
      }
    } onCancel: {
      Task { await self.cancelWaiter(for: key, waiterID: waiterID) }
    }
  }

  private func allocateID() -> UInt64 {
    nextID &+= 1
    return nextID
  }

  private func enqueue(
    key: Key,
    waiterID: UInt64,
    continuation: CheckedContinuation<Value, Error>,
    load: @escaping @Sendable () async throws -> Value
  ) {
    guard !Task.isCancelled else {
      continuation.resume(throwing: CancellationError())
      return
    }
    if let entry = entries.value(forKey: key), entry.expires.map({ $0 > .now }) ?? true {
      continuation.resume(returning: entry.value)
      return
    }
    if var existing = pending[key] {
      existing.waiters[waiterID] = continuation
      pending[key] = existing
      return
    }
    let pendingID = allocateID()
    let task = Task {
      let result: Result<Value, Error>
      do {
        result = .success(try await load())
      } catch {
        result = .failure(error)
      }
      await self.finish(for: key, pendingID: pendingID, result: result)
    }
    pending[key] = Pending(id: pendingID, task: task, waiters: [waiterID: continuation])
  }

  private func cancelWaiter(for key: Key, waiterID: UInt64) {
    guard var existing = pending[key],
          let continuation = existing.waiters.removeValue(forKey: waiterID)
    else { return }
    if existing.waiters.isEmpty {
      pending[key] = nil
      existing.task.cancel()
    } else {
      pending[key] = existing
    }
    continuation.resume(throwing: CancellationError())
  }

  private func finish(for key: Key, pendingID: UInt64, result: Result<Value, Error>) {
    guard let existing = pending[key], existing.id == pendingID else { return }
    pending[key] = nil
    if case .success(let value) = result {
      insert(value, for: key)
    }
    for continuation in existing.waiters.values {
      continuation.resume(with: result)
    }
  }
}
