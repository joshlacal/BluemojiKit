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

@Suite("Enrich", .serialized)
struct EnrichTests {
  static let did = "did:plc:w5pfavrjij2ax3ur34tvbkg2"
  static let cid = "bafkreid2gz6qqan76e5ixrw2tgrwof5aqhulxj2gqptryn7j7s4og5vepm"

  static func getItemJSON(
    adult: Bool,
    labelsJSON: String? = nil,
    fallbackText: String? = nil
  ) -> Data {
    var extras = ""
    if let labelsJSON {
      extras += ",\"labels\":\(labelsJSON)"
    }
    if let fallbackText {
      extras += ",\"fallbackText\":\"\(fallbackText)\""
    }
    return """
    {"uri":"at://\(did)/blue.moji.collection.item/test1","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(did)/blue.moji.collection.item/test1","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(did)","name":":test1:","alt":"test1","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(cid)"},"size":21278,"$type":"blob","mimeType":"image/png"}},"adultOnly":\(adult)\(extras)}}
    """.data(using: .utf8)!
  }

  static func labelJSON(_ val: String, neg: Bool = false) -> String {
    let negField = neg ? ",\"neg\":true" : ""
    return """
    {"src":"\(did)","uri":"at://\(did)/blue.moji.collection.item/test1","val":"\(val)","cts":"2026-07-08T19:13:10.369Z"\(negField)}
    """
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
    let typedLabel = "[\(Self.labelJSON("warn"))]"
    let cases: [(Data, String)] = [
      (Self.getItemJSON(adult: true), "hi ◌"),
      (Self.getItemJSON(adult: false, labelsJSON: typedLabel), "hi ◌"),
      (Data(source.replacingOccurrences(of: #""adultOnly":false"#, with: #""labels":[{"val":"warn"}]"#).utf8), text),
    ]
    for (payload, expected) in cases {
      StubURLProtocol.handler = { url in
        #expect(url.path.contains("getItem"))
        return (200, payload)
      }
      let updated = await renderer.enrich(AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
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

  @Test("structured enrich reports rendered outcome for allowed items")
  func structuredAllowed() async throws {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false, fallbackText: "!")) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [Self.facet()],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi \u{FFFC}")
    let outcome = try #require(result.outcomes.first)
    if case let .rendered(item) = outcome.status {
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
    if case let .gated(item, reason, fallbackText) = outcome.status {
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
      AttributedString("[\(item.effectiveFallbackText):\(reason.matchedLabels.joined(separator: ","))]")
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
    if case .rendered = result.outcomes.first?.status {} else {
      Issue.record("Expected rendered outcome when label is negated")
    }
  }

  @Test("self-attested facet adultOnly does not bypass getItem verification")
  func selfAttestedFacetStillVerifiesAgainstAppView() async {
    let selfAttestedFacet = AppBskyRichtextFacet(
      index: AppBskyRichtextFacet.ByteSlice(byteStart: 3, byteEnd: 10),
      features: [.unexpected(.data(.object([
        "$type": .string("blue.moji.richtext.facet"),
        "did": .string(Self.did),
        "name": .string(":test1:"),
        "adultOnly": .bool(true),
      ])))])
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: true, fallbackText: "?")) }
      Issue.record("Gated item should not fetch image asset")
      return (404, Data())
    }
    let renderer = BluemojiRenderer(session: Self.session())
    let result = await renderer.enrich(
      AttributedString("hi :test1:"), text: "hi :test1:", facets: [selfAttestedFacet],
      policy: .default(allowAdult: false))
    #expect(String(result.attributedString.characters) == "hi ?")
    if case let .gated(_, reason, fallbackText) = result.outcomes.first?.status {
      #expect(reason.adultOnly == true)
      #expect(fallbackText == "?")
    } else {
      Issue.record("Expected gated outcome from verified getItem")
    }
  }
}
