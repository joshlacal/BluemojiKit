import Foundation

/// Short-lived successful reads only. Custom URL sessions keep separate caches,
/// and a cancelled consumer never cancels another consumer's in-flight request.
actor BluemojiReadCache<Key: Hashable & Sendable, Value: Sendable> {
  private var entries: BoundedCache<Key, (expires: ContinuousClock.Instant, value: Value)>
  private var pending: [Key: Task<Value, Error>] = [:]
  private let lifetime: Duration

  init(limit: Int, lifetime: Duration) {
    self.entries = BoundedCache(limit: limit)
    self.lifetime = lifetime
  }

  func insert(_ value: Value, for key: Key) {
    entries.set((.now + lifetime, value), forKey: key)
  }

  func value(for key: Key, load: @escaping @Sendable () async throws -> Value) async throws -> Value {
    try Task.checkCancellation()
    if let entry = entries.value(forKey: key), entry.expires > .now { return entry.value }
    if let task = pending[key] {
      let result = try await task.value
      try Task.checkCancellation()
      return result
    }
    let task = Task { try await load() }
    pending[key] = task
    defer { pending[key] = nil }
    let result = try await task.value
    insert(result, for: key)
    try Task.checkCancellation()
    return result
  }
}
