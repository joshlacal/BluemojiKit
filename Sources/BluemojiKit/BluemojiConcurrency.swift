import Dispatch
import Synchronization

/// A cancellation-safe async concurrency limiter backed by a fair FIFO queue.
///
/// Permits are acquired without suspending when capacity is available. Cancelled
/// waiters are removed synchronously on cancellation and never leak permits.
final class AsyncConcurrencyLimiter: Sendable {
  private enum WaiterSlot: Sendable {
    case pending
    case cancelledBeforeInstall
    case waiting(CheckedContinuation<Void, Error>)
  }

  private struct State: Sendable {
    var available: Int
    var nextID: UInt64 = 0
    var waiterQueue: [UInt64] = []
    var slots: [UInt64: WaiterSlot] = [:]
  }

  let limit: Int
  private let state: Mutex<State>

  var pendingWaiterCount: Int {
    state.withLock { $0.waiterQueue.count }
  }

  init(limit: Int) {
    let clamped = max(1, limit)
    self.limit = clamped
    self.state = Mutex(State(available: clamped))
  }

  func withPermit<T: Sendable>(
    _ operation: @Sendable () async throws -> T
  ) async throws -> T {
    try await acquire()
    defer { release() }
    try Task.checkCancellation()
    return try await operation()
  }

  func acquire() async throws {
    try Task.checkCancellation()

    let waiterID: UInt64? = state.withLock { state in
      if state.available > 0 && state.waiterQueue.isEmpty {
        state.available -= 1
        return nil
      }
      let id = state.nextID
      state.nextID &+= 1
      state.slots[id] = .pending
      return id
    }

    guard let waiterID else { return }

    try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let action: Result<Void, Error>? = state.withLock { state in
          guard let slot = state.slots[waiterID] else {
            return .failure(CancellationError())
          }
          switch slot {
          case .cancelledBeforeInstall:
            state.slots.removeValue(forKey: waiterID)
            return .failure(CancellationError())
          case .pending:
            if Task.isCancelled {
              state.slots.removeValue(forKey: waiterID)
              return .failure(CancellationError())
            }
            if state.available > 0 && state.waiterQueue.isEmpty {
              state.slots.removeValue(forKey: waiterID)
              state.available -= 1
              return .success(())
            }
            state.slots[waiterID] = .waiting(continuation)
            state.waiterQueue.append(waiterID)
            return nil
          case .waiting:
            return nil
          }
        }
        if let action {
          continuation.resume(with: action)
        }
      }
    } onCancel: {
      let continuation: CheckedContinuation<Void, Error>? = state.withLock { state in
        guard let slot = state.slots[waiterID] else { return nil }
        switch slot {
        case .pending:
          state.slots[waiterID] = .cancelledBeforeInstall
          return nil
        case .cancelledBeforeInstall:
          return nil
        case .waiting(let continuation):
          state.slots.removeValue(forKey: waiterID)
          if let index = state.waiterQueue.firstIndex(of: waiterID) {
            state.waiterQueue.remove(at: index)
          }
          return continuation
        }
      }
      continuation?.resume(throwing: CancellationError())
    }
  }

  func release() {
    let continuation: CheckedContinuation<Void, Error>? = state.withLock { state in
      while !state.waiterQueue.isEmpty {
        let nextID = state.waiterQueue.removeFirst()
        if case .waiting(let continuation) = state.slots.removeValue(forKey: nextID) {
          return continuation
        }
      }
      state.available = min(limit, state.available + 1)
      return nil
    }
    continuation?.resume()
  }
}

/// Runs synchronous glyph-forging work on a dedicated, bounded non-cooperative
/// worker queue so ImageIO decoding and HEIC encoding never block Swift's
/// cooperative thread pool.
final class GlyphForgeQueue: Sendable {
  private struct BridgeState<T: Sendable>: Sendable {
    var continuation: CheckedContinuation<T, Error>?
    var cancelled = false
  }

  let maxConcurrentForges: Int
  private let limiter: AsyncConcurrencyLimiter
  private let queue: DispatchQueue

  init(
    maxConcurrentForges: Int,
    label: String = "blue.moji.BluemojiKit.glyphForge"
  ) {
    let clamped = max(1, maxConcurrentForges)
    self.maxConcurrentForges = clamped
    self.limiter = AsyncConcurrencyLimiter(limit: clamped)
    self.queue = DispatchQueue(label: label, qos: .userInitiated, attributes: .concurrent)
  }

  func run<T: Sendable>(
    _ work: @escaping @Sendable () -> T
  ) async throws -> T {
    try await limiter.acquire()
    if Task.isCancelled {
      limiter.release()
      throw CancellationError()
    }

    let bridge = Mutex(BridgeState<T>())

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        let shouldDispatch = bridge.withLock { state -> Bool in
          if state.cancelled || Task.isCancelled {
            state.cancelled = true
            return false
          }
          state.continuation = continuation
          return true
        }
        guard shouldDispatch else {
          limiter.release()
          continuation.resume(throwing: CancellationError())
          return
        }
        queue.async { [limiter] in
          defer { limiter.release() }
          if bridge.withLock({ $0.cancelled }) {
            return
          }
          let value = work()
          let continuation = bridge.withLock { state -> CheckedContinuation<T, Error>? in
            let current = state.continuation
            state.continuation = nil
            return current
          }
          continuation?.resume(returning: value)
        }
      }
    } onCancel: {
      let continuation = bridge.withLock { state -> CheckedContinuation<T, Error>? in
        state.cancelled = true
        let current = state.continuation
        state.continuation = nil
        return current
      }
      continuation?.resume(throwing: CancellationError())
    }
  }
}
