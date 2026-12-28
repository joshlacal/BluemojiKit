import Foundation
import Synchronization

/// Short-lived successful reads only. Custom URL sessions keep separate caches,
/// and a cancelled consumer cancels the shared request only once no consumers remain.
actor BluemojiReadCache<Key: Hashable & Sendable, Value: Sendable> {
  private struct Pending {
    let id: UInt64
    let task: Task<Void, Never>
    var waiters: [UInt64: CheckedContinuation<Value, Error>]
  }

  private let storage: Mutex<BoundedCache<Key, (expires: ContinuousClock.Instant?, value: Value)>>
  private var pending: [Key: Pending] = [:]
  private var nextID: UInt64 = 0
  private let lifetime: Duration?

  init(limit: Int, lifetime: Duration? = nil) {
    self.storage = Mutex(BoundedCache(limit: limit))
    self.lifetime = lifetime
  }

  nonisolated func cachedValue(for key: Key) -> Value? {
    storage.withLock { entries in
      guard let entry = entries.value(forKey: key),
        entry.expires.map({ $0 > .now }) ?? true
      else { return nil }
      return entry.value
    }
  }

  func insert(_ value: Value, for key: Key) {
    let expires = lifetime.map { ContinuousClock.Instant.now + $0 }
    storage.withLock { $0.set((expires, value), forKey: key) }
  }

  nonisolated func value(
    for key: Key, load: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    try Task.checkCancellation()
    if let cached = cachedValue(for: key) {
      return cached
    }
    return try await loadOrCoalesce(for: key, load: load)
  }

  private func loadOrCoalesce(
    for key: Key, load: @escaping @Sendable () async throws -> Value
  ) async throws -> Value {
    try Task.checkCancellation()
    if let cached = cachedValue(for: key) {
      return cached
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
    if let cached = cachedValue(for: key) {
      continuation.resume(returning: cached)
      return
    }
    if var existing = pending[key] {
      existing.waiters[waiterID] = continuation
      pending[key] = existing
      return
    }
    let pendingID = allocateID()
    let task = Task.detached(priority: Task.currentPriority) {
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
