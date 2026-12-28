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
  static let requestedNames = Mutex<[String]>([])
  static let heldStarted = Mutex(0)
  static let heldStopped = Mutex(0)
  nonisolated(unsafe) static var heldProtocol: BatchCancelURLProtocol?

  private let stopped = Mutex(false)

  static func reset() {
    requestedNames.withLock { $0.removeAll() }
    heldStarted.withLock { $0 = 0 }
    heldStopped.withLock { $0 = 0 }
    lock.lock()
    heldProtocol = nil
    lock.unlock()
  }

  static func deliverHeld() {
    let proto: BatchCancelURLProtocol? = {
      lock.lock()
      defer { lock.unlock() }
      let active = heldProtocol
      heldProtocol = nil
      return active
    }()
    proto?.deliverGetItem(name: ":b1:")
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
    if name == ":b1:" {
      Self.lock.lock()
      Self.heldProtocol = self
      Self.lock.unlock()
      Self.heldStarted.withLock { $0 += 1 }
      return
    }
    deliverGetItem(name: name)
  }

  override func stopLoading() {
    stopped.withLock { $0 = true }
    Self.lock.lock()
    if Self.heldProtocol === self {
      Self.heldProtocol = nil
      Self.lock.unlock()
      Self.heldStopped.withLock { $0 += 1 }
    } else {
      Self.lock.unlock()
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
    let text = "hi " + names.joined(separator: " ")
    var facets: [AppBskyRichtextFacet] = []
    var byteOffset = "hi ".utf8.count
    for name in names {
      let end = byteOffset + name.utf8.count
      facets.append(EnrichTests.facet(name: name, byteStart: byteOffset, byteEnd: end))
      byteOffset = end + 1
    }

    let output = await renderer.enrich(
      AttributedString(text), text: text, facets: facets, allowAdult: false)
    #expect(String(output.characters) == "hi \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC} \u{FFFC}")

    let snapshot = ConcurrentEnrichURLProtocol.snapshot()
    #expect(snapshot.maxInFlight == 4)
    #expect(snapshot.getItemRequests.count == 4)
    #expect(Set(snapshot.getItemRequests) == Set([":e1:", ":e2:", ":e3:", ":e4:"]))
  }

  @Test("cancelling in-flight enrich stops further batches without cancelling shared cache reads")
  func cancellingInFlightEnrichStopsFurtherBatchesAndPreservesSharedCache() async throws {
    BatchCancelURLProtocol.reset()
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [BatchCancelURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      BatchCancelURLProtocol.reset()
    }

    let renderer = BluemojiRenderer(session: session)
    let names = [":b1:", ":b2:", ":b3:", ":b4:", ":b5:", ":b6:"]
    let post1Text = names.joined(separator: " ")
    var post1Facets: [AppBskyRichtextFacet] = []
    var byteOffset = 0
    for name in names {
      let end = byteOffset + name.utf8.count
      post1Facets.append(EnrichTests.facet(name: name, byteStart: byteOffset, byteEnd: end))
      byteOffset = end + 1
    }

    let post2Text = "hi :b1:"
    let post2Facet = EnrichTests.facet(name: ":b1:", byteStart: 3, byteEnd: 3 + ":b1:".utf8.count)

    let post1Task = Task {
      await renderer.enrich(
        AttributedString(post1Text), text: post1Text, facets: post1Facets, allowAdult: false)
    }
    while BatchCancelURLProtocol.heldStarted.withLock({ $0 }) == 0 {
      try await Task.sleep(for: .milliseconds(5))
    }

    let post2Task = Task {
      await renderer.enrich(
        AttributedString(post2Text), text: post2Text, facets: [post2Facet], allowAdult: false)
    }
    try await Task.sleep(for: .milliseconds(20))

    post1Task.cancel()
    let post1Result = await post1Task.value
    #expect(String(post1Result.characters) == post1Text)
    #expect(BatchCancelURLProtocol.heldStopped.withLock { $0 } == 0)

    BatchCancelURLProtocol.deliverHeld()
    let post2Result = await post2Task.value
    #expect(String(post2Result.characters) == "hi \u{FFFC}")

    let requested = BatchCancelURLProtocol.requestedNames.withLock { $0 }
    #expect(requested.filter { $0 == ":b1:" }.count == 1)
    #expect(!requested.contains(":b5:"))
    #expect(!requested.contains(":b6:"))
  }
}
