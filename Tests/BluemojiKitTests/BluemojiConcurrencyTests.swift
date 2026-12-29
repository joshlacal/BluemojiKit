import Dispatch
import Synchronization
import Testing

@testable import BluemojiKit

@Suite("Bluemoji Concurrency")
struct BluemojiConcurrencyTests {
  @Test("AsyncConcurrencyLimiter enforces permit cap across concurrent callers")
  func limiterEnforcesCap() async throws {
    let limiter = AsyncConcurrencyLimiter(limit: 3)
    let active = Mutex(0)
    let maxActive = Mutex(0)
    let completed = Mutex(0)

    try await withThrowingTaskGroup(of: Void.self) { group in
      for _ in 0..<18 {
        group.addTask {
          try await limiter.withPermit {
            let current = active.withLock { value -> Int in
              value += 1
              return value
            }
            maxActive.withLock { $0 = max($0, current) }
            try await Task.sleep(for: .milliseconds(10))
            active.withLock { $0 -= 1 }
            completed.withLock { $0 += 1 }
          }
        }
      }
      try await group.waitForAll()
    }

    #expect(completed.withLock { $0 } == 18)
    #expect(active.withLock { $0 } == 0)
    #expect(maxActive.withLock { $0 } <= 3)
    #expect(maxActive.withLock { $0 } >= 2)
  }

  @Test("AsyncConcurrencyLimiter cancels queued waiters immediately without leaking permits")
  func limiterCancelsQueuedWaitersWithoutLeaks() async throws {
    let limiter = AsyncConcurrencyLimiter(limit: 2)
    try await limiter.acquire()
    try await limiter.acquire()

    let queuedEntered = Mutex(0)
    var cancelledTasks: [Task<Bool, Never>] = []
    for _ in 0..<6 {
      cancelledTasks.append(
        Task {
          do {
            try await limiter.withPermit {
              queuedEntered.withLock { $0 += 1 }
            }
            return false
          } catch is CancellationError {
            return true
          } catch {
            return false
          }
        })
    }

    let waitersQueued = try await Self.waitUntil {
      limiter.pendingWaiterCount == 6
    }
    try #require(waitersQueued)
    for task in cancelledTasks {
      task.cancel()
    }
    for task in cancelledTasks {
      let wasCancelled = await task.value
      #expect(wasCancelled)
    }
    #expect(limiter.pendingWaiterCount == 0)
    #expect(queuedEntered.withLock { $0 } == 0)

    // Release both original permits and verify full capacity (2) is available simultaneously.
    limiter.release()
    limiter.release()

    try await limiter.acquire()
    try await limiter.acquire()
    limiter.release()
    limiter.release()
  }

  @Test("GlyphForgeQueue bounds concurrent workers and keeps cooperative pool responsive")
  func forgeQueueBoundsWorkersAndKeepsCooperativePoolResponsive() async throws {
    let queue = GlyphForgeQueue(maxConcurrentForges: 2)
    let active = Mutex(0)
    let maxActive = Mutex(0)
    let gate = DispatchSemaphore(value: 0)
    let timedOut = Mutex(false)
    defer {
      for _ in 0..<6 {
        gate.signal()
      }
    }

    let blockedTasks = (0..<4).map { index in
      Task {
        try await queue.run {
          let current = active.withLock { value -> Int in
            value += 1
            return value
          }
          maxActive.withLock { $0 = max($0, current) }
          if gate.wait(timeout: .now() + .seconds(5)) != .success {
            timedOut.withLock { $0 = true }
          }
          active.withLock { $0 -= 1 }
          return index
        }
      }
    }

    let workersBlocked = try await Self.waitUntil {
      active.withLock { $0 } >= 2
    }
    try #require(workersBlocked)

    // While all forge workers are synchronously blocked, unrelated tasks on Swift's
    // cooperative thread pool must continue executing promptly.
    let cooperativeCompleted = await withTaskGroup(of: Int.self) { group in
      for value in 0..<16 {
        group.addTask {
          await Task.yield()
          return value
        }
      }
      var sum = 0
      for await value in group {
        sum += value
      }
      return sum
    }
    #expect(cooperativeCompleted == 120)
    #expect(maxActive.withLock { $0 } == 2)

    for _ in 0..<4 {
      gate.signal()
    }
    var results: [Int] = []
    for task in blockedTasks {
      results.append(try await task.value)
    }
    #expect(Set(results) == Set(0..<4))
    #expect(maxActive.withLock { $0 } == 2)
    #expect(!timedOut.withLock { $0 })
  }

  private static func waitUntil(
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(5),
    _ condition: @Sendable () -> Bool
  ) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !condition() {
      if ContinuousClock.now >= deadline {
        return false
      }
      try await Task.sleep(for: pollInterval)
    }
    return true
  }
}
