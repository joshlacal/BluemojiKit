import Foundation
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

// MARK: - HoldImageURLProtocol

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

@Suite("Enrich", .serialized)
struct EnrichTests {
  static let did = "did:plc:w5pfavrjij2ax3ur34tvbkg2"
  static let cid = TestFixtures.samplePNGCID
  static let sampleWebPData = Data(
    base64Encoded: "UklGRiQAAABXRUJQVlA4TBcAAAAvf8AfAAdQs2pUvv9hABLC//9KRP9T/wA=")!
  static let webpCID = TestFixtures.rawSHA256CID(for: sampleWebPData)

  static func getItemJSON(
    adult: Bool,
    cid: String = EnrichTests.cid,
    labelsJSON: String? = nil,
    fallbackText: String? = nil
  ) -> Data {
    var extras = ""
    if let labelsJSON {
      extras += ",\"labels\":\(labelsJSON)"
    }
    if let fallbackText,
      let encoded = try? JSONEncoder().encode(fallbackText),
      let literal = String(data: encoded, encoding: .utf8)
    {
      extras += ",\"fallbackText\":\(literal)"
    }
    return """
      {"uri":"at://\(did)/blue.moji.collection.item/test1","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(did)/blue.moji.collection.item/test1","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(did)","name":":test1:","alt":"test1","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(cid)"},"size":21278,"$type":"blob","mimeType":"image/png"}},"adultOnly":\(adult)\(extras)}}
      """.data(using: .utf8)!
  }

  static func labelJSON(
    _ val: String,
    neg: Bool = false,
    src: String = EnrichTests.did,
    uri: String? = nil,
    cts: String = "2026-07-08T19:13:10.369Z"
  ) -> String {
    let targetURI = uri ?? "at://\(did)/blue.moji.collection.item/test1"
    let negField = neg ? ",\"neg\":true" : ""
    return """
      {"src":"\(src)","uri":"\(targetURI)","val":"\(val)","cts":"\(cts)"\(negField)}
      """
  }

  static func samplePNG() -> Data { TestFixtures.samplePNG() }

  static func session() -> URLSession {
    TestFixtures.makeSession(protocolClasses: [StubURLProtocol.self])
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

  @Test("adultOnly without allowAdult replaces alias with default fallback text")
  func adultGated() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: true)) }
      Issue.record("Gated item should not fetch image asset")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi ◌")
  }

  @Test("a newly indexed upload renders after negative cache expires following a 404")
  func indexingDelay() async throws {
    let calls = Mutex(0)
    let renderer = BluemojiRenderer(
      session: Self.session(), verificationLifetime: .seconds(30),
      failureLifetime: .milliseconds(60))
    let text = "hi :test1:"
    StubURLProtocol.handler = { _ in
      calls.withLock { $0 += 1 }
      return (404, Data())
    }
    let initial = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(initial.characters) == text)
    #expect(calls.withLock { $0 } == 1)

    StubURLProtocol.handler = { url in
      calls.withLock { $0 += 1 }
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      return (200, Self.samplePNG())
    }
    let suppressed = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(suppressed.characters) == text)
    #expect(calls.withLock { $0 } == 1)

    let cached = renderer.enrichCached(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(cached.isComplete)
    #expect(String(cached.attributedString.characters) == text)

    try await Task.sleep(for: .milliseconds(90))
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
    let typedLabel = "[\(Self.labelJSON("warn"))]"
    let cases: [(Data, String)] = [
      (Self.getItemJSON(adult: true), "hi ◌"),
      (Self.getItemJSON(adult: false, labelsJSON: typedLabel), "hi ◌"),
      (
        Data(
          source.replacingOccurrences(
            of: #""adultOnly":false"#, with: #""labels":[{"val":"warn"}]"#
          ).utf8),
        text
      ),
    ]
    for (payload, expected) in cases {
      StubURLProtocol.handler = { url in
        #expect(url.path.contains("getItem"))
        return (200, payload)
      }
      let updated = await renderer.enrich(
        AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
      #expect(String(updated.characters) == expected)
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

  @Test("passes logical did/cid identifier directly to AdaptiveGlyphKit without manual hashing")
  func passesLogicalIdentifierToForge() async throws {
    let observedIdentifiers = Mutex<[String]>([])
    let renderer = BluemojiRenderer(
      session: Self.session(),
      verificationLifetime: .zero,
      makeGlyph: { data, id, description, maxDimension in
        observedIdentifiers.withLock { $0.append(id) }
        return BluemojiRenderer.defaultMakeGlyph(
          imageData: data,
          contentIdentifier: id,
          accessibilityDescription: description,
          maximumDimension: maxDimension)
      })
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      return (200, Self.samplePNG())
    }
    let item = try #require(await renderer.verify(did: Self.did, name: ":test1:"))
    let glyph = try #require(await renderer.glyph(for: item))
    #expect(observedIdentifiers.withLock { $0 } == ["\(Self.did)/\(Self.cid)"])
    #expect(glyph.contentDescription == "test1")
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

  @Test("a 404 keeps the alias text and reports notFound")
  func notFound() async {
    StubURLProtocol.handler = { _ in (404, Data()) }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi :test1:")
    #expect(result.outcomes.count == 1)
    #expect(result.outcomes.first?.status == .notFound)
  }

  @Test("a 500 keeps the alias text and reports transientFailure")
  func transientFailure() async {
    StubURLProtocol.handler = { _ in (500, Data()) }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi :test1:")
    #expect(result.outcomes.count == 1)
    #expect(result.outcomes.first?.status == .transientFailure)
  }

  @Test("permanent /img/ failures are negatively cached across renders")
  func permanentImageFailuresAreCached() async {
    let corrupt = Data("not a valid image".utf8)
    let corruptCID = TestFixtures.rawSHA256CID(for: corrupt)
    let cases: [(status: Int, body: Data, cid: String)] = [
      (404, Data(), Self.cid),
      (410, Data(), Self.cid),
      (200, corrupt, corruptCID),
    ]
    for testCase in cases {
      let imgCalls = Mutex(0)
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") {
          return (200, Self.getItemJSON(adult: false, cid: testCase.cid))
        }
        if url.path.contains("/img/") {
          imgCalls.withLock { $0 += 1 }
          return (testCase.status, testCase.body)
        }
        return (404, Data())
      }
      let renderer = BluemojiRenderer(session: Self.session())
      let text = "hi :test1:"
      let first = await renderer.enrich(
        AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
      #expect(String(first.characters) == text)
      #expect(imgCalls.withLock { $0 } == 1)

      let second = await renderer.enrich(
        AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
      #expect(String(second.characters) == text)
      #expect(imgCalls.withLock { $0 } == 1)

      let cached = renderer.enrichCached(
        AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
      #expect(cached.isComplete)
      #expect(String(cached.attributedString.characters) == text)
    }
  }

  @Test("transient 500 on /img/ is not cached and retries on the next render")
  func transientImageFailureRetries() async {
    let imgCalls = Mutex(0)
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains("/img/") {
        let attempt = imgCalls.withLock { count -> Int in
          count += 1
          return count
        }
        return attempt == 1 ? (500, Data()) : (200, Self.samplePNG())
      }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    let first = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(first.characters) == text)
    #expect(imgCalls.withLock { $0 } == 1)

    let cached = renderer.enrichCached(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(!cached.isComplete)

    let second = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(second.characters) == "hi \u{FFFC}")
    #expect(imgCalls.withLock { $0 } == 2)
  }

  @Test("transient 500 on getItem is not cached and retries on the next render")
  func transientVerifyFailureRetries() async {
    let verifyCalls = Mutex(0)
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        let attempt = verifyCalls.withLock { count -> Int in
          count += 1
          return count
        }
        return attempt == 1 ? (500, Data()) : (200, Self.getItemJSON(adult: false))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1:"
    let first = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(first.characters) == text)
    #expect(verifyCalls.withLock { $0 } == 1)

    let second = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(second.characters) == "hi \u{FFFC}")
    #expect(verifyCalls.withLock { $0 } == 2)
  }

  @Test("structured enrich reports rendered outcome for allowed items")
  func structuredAllowed() async throws {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        return (200, Self.getItemJSON(adult: false, fallbackText: "!"))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi \u{FFFC}")
    let outcome = try #require(result.outcomes.first)
    if case .rendered(let item) = outcome.status {
      #expect(item.name == ":test1:")
      #expect(item.fallbackText == "!")
      #expect(item.labels.isEmpty)
    } else {
      Issue.record("Expected rendered outcome, got \(outcome.status)")
    }
  }

  @Test("label gating substitutes custom fallbackText and returns gating metadata")
  func labelGatingAndCustomFallback() async throws {
    let labelsJSON = "[\(Self.labelJSON("nudity")),\(Self.labelJSON("spoiler"))]"
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        return (200, Self.getItemJSON(adult: false, labelsJSON: labelsJSON, fallbackText: "!"))
      }
      Issue.record("Gated item should not fetch image asset")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: true, allowedLabels: ["spoiler"]))
    #expect(String(result.attributedString.characters) == "hi !")
    let outcome = try #require(result.outcomes.first)
    if case .gated(let item, let reason, let fallbackText) = outcome.status {
      #expect(item.labels.map(\.val) == ["nudity", "spoiler"])
      #expect(item.fallbackText == "!")
      #expect(reason == BluemojiGatingReason(adultOnly: false, matchedLabels: ["nudity"]))
      #expect(fallbackText == "!")
    } else {
      Issue.record("Expected gated outcome, got \(outcome.status)")
    }
  }

  @Test("custom placeholder closure replaces gated facets")
  func customPlaceholderForGatedItem() async {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        return (200, Self.getItemJSON(adult: true, labelsJSON: "[\(Self.labelJSON("sexual"))]"))
      }
      Issue.record("Gated item should not fetch image asset")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false)
    ) { item, reason in
      let labels = reason.matchedLabels.joined(separator: ",")
      return AttributedString("[\(item.effectiveFallbackText):\(labels)]")
    }
    #expect(String(result.attributedString.characters) == "hi [◌:sexual]")
  }

  @Test("negated labels do not gate an otherwise allowed item")
  func negatedLabelsAreIgnored() async {
    let labelsJSON = "[\(Self.labelJSON("spoiler")),\(Self.labelJSON("spoiler", neg: true))]"
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        return (200, Self.getItemJSON(adult: false, labelsJSON: labelsJSON))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi \u{FFFC}")
    if case .rendered = result.outcomes.first?.status {
    } else {
      Issue.record("Expected rendered outcome when label is negated")
    }
  }

  @Test("negation from another labeler does not cancel an active label")
  func twoLabelersNegationScopedBySource() async throws {
    let otherLabeler = "did:plc:z72i7hdynmk6r22z27h6tvur"
    let cases = [
      // Labeler A applies, labeler B negates -> A's label remains active.
      "[\(Self.labelJSON("spoiler", src: Self.did, cts: "2026-07-08T19:13:10.000Z")),\(Self.labelJSON("spoiler", neg: true, src: otherLabeler, cts: "2026-07-08T19:13:11.000Z"))]",
      // Both A and B apply, only A negates -> B's label remains active.
      "[\(Self.labelJSON("spoiler", src: Self.did, cts: "2026-07-08T19:13:10.000Z")),\(Self.labelJSON("spoiler", src: otherLabeler, cts: "2026-07-08T19:13:11.000Z")),\(Self.labelJSON("spoiler", neg: true, src: Self.did, cts: "2026-07-08T19:13:12.000Z"))]",
    ]
    for labelsJSON in cases {
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") {
          return (200, Self.getItemJSON(adult: false, labelsJSON: labelsJSON))
        }
        Issue.record("Gated item should not fetch image asset")
        return (404, Data())
      }
      let renderer = BluemojiRenderer(session: Self.session())
      let result = await renderer.enrich(
        AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
        policy: .default(allowAdult: false))
      #expect(String(result.attributedString.characters) == "hi ◌")
      let outcome = try #require(result.outcomes.first)
      if case .gated(_, let reason, _) = outcome.status {
        #expect(reason == BluemojiGatingReason(adultOnly: false, matchedLabels: ["spoiler"]))
      } else {
        Issue.record("Expected gated outcome, got \(outcome.status)")
      }
    }
  }

  @Test("negation for a different subject does not cancel an active label")
  func negationScopedBySubject() async throws {
    let otherURI = "at://\(Self.did)/blue.moji.collection.item/other"
    let labelsJSON =
      "[\(Self.labelJSON("spoiler", cts: "2026-07-08T19:13:10.000Z")),\(Self.labelJSON("spoiler", neg: true, uri: otherURI, cts: "2026-07-08T19:13:11.000Z"))]"
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        return (200, Self.getItemJSON(adult: false, labelsJSON: labelsJSON))
      }
      Issue.record("Gated item should not fetch image asset")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi ◌")
    let outcome = try #require(result.outcomes.first)
    if case .gated(_, let reason, _) = outcome.status {
      #expect(reason == BluemojiGatingReason(adultOnly: false, matchedLabels: ["spoiler"]))
    } else {
      Issue.record("Expected gated outcome, got \(outcome.status)")
    }
  }

  @Test("later reapplication restores a negated label and respects label ordering")
  func laterReapplicationAndOrdering() async throws {
    let reappliedCases = [
      // Chronological apply -> negate -> reapply.
      "[\(Self.labelJSON("spoiler", cts: "2026-07-08T19:13:10.000Z")),\(Self.labelJSON("spoiler", neg: true, cts: "2026-07-08T19:13:11.000Z")),\(Self.labelJSON("spoiler", cts: "2026-07-08T19:13:12.000Z"))]",
      // Out-of-order array where reapply has a newer timestamp than negation.
      "[\(Self.labelJSON("spoiler", cts: "2026-07-08T19:13:12.000Z")),\(Self.labelJSON("spoiler", neg: true, cts: "2026-07-08T19:13:11.000Z"))]",
      // Equal-timestamp array order: apply -> negate -> reapply.
      "[\(Self.labelJSON("spoiler")),\(Self.labelJSON("spoiler", neg: true)),\(Self.labelJSON("spoiler"))]",
    ]
    for labelsJSON in reappliedCases {
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") {
          return (200, Self.getItemJSON(adult: false, labelsJSON: labelsJSON))
        }
        Issue.record("Gated item should not fetch image asset")
        return (404, Data())
      }
      let renderer = BluemojiRenderer(session: Self.session())
      let result = await renderer.enrich(
        AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
        policy: .default(allowAdult: false))
      #expect(String(result.attributedString.characters) == "hi ◌")
      let outcome = try #require(result.outcomes.first)
      if case .gated(_, let reason, _) = outcome.status {
        #expect(reason == BluemojiGatingReason(adultOnly: false, matchedLabels: ["spoiler"]))
      } else {
        Issue.record("Expected gated outcome, got \(outcome.status)")
      }
    }

    // Out-of-order array where negation is newer than an older apply -> remains negated.
    let staleApplyJSON =
      "[\(Self.labelJSON("spoiler", neg: true, cts: "2026-07-08T19:13:12.000Z")),\(Self.labelJSON("spoiler", cts: "2026-07-08T19:13:10.000Z"))]"
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        return (200, Self.getItemJSON(adult: false, labelsJSON: staleApplyJSON))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi \u{FFFC}")
    if case .rendered = result.outcomes.first?.status {
    } else {
      Issue.record("Expected rendered outcome when older apply follows newer negation")
    }
  }

  @Test("fallbackText is validated against the one-grapheme contract before display")
  func fallbackTextOneGraphemeContract() async throws {
    let validCases = ["!", "🔥", "👨‍👩‍👧‍👦", "e\u{0301}"]
    for fallback in validCases {
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") {
          return (200, Self.getItemJSON(adult: true, fallbackText: fallback))
        }
        Issue.record("Gated item should not fetch image asset")
        return (404, Data())
      }
      let renderer = BluemojiRenderer(session: Self.session())
      let result = await renderer.enrich(
        AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
        policy: .default(allowAdult: false))
      #expect(String(result.attributedString.characters) == "hi \(fallback)")
      let outcome = try #require(result.outcomes.first)
      if case .gated(_, _, let displayedFallback) = outcome.status {
        #expect(displayedFallback == fallback)
      } else {
        Issue.record("Expected gated outcome, got \(outcome.status)")
      }
    }

    let invalidCases = [
      "",
      "ab",
      "NSFW",
      "😀😀",
      " ",
      "\n",
      "\u{0000}",
      "\u{200B}",
      "\u{202E}",
      "a" + String(repeating: "\u{0301}", count: 40),
    ]
    for invalid in invalidCases {
      StubURLProtocol.handler = { url in
        if url.path.contains("getItem") {
          return (200, Self.getItemJSON(adult: true, fallbackText: invalid))
        }
        Issue.record("Gated item should not fetch image asset")
        return (404, Data())
      }
      let renderer = BluemojiRenderer(session: Self.session())
      let result = await renderer.enrich(
        AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
        policy: .default(allowAdult: false))
      #expect(String(result.attributedString.characters) == "hi ◌")
      let outcome = try #require(result.outcomes.first)
      if case .gated(_, _, let displayedFallback) = outcome.status {
        #expect(displayedFallback == VerifiedItem.defaultFallbackText)
      } else {
        Issue.record("Expected gated outcome, got \(outcome.status)")
      }
    }
  }

  @Test("self-attested facet adultOnly does not bypass getItem verification")
  func selfAttestedFacetStillVerifiesAgainstAppView() async {
    let selfAttestedFacet = AppBskyRichtextFacet(
      index: AppBskyRichtextFacet.ByteSlice(byteStart: 3, byteEnd: 10),
      features: [
        .unexpected(
          .data(
            .object([
              "$type": .string("blue.moji.richtext.facet"),
              "did": .string(Self.did),
              "name": .string(":test1:"),
              "adultOnly": .bool(true),
            ])))
      ])
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        return (200, Self.getItemJSON(adult: true, fallbackText: "?"))
      }
      Issue.record("Gated item should not fetch image asset")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [selfAttestedFacet],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi ?")
    if case .gated(_, let reason, let fallbackText) = result.outcomes.first?.status {
      #expect(reason.adultOnly == true)
      #expect(fallbackText == "?")
    } else {
      Issue.record("Expected gated outcome from verified getItem")
    }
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
    #expect(BluemojiCatalog.maximumVerificationBytes == 65_536)
    let validJSON = Self.getItemJSON(adult: false)
    let padding = Data(
      repeating: UInt8(ascii: " "),
      count: BluemojiCatalog.maximumVerificationBytes - validJSON.count + 1)
    let oversized = validJSON + padding
    #expect(oversized.count == 65_537)
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, oversized) }
      Issue.record("Unexpected raster fetch after oversized verify")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi :test1:")
    let cached = renderer.enrichCached(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(cached.isComplete)
    #expect(String(cached.attributedString.characters) == "hi :test1:")
    let verified = await renderer.verify(did: Self.did, name: ":test1:")
    #expect(verified == nil)
  }

  @Test("omitted item-view DID fails verification and keeps the alias text")
  func omittedItemViewDIDFallsBackToAlias() async throws {
    let source = String(decoding: Self.getItemJSON(adult: false), as: UTF8.self)
    let withoutDID = source.replacingOccurrences(of: #""did":"\#(Self.did)","#, with: "")
    #expect(withoutDID != source)
    let payload = Data(withoutDID.utf8)

    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, payload) }
      Issue.record("Unexpected raster fetch after omitted item-view DID")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi :test1:")
    let cached = renderer.enrichCached(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(cached.isComplete)
    #expect(String(cached.attributedString.characters) == "hi :test1:")
    #expect(await renderer.verify(did: Self.did, name: ":test1:") == nil)

    // Even when a catalog lookup warms the shared record cache with a URI-derived DID,
    // verified and cached verified lookups still require a concrete item-view DID.
    let catalog = BluemojiCatalog(session: Self.session())
    let item = try await catalog.item(did: Self.did, name: ":test1:")
    #expect(item.did == Self.did)
    if case .failure(let error) = catalog.cachedVerifiedItemResult(did: Self.did, name: ":test1:") {
      #expect(error as? BluemojiError == .unavailable)
    } else {
      Issue.record("Expected cached failure for omitted item-view DID")
    }
    #expect(await catalog.verify(did: Self.did, name: ":test1:") == nil)
  }

  @Test("renderer verification sends reloadIgnoringLocalCacheData")
  func verifyIgnoresLocalHTTPCache() async {
    defer { StubURLProtocol.requestHandler = nil }
    let observedPolicies = Mutex<[URLRequest.CachePolicy]>([])
    StubURLProtocol.requestHandler = { request in
      observedPolicies.withLock { $0.append(request.cachePolicy) }
      if request.url?.path.contains("getItem") == true {
        return (200, Self.getItemJSON(adult: false), ["Content-Type": "application/json"])
      }
      return (404, Data(), nil)
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let verified = await renderer.verify(did: Self.did, name: ":test1:")
    #expect(verified?.name == ":test1:")
    #expect(observedPolicies.withLock { $0 } == [.reloadIgnoringLocalCacheData])
  }

  @Test("renderer verification enforces strong-reference URI and CID equality")
  func verifyStrongReferenceValidation() async throws {
    let networkCalls = Mutex(0)
    StubURLProtocol.handler = { url in
      networkCalls.withLock { $0 += 1 }
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let matchingRef = try ComAtprotoRepoStrongRef(
      uri: ATProtocolURI(uriString: "at://\(Self.did)/blue.moji.collection.item/test1"),
      cid: CIDString(cidString: "bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa"))
    let verified = await renderer.verify(did: Self.did, name: ":test1:", record: matchingRef)
    #expect(verified?.name == ":test1:")
    #expect(networkCalls.withLock { $0 } == 1)

    let wrongCIDRef = try ComAtprotoRepoStrongRef(
      uri: matchingRef.uri,
      cid: CIDString(cidString: Self.cid))
    #expect(await renderer.verify(did: Self.did, name: ":test1:", record: wrongCIDRef) == nil)
    #expect(networkCalls.withLock { $0 } == 1)

    let wrongCollectionRef = try ComAtprotoRepoStrongRef(
      uri: ATProtocolURI(uriString: "at://\(Self.did)/app.bsky.feed.post/test1"),
      cid: matchingRef.cid)
    #expect(
      await renderer.verify(did: Self.did, name: ":test1:", record: wrongCollectionRef) == nil)

    let wrongDIDRef = try ComAtprotoRepoStrongRef(
      uri: ATProtocolURI(
        uriString: "at://did:plc:4prkargawaafljpw576fztej/blue.moji.collection.item/test1"),
      cid: matchingRef.cid)
    #expect(await renderer.verify(did: Self.did, name: ":test1:", record: wrongDIDRef) == nil)
    #expect(networkCalls.withLock { $0 } == 1)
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
    let tampered = TestFixtures.sampleImage(type: .png, red: 0.9, green: 0.1, blue: 0.1)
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
      let bytes = TestFixtures.sampleImage(type: type)
      let cid = TestFixtures.rawSHA256CID(for: bytes)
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

  @Test("VerifiedItem.inlineCID prefers WebP over PNG and preserves fallbacks")
  func inlineCIDFormatPreference() {
    let allFormats = VerifiedItem(
      did: Self.did, name: ":test1:", alt: "test1", adultOnly: false,
      png128CID: Self.cid, webp128CID: Self.webpCID, animated128CID: "bafkreianimated")
    #expect(allFormats.inlineCID == Self.webpCID)

    let webpAndPNG = VerifiedItem(
      did: Self.did, name: ":test1:", alt: "test1", adultOnly: false,
      png128CID: Self.cid, webp128CID: Self.webpCID, animated128CID: nil)
    #expect(webpAndPNG.inlineCID == Self.webpCID)

    let pngFallback = VerifiedItem(
      did: Self.did, name: ":test1:", alt: "test1", adultOnly: false,
      png128CID: Self.cid, webp128CID: nil, animated128CID: "bafkreianimated")
    #expect(pngFallback.inlineCID == Self.cid)

    let animatedFallback = VerifiedItem(
      did: Self.did, name: ":test1:", alt: "test1", adultOnly: false,
      png128CID: nil, webp128CID: nil, animated128CID: "bafkreianimated")
    #expect(animatedFallback.inlineCID == "bafkreianimated")

    let none = VerifiedItem(
      did: Self.did, name: ":test1:", alt: "test1", adultOnly: false,
      png128CID: nil, webp128CID: nil, animated128CID: nil)
    #expect(none.inlineCID == nil)
  }

  @Test("enrich fetches WebP CID when both webp_128 and png_128 are present")
  func enrichPrefersWebPOverPNG() async {
    defer { StubURLProtocol.headersHandler = nil }
    let dualFormatItem = Data(
      """
      {"uri":"at://\(Self.did)/blue.moji.collection.item/test1","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(Self.did)/blue.moji.collection.item/test1","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(Self.did)","name":":test1:","alt":"test1","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(Self.cid)"},"size":21278,"$type":"blob","mimeType":"image/png"},"webp_128":{"ref":{"$link":"\(Self.webpCID)"},"size":\(Self.sampleWebPData.count),"$type":"blob","mimeType":"image/webp"}},"adultOnly":false}}
      """.utf8)
    let fetchedImagePaths = Mutex<[String]>([])
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, dualFormatItem) }
      if url.path.contains("/img/") {
        fetchedImagePaths.withLock { $0.append(url.path) }
        if url.lastPathComponent == Self.webpCID {
          return (200, Self.sampleWebPData)
        }
        return (404, Data())
      }
      return (404, Data())
    }
    StubURLProtocol.headersHandler = { url in
      url.path.contains("/img/")
        ? ["Content-Type": "image/webp"]
        : ["Content-Type": "application/json"]
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let out = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()], allowAdult: false)
    #expect(String(out.characters) == "hi \u{FFFC}")
    #expect(fetchedImagePaths.withLock { $0 } == ["/img/\(Self.did)/\(Self.webpCID)"])
  }

  @Test(
    "BluemojiItem and VerifiedItem agree on webp_128 inlineCID and share one catalog cache entry")
  func itemAndVerifiedItemShareWebPCache() async throws {
    defer { StubURLProtocol.headersHandler = nil }
    let dualFormatItem = Data(
      """
      {"uri":"at://\(Self.did)/blue.moji.collection.item/test1","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(Self.did)/blue.moji.collection.item/test1","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(Self.did)","name":":test1:","alt":"test1","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(Self.cid)"},"size":21278,"$type":"blob","mimeType":"image/png"},"webp_128":{"ref":{"$link":"\(Self.webpCID)"},"size":\(Self.sampleWebPData.count),"$type":"blob","mimeType":"image/webp"}},"adultOnly":false}}
      """.utf8)
    let fetchedImagePaths = Mutex<[String]>([])
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, dualFormatItem) }
      if url.path.contains("/img/") {
        fetchedImagePaths.withLock { $0.append(url.path) }
        if url.lastPathComponent == Self.webpCID {
          return (200, Self.sampleWebPData)
        }
        if url.lastPathComponent == Self.cid {
          return (200, Self.samplePNG())
        }
        return (404, Data())
      }
      return (404, Data())
    }
    StubURLProtocol.headersHandler = { url in
      if url.lastPathComponent == Self.webpCID {
        return ["Content-Type": "image/webp"]
      }
      if url.lastPathComponent == Self.cid {
        return ["Content-Type": "image/png"]
      }
      return ["Content-Type": "application/json"]
    }

    let catalog = BluemojiCatalog(session: Self.session())
    let item = try await catalog.item(did: Self.did, name: ":test1:")
    let verified = try #require(await catalog.verify(did: Self.did, name: ":test1:"))
    #expect(item.inlineCID == Self.webpCID)
    #expect(verified.inlineCID == Self.webpCID)
    #expect(item.imageURL.path == "/img/\(Self.did)/\(Self.webpCID)")
    #expect(item.staticImageURL.path == "/img/\(Self.did)/\(Self.cid)")
    #expect(!item.isAnimated)

    let pickerBytes = try await catalog.imageData(for: item, sticker: false)
    #expect(pickerBytes == Self.sampleWebPData)

    let verifiedCID = try #require(verified.inlineCID)
    let verifiedURL = try catalog.configuration.assetURL(did: verified.did, cid: verifiedCID)
    let postBytes = try await catalog.rasterData(
      verifiedURL, expectedCID: verifiedCID, sticker: false)
    #expect(postBytes == Self.sampleWebPData)
    #expect(fetchedImagePaths.withLock { $0 } == ["/img/\(Self.did)/\(Self.webpCID)"])
  }
}
