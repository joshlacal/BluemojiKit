import CoreGraphics
import Foundation
import ImageIO
import Petrel
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import BluemojiKit

// MARK: - URLProtocol stub

final class StubURLProtocol: URLProtocol {
  nonisolated(unsafe) static var handler: (@Sendable (URL) -> (Int, Data))?
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url, let (status, data) = Self.handler?(url) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return
    }
    let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!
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
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
}

@Suite("Enrich", .serialized)
struct EnrichTests {
  static let did = "did:plc:w5pfavrjij2ax3ur34tvbkg2"
  static let cid = "bafkreid2gz6qqan76e5ixrw2tgrwof5aqhulxj2gqptryn7j7s4og5vepm"

  static func getItemJSON(adult: Bool) -> Data {
    """
    {"uri":"at://\(did)/blue.moji.collection.item/test1","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(did)/blue.moji.collection.item/test1","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(did)","name":":test1:","alt":"test1","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(cid)"},"size":21278,"$type":"blob","mimeType":"image/png"}},"adultOnly":\(adult)}}
    """.data(using: .utf8)!
  }

  static func samplePNG() -> Data {
    let ctx = CGContext(data: nil, width: 128, height: 128, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 0.1, green: 0.4, blue: 0.95, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: 8, y: 8, width: 112, height: 112))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
  }

  static func session() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [StubURLProtocol.self]
    return URLSession(configuration: config)
  }

  /// Facet claim over ":test1:" in "hi :test1:" (bytes 3..10).
  static func facet() -> AppBskyRichtextFacet {
    AppBskyRichtextFacet(
      index: AppBskyRichtextFacet.ByteSlice(byteStart: 3, byteEnd: 10),
      features: [.unexpected(.data(.object([
        "$type": .string("blue.moji.richtext.facet"),
        "did": .string(did), "name": .string(":test1:"),
      ])))])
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
      let output = await renderer.enrich(AttributedString(text), text: text, facets: facets, allowAdult: false)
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
    let initial = await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(initial.characters) == text)

    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      return (200, Self.samplePNG())
    }
    let updated = await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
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
    let initial = await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(initial.characters) == "hi \u{FFFC}")

    let source = String(decoding: Self.getItemJSON(adult: false), as: UTF8.self)
    for restriction in [#""adultOnly":true"#, #""labels":[{"val":"warn"}]"#] {
      let restricted = source.replacingOccurrences(of: #""adultOnly":false"#, with: restriction)
      StubURLProtocol.handler = { url in
        #expect(url.path.contains("getItem"))
        return (200, Data(restricted.utf8))
      }
      let updated = await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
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
    let first = await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(first.characters) != text)
    StubURLProtocol.handler = { _ in (404, Data()) }
    let next = await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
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
    let second = AppBskyRichtextFacet(index: .init(byteStart: 11, byteEnd: 18), features: first.features)
    let output = await renderer.enrich(AttributedString(text), text: text, facets: [first, second], allowAdult: false)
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

  @Test("oversized verify response fails gracefully and keeps the alias text")
  func oversizedVerifyResponse() async {
    let oversized = Data(repeating: UInt8(ascii: " "), count: BluemojiRenderer.maximumVerificationBytes + 1)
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
      facets.append(AppBskyRichtextFacet(
        index: .init(byteStart: byteOffset, byteEnd: end),
        features: Self.facet().features))
      byteOffset = end + 1
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let output = await renderer.enrich(AttributedString(text), text: text, facets: facets, allowAdult: false)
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
      return await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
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
}
