import CoreGraphics
import Foundation
import ImageIO
import Petrel
import PetrelBluemoji
import Synchronization
import Testing
import UniformTypeIdentifiers
@testable import BluemojiKit

private final class CatalogProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url, request.httpMethod == "GET",
          request.value(forHTTPHeaderField: "Authorization") == nil,
          request.cachePolicy == .reloadIgnoringLocalCacheData
    else { client?.urlProtocol(self, didFailWithError: URLError(.badURL)); return }
    let (code, data) = BluemojiCatalogTests.response(url)
    let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

private final class RedirectProtocol: URLProtocol {
  static let followedRedirect = Mutex(false)

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if url.host == "evil.test" {
      Self.followedRedirect.withLock { $0 = true }
      let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data())
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let target = URL(string: "https://evil.test/leaked")!
    let redirect = HTTPURLResponse(
      url: url, statusCode: 302, httpVersion: nil,
      headerFields: ["Location": target.absoluteString])!
    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

@Suite("Public catalog and authenticated publishing")
struct BluemojiCatalogTests {
  static let did = EnrichTests.did
  static let cid = "bafyreigcbejsa3332dexqnqg5t5nx5d46g57u2nndfotuiwjsq3hvsmkfa"
  static let asset = EnrichTests.cid
  static let uri = "at://\(did)/blue.moji.collection.item/test1"
  static let blob = """
    {"ref":{"$link":"\(asset)"},"size":21278,"$type":"blob","mimeType":"image/png"}
    """
  static let fixture = """
    {"uri":"\(uri)","did":"\(did)","name":":test1:","cid":"\(cid)","adultOnly":false,
    "formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":\(blob)},
    "stickerFormats":{"$type":"blue.moji.collection.item#stickerFormats_v0","png_512":\(blob)}}
    """

  static func response(_ url: URL) -> (Int, Data) {
    // The AppView decodes a literal plus as a space before percent-decoding.
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let encoded = components?.percentEncodedQuery
    components?.percentEncodedQuery = encoded?.replacingOccurrences(of: "+", with: "%20")
    let params = components?.queryItems ?? []
    func query(_ key: String) -> String? { params.first { $0.name == key }?.value }
    switch url.lastPathComponent {
    case "blue.moji.collection.searchItems":
      guard query("q") == "a+b&c %2B", query("cursor") == "n+2=" else { break }
      let adult = fixture.replacingOccurrences(of: "false", with: "true")
        .replacingOccurrences(of: "test1", with: "sensitive")
      let other = fixture.replacingOccurrences(of: did, with: "did:plc:4prkargawaafljpw576fztej")
      if query("repo") == did {
        return (200, Data("{\"items\":[\(other),\(fixture)]}".utf8))
      }
      let historical = fixture.replacingOccurrences(of: "formats_v1", with: "formats_v0")
      return (200, Data("{\"items\":[\(adult),\(historical),\(fixture)],\"cursor\":\"after\"}".utf8))
    case "blue.moji.collection.listCollection":
      guard query("repo") == did, query("reverse") == "true", query("cursor") == "n+2=" else { break }
      return (200, Data("{\"items\":[\(fixture)]}".utf8))
    case "blue.moji.collection.getItem":
      if query("name") == ":é+b:", query("repo") == did {
        let item = fixture.replacingOccurrences(of: ":test1:", with: ":é+b:")
        return (200, Data("{\"uri\":\"\(uri)\",\"item\":\(item)}".utf8))
      }
      if query("name") == ":café:", query("repo") == did {
        let international = fixture.replacingOccurrences(of: "/test1", with: "/xn--caf-dma")
          .replacingOccurrences(of: ":test1:", with: ":café:")
        let source = uri.replacingOccurrences(of: "/test1", with: "/xn--caf-dma")
        return (200, Data("{\"uri\":\"\(source)\",\"item\":\(international)}".utf8))
      }
      if url.host == "throttled.test" { return (429, Data()) }
      if url.host == "removed.test" { return (410, Data()) }
      guard query("repo") == did, ["test1", ":test1:"].contains(query("name") ?? "") else { break }
      return (200, Data("{\"uri\":\"\(uri)\",\"item\":\(fixture)}".utf8))
    case "blue.moji.feed.getTrending":
      return (200, Data("""
        {"period":"week","items":[{"count":3,"emoji":{"uri":"\(uri)","cid":"\(cid)","name":":test1:",
        "formats":{"$type":"blue.moji.richtext.facet#formats_v1","png_128":"\(asset)"}}}]}
        """.utf8))
    case asset:
      if url.host == "upload.test" { return (404, Data()) }
      return (200, url.host == "large.test" ? Data(count: 512_001) : EnrichTests.samplePNG())
    default:
      break
    }
    return (404, Data())
  }

  func catalog(host: String = "example.test") -> BluemojiCatalog {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CatalogProtocol.self]
    return BluemojiCatalog(configuration: .init(host: URL(string: "https://\(host)")!),
                           session: URLSession(configuration: config))
  }

  @Test func discovery() async throws {
    let page = try await catalog().search(query: "a+b&c %2B", cursor: "n+2=")
    #expect(page.items.map(\.name) == [":test1:"])
    #expect(page.cursor == "after")
    let all = try await catalog().search(query: "a+b&c %2B", cursor: "n+2=", allowAdult: true)
    #expect(all.items.count == 2)
    let scoped = try await catalog().search(query: "a+b&c %2B", repo: Self.did, cursor: "n+2=")
    #expect(scoped.items.map(\.did) == [Self.did])
    let own = try await catalog().collection(repo: Self.did, cursor: "n+2=")
    #expect(own.items == page.items)
    let trending = try await catalog().search(query: "")
    #expect(trending.items == own.items)
    let item = try #require(page.items.first)
    let restored = try JSONDecoder().decode(BluemojiItem.self, from: JSONEncoder().encode(item))
    #expect(restored == item)
    let facet = item.facet(byteStart: "😺".utf8.count)
    #expect(facet.index.byteStart == 4 && facet.index.byteEnd == 11)
    #expect(BluemojiFacet.claims(in: [facet]).first?.did == item.did)
    let wire = String(decoding: try JSONEncoder().encode(facet), as: UTF8.self)
    #expect(wire.contains("blue.moji.richtext.facet#formats_v1"))
    #expect(wire.contains(Self.asset))
  }

  @Test func historicalKeyAndStrongReference() throws {
    let legacy = Self.fixture.replacingOccurrences(of: "/test1", with: "/nagi_legacy")
    let view = try JSONDecoder().decode(BlueMojiCollectionItem.ItemView.self, from: Data(legacy.utf8))
    let item = try #require(BluemojiItem(view, host: BluemojiConfiguration.default.host))
    let facet = item.facet(byteStart: 0, byteCount: 9)
    let decoded = try JSONDecoder().decode(AppBskyRichtextFacet.self, from: JSONEncoder().encode(facet))
    let claim = try #require(BluemojiFacet.claims(in: [decoded]).first)
    #expect(claim.record?.uri.recordKey == "nagi_legacy")
    #expect(claim.byteEnd == 9)
    #expect(BluemojiRenderer.decodeItem(EnrichTests.getItemJSON(adult: false), record: claim.record) == nil)
  }

  @Test func plusInAliasSurvivesAppViewDecoding() async throws {
    let client = catalog()
    let item = try await client.item(did: Self.did, name: ":é+b:")
    let renderer = BluemojiRenderer(session: client.session)
    let verified = await renderer.verify(did: Self.did, name: item.name)
    #expect(verified?.name == item.name)
  }

  @Test func internationalReferencesRoundTrip() async throws {
    let client = catalog()
    let item = try await client.item(did: Self.did, name: ":café:")
    let embed = try #require(item.stickerEmbed)
    let sticker = try await client.sticker(from: embed)
    #expect(sticker == item)
    let wire = try JSONEncoder().encode(item.facet(byteStart: 5))
    let facet = try JSONDecoder().decode(AppBskyRichtextFacet.self, from: wire)
    let claim = try #require(BluemojiFacet.claims(in: [facet]).first)
    #expect(claim.byteStart == 5 && claim.byteEnd == 12)
    #expect(claim.record?.uri.recordKey == "xn--caf-dma")
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CatalogProtocol.self]
    let renderer = BluemojiRenderer(session: URLSession(configuration: config))
    let text = "😸 :café:"
    let rendered = await renderer.enrich(AttributedString(text), text: text, facets: [facet], allowAdult: false)
    #expect(String(rendered.characters) != text)
    let forged = String(decoding: try JSONEncoder().encode(embed), as: UTF8.self)
      .replacingOccurrences(of: "xn--caf-dma", with: "xn--other")
    let differentKey = try JSONDecoder().decode(ATProtocolUnknown.self, from: Data(forged.utf8))
    await #expect(throws: BluemojiError.self) { try await client.sticker(from: differentKey) }
  }

  @Test func labelsInRawOrTypedClaimsPreventDisplay() async throws {
    let client = catalog()
    let item = try await client.item(did: Self.did, name: ":test1:")
    let embed = try #require(item.stickerEmbed)
    let sticker = String(decoding: try JSONEncoder().encode(embed), as: UTF8.self)
    let facet = String(decoding: try JSONEncoder().encode(item.facet(byteStart: 0)), as: UTF8.self)
    for field in [#""labels":[{"val":"warn"}]"#, #""adultOnly":true"#] {
      let labeled = sticker.replacingOccurrences(of: #""sticker":{"#, with: #""sticker":{\#(field),"#)
      let blocked = try JSONDecoder().decode(ATProtocolUnknown.self, from: Data(labeled.utf8))
      await #expect(throws: BluemojiError.self) { try await client.sticker(from: blocked) }
      let updated = facet.replacingOccurrences(of: #""adultOnly":false"#, with: field)
      let incoming = try JSONDecoder().decode(AppBskyRichtextFacet.self, from: Data(updated.utf8))
      #expect(BluemojiFacet.claims(in: [incoming]).isEmpty)
    }
  }

  @Test func verifySticker() async throws {
    let client = catalog()
    let item = try await client.item(did: Self.did, name: ":test1:")
    let embed = try #require(item.stickerEmbed)
    let wire = String(decoding: try JSONEncoder().encode(embed), as: UTF8.self)
    #expect(wire.contains("blue.moji.embed.sticker#formats_v0"))
    let resolved = try await client.sticker(from: embed)
    #expect(resolved == item)
    let view = BlueMojiEmbedSticker.View(sticker: .init(
      fullsize: URI(uriString: "https://untrusted.example/fake"), name: item.name, record: item.reference))
    let checked = try await client.sticker(from: .record(view))
    #expect(checked.stickerURL?.host == "example.test")
    let wrong = wire.replacingOccurrences(of: Self.cid, with: Self.asset)
    let raw = try JSONDecoder().decode(ATProtocolUnknown.self, from: Data(wrong.utf8))
    await #expect(throws: BluemojiError.self) { try await client.sticker(from: raw) }
    let data = try await client.imageData(for: item, sticker: true)
    #expect(!data.isEmpty)
    let oversize = catalog(host: "large.test")
    let large = try await oversize.item(did: Self.did, name: ":test1:")
    await #expect(throws: BluemojiError.self) { try await oversize.imageData(for: large, sticker: true) }
  }

  @Test(arguments: [true, false]) func upload(sticker: Bool) async throws {
    var sizes: [Int] = []
    var sent = [Data]()
    let client = catalog(host: "upload.test")
    let item = try await client.publish(
      did: Self.did, name: " :TEST1: ", alt: " Blue dot ", imageData: EnrichTests.samplePNG(), sticker: sticker,
      uploadBlob: { data in
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        sizes.append(image.width)
        sent.append(data)
        let cid = image.width == 128 ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      }, createRecord: { input in
        #expect(input.collection.description == "blue.moji.collection.item")
        #expect(input.rkey?.description == "test1")
        #expect(input.repo.description == Self.did)
        let record = try input.record.decode(as: BlueMojiCollectionItem.self)
        #expect(record.name == ":test1:")
        #expect(record.alt == "Blue dot")
        #expect((record.stickerFormats != nil) == sticker)
        let wire = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        #expect(wire.contains("blue.moji.collection.item#formats_v1"))
        #expect(!wire.contains("original"))
        return try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    #expect(sizes == (sticker ? [128, 512] : [128]))
    #expect((item.stickerEmbed != nil) == sticker)
    #expect(item.uri == Self.uri)
    let inline = try await client.imageData(for: item)
    #expect(inline == sent.first)
    if sticker {
      let large = try await client.imageData(for: item, sticker: true)
      #expect(large == sent.last)
    }
  }

  @Test func detailedPhoto() async throws {
    // An incompressible photo with a transparent left edge. At 512×448 even
    // its RGB samples alone exceed the sticker budget.
    let space = CGColorSpaceCreateDeviceRGB()
    let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let canvas = try #require(CGContext(data: nil, width: 512, height: 448, bitsPerComponent: 8,
      bytesPerRow: 512 * 4, space: space, bitmapInfo: format))
    canvas.clear(CGRect(x: 0, y: 0, width: 512, height: 448))
    let pixels = try #require(canvas.data).assumingMemoryBound(to: UInt8.self)
    var seed: UInt32 = 42
    for pixel in 0..<(512 * 448) where pixel % 512 >= 32 {
      seed = 1664525 &* seed &+ 1013904223
      for channel in 0..<3 {
        pixels[4 * pixel + channel] = UInt8(truncatingIfNeeded: seed >> (8 * (channel + 1)))
      }
      pixels[4 * pixel + 3] = 255
    }
    let raw = NSMutableData()
    let encoder = try #require(CGImageDestinationCreateWithData(raw, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(encoder, try #require(canvas.makeImage()), nil)
    try #require(CGImageDestinationFinalize(encoder))
    #expect(raw.length > 512_000)

    var sent = [Data]()
    let client = catalog(host: "photo.test")
    let item = try await client.publish(
      did: Self.did, name: "test1", alt: "Photo", imageData: raw as Data, sticker: true,
      uploadBlob: { data in
        sent.append(data)
        let cid = sent.count == 1 ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      }, createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    try #require(sent.count == 2)
    #expect(item.stickerEmbed != nil)
    #expect(sent[0].count <= 128_000)
    #expect(sent[1].count <= 512_000)
    let source = try #require(CGImageSourceCreateWithData(sent[1] as CFData, nil))
    let sticker = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect((352..<512).contains(sticker.width))
    #expect(sticker.height * 8 == sticker.width * 7)
    canvas.clear(CGRect(x: 0, y: 0, width: 512, height: 448))
    canvas.draw(sticker, in: CGRect(x: 0, y: 0, width: 512, height: 448))
    #expect(pixels[3] == 0)
    #expect(pixels[256 * 4 + 3] == 255)
  }

  @Test func trendingErrorsStayDistinctFromEmptyResults() async throws {
    let throttled = catalog(host: "throttled.test")
    await #expect(throws: URLError.self) { try await throttled.search(query: "") }
    let removed = try await catalog(host: "removed.test").search(query: "")
    #expect(removed.items.isEmpty)
  }

  @Test func sharedReadsDeduplicateAndRetryFailures() async throws {
    actor Count {
      private(set) var value = 0
      func increment() -> Int { value += 1; return value }
    }
    let count = Count()
    let cache = BluemojiReadCache<String, Int>(limit: 1, lifetime: .seconds(30))
    await #expect(throws: URLError.self) {
      try await cache.value(for: "item") { throw URLError(.timedOut) }
    }
    async let first = cache.value(for: "item") { await count.increment() }
    async let second = cache.value(for: "item") { await count.increment() }
    let results = try await [first, second]
    #expect(results == [1, 1])
    let hit = try await cache.value(for: "item") { await count.increment() }
    #expect(hit == 1)
    _ = try await cache.value(for: "other") { await count.increment() }
    let afterEviction = try await cache.value(for: "item") { await count.increment() }
    #expect(afterEviction == 3)
  }

  @Test func resolveAliasBeforePermission() throws {
    #expect(try BluemojiCatalog.alias("  :HELLO.World_2-a:  ") == "hello.world_2-a")
    #expect(try BluemojiCatalog.alias("9") == "9")
    let longest = String(repeating: "a", count: 64)
    #expect(try BluemojiCatalog.alias(":\(longest):") == longest)
    for bad in [" ", "::", ":cat face:", "xn--a", "a/b", "𝖆", "K", "wave_", "-cat"] {
      #expect(throws: BluemojiError.self) { try BluemojiCatalog.alias(bad) }
    }
  }

  @Test func unsupportedModerationFieldsPreventDisplay() throws {
    for label in [#""labels":[{"val":"porn"}]"#, #""labels":{"values":[{"val":"porn"}]}"#, #""adultOnly":"false""#] {
      let source = Self.fixture.replacingOccurrences(of: #""adultOnly":false"#, with: label)
      let view = try JSONDecoder().decode(BlueMojiCollectionItem.ItemView.self, from: Data(source.utf8))
      #expect(BluemojiItem(view, host: BluemojiConfiguration.default.host) == nil)
      let wire = Data("{\"uri\":\"\(Self.uri)\",\"item\":\(source)}".utf8)
      #expect(BluemojiRenderer.decodeItem(wire) == nil)
    }
  }

  @Test func validationBeforeNetwork() async {
    await #expect(throws: BluemojiError.self) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "  \n ", imageData: EnrichTests.samplePNG(), sticker: false,
        uploadBlob: { _ in Issue.record("Unexpected upload"); throw BluemojiError.uploadFailed },
        createRecord: { _ in Issue.record("Unexpected create"); throw BluemojiError.uploadFailed })
    }
    for name in ["", "a:b", "ab--cd", ".bad", "bad-", String(repeating: "a", count: 65)] {
      #expect(throws: BluemojiError.self) { try BluemojiCatalog.alias(name) }
    }
    await #expect(throws: BluemojiError.self) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image", imageData: Data(), sticker: false,
        uploadBlob: { _ in Issue.record("Unexpected upload"); throw BluemojiError.uploadFailed },
        createRecord: { _ in Issue.record("Unexpected create"); throw BluemojiError.uploadFailed })
    }
  }

  @Test func defaultSessionIsIsolated() {
    let defaultCatalog = BluemojiCatalog()
    let defaultRenderer = BluemojiRenderer()
    #expect(defaultCatalog.session === BluemojiTransport.defaultSession)
    #expect(defaultRenderer.session === BluemojiTransport.defaultSession)
    #expect(defaultCatalog.session !== URLSession.shared)

    let config = defaultCatalog.session.configuration
    #expect(config.httpCookieAcceptPolicy == .never)
    #expect(config.httpShouldSetCookies == false)
    #expect(config.httpCookieStorage == nil)
    #expect(config.urlCache == nil)
    #expect(config.requestCachePolicy == .reloadIgnoringLocalCacheData)
    #expect(config.timeoutIntervalForRequest > 0)
    #expect(config.timeoutIntervalForResource >= config.timeoutIntervalForRequest)
    #expect(defaultCatalog.session.delegate is BluemojiTransport.NoRedirectDelegate)
  }

  @Test func defaultTransportRefusesRedirects() async {
    RedirectProtocol.followedRedirect.withLock { $0 = false }
    let session = BluemojiTransport.makeSession(protocolClasses: [RedirectProtocol.self])
    defer { session.invalidateAndCancel() }
    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://example.test")!),
      session: session)
    await #expect(throws: URLError.self) {
      try await client.item(did: Self.did, name: ":test1:")
    }
    let renderer = BluemojiRenderer(
      configuration: .init(host: URL(string: "https://example.test")!),
      session: session)
    let verified = await renderer.verify(did: Self.did, name: ":test1:")
    #expect(verified == nil)
    #expect(RedirectProtocol.followedRedirect.withLock { $0 } == false)
  }

  @Test func rejectsNonHTTPSAndHostlessHosts() async throws {
    let validClient = catalog()
    let validItem = try await validClient.item(did: Self.did, name: ":test1:")
    let badHosts = [
      URL(string: "http://moji.blue")!,
      URL(string: "file:///etc/passwd")!,
      URL(string: "https:///no-host")!,
    ]
    for badHost in badHosts {
      let config = BluemojiConfiguration(host: badHost)
      #expect(throws: BluemojiError.unavailable) {
        try config.requestURL("blue.moji.collection.getItem", ["repo": Self.did, "name": ":test1:"])
      }
      let badCatalog = BluemojiCatalog(configuration: config, session: validClient.session)
      await #expect(throws: BluemojiError.unavailable) {
        try await badCatalog.item(did: Self.did, name: ":test1:")
      }
      await #expect(throws: BluemojiError.unavailable) {
        try await badCatalog.imageData(for: validItem)
      }
      await #expect(throws: BluemojiError.unavailable) {
        try await badCatalog.rasterData(badHost.appending(path: "img"), sticker: false)
      }
    }
  }

  @Test func readCacheCancelsUnderlyingTaskOnlyWhenAllWaitersCancel() async throws {
    actor Gate {
      private(set) var started = false
      private(set) var cancelled = false
      private var startWaiters: [CheckedContinuation<Void, Never>] = []
      private var releaseWaiters: [CheckedContinuation<Void, Error>] = []
      private var cancelWaiters: [CheckedContinuation<Void, Never>] = []

      func markStarted() {
        started = true
        let waiters = startWaiters
        startWaiters.removeAll()
        waiters.forEach { $0.resume() }
      }

      func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
      }

      func waitForRelease() async throws {
        try await withTaskCancellationHandler {
          try await withCheckedThrowingContinuation { continuation in
            if Task.isCancelled {
              continuation.resume(throwing: CancellationError())
            } else {
              releaseWaiters.append(continuation)
            }
          }
        } onCancel: {
          Task { await self.markCancelled() }
        }
      }

      func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume() }
      }

      func markCancelled() {
        cancelled = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        waiters.forEach { $0.resume(throwing: CancellationError()) }
        let cWaiters = cancelWaiters
        cancelWaiters.removeAll()
        cWaiters.forEach { $0.resume() }
      }

      func waitUntilCancelled() async {
        if cancelled { return }
        await withCheckedContinuation { cancelWaiters.append($0) }
      }
    }

    let cache = BluemojiReadCache<String, Int>(limit: 4, lifetime: .seconds(30))

    // Cancelling one of two waiters leaves the shared fetch running for the remaining waiter.
    let sharedGate = Gate()
    let first = Task {
      try await cache.value(for: "shared") {
        await sharedGate.markStarted()
        try await sharedGate.waitForRelease()
        return 42
      }
    }
    await sharedGate.waitUntilStarted()
    let second = Task {
      try await cache.value(for: "shared") {
        Issue.record("Unexpected duplicate load for shared key")
        return 99
      }
    }
    try await Task.sleep(for: .milliseconds(20))
    first.cancel()
    await #expect(throws: CancellationError.self) { try await first.value }
    #expect(await sharedGate.cancelled == false)
    await sharedGate.release()
    #expect(try await second.value == 42)

    // Cancelling the sole waiter cancels the underlying load task.
    let soloGate = Gate()
    let solo = Task {
      try await cache.value(for: "solo") {
        await soloGate.markStarted()
        try await soloGate.waitForRelease()
        return 7
      }
    }
    await soloGate.waitUntilStarted()
    solo.cancel()
    await #expect(throws: CancellationError.self) { try await solo.value }
    await soloGate.waitUntilCancelled()
    #expect(await soloGate.cancelled == true)
  }
}
