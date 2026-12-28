import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Petrel
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import BluemojiKit

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

private enum CustomTagAttribute: AttributedStringKey {
  typealias Value = String
  static let name = "BluemojiKitTests.CustomTag"
}

// MARK: - URLProtocol stub

final class StubURLProtocol: URLProtocol {
  nonisolated(unsafe) static var handler: (@Sendable (URL) -> (Int, Data))?
  nonisolated(unsafe) static var headersHandler: (@Sendable (URL) -> [String: String])?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url, let (status, data) = Self.handler?(url) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let headers =
      Self.headersHandler?(url)
      ?? (url.path.contains("/img/")
        ? ["Content-Type": "image/png"] : ["Content-Type": "application/json"])
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

final class HoldImageURLProtocol: URLProtocol {
  static let started = Mutex(0)
  static let stopped = Mutex(0)
  nonisolated(unsafe) static var active: HoldImageURLProtocol?

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    Self.started.withLock { $0 += 1 }
    Self.active = self
  }
  override func stopLoading() {
    Self.stopped.withLock { $0 += 1 }
    if Self.active === self {
      Self.active = nil
    }
  }

  func deliver(_ data: Data) {
    guard let url = request.url else { return }
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
}

final class ConcurrentEnrichURLProtocol: URLProtocol {
  private static let lock = NSLock()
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

  static func flushPending() {
    let toDeliver: [ConcurrentEnrichURLProtocol] = {
      lock.lock()
      defer { lock.unlock() }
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
    var shouldScheduleTimer = false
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
      shouldScheduleTimer = true
    }
    Self.lock.unlock()

    if shouldScheduleTimer {
      DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(5)) {
        Self.flushPending()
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

final class BatchCancelURLProtocol: URLProtocol {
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

@Suite("Enrich", .serialized)
struct EnrichTests {
  static let did = "did:plc:w5pfavrjij2ax3ur34tvbkg2"
  static let samplePNGData = sampleImage(type: .png)
  static let cid = rawSHA256CID(for: samplePNGData)

  static func rawSHA256CID(for data: Data) -> String {
    let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567".utf8)
    var raw = Data([0x01, 0x55, 0x12, 0x20])
    raw.append(contentsOf: SHA256.hash(data: data))
    var encoded: [UInt8] = [UInt8(ascii: "b")]
    var buffer: UInt32 = 0
    var bits = 0
    for byte in raw {
      buffer = (buffer << 8) | UInt32(byte)
      bits += 8
      while bits >= 5 {
        bits -= 5
        encoded.append(alphabet[Int((buffer >> bits) & 0x1F)])
      }
    }
    if bits > 0 {
      encoded.append(alphabet[Int((buffer << (5 - bits)) & 0x1F)])
    }
    return String(decoding: encoded, as: UTF8.self)
  }

  static func getItemJSON(adult: Bool, cid: String = EnrichTests.cid) -> Data {
    """
    {"uri":"at://\(did)/blue.moji.collection.item/test1","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(did)/blue.moji.collection.item/test1","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(did)","name":":test1:","alt":"test1","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(cid)"},"size":21278,"$type":"blob","mimeType":"image/png"}},"adultOnly":\(adult)}}
    """.data(using: .utf8)!
  }

  static func samplePNG() -> Data { samplePNGData }

  static func sampleImage(
    type: UTType,
    red: CGFloat = 0.1, green: CGFloat = 0.4, blue: CGFloat = 0.95
  ) -> Data {
    let alphaInfo: CGImageAlphaInfo = type == .jpeg ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(
      data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alphaInfo.rawValue)!
    ctx.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: 8, y: 8, width: 112, height: 112))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
  }

  static func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
  }

  /// Facet claim over ":test1:" in "hi :test1:" (bytes 3..10) by default.
  static func facet(
    byteStart: Int = 3,
    byteEnd: Int = 10,
    name: String = ":test1:"
  ) -> AppBskyRichtextFacet {
    AppBskyRichtextFacet(
      index: AppBskyRichtextFacet.ByteSlice(byteStart: byteStart, byteEnd: byteEnd),
      features: [
        .unexpected(
          .data(
            .object([
              "$type": .string("blue.moji.richtext.facet"),
              "did": .string(did), "name": .string(name),
            ])))
      ])
  }

  @Test("mismatched, overlapping and mid-character claims never perform a lookup")
  func invalidRanges() async {
    StubURLProtocol.handler = { _ in
      Issue.record("Unsafe claim reached the network")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let facet = Self.facet()
    let tag = AppBskyRichtextFacet(
      index: .init(byteStart: 2, byteEnd: 5),
      features: [.appBskyRichtextFacetTag(.init(tag: "hi"))])
    let mixed = AppBskyRichtextFacet(index: facet.index, features: facet.features + tag.features)
    let samples = [
      ("hi :other:", [facet]), ("😸:test1:", [facet]), ("hi :test1:", [facet, tag]),
      ("hi :test1:", [mixed]), ("hi :test1:", [facet, facet]),
    ]
    for (text, facets) in samples {
      let output = await renderer.enrich(
        AttributedString(text), text: text, facets: facets, allowAdult: false)
      #expect(String(output.characters) == text)
    }
  }

  @Test("splices a glyph over the alias on success")
  func splices() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi \u{FFFC}")
  }

  @Test("splices a glyph over valid disambiguated alias spans")
  func disambiguatedSpans() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let maxSuffix = String(repeating: "a", count: 258 - ":test1-:".utf8.count)
    let tokens = [
      ":test1-2:", ":test1_2:", ":test1~2:", ":test1.2:",
      ":test1@alice:", ":test1/2:", ":test1:2:",
      ":alice:test1:", ":alice.bsky.social:test1:", ":2-test1:",
      ":test1-\(maxSuffix):",
    ]
    for token in tokens {
      let text = "hi \(token)"
      let facet = Self.facet(byteStart: 3, byteEnd: 3 + token.utf8.count)
      let out = await renderer.enrich(
        AttributedString(text), text: text, facets: [facet], allowAdult: false)
      #expect(String(out.characters) == "hi \u{FFFC}")
    }
  }

  @Test("rejects invalid disambiguated spans and malformed claim names without network calls")
  func invalidDisambiguatedSpans() async {
    StubURLProtocol.handler = { _ in
      Issue.record("Unsafe claim reached the network")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let oversizedSuffix = String(repeating: "a", count: 259 - ":test1-:".utf8.count)
    let samples: [(String, String)] = [
      (":other:", ":test1:"),
      (":test12:", ":test1:"),
      (":mytest1:", ":test1:"),
      (":test1: extra", ":test1:"),
      (":test1-:", ":test1:"),
      (":-test1:", ":test1:"),
      (":alice::test1:", ":test1:"),
      (":test1::2:", ":test1:"),
      (":test1 -2:", ":test1:"),
      (":test1\n-2:", ":test1:"),
      ("test1-2", ":test1:"),
      (":test1-2", ":test1:"),
      (":test1-\(oversizedSuffix):", ":test1:"),
      ("::", "::"),
      (":", ":"),
      ("test1", "test1"),
      (":test1", ":test1"),
      ("test1:", "test1:"),
      (":a:b:", ":a:b:"),
      (":a b:", ":a b:"),
    ]
    for (token, claimName) in samples {
      let text = "hi \(token)"
      let facet = Self.facet(byteStart: 3, byteEnd: 3 + token.utf8.count, name: claimName)
      let output = await renderer.enrich(
        AttributedString(text), text: text, facets: [facet], allowAdult: false)
      #expect(String(output.characters) == text)
    }
  }

  @Test("spliced glyph runs preserve base attributes from the replaced alias range")
  func preservesBaseAttributes() async throws {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    var base = AttributedString(text)

    #if canImport(UIKit)
      let font = UIFont.systemFont(ofSize: 20)
      let color = UIColor.systemBlue
    #elseif canImport(AppKit)
      let font = NSFont.systemFont(ofSize: 20)
      let color = NSColor.systemBlue
    #endif
    let paragraphStyle = NSMutableParagraphStyle()
    paragraphStyle.lineSpacing = 6
    let link = try #require(URL(string: "https://example.com/emoji"))

    let prefixEnd = base.index(base.startIndex, offsetByCharacters: 3)
    let aliasMid = base.index(base.startIndex, offsetByCharacters: 6)
    #if canImport(UIKit)
      base[base.startIndex..<prefixEnd].uiKit.font = font
    #elseif canImport(AppKit)
      base[base.startIndex..<prefixEnd].appKit.font = font
    #endif
    base[base.startIndex..<prefixEnd][CustomTagAttribute.self] = "prefix"

    // Span two runs across the alias range to verify deterministic first-run inheritance.
    #if canImport(UIKit)
      base[prefixEnd..<aliasMid].uiKit.font = font
      base[prefixEnd..<aliasMid].uiKit.foregroundColor = color
      base[prefixEnd..<aliasMid].uiKit.paragraphStyle = paragraphStyle
    #elseif canImport(AppKit)
      base[prefixEnd..<aliasMid].appKit.font = font
      base[prefixEnd..<aliasMid].appKit.foregroundColor = color
      base[prefixEnd..<aliasMid].appKit.paragraphStyle = paragraphStyle
    #endif
    base[prefixEnd..<aliasMid].link = link
    base[prefixEnd..<aliasMid][CustomTagAttribute.self] = "first-alias-run"
    base[aliasMid..<base.endIndex][CustomTagAttribute.self] = "second-alias-run"

    let out = await renderer.enrich(base, text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi \u{FFFC}")

    let glyphIndex = out.index(out.startIndex, offsetByCharacters: 3)
    let prefixRun = try #require(out[out.startIndex..<glyphIndex].runs.first)
    #if canImport(UIKit)
      let prefixFont = try #require(prefixRun.uiKit.font)
    #elseif canImport(AppKit)
      let prefixFont = try #require(prefixRun.appKit.font)
    #endif
    #expect(prefixFont == font)
    #expect(prefixRun[CustomTagAttribute.self] == "prefix")

    let glyphRun = try #require(out[glyphIndex...].runs.first)
    #if canImport(UIKit)
      let glyph = try #require(glyphRun.uiKit.adaptiveImageGlyph)
      let glyphFont = try #require(glyphRun.uiKit.font)
      let glyphColor = try #require(glyphRun.uiKit.foregroundColor)
      let glyphParagraphStyle = try #require(glyphRun.uiKit.paragraphStyle)
    #elseif canImport(AppKit)
      let glyph = try #require(glyphRun.appKit.adaptiveImageGlyph)
      let glyphFont = try #require(glyphRun.appKit.font)
      let glyphColor = try #require(glyphRun.appKit.foregroundColor)
      let glyphParagraphStyle = try #require(glyphRun.appKit.paragraphStyle)
    #endif
    #expect(glyph.contentDescription == "test1")
    #expect(glyphFont == font)
    #expect(glyphColor == color)
    #expect(glyphParagraphStyle.lineSpacing == 6)
    #expect(glyphRun.link == link)
    #expect(glyphRun[CustomTagAttribute.self] == "first-alias-run")
  }
  @Test("adultOnly without allowAdult keeps the alias text")
  func adultGated() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: true)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi :test1:")
  }

  @Test("a newly indexed upload can render on the next pass after a 404")
  func indexingDelay() async {
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    StubURLProtocol.handler = { _ in (404, Data()) }
    let initial = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(initial.characters) == text)

    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      return (200, Self.samplePNG())
    }
    let updated = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(updated.characters) == "hi \u{FFFC}")
  }

  @Test("expired verification rechecks labels before using an existing glyph")
  func refreshedModeration() async {
    let renderer = BluemojiRenderer(session: Self.session(), verificationLifetime: .zero)
    let text = "hi :test1:"
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      return (200, Self.samplePNG())
    }
    let initial = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(initial.characters) == "hi \u{FFFC}")

    let source = String(decoding: Self.getItemJSON(adult: false), as: UTF8.self)
    for restriction in [#""adultOnly":true"#, #""labels":[{"val":"warn"}]"#] {
      let restricted = source.replacingOccurrences(of: #""adultOnly":false"#, with: restriction)
      StubURLProtocol.handler = { url in
        #expect(url.path.contains("getItem"))
        return (200, Data(restricted.utf8))
      }
      let updated = await renderer.enrich(
        AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
      #expect(String(updated.characters) == text)
    }
  }

  @Test("removed items lose their glyph after verification expires")
  func removedItem() async {
    let renderer = BluemojiRenderer(session: Self.session(), verificationLifetime: .zero)
    let text = "hi :test1:"
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      return (200, Self.samplePNG())
    }
    let first = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(first.characters) != text)
    StubURLProtocol.handler = { _ in (404, Data()) }
    let next = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(next.characters) == text)
  }

  @Test("a new description for the same image updates its accessibility label")
  func refreshedDescriptions() async throws {
    let renderer = BluemojiRenderer(session: Self.session(), verificationLifetime: .zero)
    let source = String(decoding: Self.getItemJSON(adult: false), as: UTF8.self)
    for alt in ["First description", "Updated description", "  "] {
      let changed = source.replacingOccurrences(of: #""alt":"test1""#, with: #""alt":"\#(alt)""#)
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") { return (200, Data(changed.utf8)) }
        return (200, Self.samplePNG())
      }
      let item = try #require(await renderer.verify(did: Self.did, name: ":test1:"))
      #expect(item.alt == alt)
      let glyph = try #require(await renderer.glyph(for: item))
      #expect(glyph.contentDescription == (alt == "  " ? item.name : alt))
    }
  }

  @Test("repeating a missing alias within one post performs only one lookup")
  func repeatedMiss() async {
    let calls = Mutex(0)
    StubURLProtocol.handler = { _ in
      calls.withLock { $0 += 1 }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1: :test1:"
    let first = Self.facet()
    let second = AppBskyRichtextFacet(
      index: .init(byteStart: 11, byteEnd: 18), features: first.features)
    let output = await renderer.enrich(
      AttributedString(text), text: text, facets: [first, second], allowAdult: false)
    #expect(String(output.characters) == text)
    let count = calls.withLock { $0 }
    #expect(count == 1)
  }

  @Test("a 404 keeps the alias text")
  func notFound() async {
    StubURLProtocol.handler = { _ in (404, Data()) }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi :test1:")
  }
  static func getItemJSON(name: String, recordKey: String, adult: Bool) -> Data {
    """
    {"uri":"at://\(did)/blue.moji.collection.item/\(recordKey)","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(did)/blue.moji.collection.item/\(recordKey)","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(did)","name":"\(name)","alt":"\(recordKey)","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(cid)"},"size":21278,"$type":"blob","mimeType":"image/png"}},"adultOnly":\(adult)}}
    """.data(using: .utf8)!
  }

  static func facet(name: String, byteStart: Int, byteEnd: Int) -> AppBskyRichtextFacet {
    AppBskyRichtextFacet(
      index: AppBskyRichtextFacet.ByteSlice(byteStart: byteStart, byteEnd: byteEnd),
      features: [
        .unexpected(
          .data(
            .object([
              "$type": .string("blue.moji.richtext.facet"),
              "did": .string(did), "name": .string(name),
            ])))
      ])
  }

  @Test("enrichCached resolves warm unexpired items synchronously with zero network calls")
  func enrichCachedHit() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    let warmed = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(warmed.characters) == "hi \u{FFFC}")

    StubURLProtocol.handler = { _ in
      Issue.record("enrichCached should never perform network calls")
      return (404, Data())
    }
    let cached = renderer.enrichCached(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(cached.isComplete)
    #expect(String(cached.attributedString.characters) == "hi \u{FFFC}")
  }

  @Test("enrichCached returns partial replacements and marks incomplete when any claim is uncached")
  func enrichCachedPartialHit() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    _ = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)

    StubURLProtocol.handler = { _ in
      Issue.record("enrichCached should never perform network calls")
      return (404, Data())
    }
    let text = "hi :test1: :test2:"
    let first = Self.facet()
    let second = Self.facet(name: ":test2:", byteStart: 11, byteEnd: 18)
    let result = renderer.enrichCached(
      AttributedString(text), text: text, facets: [first, second], allowAdult: false)
    #expect(!result.isComplete)
    #expect(String(result.attributedString.characters) == "hi \u{FFFC} :test2:")
  }

  @Test("enrichCached treats expired verification as a cache miss")
  func enrichCachedExpiredMiss() async {
    let renderer = BluemojiRenderer(session: Self.session(), verificationLifetime: .zero)
    let text = "hi :test1:"
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let warmed = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(warmed.characters) == "hi \u{FFFC}")

    StubURLProtocol.handler = { _ in
      Issue.record("enrichCached should never perform network calls")
      return (404, Data())
    }
    let result = renderer.enrichCached(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(!result.isComplete)
    #expect(String(result.attributedString.characters) == text)
  }

  @Test("enrichCached enforces allowAdult gating even when an adult glyph is cached")
  func enrichCachedAdultGating() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: true)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    let warmed = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: true)
    #expect(String(warmed.characters) == "hi \u{FFFC}")

    StubURLProtocol.handler = { _ in
      Issue.record("enrichCached should never perform network calls")
      return (404, Data())
    }
    let blocked = renderer.enrichCached(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(blocked.isComplete)
    #expect(String(blocked.attributedString.characters) == text)

    let allowed = renderer.enrichCached(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: true)
    #expect(allowed.isComplete)
    #expect(String(allowed.attributedString.characters) == "hi \u{FFFC}")
  }

  @Test("enrichCached preserves UTF-8 parity and alias-slice guards")
  func enrichCachedGuards() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    _ = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)

    StubURLProtocol.handler = { _ in
      Issue.record("enrichCached should never perform network calls")
      return (404, Data())
    }
    let diverged = renderer.enrichCached(
      AttributedString("different!"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(diverged.isComplete)
    #expect(String(diverged.attributedString.characters) == "different!")

    let mismatched = renderer.enrichCached(
      AttributedString("hi :other:"), text: "hi :other:", facets: [Self.facet()], allowAdult: false)
    #expect(mismatched.isComplete)
    #expect(String(mismatched.attributedString.characters) == "hi :other:")
  }

  @Test("prefetch warms verified items and glyphs for synchronous enrichCached")
  func prefetchWarmsCache() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let name = query.first(where: { $0.name == "name" })?.value ?? ":test1:"
        let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return (200, Self.getItemJSON(name: name, recordKey: key, adult: false))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let post1 = (text: "hi :test1:", facets: [Self.facet()])
    let post2 = (
      text: "yo :test2:", facets: [Self.facet(name: ":test2:", byteStart: 3, byteEnd: 10)]
    )
    await renderer.prefetch(posts: [post1, post2], allowAdult: false)

    StubURLProtocol.handler = { _ in
      Issue.record("enrichCached should resolve prefetched posts without network calls")
      return (404, Data())
    }
    let cached1 = renderer.enrichCached(
      AttributedString(post1.text), text: post1.text, facets: post1.facets, allowAdult: false)
    #expect(cached1.isComplete)
    #expect(String(cached1.attributedString.characters) == "hi \u{FFFC}")

    let cached2 = renderer.enrichCached(
      AttributedString(post2.text), text: post2.text, facets: post2.facets, allowAdult: false)
    #expect(cached2.isComplete)
    #expect(String(cached2.attributedString.characters) == "yo \u{FFFC}")
  }

  @Test("concurrent enrichCached reads and prefetch/enrich writes are safe")
  func concurrentReadWriteSafety() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    let facets = [Self.facet()]

    await withTaskGroup(of: Void.self) { group in
      for _ in 0..<8 {
        group.addTask {
          for _ in 0..<25 {
            let result = renderer.enrichCached(
              AttributedString(text), text: text, facets: facets, allowAdult: false)
            let rendered = String(result.attributedString.characters)
            if result.isComplete {
              #expect(rendered == "hi \u{FFFC}")
            } else {
              #expect(rendered == text)
            }
          }
        }
      }
      for _ in 0..<4 {
        group.addTask {
          await renderer.prefetch(text: text, facets: facets, allowAdult: false)
          let enriched = await renderer.enrich(
            AttributedString(text), text: text, facets: facets, allowAdult: false)
          #expect(String(enriched.characters) == "hi \u{FFFC}")
        }
      }
    }

    let final = renderer.enrichCached(
      AttributedString(text), text: text, facets: facets, allowAdult: false)
    #expect(final.isComplete)
    #expect(String(final.attributedString.characters) == "hi \u{FFFC}")
  }

  @Test("oversized verify response fails gracefully and keeps the alias text")
  func oversizedVerifyResponse() async {
    let oversized = Data(
      repeating: UInt8(ascii: " "), count: BluemojiRenderer.maximumVerificationBytes + 1)
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, oversized) }
      Issue.record("Unexpected raster fetch after oversized verify")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let verified = await renderer.verify(did: Self.did, name: ":test1:")
    #expect(verified == nil)
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi :test1:")
  }

  @Test("non-HTTPS host never performs network requests and keeps alias text")
  func nonHTTPSHost() async {
    StubURLProtocol.handler = { _ in
      Issue.record("Non-HTTPS host reached the network")
      return (200, Self.getItemJSON(adult: false))
    }
    let renderer = BluemojiRenderer(
      configuration: BluemojiConfiguration(host: URL(string: "http://moji.blue")!),
      session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi :test1:")
  }

  @Test("caps the number of Bluemoji facets processed per post")
  func capsFacetsPerPost() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let total = BluemojiRenderer.maximumClaimsPerPost + 5
    let token = ":test1:"
    let text = Array(repeating: token, count: total).joined(separator: " ")
    var facets: [AppBskyRichtextFacet] = []
    var byteOffset = 0
    for _ in 0..<total {
      let end = byteOffset + token.utf8.count
      facets.append(
        AppBskyRichtextFacet(
          index: .init(byteStart: byteOffset, byteEnd: end),
          features: Self.facet().features))
      byteOffset = end + 1
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let output = await renderer.enrich(
      AttributedString(text), text: text, facets: facets, allowAdult: false)
    let rendered = String(output.characters)
    let replacedCount = rendered.filter { $0 == "\u{FFFC}" }.count
    let remainingAliases = rendered.components(separatedBy: token).count - 1
    #expect(replacedCount == BluemojiRenderer.maximumClaimsPerPost)
    #expect(remainingAliases == 5)
  }

  @Test("cancelling enrich returns base text unchanged without starting network work")
  func cancelledEnrichStopsPromptly() async {
    let calls = Mutex(0)
    StubURLProtocol.handler = { _ in
      calls.withLock { $0 += 1 }
      return (200, Self.getItemJSON(adult: false))
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    let task = Task {
      try? await Task.sleep(for: .milliseconds(50))
      return await renderer.enrich(
        AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    }
    task.cancel()
    let result = await task.value
    #expect(String(result.characters) == text)
    #expect(calls.withLock { $0 } == 0)
  }

  @Test("glyph cancels in-flight download only when all callers cancel")
  func glyphCancellationCoalescing() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [HoldImageURLProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let renderer = BluemojiRenderer(session: session)
    let item1 = VerifiedItem(
      did: Self.did, name: ":cancel1:", alt: "cancel1", adultOnly: false,
      png128CID: Self.cid, webp128CID: nil, animated128CID: nil)

    // Cancelling the sole caller cancels the underlying URLProtocol load.
    HoldImageURLProtocol.started.withLock { $0 = 0 }
    HoldImageURLProtocol.stopped.withLock { $0 = 0 }
    let solo = Task { await renderer.glyph(for: item1) }
    while HoldImageURLProtocol.started.withLock({ $0 }) == 0 {
      try await Task.sleep(for: .milliseconds(5))
    }
    solo.cancel()
    #expect(await solo.value == nil)
    while HoldImageURLProtocol.stopped.withLock({ $0 }) == 0 {
      try await Task.sleep(for: .milliseconds(5))
    }
    #expect(HoldImageURLProtocol.stopped.withLock { $0 } == 1)

    // Cancelling one of two callers lets the remaining caller receive the glyph.
    HoldImageURLProtocol.started.withLock { $0 = 0 }
    HoldImageURLProtocol.stopped.withLock { $0 = 0 }
    let item2 = VerifiedItem(
      did: Self.did, name: ":shared2:", alt: "shared2", adultOnly: false,
      png128CID: Self.cid, webp128CID: nil, animated128CID: nil)
    let first = Task { await renderer.glyph(for: item2) }
    while HoldImageURLProtocol.started.withLock({ $0 }) == 0 {
      try await Task.sleep(for: .milliseconds(5))
    }
    let second = Task { await renderer.glyph(for: item2) }
    try await Task.sleep(for: .milliseconds(20))
    first.cancel()
    #expect(await first.value == nil)
    #expect(HoldImageURLProtocol.stopped.withLock { $0 } == 0)
    HoldImageURLProtocol.active?.deliver(Self.samplePNG())
    #expect(await second.value != nil)
    #expect(HoldImageURLProtocol.started.withLock { $0 } == 1)
  }

  @Test("mismatched CID digest falls back to alias text")
  func tamperedBlobFallsBackToAlias() async {
    let tampered = Self.sampleImage(type: .png, red: 0.9, green: 0.1, blue: 0.1)
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, tampered) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi :test1:")
  }

  @Test("disallowed or missing Content-Type falls back to alias text")
  func disallowedContentTypeFallsBackToAlias() async {
    defer { StubURLProtocol.headersHandler = nil }
    let disallowedHeaders: [[String: String]] = [
      ["Content-Type": "text/html; charset=utf-8"],
      ["Content-Type": "image/svg+xml"],
      ["Content-Type": "image/jpeg"],
      [:],
    ]
    for headers in disallowedHeaders {
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
        if url.path.contains("/img/") { return (200, Self.samplePNG()) }
        return (404, Data())
      }
      StubURLProtocol.headersHandler = { url in
        url.path.contains("/img/") ? headers : ["Content-Type": "application/json"]
      }
      let renderer = BluemojiRenderer(session: Self.session())
      let out = await renderer.enrich(
        AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
        allowAdult: false)
      #expect(String(out.characters) == "hi :test1:")
    }
  }

  @Test("Content-Type allowlist ignores case and MIME parameters")
  func contentTypeParametersAndCaseAccepted() async {
    defer { StubURLProtocol.headersHandler = nil }
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    StubURLProtocol.headersHandler = { url in
      url.path.contains("/img/")
        ? ["Content-Type": "IMAGE/PNG; charset=binary"]
        : ["Content-Type": "application/json"]
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi \u{FFFC}")
  }

  @Test("disallowed ImageIO formats fall back to alias text even with matching CID")
  func disallowedImageFormatFallsBackToAlias() async {
    for type in [UTType.jpeg, UTType.tiff] {
      let bytes = Self.sampleImage(type: type)
      let cid = Self.rawSHA256CID(for: bytes)
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false, cid: cid)) }
        if url.path.contains("/img/") { return (200, bytes) }
        return (404, Data())
      }
      let renderer = BluemojiRenderer(session: Self.session())
      let out = await renderer.enrich(
        AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
        allowAdult: false)
      #expect(String(out.characters) == "hi :test1:")
    }
  }

  @Test("path traversal DID or CID segments fail glyph fetch without network calls")
  func pathTraversalSegmentsFailWithoutNetwork() async {
    StubURLProtocol.handler = { _ in
      Issue.record("Unsafe path segment reached the network")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let badSegments = ["", ".", "..", "a/b", "a\\b", "a%2Fb", "a%2fb", "%2e%2e", "a b"]
    for bad in badSegments {
      let badDID = VerifiedItem(
        did: bad, name: ":test1:", alt: nil, adultOnly: false,
        png128CID: Self.cid, webp128CID: nil, animated128CID: nil)
      #expect(await renderer.glyph(for: badDID) == nil)

      let badCID = VerifiedItem(
        did: Self.did, name: ":test1:", alt: nil, adultOnly: false,
        png128CID: bad, webp128CID: nil, animated128CID: nil)
      #expect(await renderer.glyph(for: badCID) == nil)
    }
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
    let text = "hi " + names.joined(separator: " ")
    var facets: [AppBskyRichtextFacet] = []
    var byteOffset = "hi ".utf8.count
    for name in names {
      let end = byteOffset + name.utf8.count
      facets.append(Self.facet(name: name, byteStart: byteOffset, byteEnd: end))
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
      post1Facets.append(Self.facet(name: name, byteStart: byteOffset, byteEnd: end))
      byteOffset = end + 1
    }

    let post2Text = "hi :b1:"
    let post2Facet = Self.facet(name: ":b1:", byteStart: 3, byteEnd: 3 + ":b1:".utf8.count)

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
