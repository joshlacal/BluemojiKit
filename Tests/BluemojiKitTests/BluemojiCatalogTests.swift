import CoreGraphics
import Foundation
import ImageIO
import Petrel
import PetrelBluemoji
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import BluemojiKit

private final class CatalogProtocol: BaseStubURLProtocol {
  override func response(for request: URLRequest) -> (Int, Data, [String: String]?)? {
    guard let url = request.url, request.httpMethod == "GET",
      request.value(forHTTPHeaderField: "Authorization") == nil,
      request.cachePolicy == .reloadIgnoringLocalCacheData
    else { return nil }
    return BluemojiCatalogTests.response(url)
  }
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
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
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

private final class SuspendedAssetProtocol: URLProtocol {
  private struct Box: @unchecked Sendable {
    let proto: SuspendedAssetProtocol
  }

  private struct State: Sendable {
    var requests = 0
    var active: Box?
    var startWaiter: CheckedContinuation<Void, Never>?
  }

  private static let state = Mutex(State())

  static var requestCount: Int {
    state.withLock { $0.requests }
  }

  static func reset() {
    state.withLock { state in
      state.requests = 0
      state.active = nil
      state.startWaiter = nil
    }
  }

  static func waitUntilStarted() async {
    await withCheckedContinuation { continuation in
      let alreadyStarted = state.withLock { state -> Bool in
        if state.active != nil {
          return true
        }
        state.startWaiter = continuation
        return false
      }
      if alreadyStarted {
        continuation.resume()
      }
    }
  }

  static func deliverNotFound() {
    let active = state.withLock { state -> Box? in
      let current = state.active
      state.active = nil
      return current
    }
    active?.proto.finishNotFound()
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if url.lastPathComponent == BluemojiCatalogTests.asset {
      let active = Box(proto: self)
      let waiter = Self.state.withLock { state -> CheckedContinuation<Void, Never>? in
        state.requests += 1
        state.active = active
        let waiter = state.startWaiter
        state.startWaiter = nil
        return waiter
      }
      waiter?.resume()
      return
    }
    let (code, data, headers) = BluemojiCatalogTests.response(url)
    let response = HTTPURLResponse(
      url: url, statusCode: code, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}

  private func finishNotFound() {
    guard let url = request.url else { return }
    let response = HTTPURLResponse(
      url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data())
    client?.urlProtocolDidFinishLoading(self)
  }
}

private final class ChunkedDownloadProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    switch url.path {
    case "/chunked-png":
      let payload = EnrichTests.samplePNG()
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      let chunkSize = max(1, payload.count / 4)
      for start in stride(from: 0, to: payload.count, by: chunkSize) {
        let end = min(start + chunkSize, payload.count)
        client?.urlProtocol(self, didLoad: payload.subdata(in: start..<end))
      }
      client?.urlProtocolDidFinishLoading(self)
    case "/exact-limit":
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Content-Type": "application/octet-stream"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(repeating: 0xAA, count: 64))
      client?.urlProtocol(self, didLoad: Data(repeating: 0xBB, count: 64))
      client?.urlProtocolDidFinishLoading(self)
    case "/oversize-header":
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Content-Type": "image/png", "Content-Length": "1024"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(repeating: 0x01, count: 64))
      client?.urlProtocolDidFinishLoading(self)
    case "/oversize-chunks":
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data(repeating: 0x01, count: 60))
      client?.urlProtocol(self, didLoad: Data(repeating: 0x02, count: 60))
      client?.urlProtocol(self, didLoad: Data(repeating: 0x03, count: 60))
      client?.urlProtocolDidFinishLoading(self)
    case "/status-400":
      let response = HTTPURLResponse(
        url: url, statusCode: 400, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    case "/status-404":
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    case "/status-410":
      let response = HTTPURLResponse(
        url: url, statusCode: 410, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    case "/status-500":
      let response = HTTPURLResponse(
        url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    case "/bad-mime":
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Content-Type": "text/html; charset=utf-8"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: Data("<html></html>".utf8))
      client?.urlProtocolDidFinishLoading(self)
    case "/no-response":
      client?.urlProtocolDidFinishLoading(self)
    case "/data-without-response":
      client?.urlProtocol(self, didLoad: Data("orphan".utf8))
      client?.urlProtocolDidFinishLoading(self)
    case "/non-http-response":
      let response = URLResponse(
        url: url, mimeType: "application/octet-stream", expectedContentLength: 0,
        textEncodingName: nil)
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    default:
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
    }
  }

  override func stopLoading() {}
}

private final class HoldChunkedDownloadProtocol: URLProtocol {
  static let started = Mutex(0)
  static let stopped = Mutex(0)

  static func reset() {
    started.withLock { $0 = 0 }
    stopped.withLock { $0 = 0 }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    Self.started.withLock { $0 += 1 }
  }

  override func stopLoading() {
    Self.stopped.withLock { $0 += 1 }
  }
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

  static let tamperedPNG = TestFixtures.sampleImage(type: .png, red: 0.9, green: 0.1, blue: 0.1)
  static let sampleJPEG = TestFixtures.sampleImage(type: .jpeg)
  static let jpegCID = TestFixtures.rawSHA256CID(for: sampleJPEG)
  static let sampleTIFF = TestFixtures.sampleImage(type: .tiff)
  static let tiffCID = TestFixtures.rawSHA256CID(for: sampleTIFF)

  static func response(_ url: URL) -> (Int, Data, [String: String]?) {
    // The AppView decodes a literal plus as a space before percent-decoding.
    var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let encoded = components?.percentEncodedQuery
    components?.percentEncodedQuery = encoded?.replacingOccurrences(of: "+", with: "%20")
    let params = components?.queryItems ?? []
    func query(_ key: String) -> String? { params.first { $0.name == key }?.value }
    switch url.lastPathComponent {
    case "blue.moji.collection.searchItems":
      guard query("q") == "a+b&c %2B", query("cursor") == "n+2=" else { break }
      if url.host == "large-list.test" {
        let base = Data("{\"items\":[\(fixture)]}".utf8)
        let padding = Data(
          repeating: UInt8(ascii: " "),
          count: BluemojiCatalog.maximumVerificationBytes - base.count + 1)
        return (200, base + padding, nil)
      }
      let adult = fixture.replacingOccurrences(of: "false", with: "true")
        .replacingOccurrences(of: "test1", with: "sensitive")
      let other = fixture.replacingOccurrences(of: did, with: "did:plc:4prkargawaafljpw576fztej")
      if query("repo") == did {
        return (200, Data("{\"items\":[\(other),\(fixture)]}".utf8), nil)
      }
      let historical = fixture.replacingOccurrences(of: "formats_v1", with: "formats_v0")
      return (
        200, Data("{\"items\":[\(adult),\(historical),\(fixture)],\"cursor\":\"after\"}".utf8), nil
      )
    case "blue.moji.collection.listCollection":
      guard query("repo") == did, query("reverse") == "true", query("cursor") == "n+2=" else {
        break
      }
      if url.host == "large-list.test" {
        let base = Data("{\"items\":[\(fixture)]}".utf8)
        let padding = Data(
          repeating: UInt8(ascii: " "),
          count: BluemojiCatalog.maximumVerificationBytes - base.count + 1)
        return (200, base + padding, nil)
      }
      return (200, Data("{\"items\":[\(fixture)]}".utf8), nil)
    case "blue.moji.collection.getItem":
      if query("name") == ":é+b:", query("repo") == did {
        let item = fixture.replacingOccurrences(of: ":test1:", with: ":é+b:")
        return (200, Data("{\"uri\":\"\(uri)\",\"item\":\(item)}".utf8), nil)
      }
      if query("name") == ":café:", query("repo") == did {
        let international = fixture.replacingOccurrences(of: "/test1", with: "/xn--caf-dma")
          .replacingOccurrences(of: ":test1:", with: ":café:")
        let source = uri.replacingOccurrences(of: "/test1", with: "/xn--caf-dma")
        return (200, Data("{\"uri\":\"\(source)\",\"item\":\(international)}".utf8), nil)
      }
      if url.host == "throttled.test" { return (429, Data(), nil) }
      if url.host == "removed.test" { return (410, Data(), nil) }
      if url.host == "jpeg.test" {
        let item = fixture.replacingOccurrences(of: asset, with: jpegCID)
        return (200, Data("{\"uri\":\"\(uri)\",\"item\":\(item)}".utf8), nil)
      }
      if url.host == "tiff.test" {
        let item = fixture.replacingOccurrences(of: asset, with: tiffCID)
        return (200, Data("{\"uri\":\"\(uri)\",\"item\":\(item)}".utf8), nil)
      }
      guard query("repo") == did, ["test1", ":test1:"].contains(query("name") ?? "") else { break }
      return (200, Data("{\"uri\":\"\(uri)\",\"item\":\(fixture)}".utf8), nil)
    case "blue.moji.feed.getTrending":
      return (
        200,
        Data(
          """
          {"period":"week","items":[{"count":3,"emoji":{"uri":"\(uri)","cid":"\(cid)","name":":test1:",
          "formats":{"$type":"blue.moji.richtext.facet#formats_v1","png_128":"\(asset)"}}}]}
          """.utf8), nil
      )
    case asset:
      switch url.host {
      case "upload.test":
        return (404, Data(), nil)
      case "large.test":
        return (200, Data(count: 512_001), ["Content-Type": "image/png"])
      case "tampered.test":
        return (200, tamperedPNG, ["Content-Type": "image/png"])
      case "html.test":
        return (200, EnrichTests.samplePNG(), ["Content-Type": "text/html; charset=utf-8"])
      case "svg.test":
        return (200, EnrichTests.samplePNG(), ["Content-Type": "image/svg+xml"])
      case "nomime.test":
        return (200, EnrichTests.samplePNG(), nil)
      case "mimeparams.test":
        return (200, EnrichTests.samplePNG(), ["Content-Type": "Image/PNG; charset=binary"])
      default:
        return (200, EnrichTests.samplePNG(), ["Content-Type": "image/png"])
      }
    case jpegCID:
      return (200, sampleJPEG, ["Content-Type": "image/png"])
    case tiffCID:
      return (200, sampleTIFF, ["Content-Type": "image/png"])
    default:
      break
    }
    return (404, Data(), nil)
  }

  func catalog(host: String = "example.test") -> BluemojiCatalog {
    BluemojiCatalog(
      configuration: .init(host: URL(string: "https://\(host)")!),
      session: TestFixtures.makeSession(protocolClasses: [CatalogProtocol.self]))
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
    let view = try JSONDecoder().decode(
      BlueMojiCollectionItem.ItemView.self, from: Data(legacy.utf8))
    let item = try #require(BluemojiItem(view, host: BluemojiConfiguration.default.host))
    let facet = item.facet(byteStart: 0, byteCount: 9)
    let decoded = try JSONDecoder().decode(
      AppBskyRichtextFacet.self, from: JSONEncoder().encode(facet))
    let claim = try #require(BluemojiFacet.claims(in: [decoded]).first)
    #expect(claim.record?.uri.recordKey == "nagi_legacy")
    #expect(claim.byteEnd == 9)
    #expect(
      BluemojiRenderer.decodeItem(EnrichTests.getItemJSON(adult: false), record: claim.record)
        == nil)
  }

  @Test func disambiguatedFacetRendersWithRenderer() async throws {
    let client = catalog()
    let item = try await client.item(did: Self.did, name: ":test1:")
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CatalogProtocol.self]
    let renderer = BluemojiRenderer(session: URLSession(configuration: config))

    for token in [":test1-2:", ":test1_2:", ":alice:test1:"] {
      let text = "hi \(token)"
      let wire = try JSONEncoder().encode(item.facet(byteStart: 3, byteCount: token.utf8.count))
      let facet = try JSONDecoder().decode(AppBskyRichtextFacet.self, from: wire)
      let claim = try #require(BluemojiFacet.claims(in: [facet]).first)
      #expect(claim.name == ":test1:")
      #expect(claim.byteStart == 3 && claim.byteEnd == 3 + token.utf8.count)
      let rendered = await renderer.enrich(
        AttributedString(text), text: text, facets: [facet], allowAdult: false)
      #expect(String(rendered.characters) == "hi \u{FFFC}")
    }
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
    let rendered = await renderer.enrich(
      AttributedString(text), text: text, facets: [facet], allowAdult: false)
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
      let labeled = sticker.replacingOccurrences(
        of: #""sticker":{"#, with: #""sticker":{\#(field),"#)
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
    let view = BlueMojiEmbedSticker.View(
      sticker: .init(
        fullsize: URI(uriString: "https://untrusted.example/fake"), name: item.name,
        record: item.reference))
    let checked = try await client.sticker(from: .record(view))
    #expect(checked.stickerURL?.host == "example.test")
    let wrong = wire.replacingOccurrences(of: Self.cid, with: Self.asset)
    let raw = try JSONDecoder().decode(ATProtocolUnknown.self, from: Data(wrong.utf8))
    await #expect(throws: BluemojiError.self) { try await client.sticker(from: raw) }
    let data = try await client.imageData(for: item, sticker: true)
    #expect(!data.isEmpty)
    let oversize = catalog(host: "large.test")
    let large = try await oversize.item(did: Self.did, name: ":test1:")
    await #expect(throws: BluemojiError.self) {
      try await oversize.imageData(for: large, sticker: true)
    }
  }

  private static func makePNG(
    width: Int, height: Int, colorSpace: CGColorSpace, opaque: Bool
  ) throws -> Data {
    try #require(
      TestFixtures.makePNG(width: width, height: height, colorSpace: colorSpace, opaque: opaque))
  }

  private actor UploadRecorder {
    private(set) var payloads: [Data] = []
    private(set) var widths: [Int] = []

    @discardableResult
    func record(_ data: Data, width: Int? = nil) -> Int {
      payloads.append(data)
      if let width {
        widths.append(width)
      }
      return payloads.count
    }

    func payload(width targetWidth: Int) throws -> Data? {
      for data in payloads {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        if image.width == targetWidth {
          return data
        }
      }
      return nil
    }
  }

  @Test(arguments: [true, false], [false, true])
  func upload(sticker: Bool, adultOnly: Bool) async throws {
    let largeSource = try Self.makePNG(
      width: 640, height: 640, colorSpace: try #require(CGColorSpace(name: CGColorSpace.sRGB)),
      opaque: false)
    let recorder = UploadRecorder()
    let client = catalog(host: "upload.test")
    let item = try await client.publish(
      did: Self.did, name: " :TEST1: ", alt: " Blue dot ", imageData: largeSource,
      sticker: sticker, adultOnly: adultOnly,
      uploadBlob: { data in
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        await recorder.record(data, width: image.width)
        let cid =
          image.width == 128
          ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      },
      createRecord: { input in
        #expect(input.collection.description == "blue.moji.collection.item")
        #expect(input.rkey?.description == "test1")
        #expect(input.repo.description == Self.did)
        let record = try input.record.decode(as: BlueMojiCollectionItem.self)
        #expect(record.name == ":test1:")
        #expect(record.alt == "Blue dot")
        #expect(record.adultOnly == adultOnly)
        #expect((record.stickerFormats != nil) == sticker)
        let wire = String(decoding: try JSONEncoder().encode(input), as: UTF8.self)
        #expect(wire.contains("blue.moji.collection.item#formats_v1"))
        #expect(!wire.contains("original"))
        return try .init(
          uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    #expect(await recorder.widths.sorted() == (sticker ? [128, 512] : [128]))
    #expect((item.stickerEmbed != nil) == sticker)
    #expect(item.adultOnly == adultOnly)
    #expect(item.uri == Self.uri)
    let facet = item.facet(byteStart: 0)
    let facetWire = String(decoding: try JSONEncoder().encode(facet), as: UTF8.self)
    #expect(facetWire.contains("\"adultOnly\":\(adultOnly)"))
    #expect(BluemojiFacet.claims(in: [facet], allowAdult: false).isEmpty == adultOnly)
    #expect(BluemojiFacet.claims(in: [facet], allowAdult: true).count == 1)
    let inline = try await client.imageData(for: item)
    #expect(inline == (try #require(try await recorder.payload(width: 128))))
    if sticker {
      let large = try await client.imageData(for: item, sticker: true)
      #expect(large == (try #require(try await recorder.payload(width: 512))))
    }
  }

  @Test func preservesSmallArtwork() async throws {
    let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let smallIcon = try Self.makePNG(width: 48, height: 32, colorSpace: srgb, opaque: false)
    let recorder = UploadRecorder()
    let client = catalog(host: "small.test")
    _ = try await client.publish(
      did: Self.did, name: "test1", alt: "Small icon", imageData: smallIcon, sticker: true,
      uploadBlob: { data in
        let count = await recorder.record(data)
        let cid =
          count == 1
          ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let sent = await recorder.payloads
    try #require(sent.count == 2)
    for data in sent {
      let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
      let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      #expect(image.width == 48)
      #expect(image.height == 32)
    }

    // A 128×128 source stays 128×128 for stickers instead of upscaling to 512×512.
    let stickerRecorder = UploadRecorder()
    _ = try await client.publish(
      did: Self.did, name: "test1", alt: "Blue dot", imageData: EnrichTests.samplePNG(),
      sticker: true,
      uploadBlob: { data in
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let count = await stickerRecorder.record(data, width: image.width)
        let cid =
          count == 1
          ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    #expect(await stickerRecorder.widths == [128, 128])
  }

  @Test func stripsUnusedAlphaFromOpaqueImages() async throws {
    let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let opaqueRGBA = try Self.makePNG(width: 64, height: 64, colorSpace: srgb, opaque: true)
    let opaqueRecorder = UploadRecorder()
    let client = catalog(host: "opaque.test")
    _ = try await client.publish(
      did: Self.did, name: "test1", alt: "Opaque square", imageData: opaqueRGBA, sticker: false,
      uploadBlob: { data in
        await opaqueRecorder.record(data)
        return Blob(
          ref: try ATProtoLink(cidString: Self.asset), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let opaqueData = try #require(await opaqueRecorder.payloads.first)
    let opaqueSource = try #require(CGImageSourceCreateWithData(opaqueData as CFData, nil))
    let opaqueProps = CGImageSourceCopyPropertiesAtIndex(opaqueSource, 0, nil) as? [CFString: Any]
    let opaqueImage = try #require(CGImageSourceCreateImageAtIndex(opaqueSource, 0, nil))
    #expect((opaqueProps?[kCGImagePropertyHasAlpha] as? Bool) != true)
    #expect([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(opaqueImage.alphaInfo))

    let transparentRecorder = UploadRecorder()
    _ = try await client.publish(
      did: Self.did, name: "test1", alt: "Transparent circle", imageData: EnrichTests.samplePNG(),
      sticker: false,
      uploadBlob: { data in
        await transparentRecorder.record(data)
        return Blob(
          ref: try ATProtoLink(cidString: Self.asset), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let transparentData = try #require(await transparentRecorder.payloads.first)
    let transparentSource = try #require(
      CGImageSourceCreateWithData(transparentData as CFData, nil))
    let transparentProps =
      CGImageSourceCopyPropertiesAtIndex(transparentSource, 0, nil) as? [CFString: Any]
    #expect((transparentProps?[kCGImagePropertyHasAlpha] as? Bool) == true)
  }

  @Test func preservesDisplayP3ColorSpace() async throws {
    let displayP3 = try #require(CGColorSpace(name: CGColorSpace.displayP3))
    let p3Data = try Self.makePNG(width: 64, height: 64, colorSpace: displayP3, opaque: true)
    let p3Recorder = UploadRecorder()
    let client = catalog(host: "p3.test")
    _ = try await client.publish(
      did: Self.did, name: "test1", alt: "Wide gamut", imageData: p3Data, sticker: false,
      uploadBlob: { data in
        await p3Recorder.record(data)
        return Blob(
          ref: try ATProtoLink(cidString: Self.asset), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let encodedP3 = try #require(await p3Recorder.payloads.first)
    let p3Source = try #require(CGImageSourceCreateWithData(encodedP3 as CFData, nil))
    let p3Image = try #require(CGImageSourceCreateImageAtIndex(p3Source, 0, nil))
    #expect(p3Image.colorSpace?.model == .rgb)
    #expect(p3Image.colorSpace?.isWideGamutRGB == true)

    let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let srgbData = try Self.makePNG(width: 64, height: 64, colorSpace: srgb, opaque: true)
    let srgbRecorder = UploadRecorder()
    _ = try await client.publish(
      did: Self.did, name: "test1", alt: "Standard gamut", imageData: srgbData, sticker: false,
      uploadBlob: { data in
        await srgbRecorder.record(data)
        return Blob(
          ref: try ATProtoLink(cidString: Self.asset), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let encodedSRGB = try #require(await srgbRecorder.payloads.first)
    let srgbSource = try #require(CGImageSourceCreateWithData(encodedSRGB as CFData, nil))
    let srgbImage = try #require(CGImageSourceCreateImageAtIndex(srgbSource, 0, nil))
    #expect(srgbImage.colorSpace?.isWideGamutRGB != true)
  }

  @Test func adaptiveStepDownRespectsFloorAndThrowsTooLarge() throws {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let canvas = try #require(
      CGContext(
        data: nil, width: 128, height: 128, bitsPerComponent: 8,
        bytesPerRow: 128 * 4, space: space, bitmapInfo: format))
    let pixels = try #require(canvas.data).assumingMemoryBound(to: UInt8.self)
    var seed: UInt32 = 99
    for pixel in 0..<(128 * 128) {
      seed = 1_664_525 &* seed &+ 1_013_904_223
      for channel in 0..<3 {
        pixels[4 * pixel + channel] = UInt8(truncatingIfNeeded: seed >> (8 * (channel + 1)))
      }
      pixels[4 * pixel + 3] = 255
    }
    let raw = NSMutableData()
    let encoder = try #require(
      CGImageDestinationCreateWithData(raw, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(encoder, try #require(canvas.makeImage()), nil)
    try #require(CGImageDestinationFinalize(encoder))
    let source = try #require(CGImageSourceCreateWithData(raw as CFData, nil))

    // A tight 16 KB budget forces the 128×128 noisy image to step down while staying >= 32 px.
    let adapted = try BluemojiCatalog.png(source, edge: 128, minimumEdge: 32, limit: 16_000)
    #expect(adapted.count <= 16_000)
    let adaptedSource = try #require(CGImageSourceCreateWithData(adapted as CFData, nil))
    let adaptedImage = try #require(CGImageSourceCreateImageAtIndex(adaptedSource, 0, nil))
    #expect((32..<128).contains(adaptedImage.width))

    // An impossibly small budget still throws BluemojiError.tooLarge after hitting the floor.
    #expect(throws: BluemojiError.tooLarge) {
      _ = try BluemojiCatalog.png(source, edge: 128, minimumEdge: 32, limit: 512)
    }
  }

  @Test func uploadErrorMappingAndDescriptions() throws {
    #expect(BluemojiCatalog.uploadError(statusCode: 401) == .unauthorized)
    #expect(BluemojiCatalog.uploadError(statusCode: 403) == .unauthorized)
    #expect(BluemojiCatalog.uploadError(statusCode: 409) == .duplicateName)
    #expect(BluemojiCatalog.uploadError(statusCode: 429) == .rateLimited)
    #expect(
      BluemojiCatalog.uploadError(
        statusCode: 400, reason: "InvalidRequest: Record already exists", isCreateRecord: true)
        == .duplicateName)
    #expect(
      BluemojiCatalog.uploadError(
        statusCode: 400, reason: "DuplicateRecord", isCreateRecord: true)
        == .duplicateName)
    #expect(
      BluemojiCatalog.uploadError(
        statusCode: 400, reason: "InvalidRequest: Record already exists", isCreateRecord: false)
        == .serverError(statusCode: 400, reason: "InvalidRequest: Record already exists"))
    #expect(
      BluemojiCatalog.uploadError(
        statusCode: 400, reason: "InvalidSwap", isCreateRecord: true)
        == .serverError(statusCode: 400, reason: "InvalidSwap"))
    #expect(
      BluemojiCatalog.uploadError(statusCode: 503, reason: "  Upstream down  ")
        == .serverError(statusCode: 503, reason: "Upstream down"))
    #expect(
      BluemojiCatalog.uploadError(statusCode: 500, reason: "   ")
        == .serverError(statusCode: 500, reason: nil))

    let duplicateXRPC = ATProtoXRPCError(
      error: "InvalidRequest", message: "Record already exists", statusCode: 400)
    #expect(
      BluemojiCatalog.uploadError(from: duplicateXRPC, isCreateRecord: true) as? BluemojiError
        == .duplicateName)
    let emptyServerXRPC = ATProtoXRPCError(error: "HTTP 502", message: nil, statusCode: 502)
    #expect(
      BluemojiCatalog.uploadError(from: emptyServerXRPC, isCreateRecord: false) as? BluemojiError
        == .serverError(statusCode: 502, reason: nil))
    let swapError = ATProtoError<ComAtprotoRepoCreateRecord.Error>(
      error: .invalidSwap, message: "commit mismatch", statusCode: 400)
    #expect(
      BluemojiCatalog.uploadError(from: swapError, isCreateRecord: true) as? BluemojiError
        == .serverError(statusCode: 400, reason: "InvalidSwap: commit mismatch"))
    let decodeError = XRPCResponseDecodingError(
      endpoint: "com.atproto.repo.uploadBlob", statusCode: 200,
      underlying: URLError(.cannotDecodeRawData))
    #expect(
      BluemojiCatalog.uploadError(from: decodeError, isCreateRecord: false) as? BluemojiError
        == .uploadFailed)
    #expect(
      BluemojiCatalog.uploadError(from: NetworkError.expiredToken, isCreateRecord: false)
        as? BluemojiError
        == .unauthorized)
    #expect(
      BluemojiCatalog.uploadError(
        from: NetworkError.responseError(statusCode: 429), isCreateRecord: true)
        as? BluemojiError == .rateLimited)
    #expect(
      BluemojiCatalog.uploadError(from: CancellationError(), isCreateRecord: false)
        is CancellationError)

    #expect(BluemojiError.unauthorized.errorDescription?.isEmpty == false)
    #expect(BluemojiError.duplicateName.errorDescription?.isEmpty == false)
    #expect(BluemojiError.rateLimited.errorDescription?.isEmpty == false)
    let detailed = try #require(
      BluemojiError.serverError(statusCode: 503, reason: "Maintenance").errorDescription)
    #expect(detailed.contains("503"))
    #expect(detailed.contains("Maintenance"))
    let bare = try #require(
      BluemojiError.serverError(statusCode: 500, reason: nil).errorDescription)
    #expect(bare.contains("500"))
    #expect(!bare.contains(":"))
  }
  @Test func detailedPhoto() async throws {
    // An incompressible photo with a transparent left edge. At 512×448 even
    // its RGB samples alone exceed the sticker budget.
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let canvas = try #require(
      CGContext(
        data: nil, width: 512, height: 448, bitsPerComponent: 8,
        bytesPerRow: 512 * 4, space: space, bitmapInfo: format))
    canvas.clear(CGRect(x: 0, y: 0, width: 512, height: 448))
    let pixels = try #require(canvas.data).assumingMemoryBound(to: UInt8.self)
    var seed: UInt32 = 42
    for pixel in 0..<(512 * 448) where pixel % 512 >= 32 {
      seed = 1_664_525 &* seed &+ 1_013_904_223
      for channel in 0..<3 {
        pixels[4 * pixel + channel] = UInt8(truncatingIfNeeded: seed >> (8 * (channel + 1)))
      }
      pixels[4 * pixel + 3] = 255
    }
    let raw = NSMutableData()
    let encoder = try #require(
      CGImageDestinationCreateWithData(raw, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(encoder, try #require(canvas.makeImage()), nil)
    try #require(CGImageDestinationFinalize(encoder))
    #expect(raw.length > 512_000)

    let recorder = UploadRecorder()
    let client = catalog(host: "photo.test")
    let item = try await client.publish(
      did: Self.did, name: "test1", alt: "Photo", imageData: raw as Data, sticker: true,
      uploadBlob: { data in
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        await recorder.record(data, width: image.width)
        let cid =
          image.width <= 128
          ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let sent = await recorder.payloads
    try #require(sent.count == 2)
    #expect(item.stickerEmbed != nil)
    let decoded = try sent.map { data -> (data: Data, image: CGImage) in
      let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
      let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      return (data, image)
    }
    let ordered = decoded.sorted { $0.image.width < $1.image.width }
    let inline = ordered[0]
    let stickerPayload = ordered[1]
    #expect(inline.data.count <= 128_000)
    #expect(inline.image.width <= 128)
    #expect(stickerPayload.data.count <= 512_000)
    let sticker = stickerPayload.image
    #expect((352..<512).contains(sticker.width))
    #expect(sticker.height * 8 == sticker.width * 7)
    canvas.clear(CGRect(x: 0, y: 0, width: 512, height: 448))
    canvas.draw(sticker, in: CGRect(x: 0, y: 0, width: 512, height: 448))
    #expect(pixels[3] == 0)
    #expect(pixels[256 * 4 + 3] == 255)
  }

  @Test func stickerUploadsRunConcurrently() async throws {
    struct WaitTimeoutError: Error {}

    actor Rendezvous {
      private var arrived = 0
      private var inFlight = 0
      private var maxInFlight = 0
      private var rendezvousComplete = false
      private var rendezvousTimedOut = false
      private var rendezvousWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
      private var rendezvousTimeoutTask: Task<Void, Never>?

      private var stickerCompleted = false
      private var stickerWaitTimedOut = false
      private var stickerWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
      private var stickerTimeoutTask: Task<Void, Never>?

      private func suspendAtRendezvous(waiterID: UUID, timeout: Duration) async throws {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          if rendezvousComplete {
            continuation.resume()
          } else if rendezvousTimedOut {
            continuation.resume(throwing: WaitTimeoutError())
          } else if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
          } else {
            rendezvousWaiters[waiterID] = continuation
            if rendezvousTimeoutTask == nil {
              rendezvousTimeoutTask = Task {
                do {
                  try await Task.sleep(for: timeout)
                } catch {
                  return
                }
                self.expireRendezvous()
              }
            }
          }
        }
      }

      func arrive(timeout: Duration) async throws {
        arrived += 1
        inFlight += 1
        maxInFlight = max(maxInFlight, inFlight)
        if arrived >= 2 {
          rendezvousComplete = true
          rendezvousTimeoutTask?.cancel()
          rendezvousTimeoutTask = nil
          resumeRendezvousWaiters(with: .success(()))
          return
        }
        if rendezvousTimedOut {
          throw WaitTimeoutError()
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
          try await self.suspendAtRendezvous(waiterID: waiterID, timeout: timeout)
        } onCancel: {
          Task { await self.cancelRendezvousWaiter(waiterID) }
        }
      }

      private func expireRendezvous() {
        guard !rendezvousComplete else { return }
        rendezvousTimedOut = true
        rendezvousTimeoutTask = nil
        resumeRendezvousWaiters(with: .failure(WaitTimeoutError()))
      }

      private func cancelRendezvousWaiter(_ id: UUID) {
        if let waiter = rendezvousWaiters.removeValue(forKey: id) {
          waiter.resume(throwing: CancellationError())
        }
        if rendezvousWaiters.isEmpty {
          rendezvousTimeoutTask?.cancel()
          rendezvousTimeoutTask = nil
        }
      }

      private func resumeRendezvousWaiters(with result: Result<Void, Error>) {
        let pending = Array(rendezvousWaiters.values)
        rendezvousWaiters.removeAll()
        for waiter in pending {
          waiter.resume(with: result)
        }
      }

      func leave() {
        inFlight -= 1
      }

      private func suspendForStickerCompletion(waiterID: UUID, timeout: Duration) async throws {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          if stickerCompleted {
            continuation.resume()
          } else if stickerWaitTimedOut {
            continuation.resume(throwing: WaitTimeoutError())
          } else if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
          } else {
            stickerWaiters[waiterID] = continuation
            if stickerTimeoutTask == nil {
              stickerTimeoutTask = Task {
                do {
                  try await Task.sleep(for: timeout)
                } catch {
                  return
                }
                self.expireStickerWait()
              }
            }
          }
        }
      }

      func waitForStickerCompletion(timeout: Duration) async throws {
        if stickerCompleted { return }
        if stickerWaitTimedOut { throw WaitTimeoutError() }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
          try await self.suspendForStickerCompletion(waiterID: waiterID, timeout: timeout)
        } onCancel: {
          Task { await self.cancelStickerWaiter(waiterID) }
        }
      }

      func markStickerCompleted() {
        stickerCompleted = true
        stickerTimeoutTask?.cancel()
        stickerTimeoutTask = nil
        resumeStickerWaiters(with: .success(()))
      }

      private func expireStickerWait() {
        guard !stickerCompleted else { return }
        stickerWaitTimedOut = true
        stickerTimeoutTask = nil
        resumeStickerWaiters(with: .failure(WaitTimeoutError()))
      }

      private func cancelStickerWaiter(_ id: UUID) {
        if let waiter = stickerWaiters.removeValue(forKey: id) {
          waiter.resume(throwing: CancellationError())
        }
        if stickerWaiters.isEmpty {
          stickerTimeoutTask?.cancel()
          stickerTimeoutTask = nil
        }
      }

      private func resumeStickerWaiters(with result: Result<Void, Error>) {
        let pending = Array(stickerWaiters.values)
        stickerWaiters.removeAll()
        for waiter in pending {
          waiter.resume(with: result)
        }
      }

      func peakInFlight() -> Int {
        maxInFlight
      }
    }

    let largeSource = try Self.makePNG(
      width: 640, height: 640, colorSpace: try #require(CGColorSpace(name: CGColorSpace.sRGB)),
      opaque: false)
    let inlineCID = Self.asset
    let stickerCID = "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
    try #require(inlineCID != stickerCID)
    let rendezvous = Rendezvous()
    let client = catalog(host: "concurrent.test")
    let item = try await client.publish(
      did: Self.did, name: "test1", alt: "Concurrent sticker", imageData: largeSource,
      sticker: true,
      uploadBlob: { data in
        try await rendezvous.arrive(timeout: .seconds(5))
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        await rendezvous.leave()
        if image.width == 128 {
          try await rendezvous.waitForStickerCompletion(timeout: .seconds(5))
          return Blob(
            ref: try ATProtoLink(cidString: inlineCID), mimeType: "image/png", size: data.count)
        }
        let blob = Blob(
          ref: try ATProtoLink(cidString: stickerCID), mimeType: "image/png", size: data.count)
        defer {
          Task { await rendezvous.markStickerCompleted() }
        }
        return blob
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    #expect(await rendezvous.peakInFlight() == 2)
    #expect(item.inlineCID == inlineCID)
    #expect(item.stickerCID == stickerCID)
    #expect(item.stickerEmbed != nil)
    #expect(item.uri == Self.uri)
  }

  @Test func stickerUploadFailureCancelsSiblingAndSkipsCreateRecord() async throws {
    struct WaitTimeoutError: Error {}

    actor FailureGate {
      private var arrived = 0
      private var firstWaiting = false
      private var firstWaitingTimedOut = false
      private var firstWaitingWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
      private var firstWaitingTimeoutTask: Task<Void, Never>?

      private var siblingCancelled = false
      private var cancelTimedOut = false
      private var cancelWaiters: [UUID: CheckedContinuation<Void, Error>] = [:]
      private var cancelTimeoutTask: Task<Void, Never>?

      private var createRecordCalled = false

      func nextRole() -> Int {
        arrived += 1
        return arrived
      }

      private func suspendUntilCancelled(waiterID: UUID, timeout: Duration) async throws {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          firstWaiting = true
          firstWaitingTimeoutTask?.cancel()
          firstWaitingTimeoutTask = nil
          resumeFirstWaitingWaiters(with: .success(()))

          if cancelTimedOut {
            continuation.resume(throwing: WaitTimeoutError())
          } else if Task.isCancelled || siblingCancelled {
            siblingCancelled = true
            continuation.resume(throwing: CancellationError())
          } else {
            cancelWaiters[waiterID] = continuation
            if cancelTimeoutTask == nil {
              cancelTimeoutTask = Task {
                do {
                  try await Task.sleep(for: timeout)
                } catch {
                  return
                }
                self.expireCancelWait()
              }
            }
          }
        }
      }

      func waitUntilCancelled(timeout: Duration) async throws {
        let waiterID = UUID()
        try await withTaskCancellationHandler {
          try await self.suspendUntilCancelled(waiterID: waiterID, timeout: timeout)
        } onCancel: {
          Task { await self.markCancelled() }
        }
      }

      private func suspendForFirstToBlock(waiterID: UUID, timeout: Duration) async throws {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          if firstWaiting {
            continuation.resume()
          } else if firstWaitingTimedOut {
            continuation.resume(throwing: WaitTimeoutError())
          } else if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
          } else {
            firstWaitingWaiters[waiterID] = continuation
            if firstWaitingTimeoutTask == nil {
              firstWaitingTimeoutTask = Task {
                do {
                  try await Task.sleep(for: timeout)
                } catch {
                  return
                }
                self.expireFirstWaiting()
              }
            }
          }
        }
      }

      func waitForFirstToBlock(timeout: Duration) async throws {
        if firstWaiting { return }
        if firstWaitingTimedOut { throw WaitTimeoutError() }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
          try await self.suspendForFirstToBlock(waiterID: waiterID, timeout: timeout)
        } onCancel: {
          Task { await self.cancelFirstWaitingWaiter(waiterID) }
        }
      }

      private func markCancelled() {
        guard !cancelTimedOut else { return }
        siblingCancelled = true
        cancelTimeoutTask?.cancel()
        cancelTimeoutTask = nil
        resumeCancelWaiters(with: .failure(CancellationError()))
      }

      private func expireCancelWait() {
        guard !siblingCancelled else { return }
        cancelTimedOut = true
        cancelTimeoutTask = nil
        resumeCancelWaiters(with: .failure(WaitTimeoutError()))
      }

      private func expireFirstWaiting() {
        guard !firstWaiting else { return }
        firstWaitingTimedOut = true
        firstWaitingTimeoutTask = nil
        resumeFirstWaitingWaiters(with: .failure(WaitTimeoutError()))
      }

      private func cancelFirstWaitingWaiter(_ id: UUID) {
        if let waiter = firstWaitingWaiters.removeValue(forKey: id) {
          waiter.resume(throwing: CancellationError())
        }
        if firstWaitingWaiters.isEmpty {
          firstWaitingTimeoutTask?.cancel()
          firstWaitingTimeoutTask = nil
        }
      }

      private func resumeFirstWaitingWaiters(with result: Result<Void, Error>) {
        let pending = Array(firstWaitingWaiters.values)
        firstWaitingWaiters.removeAll()
        for waiter in pending {
          waiter.resume(with: result)
        }
      }

      private func resumeCancelWaiters(with result: Result<Void, Error>) {
        let pending = Array(cancelWaiters.values)
        cancelWaiters.removeAll()
        for waiter in pending {
          waiter.resume(with: result)
        }
      }

      func recordCreateRecordCall() {
        createRecordCalled = true
      }

      func wasSiblingCancelled() -> Bool {
        siblingCancelled
      }

      func wasCreateRecordCalled() -> Bool {
        createRecordCalled
      }
    }

    let largeSource = try Self.makePNG(
      width: 640, height: 640, colorSpace: try #require(CGColorSpace(name: CGColorSpace.sRGB)),
      opaque: false)
    let gate = FailureGate()
    let client = catalog(host: "cancel.test")
    await #expect(throws: BluemojiError.rateLimited) {
      _ = try await client.publish(
        did: Self.did, name: "test1", alt: "Cancelled sticker", imageData: largeSource,
        sticker: true,
        uploadBlob: { data in
          if await gate.nextRole() == 1 {
            try await gate.waitUntilCancelled(timeout: .seconds(5))
            return Blob(
              ref: try ATProtoLink(cidString: Self.asset), mimeType: "image/png", size: data.count)
          }
          try await gate.waitForFirstToBlock(timeout: .seconds(5))
          throw BluemojiError.rateLimited
        },
        createRecord: { _ in
          await gate.recordCreateRecordCall()
          Issue.record("Unexpected createRecord after failed blob upload")
          return try .init(
            uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
        })
    }
    #expect(await gate.wasSiblingCancelled())
    #expect(await gate.wasCreateRecordCalled() == false)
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
      func increment() -> Int {
        value += 1
        return value
      }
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

  @Test func readCacheNegativeCachesPermanentFailuresAndOverwritesOnInsert() async throws {
    let attempts = Mutex(0)
    let cache = BluemojiReadCache<String, Int>(
      limit: 4,
      lifetime: .seconds(30),
      failureLifetime: .milliseconds(60),
      shouldCacheError: { BluemojiError.isPermanentReadFailure($0) })

    // Permanent BluemojiError values are cached until failureLifetime expires.
    await #expect(throws: BluemojiError.unavailable) {
      try await cache.value(for: "missing") {
        attempts.withLock { $0 += 1 }
        throw BluemojiError.unavailable
      }
    }
    #expect(attempts.withLock { $0 } == 1)
    #expect(cache.cachedValue(for: "missing") == nil)
    if case .failure(let error) = cache.cachedResult(for: "missing") {
      #expect(error as? BluemojiError == .unavailable)
    } else {
      Issue.record("Expected cached failure for permanent error")
    }

    await #expect(throws: BluemojiError.unavailable) {
      try await cache.value(for: "missing") {
        attempts.withLock { $0 += 1 }
        return 42
      }
    }
    #expect(attempts.withLock { $0 } == 1)

    try await Task.sleep(for: .milliseconds(90))
    let recovered = try await cache.value(for: "missing") {
      attempts.withLock { $0 += 1 }
      return 42
    }
    #expect(recovered == 42)
    #expect(attempts.withLock { $0 } == 2)

    // Transient URLError responses are never cached and retry immediately.
    let transientAttempts = Mutex(0)
    await #expect(throws: URLError.self) {
      try await cache.value(for: "transient") {
        transientAttempts.withLock { $0 += 1 }
        throw URLError(.badServerResponse)
      }
    }
    let retried = try await cache.value(for: "transient") {
      transientAttempts.withLock { $0 += 1 }
      return 7
    }
    #expect(retried == 7)
    #expect(transientAttempts.withLock { $0 } == 2)

    // CancellationError is never cached even when the predicate allows all errors.
    let permissiveCache = BluemojiReadCache<String, Int>(
      limit: 2,
      lifetime: .seconds(30),
      failureLifetime: .seconds(15),
      shouldCacheError: { _ in true })
    await #expect(throws: CancellationError.self) {
      try await permissiveCache.value(for: "cancelled") { throw CancellationError() }
    }
    let afterCancel = try await permissiveCache.value(for: "cancelled") { 11 }
    #expect(afterCancel == 11)

    // insert(_:for:) immediately overwrites a cached negative entry.
    await #expect(throws: BluemojiError.invalidImage) {
      try await cache.value(for: "overwrite") { throw BluemojiError.invalidImage }
    }
    await cache.insert(99, for: "overwrite")
    let seeded = try await cache.value(for: "overwrite") {
      Issue.record("Unexpected load after insert")
      return 0
    }
    #expect(seeded == 99)
  }

  @Test func seedUploadOverwritesCachedAssetFailure() async throws {
    let client = catalog(host: "upload.test")
    let item = try await client.item(did: Self.did, name: ":test1:")
    await #expect(throws: BluemojiError.unavailable) {
      try await client.imageData(for: item)
    }
    await client.seedUpload(item, inline: EnrichTests.samplePNG(), sticker: nil)
    let seeded = try await client.imageData(for: item)
    #expect(seeded == EnrichTests.samplePNG())
  }

  @Test func seedUploadSurvivesLateNotFoundFromInFlightLoad() async throws {
    SuspendedAssetProtocol.reset()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [SuspendedAssetProtocol.self]
    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://upload.test")!),
      session: URLSession(configuration: config))
    let item = try await client.item(did: Self.did, name: ":test1:")
    let seededBytes = EnrichTests.samplePNG()

    let inFlight = Task {
      try await client.imageData(for: item)
    }
    await SuspendedAssetProtocol.waitUntilStarted()
    await client.seedUpload(item, inline: seededBytes, sticker: nil)
    SuspendedAssetProtocol.deliverNotFound()

    await #expect(throws: BluemojiError.unavailable) {
      try await inFlight.value
    }

    let next = try await client.imageData(for: item)
    #expect(next == seededBytes)
    #expect(SuspendedAssetProtocol.requestCount == 1)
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
    for label in [
      #""labels":[{"val":"porn"}]"#, #""labels":{"values":[{"val":"porn"}]}"#,
      #""adultOnly":"false""#,
    ] {
      let source = Self.fixture.replacingOccurrences(of: #""adultOnly":false"#, with: label)
      let view = try JSONDecoder().decode(
        BlueMojiCollectionItem.ItemView.self, from: Data(source.utf8))
      #expect(BluemojiItem(view, host: BluemojiConfiguration.default.host) == nil)
      let wire = Data("{\"uri\":\"\(Self.uri)\",\"item\":\(source)}".utf8)
      #expect(BluemojiRenderer.decodeItem(wire) == nil)
    }
  }

  private static func pngHeader(width: UInt32, height: UInt32) -> Data {
    var data = EnrichTests.samplePNG()
    for (offset, value) in [(16, width), (20, height)] {
      var big = value.bigEndian
      withUnsafeBytes(of: &big) { data.replaceSubrange(offset..<(offset + 4), with: $0) }
    }
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in data[12..<29] {
      crc ^= UInt32(byte)
      for _ in 0..<8 {
        crc = (crc & 1) == 0 ? (crc >> 1) : ((crc >> 1) ^ 0xEDB8_8320)
      }
    }
    var checksum = (~crc).bigEndian
    withUnsafeBytes(of: &checksum) { data.replaceSubrange(29..<33, with: $0) }
    return data
  }

  private static func makeSampleTIFF() -> Data {
    TestFixtures.sampleImage(type: .tiff, width: 16, height: 16, red: 0.2, green: 0.6, blue: 0.3)
  }

  @Test func validationBeforeNetwork() async throws {
    let noUpload: @Sendable (Data) async throws -> Blob = { _ in
      Issue.record("Unexpected upload")
      throw BluemojiError.uploadFailed
    }
    let noCreate:
      @Sendable (ComAtprotoRepoCreateRecord.Input) async throws -> ComAtprotoRepoCreateRecord.Output =
        { _ in
          Issue.record("Unexpected create")
          throw BluemojiError.uploadFailed
        }
    await #expect(throws: BluemojiError.missingAlt) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "  \n ", imageData: EnrichTests.samplePNG(),
        sticker: false,
        uploadBlob: noUpload, createRecord: noCreate)
    }
    for alt in [String(repeating: "a", count: 1001), String(repeating: "😀", count: 751)] {
      await #expect(throws: BluemojiError.altTooLong) {
        try await catalog().publish(
          did: Self.did, name: "test1", alt: alt, imageData: EnrichTests.samplePNG(),
          sticker: false,
          uploadBlob: noUpload, createRecord: noCreate)
      }
    }
    for name in ["", "a:b", "ab--cd", ".bad", "bad-", String(repeating: "a", count: 65)] {
      #expect(throws: BluemojiError.self) { try BluemojiCatalog.alias(name) }
    }
    await #expect(throws: BluemojiError.invalidImage) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image", imageData: Data(), sticker: false,
        uploadBlob: noUpload, createRecord: noCreate)
    }
    for imageData in [
      Self.pngHeader(width: 8193, height: 1), Self.pngHeader(width: 8000, height: 8000),
    ] {
      await #expect(throws: BluemojiError.tooLarge) {
        try await catalog().publish(
          did: Self.did, name: "test1", alt: "image", imageData: imageData, sticker: true,
          uploadBlob: noUpload, createRecord: noCreate)
      }
    }
    let tiff = Self.makeSampleTIFF()
    await #expect(throws: BluemojiError.invalidImage) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image", imageData: tiff, sticker: false,
        uploadBlob: noUpload, createRecord: noCreate)
    }
  }
  @Test func defaultSessionIsIsolated() async {
    let defaultCatalog = BluemojiCatalog()
    let defaultRenderer = BluemojiRenderer()
    let rendererSession = await defaultRenderer.session
    #expect(defaultCatalog.session === BluemojiTransport.defaultSession)
    #expect(rendererSession === BluemojiTransport.defaultSession)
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
        try config.requestURL(
          "blue.moji.collection.getItem", ["repo": Self.did, "name": ":test1:"])
      }
      let badCatalog = BluemojiCatalog(configuration: config, session: validClient.session)
      await #expect(throws: BluemojiError.unavailable) {
        try await badCatalog.item(did: Self.did, name: ":test1:")
      }
      await #expect(throws: BluemojiError.unavailable) {
        try await badCatalog.imageData(for: validItem)
      }
      await #expect(throws: BluemojiError.unavailable) {
        try await badCatalog.rasterData(
          badHost.appending(path: "img"), expectedCID: Self.asset, sticker: false)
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
        for waiter in waiters {
          waiter.resume()
        }
      }

      func waitUntilStarted() async {
        if started { return }
        await withCheckedContinuation { startWaiters.append($0) }
      }

      private func waitForReleaseBody() async throws {
        try await withCheckedThrowingContinuation {
          (continuation: CheckedContinuation<Void, Error>) in
          if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
          } else {
            releaseWaiters.append(continuation)
          }
        }
      }

      func waitForRelease() async throws {
        try await withTaskCancellationHandler {
          try await self.waitForReleaseBody()
        } onCancel: {
          Task { await self.markCancelled() }
        }
      }

      func release() {
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
          waiter.resume()
        }
      }

      func markCancelled() {
        cancelled = true
        let waiters = releaseWaiters
        releaseWaiters.removeAll()
        for waiter in waiters {
          waiter.resume(throwing: CancellationError())
        }
        let cWaiters = cancelWaiters
        cancelWaiters.removeAll()
        for waiter in cWaiters {
          waiter.resume()
        }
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

  @Test func cidv1MultihashValidation() {
    let png = EnrichTests.samplePNG()
    #expect(BluemojiMediaValidation.matchesCID(png, expectedCID: Self.asset))
    #expect(!BluemojiMediaValidation.matchesCID(Self.tamperedPNG, expectedCID: Self.asset))
    // Reject non-raw (dag-cbor) CIDs, uppercase, padding, non-'b' prefix, and non-canonical lengths.
    let invalidCIDs = [
      Self.cid,
      Self.asset.uppercased(),
      "B" + Self.asset.dropFirst(),
      Self.asset + "==",
      Self.asset + "a",
      String(Self.asset.dropLast()),
      "",
    ]
    for invalid in invalidCIDs {
      #expect(BluemojiMediaValidation.sha256Digest(fromCID: invalid) == nil)
      #expect(!BluemojiMediaValidation.matchesCID(png, expectedCID: invalid))
    }
  }

  @Test func pathSegmentAndAssetURLValidation() {
    let host = URL(string: "https://example.test")!
    #expect(BluemojiMediaValidation.isValidPathSegment(Self.did))
    #expect(BluemojiMediaValidation.isValidPathSegment("did:web:example.com"))
    #expect(BluemojiMediaValidation.isValidPathSegment(Self.asset))
    #expect(BluemojiMediaValidation.assetURL(host: host, did: Self.did, cid: Self.asset) != nil)

    for bad in ["", ".", "..", "a/b", "a\\b", "a%2Fb", "a%2fb", "%2e%2e", "a b", "a?x=1", "a#frag"]
    {
      #expect(!BluemojiMediaValidation.isValidPathSegment(bad))
      #expect(BluemojiMediaValidation.assetURL(host: host, did: bad, cid: Self.asset) == nil)
      #expect(BluemojiMediaValidation.assetURL(host: host, did: Self.did, cid: bad) == nil)
    }

    let validURL = URL(string: "https://example.test/img/\(Self.did)/\(Self.asset)")!
    #expect(
      BluemojiMediaValidation.isValidAssetURL(
        validURL, host: host, did: Self.did, expectedCID: Self.asset))

    let invalidURLs = [
      URL(string: "https://example.test/other/\(Self.did)/\(Self.asset)")!,
      URL(string: "https://example.test/prefix/img/\(Self.did)/\(Self.asset)")!,
      URL(string: "https://example.test/img/\(Self.did)/\(Self.asset)/extra")!,
      URL(string: "https://example.test/img/\(Self.did)/\(Self.asset)/")!,
      URL(string: "https://example.test/img/\(Self.did)/\(Self.asset)?foo=1")!,
      URL(string: "https://other.test/img/\(Self.did)/\(Self.asset)")!,
    ]
    for url in invalidURLs {
      #expect(
        !BluemojiMediaValidation.isValidAssetURL(
          url, host: host, did: Self.did, expectedCID: Self.asset))
    }
  }

  @Test func imageDataRejectsTamperedCIDAndDisallowedMedia() async throws {
    for host in ["tampered.test", "html.test", "svg.test", "nomime.test", "jpeg.test", "tiff.test"]
    {
      let client = catalog(host: host)
      let item = try await client.item(did: Self.did, name: ":test1:")
      await #expect(throws: BluemojiError.invalidImage) {
        try await client.imageData(for: item, sticker: false)
      }
      await #expect(throws: BluemojiError.invalidImage) {
        try await client.imageData(for: item, sticker: true)
      }
    }

    let parameterized = catalog(host: "mimeparams.test")
    let validItem = try await parameterized.item(did: Self.did, name: ":test1:")
    let data = try await parameterized.imageData(for: validItem, sticker: false)
    #expect(data == EnrichTests.samplePNG())
  }

  @Test func imageDataRejectsInvalidURLPaths() async throws {
    let client = catalog()
    let item = try await client.item(did: Self.did, name: ":test1:")
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let encoded = String(decoding: try encoder.encode(item), as: UTF8.self)
    for badHost in ["https://example.test/prefix", "https://example.test/other/path"] {
      let mutated = encoded.replacingOccurrences(of: "https://example.test", with: badHost)
      #expect(mutated != encoded)
      let tamperedItem = try JSONDecoder().decode(BluemojiItem.self, from: Data(mutated.utf8))
      await #expect(throws: BluemojiError.unavailable) {
        try await client.imageData(for: tamperedItem, sticker: false)
      }
      await #expect(throws: BluemojiError.unavailable) {
        try await client.imageData(for: tamperedItem, sticker: true)
      }
    }
  }

  @Test func strongRefValidationHelperRejectsInvalidReferences() throws {
    let valid = try ComAtprotoRepoStrongRef(
      uri: ATProtocolURI(uriString: Self.uri),
      cid: CIDString(cidString: Self.cid))
    #expect(valid.isValidBluemojiItem(for: Self.did))
    #expect(!valid.isValidBluemojiItem(for: "did:plc:4prkargawaafljpw576fztej"))

    let wrongCollection = try ComAtprotoRepoStrongRef(
      uri: ATProtocolURI(uriString: "at://\(Self.did)/app.bsky.feed.post/test1"),
      cid: CIDString(cidString: Self.cid))
    #expect(!wrongCollection.isValidBluemojiItem(for: Self.did))
  }

  @Test func listEndpointsPreserveLargerMetadataBudget() async throws {
    #expect(BluemojiCatalog.maximumMetadataBytes == 2_000_000)
    #expect(BluemojiCatalog.maximumVerificationBytes == 65_536)
    let client = catalog(host: "large-list.test")
    let searchPage = try await client.search(query: "a+b&c %2B", cursor: "n+2=")
    #expect(searchPage.items.map(\.name) == [":test1:"])
    let collectionPage = try await client.collection(repo: Self.did, cursor: "n+2=")
    #expect(collectionPage.items.map(\.name) == [":test1:"])
  }

  @Test func chunkedDownloadStreamsAndEnforcesSizeLimit() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ChunkedDownloadProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://chunked.test")!),
      session: session)

    let png = EnrichTests.samplePNG()
    let downloadedPNG = try await client.download(
      URL(string: "https://chunked.test/chunked-png")!,
      maximumBytes: png.count,
      allowedContentTypes: BluemojiMediaValidation.allowedRasterContentTypes)
    #expect(downloadedPNG == png)

    let exact = try await client.download(
      URL(string: "https://chunked.test/exact-limit")!,
      maximumBytes: 128)
    #expect(exact.count == 128)

    await #expect(throws: BluemojiError.tooLarge) {
      try await client.download(
        URL(string: "https://chunked.test/oversize-header")!,
        maximumBytes: 100)
    }
    await #expect(throws: BluemojiError.tooLarge) {
      try await client.download(
        URL(string: "https://chunked.test/oversize-chunks")!,
        maximumBytes: 100)
    }

    for statusPath in ["/status-400", "/status-404", "/status-410"] {
      await #expect(throws: BluemojiError.unavailable) {
        try await client.download(
          URL(string: "https://chunked.test\(statusPath)")!,
          maximumBytes: 1024)
      }
    }
    await #expect(throws: URLError.self) {
      try await client.download(
        URL(string: "https://chunked.test/status-500")!,
        maximumBytes: 1024)
    }
    await #expect(throws: BluemojiError.invalidImage) {
      try await client.download(
        URL(string: "https://chunked.test/bad-mime")!,
        maximumBytes: 1024,
        allowedContentTypes: BluemojiMediaValidation.allowedRasterContentTypes)
    }
  }

  @Test func chunkedDownloadCancelsInFlightTask() async throws {
    HoldChunkedDownloadProtocol.reset()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [HoldChunkedDownloadProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      HoldChunkedDownloadProtocol.reset()
    }
    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://chunked.test")!),
      session: session)

    let downloadTask = Task {
      try await client.download(
        URL(string: "https://chunked.test/hold")!,
        maximumBytes: 1024,
        allowedContentTypes: BluemojiMediaValidation.allowedRasterContentTypes)
    }
    while HoldChunkedDownloadProtocol.started.withLock({ $0 }) == 0 {
      try await Task.sleep(for: .milliseconds(5))
    }

    downloadTask.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await downloadTask.value
    }

    var attempts = 0
    while HoldChunkedDownloadProtocol.stopped.withLock({ $0 }) == 0, attempts < 200 {
      try await Task.sleep(for: .milliseconds(5))
      attempts += 1
    }
    #expect(HoldChunkedDownloadProtocol.stopped.withLock { $0 } >= 1)
  }

  @Test func chunkedDownloadRejectsCompletionWithoutAcceptedResponse() async throws {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [ChunkedDownloadProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://chunked.test")!),
      session: session)

    for path in ["/no-response", "/data-without-response", "/non-http-response"] {
      await #expect {
        _ = try await client.download(
          URL(string: "https://chunked.test\(path)")!,
          maximumBytes: 1024)
      } throws: { error in
        (error as? URLError)?.code == .badServerResponse
      }
    }
  }
}
