import Foundation
import Petrel
import Synchronization
import Testing

@testable import BluemojiKit

private final class ConcurrentEnrichURLProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) static var generation = 0
  nonisolated(unsafe) static var pending: [ConcurrentEnrichURLProtocol] = []
  nonisolated(unsafe) static var inFlight = 0
  nonisolated(unsafe) static var maxInFlight = 0
  nonisolated(unsafe) static var getItemRequests: [String] = []
  nonisolated(unsafe) static var barrierCount = 4
  nonisolated(unsafe) static var timerScheduled = false

  private let stopped = Mutex(false)

  static func reset(barrierCount: Int) {
    lock.lock()
    defer { lock.unlock() }
    generation &+= 1
    pending.removeAll()
    inFlight = 0
    maxInFlight = 0
    getItemRequests.removeAll()
    self.barrierCount = barrierCount
    timerScheduled = false
  }

  static func snapshot() -> (maxInFlight: Int, getItemRequests: [String]) {
    lock.lock()
    defer { lock.unlock() }
    return (maxInFlight, getItemRequests)
  }

  static func flushPending(generation expectedGeneration: Int) {
    let toDeliver: [ConcurrentEnrichURLProtocol] = {
      lock.lock()
      defer { lock.unlock() }
      guard generation == expectedGeneration else { return [] }
      let items = pending
      pending.removeAll()
      inFlight = max(0, inFlight - items.count)
      return items
    }()
    for proto in toDeliver {
      proto.deliverGetItem()
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if url.path.contains("/img/") {
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: EnrichTests.samplePNG())
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    guard url.path.contains("getItem") else {
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let name = query.first(where: { $0.name == "name" })?.value ?? ""

    var ready: [ConcurrentEnrichURLProtocol] = []
    var scheduledGeneration: Int?
    Self.lock.lock()
    Self.getItemRequests.append(name)
    Self.inFlight += 1
    Self.maxInFlight = max(Self.maxInFlight, Self.inFlight)
    Self.pending.append(self)
    if Self.pending.count >= Self.barrierCount {
      ready = Self.pending
      Self.pending.removeAll()
      Self.inFlight = max(0, Self.inFlight - ready.count)
    } else if !Self.timerScheduled {
      Self.timerScheduled = true
      scheduledGeneration = Self.generation
    }
    Self.lock.unlock()

    if let scheduledGeneration {
      DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(5)) {
        Self.flushPending(generation: scheduledGeneration)
      }
    }
    for proto in ready {
      proto.deliverGetItem()
    }
  }

  override func stopLoading() {
    stopped.withLock { $0 = true }
    Self.lock.lock()
    if let index = Self.pending.firstIndex(where: { $0 === self }) {
      Self.pending.remove(at: index)
      Self.inFlight = max(0, Self.inFlight - 1)
    }
    Self.lock.unlock()
  }

  private func deliverGetItem() {
    guard !stopped.withLock({ $0 }), let url = request.url else { return }
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let name = query.first(where: { $0.name == "name" })?.value ?? ":test1:"
    let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(
      self, didLoad: EnrichTests.getItemJSON(name: name, recordKey: key, adult: false))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class BatchCancelURLProtocol: URLProtocol {
  private static let lock = NSLock()
  private static let heldNames: Set<String> = [":b1:", ":b2:", ":b3:", ":b4:"]
  static let requestedNames = Mutex<[String]>([])
  static let heldStarted = Mutex(0)
  static let b1Stopped = Mutex(0)
  nonisolated(unsafe) static var heldProtocols: [String: BatchCancelURLProtocol] = [:]

  private let stopped = Mutex(false)
  private let requestName = Mutex<String?>(nil)

  static func reset() {
    requestedNames.withLock { $0.removeAll() }
    heldStarted.withLock { $0 = 0 }
    b1Stopped.withLock { $0 = 0 }
    lock.lock()
    heldProtocols.removeAll()
    lock.unlock()
  }

  static func deliverHeld(name: String) {
    let proto: BatchCancelURLProtocol? = {
      lock.lock()
      defer { lock.unlock() }
      return heldProtocols.removeValue(forKey: name)
    }()
    proto?.deliverGetItem(name: name)
  }

  static func deliverAllHeld() {
    let held: [(String, BatchCancelURLProtocol)] = {
      lock.lock()
      defer { lock.unlock() }
      let entries = Array(heldProtocols)
      heldProtocols.removeAll()
      return entries
    }()
    for (name, proto) in held {
      proto.deliverGetItem(name: name)
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if url.path.contains("/img/") {
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: EnrichTests.samplePNG())
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    guard url.path.contains("getItem") else {
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let name = query.first(where: { $0.name == "name" })?.value ?? ""
    Self.requestedNames.withLock { $0.append(name) }
    if Self.heldNames.contains(name) {
      requestName.withLock { $0 = name }
      Self.lock.lock()
      Self.heldProtocols[name] = self
      Self.lock.unlock()
      Self.heldStarted.withLock { $0 += 1 }
      return
    }
    deliverGetItem(name: name)
  }

  override func stopLoading() {
    stopped.withLock { $0 = true }
    let name = requestName.withLock { $0 }
    guard let name else { return }
    Self.lock.lock()
    let wasHeld = Self.heldProtocols[name] === self
    if wasHeld {
      Self.heldProtocols.removeValue(forKey: name)
    }
    Self.lock.unlock()
    if wasHeld, name == ":b1:" {
      Self.b1Stopped.withLock { $0 += 1 }
    }
  }

  private func deliverGetItem(name: String) {
    guard !stopped.withLock({ $0 }), let url = request.url else { return }
    let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(
      self, didLoad: EnrichTests.getItemJSON(name: name, recordKey: key, adult: false))
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class SlidingWindowURLProtocol: URLProtocol {
  private struct Box: @unchecked Sendable {
    let proto: SlidingWindowURLProtocol
  }

  private struct State: Sendable {
    var heldName: String?
    var heldProtocol: Box?
    var heldStarted = false
    var inFlight = 0
    var maxInFlight = 0
    var requestedNames: [String] = []
    var completedNames: Set<String> = []
  }

  private static let state = Mutex(State())
  private let stopped = Mutex(false)
  private let activeGetItem = Mutex(false)

  static func reset(heldName: String?) {
    state.withLock { state in
      state.heldName = heldName
      state.heldProtocol = nil
      state.heldStarted = false
      state.inFlight = 0
      state.maxInFlight = 0
      state.requestedNames.removeAll()
      state.completedNames.removeAll()
    }
  }

  static func snapshot() -> (
    heldStarted: Bool,
    maxInFlight: Int,
    requestedNames: [String],
    completedNames: Set<String>
  ) {
    state.withLock { state in
      (state.heldStarted, state.maxInFlight, state.requestedNames, state.completedNames)
    }
  }

  static func deliverHeld() {
    let target: (Box, String)? = state.withLock { state in
      guard let held = state.heldProtocol, let name = state.heldName else { return nil }
      state.heldProtocol = nil
      state.inFlight = max(0, state.inFlight - 1)
      state.completedNames.insert(name)
      return (held, name)
    }
    if let (box, name) = target {
      box.proto.activeGetItem.withLock { $0 = false }
      box.proto.deliverGetItem(name: name)
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if url.path.contains("/img/") {
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: EnrichTests.samplePNG())
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    guard url.path.contains("getItem") else {
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let name = query.first(where: { $0.name == "name" })?.value ?? ""
    let shouldHold = Self.state.withLock { state -> Bool in
      state.requestedNames.append(name)
      state.inFlight += 1
      state.maxInFlight = max(state.maxInFlight, state.inFlight)
      if state.heldName == name {
        state.heldProtocol = Box(proto: self)
        state.heldStarted = true
        return true
      }
      state.inFlight = max(0, state.inFlight - 1)
      state.completedNames.insert(name)
      return false
    }
    if shouldHold {
      activeGetItem.withLock { $0 = true }
      return
    }
    deliverGetItem(name: name)
  }

  override func stopLoading() {
    stopped.withLock { $0 = true }
    let wasActive = activeGetItem.withLock { active -> Bool in
      let previous = active
      active = false
      return previous
    }
    if wasActive {
      Self.state.withLock { state in
        if state.heldProtocol?.proto === self {
          state.heldProtocol = nil
        }
        state.inFlight = max(0, state.inFlight - 1)
      }
    }
  }

  private func deliverGetItem(name: String) {
    guard !stopped.withLock({ $0 }), let url = request.url else { return }
    let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(
      self, didLoad: EnrichTests.getItemJSON(name: name, recordKey: key, adult: false))
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite("Concurrent Enrich", .serialized)
struct ConcurrentEnrichTests {
  private static func post(for names: [String], prefix: String = "") -> (
    text: String, facets: [AppBskyRichtextFacet]
  ) {
    let text = prefix + names.joined(separator: " ")
    var facets: [AppBskyRichtextFacet] = []
    var byteOffset = prefix.utf8.count
    for name in names {
      let end = byteOffset + name.utf8.count
      facets.append(EnrichTests.facet(name: name, byteStart: byteOffset, byteEnd: end))
      byteOffset = end + 1
    }
    return (text, facets)
  }

  private static func waitUntil(
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(5),
    _ condition: @Sendable () async -> Bool
  ) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
      if ContinuousClock.now >= deadline {
        return false
      }
      try await Task.sleep(for: pollInterval)
    }
    return true
  }

  @Test("multiple distinct claims resolve concurrently and deduplicate repeated keys")
  func concurrentMultiEmojiEnrichment() async {
    ConcurrentEnrichURLProtocol.reset(barrierCount: 4)
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [ConcurrentEnrichURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      ConcurrentEnrichURLProtocol.reset(barrierCount: 4)
    }

    let renderer = BluemojiRenderer(session: session)
    let names = [":e1:", ":e2:", ":e3:", ":e4:", ":e1:"]
    let (text, facets) = Self.post(for: names, prefix: "hi ")

    let output = await renderer.enrich(
      AttributedString(text), text: text, facets: facets, allowAdult: false)
    #expect(String(output.characters) == "hi \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC}")

    let snapshot = ConcurrentEnrichURLProtocol.snapshot()
    #expect(snapshot.maxInFlight == 4)
    #expect(snapshot.getItemRequests.count == 4)
    #expect(Set(snapshot.getItemRequests) == Set([":e1:", ":e2:", ":e3:", ":e4:"]))
  }

  @Test("cancelling in-flight enrich stops further queued items without cancelling shared reads")
  func cancellingInFlightEnrichStopsFurtherBatchesAndPreservesSharedCache() async throws {
    BatchCancelURLProtocol.reset()
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [BatchCancelURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
<<<<<<< HEAD
      BatchCancelURLProtocol.deliverHeld()
=======
      BatchCancelURLProtocol.deliverAllHeld()
>>>>>>> pr-52
      session.invalidateAndCancel()
      BatchCancelURLProtocol.reset()
    }

    let renderer = BluemojiRenderer(session: session)
    let names = [":b1:", ":b2:", ":b3:", ":b4:", ":b5:", ":b6:"]
    let (post1Text, post1Facets) = Self.post(for: names)

    let post2Text = "hi :b1:"
    let post2Facet = EnrichTests.facet(name: ":b1:", byteStart: 3, byteEnd: 3 + ":b1:".utf8.count)

    let post1Task = Task {
      await renderer.enrich(
        AttributedString(post1Text), text: post1Text, facets: post1Facets, allowAdult: false)
    }
<<<<<<< HEAD
    let started = try await Self.waitUntil {
      BatchCancelURLProtocol.heldStarted.withLock { $0 } > 0
=======
    defer { post1Task.cancel() }

    let started = try await Self.waitUntil {
      BatchCancelURLProtocol.heldStarted.withLock { $0 } >= 4
>>>>>>> pr-52
    }
    try #require(started)

    let post2Task = Task {
      await renderer.enrich(
        AttributedString(post2Text), text: post2Text, facets: [post2Facet], allowAdult: false)
    }
<<<<<<< HEAD
=======
    defer { post2Task.cancel() }

>>>>>>> pr-52
    let coalesced = try await Self.waitUntil {
      await renderer.pendingVerificationWaiterCount(did: EnrichTests.did, name: ":b1:") >= 2
    }
    try #require(coalesced)

    post1Task.cancel()
    let post1Result = await post1Task.value
    #expect(String(post1Result.characters) == post1Text)
    #expect(BatchCancelURLProtocol.b1Stopped.withLock { $0 } == 0)

    BatchCancelURLProtocol.deliverHeld(name: ":b1:")
    let post2Result = await post2Task.value
    #expect(String(post2Result.characters) == "hi \u{FFFC}")

    let requested = BatchCancelURLProtocol.requestedNames.withLock { $0 }
    #expect(requested.filter { $0 == ":b1:" }.count == 1)
    #expect(!requested.contains(":b5:"))
    #expect(!requested.contains(":b6:"))
  }

<<<<<<< HEAD
  @Test("cancelling saturated enrich with limit one preserves coalesced shared read")
  func cancellingSaturatedEnrichPreservesCoalescedReadWithLimitOne() async throws {
    BatchCancelURLProtocol.reset()
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [BatchCancelURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      BatchCancelURLProtocol.deliverHeld()
      session.invalidateAndCancel()
      BatchCancelURLProtocol.reset()
    }

    let renderer = BluemojiRenderer(
      configuration: BluemojiConfiguration(
        maximumConcurrentOperations: 1,
        maximumConcurrentGlyphForges: 1),
      session: session)
    let (post1Text, post1Facets) = Self.makePost(names: [":b1:", ":b2:"])
    let post2Text = "hi :b1:"
    let post2Facet = EnrichTests.facet(name: ":b1:", byteStart: 3, byteEnd: 3 + ":b1:".utf8.count)

    let post1Task = Task {
      await renderer.enrich(
        AttributedString(post1Text), text: post1Text, facets: post1Facets, allowAdult: false)
    }
    let started = try await Self.waitUntil {
      BatchCancelURLProtocol.heldStarted.withLock { $0 } > 0
    }
    try #require(started)

    // The single operation permit is now saturated by :b1:; post2 must still coalesce
    // onto the in-flight read rather than queueing behind the limiter.
    let post2Task = Task {
      await renderer.enrich(
        AttributedString(post2Text), text: post2Text, facets: [post2Facet], allowAdult: false)
    }
    let coalesced = try await Self.waitUntil {
      await renderer.pendingVerificationWaiterCount(did: EnrichTests.did, name: ":b1:") >= 2
    }
    try #require(coalesced)

    post1Task.cancel()
    let post1Result = await post1Task.value
    #expect(String(post1Result.characters) == post1Text)
    #expect(BatchCancelURLProtocol.heldStopped.withLock { $0 } == 0)

    BatchCancelURLProtocol.deliverHeld()
    let post2Result = await post2Task.value
    #expect(String(post2Result.characters) == "hi \u{FFFC}")

    let requested = BatchCancelURLProtocol.requestedNames.withLock { $0 }
    #expect(requested.filter { $0 == ":b1:" }.count == 1)
    #expect(!requested.contains(":b2:"))
  }

  @Test("concurrent enrich and prefetch calls share the renderer operation concurrency cap")
  func concurrentEnrichAndPrefetchShareOperationLimiterCap() async {
    SharedLimiterURLProtocol.reset(holdPrefix: nil)
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 12
    config.protocolClasses = [SharedLimiterURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      SharedLimiterURLProtocol.reset(holdPrefix: nil)
    }

    let renderer = BluemojiRenderer(
      configuration: BluemojiConfiguration(
        maximumConcurrentOperations: 4,
        maximumConcurrentGlyphForges: 2),
      session: session)

    let enrichPosts = [
      [":s1:", ":s2:"],
      [":s3:", ":s4:"],
      [":s5:", ":s6:"],
    ]
    let prefetchPosts = [
      [":s7:", ":s8:"],
      [":s9:", ":s10:"],
    ]

    await withTaskGroup(of: Void.self) { group in
      for names in enrichPosts {
        let (text, facets) = Self.makePost(names: names)
        group.addTask {
          let output = await renderer.enrich(
            AttributedString(text), text: text, facets: facets, allowAdult: false)
          let expected = Array(repeating: "\u{FFFC}", count: names.count).joined(separator: " ")
          #expect(String(output.characters) == expected)
        }
      }
      for names in prefetchPosts {
        let (text, facets) = Self.makePost(names: names)
        group.addTask {
          await renderer.prefetch(text: text, facets: facets, allowAdult: false)
        }
      }
    }

    let snapshot = SharedLimiterURLProtocol.snapshot()
    #expect(snapshot.maxInFlight <= 4)
    #expect(snapshot.requested.count == 10)
  }

  @Test("cancelling queued enrich and prefetch waiters returns promptly without leaking permits")
  func cancellingQueuedWaitersReturnsPromptlyWithoutLeakingPermits() async throws {
    SharedLimiterURLProtocol.reset(holdPrefix: ":h")
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 12
    config.protocolClasses = [SharedLimiterURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      SharedLimiterURLProtocol.deliverAllHeld()
      session.invalidateAndCancel()
      SharedLimiterURLProtocol.reset(holdPrefix: nil)
    }

    let renderer = BluemojiRenderer(
      configuration: BluemojiConfiguration(
        maximumConcurrentOperations: 4,
        maximumConcurrentGlyphForges: 2),
      session: session)

    // Saturate all 4 shared operation permits with held requests.
    let heldTasks = [":h1:", ":h2:", ":h3:", ":h4:"].map { name in
      let (text, facets) = Self.makePost(names: [name])
      return Task {
        await renderer.enrich(
          AttributedString(text), text: text, facets: facets, allowAdult: false)
      }
    }

    let saturated = try await Self.waitUntil {
      SharedLimiterURLProtocol.heldCount() >= 4
    }
    try #require(saturated)

    // Queue an enrich and a prefetch call behind the saturated limiter.
    let (queuedEnrichText, queuedEnrichFacets) = Self.makePost(names: [":q1:"])
    let (queuedPrefetchText, queuedPrefetchFacets) = Self.makePost(names: [":q2:"])
    let queuedEnrichTask = Task {
      await renderer.enrich(
        AttributedString(queuedEnrichText),
        text: queuedEnrichText,
        facets: queuedEnrichFacets,
        allowAdult: false)
    }
    let queuedPrefetchTask = Task {
      await renderer.prefetch(
        text: queuedPrefetchText, facets: queuedPrefetchFacets, allowAdult: false)
    }

    let waitersQueued = try await Self.waitUntil {
      renderer.pendingOperationWaiterCount() >= 2
    }
    try #require(waitersQueued)
    let beforeCancel = SharedLimiterURLProtocol.snapshot().requested
    #expect(!beforeCancel.contains(":q1:"))
    #expect(!beforeCancel.contains(":q2:"))

    // Cancel both queued waiters; they must return promptly without starting requests.
    queuedEnrichTask.cancel()
    queuedPrefetchTask.cancel()
    let cancelledEnrichOutput = await queuedEnrichTask.value
    await queuedPrefetchTask.value
    #expect(String(cancelledEnrichOutput.characters) == queuedEnrichText)
    #expect(renderer.pendingOperationWaiterCount() == 0)

    let afterCancel = SharedLimiterURLProtocol.snapshot().requested
    #expect(!afterCancel.contains(":q1:"))
    #expect(!afterCancel.contains(":q2:"))

    // Release the 4 held tasks.
    SharedLimiterURLProtocol.deliverAllHeld()
    for task in heldTasks {
      let output = await task.value
      #expect(String(output.characters) == "\u{FFFC}")
    }

    // Verify all 4 permits are available again (zero leaked permits) by holding 4 new requests.
    SharedLimiterURLProtocol.reset(holdPrefix: ":p")
    let verifyTasks = [":p1:", ":p2:", ":p3:", ":p4:"].map { name in
      let (text, facets) = Self.makePost(names: [name])
      return Task {
        await renderer.enrich(
          AttributedString(text), text: text, facets: facets, allowAdult: false)
      }
    }

    let allPermitsAvailable = try await Self.waitUntil {
      SharedLimiterURLProtocol.heldCount() >= 4
    }
    try #require(allPermitsAvailable)
    #expect(SharedLimiterURLProtocol.heldCount() == 4)

    SharedLimiterURLProtocol.deliverAllHeld()
    for task in verifyTasks {
      let output = await task.value
      #expect(String(output.characters) == "\u{FFFC}")
    }
  }

  private static func waitUntil(
    timeout: Duration = .seconds(5),
    pollInterval: Duration = .milliseconds(5),
    _ condition: @Sendable () async -> Bool
  ) async throws -> Bool {
    let deadline = ContinuousClock.now + timeout
    while !(await condition()) {
      if ContinuousClock.now >= deadline {
        return false
      }
      try await Task.sleep(for: pollInterval)
    }
    return true
  }

  private static func makePost(names: [String]) -> (String, [AppBskyRichtextFacet]) {
    let text = names.joined(separator: " ")
    var facets: [AppBskyRichtextFacet] = []
    var byteOffset = 0
    for name in names {
      let end = byteOffset + name.utf8.count
      facets.append(EnrichTests.facet(name: name, byteStart: byteOffset, byteEnd: end))
      byteOffset = end + 1
    }
    return (text, facets)
  }
}

private final class SharedLimiterURLProtocol: URLProtocol {
  private static let lock = NSLock()
  nonisolated(unsafe) static var holdPrefix: String?
  nonisolated(unsafe) static var held: [SharedLimiterURLProtocol] = []
  nonisolated(unsafe) static var delayed: [UInt64: SharedLimiterURLProtocol] = [:]
  nonisolated(unsafe) static var nextDelayID: UInt64 = 0
  nonisolated(unsafe) static var inFlight = 0
  nonisolated(unsafe) static var maxInFlight = 0
  nonisolated(unsafe) static var requested: [String] = []

  private let stopped = Mutex(false)

  static func reset(holdPrefix: String?) {
    lock.lock()
    defer { lock.unlock() }
    self.holdPrefix = holdPrefix
    held.removeAll()
    delayed.removeAll()
    inFlight = 0
    maxInFlight = 0
    requested.removeAll()
  }

  static func snapshot() -> (maxInFlight: Int, requested: [String]) {
    lock.lock()
    defer { lock.unlock() }
    return (maxInFlight, requested)
  }

  static func heldCount() -> Int {
    lock.lock()
    defer { lock.unlock() }
    return held.count
  }

  static func deliverAllHeld() {
    let toDeliver: [SharedLimiterURLProtocol] = {
      lock.lock()
      defer { lock.unlock() }
      let items = held
      held.removeAll()
      inFlight = max(0, inFlight - items.count)
      return items
    }()
    for proto in toDeliver {
      proto.deliverGetItem()
    }
  }

  private static func deliverDelayed(id: UInt64) {
    let proto: SharedLimiterURLProtocol? = {
      lock.lock()
      defer { lock.unlock() }
      guard let active = delayed.removeValue(forKey: id) else { return nil }
      inFlight = max(0, inFlight - 1)
      return active
    }()
    proto?.deliverGetItem()
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if url.path.contains("/img/") {
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: EnrichTests.samplePNG())
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    guard url.path.contains("getItem") else {
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let name = query.first(where: { $0.name == "name" })?.value ?? ""

    Self.lock.lock()
    Self.requested.append(name)
    Self.inFlight += 1
    Self.maxInFlight = max(Self.maxInFlight, Self.inFlight)
    let shouldHold = Self.holdPrefix.map { name.hasPrefix($0) } ?? false
    if shouldHold {
      Self.held.append(self)
      Self.lock.unlock()
      return
    }
    Self.nextDelayID &+= 1
    let delayID = Self.nextDelayID
    Self.delayed[delayID] = self
    Self.lock.unlock()

    DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(25)) {
      Self.deliverDelayed(id: delayID)
    }
  }

  override func stopLoading() {
    stopped.withLock { $0 = true }
    Self.lock.lock()
    if let index = Self.held.firstIndex(where: { $0 === self }) {
      Self.held.remove(at: index)
      Self.inFlight = max(0, Self.inFlight - 1)
    }
    if let entry = Self.delayed.first(where: { $0.value === self }) {
      Self.delayed.removeValue(forKey: entry.key)
      Self.inFlight = max(0, Self.inFlight - 1)
    }
    Self.lock.unlock()
  }

  private func deliverGetItem() {
    guard !stopped.withLock({ $0 }), let url = request.url else { return }
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let name = query.first(where: { $0.name == "name" })?.value ?? ":s1:"
    let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(
      self, didLoad: EnrichTests.getItemJSON(name: name, recordKey: key, adult: false))
    client?.urlProtocolDidFinishLoading(self)
=======
  @Test("stalled lookup in 6-item enrich does not block items 5 and 6 on remaining slots")
  func slidingWindowEnrichContinuesPastStalledLookup() async throws {
    SlidingWindowURLProtocol.reset(heldName: ":w1:")
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [SlidingWindowURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      SlidingWindowURLProtocol.reset(heldName: nil)
    }

    let renderer = BluemojiRenderer(session: session)
    let names = [":w1:", ":w2:", ":w3:", ":w4:", ":w5:", ":w6:"]
    let (text, facets) = Self.post(for: names)

    let enrichTask = Task {
      await renderer.enrich(
        AttributedString(text), text: text, facets: facets, allowAdult: false)
    }

    var attempts = 0
    while attempts < 400 {
      let snapshot = SlidingWindowURLProtocol.snapshot()
      if snapshot.heldStarted,
        snapshot.completedNames.contains(":w5:"),
        snapshot.completedNames.contains(":w6:")
      {
        break
      }
      try await Task.sleep(for: .milliseconds(5))
      attempts += 1
    }

    let midSnapshot = SlidingWindowURLProtocol.snapshot()
    #expect(midSnapshot.heldStarted)
    #expect(midSnapshot.completedNames.contains(":w5:"))
    #expect(midSnapshot.completedNames.contains(":w6:"))
    #expect(midSnapshot.maxInFlight <= BluemojiRenderer.enrichBatchSize)

    SlidingWindowURLProtocol.deliverHeld()
    let output = await enrichTask.value
    #expect(String(output.characters) == "\u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC}")

    let finalSnapshot = SlidingWindowURLProtocol.snapshot()
    #expect(Set(finalSnapshot.requestedNames) == Set(names))
    #expect(finalSnapshot.maxInFlight <= BluemojiRenderer.enrichBatchSize)
  }

  @Test("stalled lookup in 6-item prefetch does not block items 5 and 6 and warm keys are skipped")
  func slidingWindowPrefetchContinuesPastStalledLookupAndSkipsWarmKeys() async throws {
    SlidingWindowURLProtocol.reset(heldName: ":p1:")
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [SlidingWindowURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      SlidingWindowURLProtocol.reset(heldName: nil)
    }

    let renderer = BluemojiRenderer(session: session)
    let names = [":p1:", ":p2:", ":p3:", ":p4:", ":p5:", ":p6:"]
    let (text, facets) = Self.post(for: names)
    let (tailText, tailFacets) = Self.post(for: [":p5:", ":p6:"])

    let prefetchTask = Task {
      await renderer.prefetch(text: text, facets: facets, allowAdult: false)
    }

    var attempts = 0
    while attempts < 400 {
      let cachedTail = renderer.enrichCached(
        AttributedString(tailText), text: tailText, facets: tailFacets, allowAdult: false)
      if cachedTail.isComplete, SlidingWindowURLProtocol.snapshot().heldStarted {
        break
      }
      try await Task.sleep(for: .milliseconds(5))
      attempts += 1
    }

    let cachedTail = renderer.enrichCached(
      AttributedString(tailText), text: tailText, facets: tailFacets, allowAdult: false)
    #expect(cachedTail.isComplete)
    #expect(String(cachedTail.attributedString.characters) == "\u{FFFC} \u{FFFC}")

    let midSnapshot = SlidingWindowURLProtocol.snapshot()
    #expect(midSnapshot.heldStarted)
    #expect(midSnapshot.completedNames.contains(":p5:"))
    #expect(midSnapshot.completedNames.contains(":p6:"))
    #expect(midSnapshot.maxInFlight <= BluemojiRenderer.enrichBatchSize)

    SlidingWindowURLProtocol.deliverHeld()
    await prefetchTask.value

    let fullCached = renderer.enrichCached(
      AttributedString(text), text: text, facets: facets, allowAdult: false)
    #expect(fullCached.isComplete)
    #expect(
      String(fullCached.attributedString.characters)
        == "\u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC}")

    // Re-prefetching already-warm keys skips all network lookups synchronously.
    SlidingWindowURLProtocol.reset(heldName: nil)
    await renderer.prefetch(text: text, facets: facets, allowAdult: false)
    #expect(SlidingWindowURLProtocol.snapshot().requestedNames.isEmpty)
  }

  @Test("warm cached items in enrich do not consume concurrency slots or block behind misses")
  func warmCachedItemsDoNotConsumeConcurrencySlots() async {
    ConcurrentEnrichURLProtocol.reset(barrierCount: 4)
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [ConcurrentEnrichURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      ConcurrentEnrichURLProtocol.reset(barrierCount: 4)
    }

    let renderer = BluemojiRenderer(session: session)
    let warmNames = [":c1:", ":c2:", ":c3:", ":c4:"]
    let (warmText, warmFacets) = Self.post(for: warmNames)
    await renderer.prefetch(text: warmText, facets: warmFacets, allowAdult: false)

    // Reset the 4-way barrier and enrich a post with 4 warm hits followed by 4 misses.
    // All 4 misses must fill the 4 concurrency slots concurrently with zero requests for warm keys.
    ConcurrentEnrichURLProtocol.reset(barrierCount: 4)
    let mixedNames = warmNames + [":m1:", ":m2:", ":m3:", ":m4:"]
    let (mixedText, mixedFacets) = Self.post(for: mixedNames)
    let output = await renderer.enrich(
      AttributedString(mixedText), text: mixedText, facets: mixedFacets, allowAdult: false)
    #expect(
      String(output.characters)
        == "\u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC}")

    let snapshot = ConcurrentEnrichURLProtocol.snapshot()
    #expect(snapshot.maxInFlight == 4)
    #expect(snapshot.getItemRequests.count == 4)
    #expect(Set(snapshot.getItemRequests) == Set([":m1:", ":m2:", ":m3:", ":m4:"]))
>>>>>>> pr-52
  }
}
