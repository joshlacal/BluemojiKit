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

  static func getItemJSON(name: String, recordKey: String, adult: Bool) -> Data {
    """
    {"uri":"at://\(did)/blue.moji.collection.item/\(recordKey)","item":{"$type":"blue.moji.collection.item#itemView","uri":"at://\(did)/blue.moji.collection.item/\(recordKey)","cid":"bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa","did":"\(did)","name":"\(name)","alt":"\(recordKey)","createdAt":"2026-07-08T19:13:10.369Z","formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":{"ref":{"$link":"\(cid)"},"size":21278,"$type":"blob","mimeType":"image/png"}},"adultOnly":\(adult)}}
    """.data(using: .utf8)!
  }

  static func facet(name: String, byteStart: Int, byteEnd: Int) -> AppBskyRichtextFacet {
    AppBskyRichtextFacet(
      index: AppBskyRichtextFacet.ByteSlice(byteStart: byteStart, byteEnd: byteEnd),
      features: [.unexpected(.data(.object([
        "$type": .string("blue.moji.richtext.facet"),
        "did": .string(did), "name": .string(name),
      ])))])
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
    let post2 = (text: "yo :test2:", facets: [Self.facet(name: ":test2:", byteStart: 3, byteEnd: 10)])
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
}
