import CoreGraphics
import Dispatch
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

private final class CustomSessionRedirectProtocol: URLProtocol {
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

private final class CacheableResponseProtocol: URLProtocol {
  struct ObservedRequest: Sendable {
    let url: URL
    let ignoresLocalCache: Bool
  }

  static let observedRequests = Mutex<[ObservedRequest]>([])

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    Self.observedRequests.withLock {
      $0.append(
        ObservedRequest(
          url: url,
          ignoresLocalCache: request.cachePolicy == .reloadIgnoringLocalCacheData))
    }
    let (status, data, baseHeaders) = BluemojiCatalogTests.response(url)
    var headers = baseHeaders ?? [:]
    headers["Cache-Control"] = "public, max-age=3600"
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private final class CookieGuardProtocol: URLProtocol {
  struct ObservedRequest: Sendable {
    let url: URL
    let httpShouldHandleCookies: Bool
    let cookieHeader: String?
  }

  static let observedRequests = Mutex<[ObservedRequest]>([])

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    Self.observedRequests.withLock {
      $0.append(
        ObservedRequest(
          url: url,
          httpShouldHandleCookies: request.httpShouldHandleCookies,
          cookieHeader: request.value(forHTTPHeaderField: "Cookie")))
    }
    let (status, data, baseHeaders) = BluemojiCatalogTests.response(url)
    var headers = baseHeaders ?? [:]
    headers["Set-Cookie"] = "tracking=leaked; Path=/; Secure"
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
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
    case "/status-429":
      let response = HTTPURLResponse(
        url: url, statusCode: 429, httpVersion: nil, headerFields: nil)!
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

private final class RenditionProtocol: BaseStubURLProtocol {
  static let requestedPaths = Mutex<[String]>([])

  static func reset() {
    requestedPaths.withLock { $0.removeAll() }
  }

  override func response(for request: URLRequest) -> (Int, Data, [String: String]?)? {
    guard let url = request.url else { return nil }
    Self.requestedPaths.withLock { $0.append(url.path) }
    switch url.lastPathComponent {
    case "blue.moji.collection.getItem":
      let pngBlob = """
        {"ref":{"$link":"\(BluemojiCatalogTests.asset)"},"size":\(EnrichTests.samplePNG().count),\
        "$type":"blob","mimeType":"image/png"}
        """
      let webpBlob = """
        {"ref":{"$link":"\(EnrichTests.webpCID)"},"size":\(EnrichTests.sampleWebPData.count),\
        "$type":"blob","mimeType":"image/webp"}
        """
      let body = """
        {"uri":"\(BluemojiCatalogTests.uri)","item":{\
        "uri":"\(BluemojiCatalogTests.uri)","did":"\(BluemojiCatalogTests.did)",\
        "name":":test1:","cid":"\(BluemojiCatalogTests.cid)","adultOnly":false,\
        "formats":{"$type":"blue.moji.collection.item#formats_v1",\
        "png_128":\(pngBlob),"webp_128":\(webpBlob)},\
        "stickerFormats":{"$type":"blue.moji.collection.item#stickerFormats_v0",\
        "png_512":\(pngBlob),"webp_512":\(webpBlob)}}}
        """
      return (200, Data(body.utf8), ["Content-Type": "application/json"])
    case EnrichTests.webpCID:
      return (200, EnrichTests.sampleWebPData, ["Content-Type": "image/webp"])
    case BluemojiCatalogTests.asset:
      return (200, EnrichTests.samplePNG(), ["Content-Type": "image/png"])
    default:
      return (404, Data(), nil)
    }
  }
}

private final class SearchQueryCaptureProtocol: BaseStubURLProtocol {
  static let capturedQueries = Mutex<[String]>([])

  static func reset() {
    capturedQueries.withLock { $0.removeAll() }
  }

  override func response(for request: URLRequest) -> (Int, Data, [String: String]?)? {
    guard let url = request.url,
      url.lastPathComponent == "blue.moji.collection.searchItems"
    else { return nil }
    let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
    let query = components?.queryItems?.first { $0.name == "q" }?.value ?? ""
    Self.capturedQueries.withLock { $0.append(query) }
    return (200, Data("{\"items\":[]}".utf8), nil)
  }
}

private final class StatusReadProtocol: BaseStubURLProtocol {
  static let requestCounts = Mutex<[String: Int]>([:])

  static func reset() {
    requestCounts.withLock { $0.removeAll() }
  }

  static func count(for key: String) -> Int {
    requestCounts.withLock { $0[key, default: 0] }
  }

  override func response(for request: URLRequest) -> (Int, Data, [String: String]?)? {
    guard let url = request.url, let host = url.host else { return nil }
    let key = "\(host)/\(url.lastPathComponent)"
    Self.requestCounts.withLock { $0[key, default: 0] += 1 }
    let prefix = "status-"
    let suffix = ".test"
    guard host.hasPrefix(prefix), host.hasSuffix(suffix),
      let code = Int(host.dropFirst(prefix.count).dropLast(suffix.count))
    else { return (500, Data(), nil) }
    return (code, Data(), nil)
  }
}

private final class TrendingSlidingWindowURLProtocol: URLProtocol {
  private struct Box: @unchecked Sendable {
    let proto: TrendingSlidingWindowURLProtocol
  }

  private struct State: Sendable {
    var heldKey: String?
    var heldProtocol: Box?
    var heldStarted = false
    var inFlight = 0
    var maxInFlight = 0
    var completedKeys: Set<String> = []
  }

  private static let state = Mutex(State())
  private let stopped = Mutex(false)
  private let activeGetItem = Mutex(false)

  static func reset(heldKey: String?) {
    state.withLock { state in
      state.heldKey = heldKey
      state.heldProtocol = nil
      state.heldStarted = false
      state.inFlight = 0
      state.maxInFlight = 0
      state.completedKeys.removeAll()
    }
  }

  static func snapshot() -> (heldStarted: Bool, maxInFlight: Int, completedKeys: Set<String>) {
    state.withLock { state in
      (state.heldStarted, state.maxInFlight, state.completedKeys)
    }
  }

  static func deliverHeld() {
    let target: (Box, String)? = state.withLock { state in
      guard let held = state.heldProtocol, let key = state.heldKey else { return nil }
      state.heldProtocol = nil
      state.inFlight = max(0, state.inFlight - 1)
      state.completedKeys.insert(key)
      return (held, key)
    }
    if let (box, key) = target {
      box.proto.activeGetItem.withLock { $0 = false }
      box.proto.deliverGetItem(key: key)
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if url.lastPathComponent == "blue.moji.feed.getTrending" {
      let rows = (1...6).map { index in
        let key = "t\(index)"
        let itemURI = "at://\(BluemojiCatalogTests.did)/blue.moji.collection.item/\(key)"
        return """
          {"count":\(10 - index),"emoji":{"uri":"\(itemURI)","cid":"\(BluemojiCatalogTests.cid)",\
          "name":":\(key):","formats":{"$type":"blue.moji.richtext.facet#formats_v1",\
          "png_128":"\(BluemojiCatalogTests.asset)"}}}
          """
      }.joined(separator: ",")
      let data = Data("{\"period\":\"week\",\"items\":[\(rows)]}".utf8)
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil,
        headerFields: ["Content-Type": "application/json"])!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocol(self, didLoad: data)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    guard url.lastPathComponent == "blue.moji.collection.getItem" else {
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!
      client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
      client?.urlProtocolDidFinishLoading(self)
      return
    }
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let key = query.first(where: { $0.name == "name" })?.value ?? ""
    let shouldHold = Self.state.withLock { state -> Bool in
      state.inFlight += 1
      state.maxInFlight = max(state.maxInFlight, state.inFlight)
      if state.heldKey == key {
        state.heldProtocol = Box(proto: self)
        state.heldStarted = true
        return true
      }
      state.inFlight = max(0, state.inFlight - 1)
      state.completedKeys.insert(key)
      return false
    }
    if shouldHold {
      activeGetItem.withLock { $0 = true }
      return
    }
    deliverGetItem(key: key)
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

  private func deliverGetItem(key: String) {
    guard !stopped.withLock({ $0 }), let url = request.url else { return }
    let response = HTTPURLResponse(
      url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(
      self, didLoad: EnrichTests.getItemJSON(name: ":\(key):", recordKey: key, adult: false))
    client?.urlProtocolDidFinishLoading(self)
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
      if url.host == "unindexed.test" { return (404, Data(), nil) }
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
      if url.host == "mismatched-ref.test", query("repo") == did, query("name") == "nagi_legacy" {
        return (200, EnrichTests.getItemJSON(adult: false), ["Content-Type": "application/json"])
      }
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
      case "upload.test", "unindexed.test":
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

  @Test func historicalKeyAndStrongReference() async throws {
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
    let client = catalog(host: "mismatched-ref.test")
    #expect(await client.verify(did: claim.did, name: claim.name, record: claim.record) == nil)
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

    // An impossibly small budget throws encodedImageTooLarge after hitting the floor.
    #expect(throws: BluemojiError.encodedImageTooLarge(limitBytes: 512)) {
      _ = try BluemojiCatalog.png(source, edge: 128, minimumEdge: 32, limit: 512)
    }
  }

  private static func makeNoisyPNG(
    width: Int, height: Int, seed initialSeed: UInt32, transparentPixels: Set<Int> = []
  ) throws -> Data {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let canvas = try #require(
      CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8,
        bytesPerRow: width * 4, space: space, bitmapInfo: format))
    let pixels = try #require(canvas.data).assumingMemoryBound(to: UInt8.self)
    var seed = initialSeed
    for pixel in 0..<(width * height) {
      if transparentPixels.contains(pixel) {
        for channel in 0..<4 {
          pixels[4 * pixel + channel] = 0
        }
        continue
      }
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
    return raw as Data
  }

  @Test func opaqueRGBAMultiPassStepDownStripsAlphaAndSelectsLargestEdge() throws {
    let inlineCandidates = BluemojiCatalog.candidateEdges(from: 128, floor: 32)
    #expect(inlineCandidates == [112, 96, 80, 72, 64, 56, 48, 40, 32])
    let stickerCandidates = BluemojiCatalog.candidateEdges(from: 512, floor: 64)
    #expect(
      stickerCandidates == [432, 368, 312, 264, 224, 192, 160, 136, 112, 96, 80, 72, 64])

    let raw = try Self.makeNoisyPNG(width: 128, height: 128, seed: 1337)
    let source = try #require(CGImageSourceCreateWithData(raw as CFData, nil))

    let limit = 16_000
    let adapted = try BluemojiCatalog.png(source, edge: 128, minimumEdge: 32, limit: limit)
    #expect(adapted.count <= limit)
    let adaptedSource = try #require(CGImageSourceCreateWithData(adapted as CFData, nil))
    let adaptedProps =
      CGImageSourceCopyPropertiesAtIndex(adaptedSource, 0, nil) as? [CFString: Any]
    let adaptedImage = try #require(CGImageSourceCreateImageAtIndex(adaptedSource, 0, nil))
    #expect(inlineCandidates.contains(adaptedImage.width))
    #expect((adaptedProps?[kCGImagePropertyHasAlpha] as? Bool) != true)
    #expect(
      [CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(adaptedImage.alphaInfo))

    // Verify step-down chose the largest fitting candidate edge.
    if let chosenIndex = inlineCandidates.firstIndex(of: adaptedImage.width), chosenIndex > 0 {
      for largerEdge in inlineCandidates[..<chosenIndex] {
        #expect(throws: BluemojiError.encodedImageTooLarge(limitBytes: limit)) {
          _ = try BluemojiCatalog.png(
            source, edge: largerEdge, minimumEdge: largerEdge, limit: limit)
        }
      }
    }
  }

  @Test func stepDownSelectsLargestFittingCandidateOnNonmonotonicSizes() throws {
    // Reproduces the non-monotonic PNG size progression where 80px fits (752 bytes),
    // 72px exceeds the budget (857 bytes), and 64px fits (726 bytes).
    let nonmonotonicSizes: [Int: Int] = [
      80: 752,
      72: 857,
      64: 726,
    ]
    var evaluated = [Int]()
    let selected = try BluemojiCatalog.selectLargestFittingPNG(
      target: 510,
      floor: 64,
      limit: 752,
      render: { edge in
        evaluated.append(edge)
        let size = nonmonotonicSizes[edge] ?? 1000
        return Data(repeating: UInt8(edge & 0xFF), count: size)
      })
    #expect(selected.count == 752)
    #expect(evaluated.last == 80)
    #expect(evaluated == [510, 432, 368, 312, 264, 224, 192, 160, 136, 112, 96, 80])

    // A fitting candidate above an oversized floor must still be selected instead of
    // throwing BluemojiError.tooLarge.
    let oversizedFloorSizes: [Int: Int] = [
      80: 752,
      72: 857,
      64: 900,
    ]
    var oversizedFloorEvaluated = [Int]()
    let aboveOversizedFloor = try BluemojiCatalog.selectLargestFittingPNG(
      target: 510,
      floor: 64,
      limit: 752,
      render: { edge in
        oversizedFloorEvaluated.append(edge)
        let size = oversizedFloorSizes[edge] ?? 1000
        return Data(repeating: UInt8(edge & 0xFF), count: size)
      })
    #expect(aboveOversizedFloor.count == 752)
    #expect(oversizedFloorEvaluated.last == 80)

    // With multiple non-monotonic dips, the largest fitting candidate is chosen first.
    let multiDipSizes: [Int: Int] = [
      128: 900,
      112: 480,
      96: 700,
      80: 450,
      72: 600,
      32: 650,
    ]
    var multiDipEvaluated = [Int]()
    let largestDip = try BluemojiCatalog.selectLargestFittingPNG(
      target: 128,
      floor: 32,
      limit: 500,
      render: { edge in
        multiDipEvaluated.append(edge)
        let size = multiDipSizes[edge] ?? 700
        return Data(repeating: UInt8(edge & 0xFF), count: size)
      })
    #expect(largestDip.count == 480)
    #expect(multiDipEvaluated == [128, 112])

    // When every candidate including the floor exceeds the budget, throws tooLarge
    // only after checking all candidates down to the floor.
    var allOversizedEvaluated = [Int]()
    #expect(throws: BluemojiError.encodedImageTooLarge(limitBytes: 500)) {
      _ = try BluemojiCatalog.selectLargestFittingPNG(
        target: 128,
        floor: 32,
        limit: 500,
        render: { edge in
          allOversizedEvaluated.append(edge)
          return Data(repeating: 0, count: 501)
        })
    }
    #expect(allOversizedEvaluated == [128, 112, 96, 80, 72, 64, 56, 48, 40, 32])
  }

  @Test func stepDownExactFloorFitAndFloorFailureThrowsTooLarge() throws {
    let raw = try Self.makeNoisyPNG(width: 128, height: 128, seed: 2025)
    let source = try #require(CGImageSourceCreateWithData(raw as CFData, nil))
    let decoded = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))

    let floorData = try BluemojiCatalog.png(
      from: decoded, edge: 32, minimumEdge: 32, limit: 128_000, isOpaque: true)
    let floorBytes = floorData.count
    try #require(floorBytes > 1)

    // Budget matching the exact floor size succeeds.
    let exactFit = try BluemojiCatalog.png(
      from: decoded, edge: 128, minimumEdge: 32, limit: floorBytes, isOpaque: true)
    #expect(exactFit.count <= floorBytes)
    let fitSource = try #require(CGImageSourceCreateWithData(exactFit as CFData, nil))
    let fitImage = try #require(CGImageSourceCreateImageAtIndex(fitSource, 0, nil))
    #expect(fitImage.width >= 32)

    // One byte below the floor size fails with BluemojiError.tooLarge.
    #expect(throws: BluemojiError.encodedImageTooLarge(limitBytes: floorBytes - 1)) {
      _ = try BluemojiCatalog.png(
        from: decoded, edge: 128, minimumEdge: 32, limit: floorBytes - 1, isOpaque: true)
    }
    #expect(throws: BluemojiError.encodedImageTooLarge(limitBytes: floorBytes - 1)) {
      _ = try BluemojiCatalog.png(
        from: decoded, edge: 32, minimumEdge: 32, limit: floorBytes - 1, isOpaque: true)
    }
  }

  @Test func stickerConcurrentEncodingRunsInParallelAndPreservesConsistentOpacity() async throws {
    let opaqueNoisy = try Self.makeNoisyPNG(width: 512, height: 512, seed: 77)
    let state = Mutex<(active: Int, maxActive: Int, timedOut: Bool)>((0, 0, false))
    let rendezvousDone = Mutex(false)
    let bothEntered = DispatchSemaphore(value: 0)
    defer {
      bothEntered.signal()
      bothEntered.signal()
    }

    let (small, largeOptional) = try await BluemojiCatalog.prepareRenditions(
      imageData: opaqueNoisy,
      sticker: true,
      onBeforePass: {
        let shouldWait = rendezvousDone.withLock { done -> Bool in
          !done
        }
        guard shouldWait else { return }
        let current = state.withLock { value -> Int in
          value.active += 1
          if value.active > value.maxActive {
            value.maxActive = value.active
          }
          return value.active
        }
        defer { state.withLock { $0.active -= 1 } }
        if current >= 2 {
          rendezvousDone.withLock { $0 = true }
          bothEntered.signal()
          return
        }
        if bothEntered.wait(timeout: .now() + .seconds(5)) == .success {
          bothEntered.signal()
        } else {
          state.withLock { $0.timedOut = true }
        }
      })

    let snapshot = state.withLock { $0 }
    #expect(!snapshot.timedOut)
    #expect(snapshot.maxActive >= 2)

    let large = try #require(largeOptional)
    #expect(small.count <= 128_000)
    #expect(large.count <= 512_000)
    for data in [small, large] {
      let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
      let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
      #expect((props?[kCGImagePropertyHasAlpha] as? Bool) != true)
      #expect([CGImageAlphaInfo.none, .noneSkipFirst, .noneSkipLast].contains(image.alphaInfo))
    }

    // A single transparent pixel in the decoded image preserves alpha across both renditions.
    let singleTransparentPixel = try Self.makeNoisyPNG(
      width: 512, height: 512, seed: 88, transparentPixels: [0])
    let sentBox = Mutex<[Data]>([])
    let client = catalog(host: "concurrent-sticker.test")
    _ = try await client.publish(
      did: Self.did, name: "test1", alt: "Single transparent pixel",
      imageData: singleTransparentPixel, sticker: true,
      uploadBlob: { data in
        let count = sentBox.withLock { list in
          list.append(data)
          return list.count
        }
        let cid =
          count == 1
          ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let sent = sentBox.withLock { $0 }
    try #require(sent.count == 2)
    #expect(sent.allSatisfy { $0.count <= 512_000 })
    #expect(sent.contains { $0.count <= 128_000 })
    for data in sent {
      let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
      let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
      #expect((props?[kCGImagePropertyHasAlpha] as? Bool) == true)
    }
  }

  @Test func uploadEncodingCancelsCooperatively() async throws {
    let noisy = try Self.makeNoisyPNG(width: 512, height: 512, seed: 314)
    let client = catalog(host: "cancel-upload.test")

    // Pre-cancelled task exits with CancellationError before any network call.
    let preCancelled = Task {
      while !Task.isCancelled {
        await Task.yield()
      }
      return try await client.publish(
        did: Self.did, name: "test1", alt: "Cancelled", imageData: noisy, sticker: true,
        uploadBlob: { _ in
          Issue.record("Unexpected uploadBlob on cancelled task")
          throw BluemojiError.uploadFailed
        },
        createRecord: { _ in
          Issue.record("Unexpected createRecord on cancelled task")
          throw BluemojiError.uploadFailed
        })
    }
    preCancelled.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await preCancelled.value
    }

    // In-flight cancellation during off-pool encoding stops between passes.
    let enteredFirstPass = Mutex(false)
    let passCount = Mutex(0)
    let releasePass = DispatchSemaphore(value: 0)
    defer { releasePass.signal() }

    let inFlight = Task {
      try await BluemojiCatalog.prepareRenditions(
        imageData: noisy,
        sticker: true,
        onBeforePass: {
          let isFirst = passCount.withLock { count -> Bool in
            count += 1
            return count == 1
          }
          if isFirst {
            enteredFirstPass.withLock { $0 = true }
            _ = releasePass.wait(timeout: .now() + .seconds(5))
          }
        })
    }

    while !enteredFirstPass.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(5))
    }
    inFlight.cancel()
    releasePass.signal()

    await #expect(throws: CancellationError.self) {
      _ = try await inFlight.value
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
    let rateLimited = try #require(BluemojiError.rateLimited.errorDescription)
    #expect(!rateLimited.isEmpty)
    #expect(!rateLimited.localizedCaseInsensitiveContains("upload"))
    let detailed = try #require(
      BluemojiError.serverError(statusCode: 503, reason: "Maintenance").errorDescription)
    #expect(detailed.contains("503"))
    #expect(detailed.contains("Maintenance"))
    #expect(!detailed.localizedCaseInsensitiveContains("create"))
    let bare = try #require(
      BluemojiError.serverError(statusCode: 500, reason: nil).errorDescription)
    #expect(bare.contains("500"))
    #expect(!bare.contains(":"))
    #expect(!bare.localizedCaseInsensitiveContains("create"))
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
    await #expect(throws: BluemojiError.rateLimited) { try await throttled.search(query: "") }
    let removed = try await catalog(host: "removed.test").search(query: "")
    #expect(removed.items.isEmpty)
  }

  @Test func trendingHydratesThroughSlidingWindowAndPreservesOrder() async throws {
    TrendingSlidingWindowURLProtocol.reset(heldKey: "t1")
    let config = URLSessionConfiguration.ephemeral
    config.httpMaximumConnectionsPerHost = 6
    config.protocolClasses = [TrendingSlidingWindowURLProtocol.self]
    let session = URLSession(configuration: config)
    defer {
      session.invalidateAndCancel()
      TrendingSlidingWindowURLProtocol.reset(heldKey: nil)
    }

    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://trending-window.test")!),
      session: session)

    let trendingTask = Task {
      try await client.search(query: "")
    }

    var attempts = 0
    while attempts < 400 {
      let snapshot = TrendingSlidingWindowURLProtocol.snapshot()
      if snapshot.heldStarted,
        snapshot.completedKeys.contains("t5"),
        snapshot.completedKeys.contains("t6")
      {
        break
      }
      try await Task.sleep(for: .milliseconds(5))
      attempts += 1
    }

    let midSnapshot = TrendingSlidingWindowURLProtocol.snapshot()
    #expect(midSnapshot.heldStarted)
    #expect(midSnapshot.completedKeys.contains("t5"))
    #expect(midSnapshot.completedKeys.contains("t6"))
    #expect(midSnapshot.maxInFlight <= 4)

    TrendingSlidingWindowURLProtocol.deliverHeld()
    let page = try await trendingTask.value
    #expect(page.items.map(\.name) == [":t1:", ":t2:", ":t3:", ":t4:", ":t5:", ":t6:"])
    #expect(TrendingSlidingWindowURLProtocol.snapshot().maxInFlight <= 4)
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

    // Transient URLError and non-permanent BluemojiError responses are never cached.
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

    for (key, transientError) in [
      ("rate-limited", BluemojiError.rateLimited),
      ("server-500", BluemojiError.serverError(statusCode: 500, reason: nil)),
      ("server-400", BluemojiError.serverError(statusCode: 400, reason: nil)),
    ] {
      #expect(!BluemojiError.isPermanentReadFailure(transientError))
      let count = Mutex(0)
      await #expect(throws: transientError) {
        try await cache.value(for: key) {
          count.withLock { $0 += 1 }
          throw transientError
        }
      }
      let recovered = try await cache.value(for: key) {
        count.withLock { $0 += 1 }
        return 19
      }
      #expect(recovered == 19)
      #expect(count.withLock { $0 } == 2)
    }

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

  private static func makeSolidImage(red: CGFloat, green: CGFloat, blue: CGFloat) throws -> CGImage
  {
    let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    let context = try #require(
      CGContext(
        data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 0, space: space,
        bitmapInfo: format))
    context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
    return try #require(context.makeImage())
  }

  private static func makeTwoFrameGIF() throws -> Data {
    let out = NSMutableData()
    let dest = try #require(
      CGImageDestinationCreateWithData(out, UTType.gif.identifier as CFString, 2, nil))
    let gifProps =
      [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary
    CGImageDestinationSetProperties(dest, gifProps)
    let frameProps =
      [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary
    CGImageDestinationAddImage(
      dest, try makeSolidImage(red: 1, green: 0, blue: 0), frameProps)
    CGImageDestinationAddImage(
      dest, try makeSolidImage(red: 0, green: 1, blue: 0), frameProps)
    try #require(CGImageDestinationFinalize(dest))
    return out as Data
  }

  private static func makeTwoFrameAPNG() throws -> Data {
    let out = NSMutableData()
    let dest = try #require(
      CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 2, nil))
    let pngProps =
      [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGLoopCount: 0]] as CFDictionary
    CGImageDestinationSetProperties(dest, pngProps)
    let frameProps =
      [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGDelayTime: 0.1]] as CFDictionary
    CGImageDestinationAddImage(
      dest, try makeSolidImage(red: 1, green: 0, blue: 0), frameProps)
    CGImageDestinationAddImage(
      dest, try makeSolidImage(red: 0, green: 1, blue: 0), frameProps)
    try #require(CGImageDestinationFinalize(dest))
    return out as Data
  }

  private static func makeTwoFrameWebP() throws -> Data {
    // 16×16 lossless animated WebP with 2 frames: frame 0 solid red, frame 1 solid green.
    let base64 = [
      "UklGRoQAAABXRUJQVlA4WAoAAAACAAAADwAADwAAQU5JTQYAAAAAAAAAAABBTk1G",
      "KAAAAAAAAAAAAA8AAA8AAGQAAAJWUDhMDwAAAC8PwAMABxD9j/4HIqL/AQBBTk1G",
      "KAAAAAAAAAAAAA8AAA8AAGQAAABWUDhMDwAAAC8PwAMAB9D/iP4HIqL/AQA=",
    ].joined()
    return try #require(Data(base64Encoded: base64))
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
    await #expect(throws: BluemojiError.fileTooLarge) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image", imageData: Data(count: 32_000_001),
        sticker: false,
        uploadBlob: noUpload, createRecord: noCreate)
    }
    await #expect(throws: BluemojiError.invalidImage) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image", imageData: Data(), sticker: false,
        uploadBlob: noUpload, createRecord: noCreate)
    }
    await #expect(throws: BluemojiError.imageDimensionsTooLarge) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image",
        imageData: Self.pngHeader(width: 8193, height: 1), sticker: true,
        uploadBlob: noUpload, createRecord: noCreate)
    }
    await #expect(throws: BluemojiError.imagePixelCountTooLarge) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image",
        imageData: Self.pngHeader(width: 8000, height: 8000), sticker: true,
        uploadBlob: noUpload, createRecord: noCreate)
    }
    let tiff = Self.makeSampleTIFF()
    await #expect(throws: BluemojiError.unsupportedImageFormat) {
      try await catalog().publish(
        did: Self.did, name: "test1", alt: "image", imageData: tiff, sticker: false,
        uploadBlob: noUpload, createRecord: noCreate)
    }
  }

  @Test func multiFrameImagesRequireStaticFrameFallback() async throws {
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

    let samples: [(String, Data)] = [
      ("GIF", try Self.makeTwoFrameGIF()),
      ("APNG", try Self.makeTwoFrameAPNG()),
      ("WebP", try Self.makeTwoFrameWebP()),
    ]

    for (_, imageData) in samples {
      let source = try #require(CGImageSourceCreateWithData(imageData as CFData, nil))
      #expect(CGImageSourceGetCount(source) == 2)

      await #expect(throws: BluemojiError.animatedImageUnsupported) {
        try await catalog().publish(
          did: Self.did, name: "test1", alt: "Animated", imageData: imageData, sticker: false,
          uploadBlob: noUpload, createRecord: noCreate)
      }

      let uploadedBox = Mutex<[Data]>([])
      let item = try await catalog(host: "unindexed.test").publish(
        did: Self.did, name: "test1", alt: "Animated", imageData: imageData, sticker: false,
        allowStaticFrameFallback: true,
        uploadBlob: { data in
          uploadedBox.withLock { $0.append(data) }
          return Blob(
            ref: try ATProtoLink(cidString: Self.asset), mimeType: "image/png", size: data.count)
        },
        createRecord: { _ in
          try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
        })
      #expect(item.uri == Self.uri)
      let pngData = try #require(uploadedBox.withLock { $0.first })
      let uploadedSource = try #require(CGImageSourceCreateWithData(pngData as CFData, nil))
      #expect(CGImageSourceGetType(uploadedSource) as String? == UTType.png.identifier)
      #expect(CGImageSourceGetCount(uploadedSource) == 1)
      let uploadedImage = try #require(CGImageSourceCreateImageAtIndex(uploadedSource, 0, nil))
      let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
      let format =
        CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
      let context = try #require(
        CGContext(
          data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
          bitmapInfo: format))
      context.draw(uploadedImage, in: CGRect(x: 0, y: 0, width: 1, height: 1))
      let pixel = try #require(context.data).assumingMemoryBound(to: UInt8.self)
      // Frame 0 is red; frame 1 is green. Confirm frame 0 was flattened.
      #expect(pixel[0] > 200)
      #expect(pixel[1] < 50)
    }
  }

  @Test func validationErrorDescriptionsExplainLimits() throws {
    let animated = try #require(BluemojiError.animatedImageUnsupported.errorDescription)
    #expect(animated.localizedCaseInsensitiveContains("animated"))

    let unsupported = try #require(BluemojiError.unsupportedImageFormat.errorDescription)
    for format in ["PNG", "JPEG", "HEIC", "WebP", "GIF"] {
      #expect(unsupported.contains(format))
    }

    let alt = try #require(BluemojiError.altTooLong.errorDescription)
    #expect(alt.contains("1,000"))
    #expect(alt.contains("3,000"))
    #expect(alt.contains("UTF-8"))

    let fileLimit = try #require(BluemojiError.fileTooLarge.errorDescription)
    #expect(fileLimit.contains("32 MB"))

    let edgeLimit = try #require(BluemojiError.imageDimensionsTooLarge.errorDescription)
    #expect(edgeLimit.contains("8,192"))

    let pixelLimit = try #require(BluemojiError.imagePixelCountTooLarge.errorDescription)
    #expect(pixelLimit.contains("50"))

    let inlineLimit = try #require(
      BluemojiError.encodedImageTooLarge(limitBytes: 128_000).errorDescription)
    #expect(inlineLimit.contains("128 KB"))

    let stickerLimit = try #require(
      BluemojiError.encodedImageTooLarge(limitBytes: 512_000).errorDescription)
    #expect(stickerLimit.contains("512 KB"))

    let customLimit = try #require(
      BluemojiError.encodedImageTooLarge(limitBytes: 512).errorDescription)
    #expect(customLimit.contains("512 bytes"))
  }

  @Test func publishSeedsRecordsForImmediateItemAndStickerReads() async throws {
    let srgb = try #require(CGColorSpace(name: CGColorSpace.sRGB))
    let sourcePNG = try Self.makePNG(width: 256, height: 256, colorSpace: srgb, opaque: false)

    // Non-adult upload overwrites any prior 404 negative cache entry and serves item + sticker.
    let client = catalog(host: "unindexed.test")
    await #expect(throws: BluemojiError.unavailable) {
      try await client.item(did: Self.did, name: ":test1:")
    }
    let sentBox = Mutex<[Data]>([])
    let uploaded = try await client.publish(
      did: Self.did, name: "test1", alt: "Fresh sticker", imageData: sourcePNG, sticker: true,
      adultOnly: false,
      uploadBlob: { data in
        let count = sentBox.withLock { list in
          list.append(data)
          return list.count
        }
        let cid =
          count == 1
          ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })

    let resolvedItem = try await client.item(did: Self.did, name: ":test1:")
    #expect(resolvedItem == uploaded)

    let embed = try #require(uploaded.stickerEmbed)
    let resolvedSticker = try await client.sticker(from: embed)
    #expect(resolvedSticker == uploaded)

    let stickerView = BlueMojiEmbedSticker.View(
      sticker: .init(
        fullsize: URI(uriString: "https://untrusted.example/fake"), name: uploaded.name,
        record: uploaded.reference))
    let resolvedStickerView = try await client.sticker(from: .record(stickerView))
    #expect(resolvedStickerView == uploaded)

    let sent = sentBox.withLock { $0 }
    let inlineBytes = try await client.imageData(for: resolvedItem)
    #expect(sent.contains(inlineBytes))
    let stickerBytes = try await client.imageData(for: resolvedSticker, sticker: true)
    #expect(sent.contains(stickerBytes))

    // Adult-only upload still respects allowAdult filtering on cached records.
    let adultClient = catalog(host: "unindexed.test")
    let adultUploadCount = Mutex(0)
    let adultItem = try await adultClient.publish(
      did: Self.did, name: "test1", alt: "Adult sticker", imageData: sourcePNG, sticker: true,
      adultOnly: true,
      uploadBlob: { data in
        let count = adultUploadCount.withLock { n in
          n += 1
          return n
        }
        let cid =
          count == 1
          ? Self.asset : "bafkreigghdevmt4l5xltbnig5nfecnmy7nl7xgt6b6bprojfoxvjpclhzi"
        return Blob(ref: try ATProtoLink(cidString: cid), mimeType: "image/png", size: data.count)
      },
      createRecord: { _ in
        try .init(uri: ATProtocolURI(uriString: Self.uri), cid: CIDString(cidString: Self.cid))
      })
    let adultEmbed = try #require(adultItem.stickerEmbed)

    await #expect(throws: BluemojiError.unavailable) {
      try await adultClient.item(did: Self.did, name: ":test1:", allowAdult: false)
    }
    let allowedAdultItem = try await adultClient.item(
      did: Self.did, name: ":test1:", allowAdult: true)
    #expect(allowedAdultItem == adultItem)

    await #expect(throws: BluemojiError.unavailable) {
      try await adultClient.sticker(from: adultEmbed, allowAdult: false)
    }
    let allowedAdultSticker = try await adultClient.sticker(from: adultEmbed, allowAdult: true)
    #expect(allowedAdultSticker == adultItem)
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

  @Test func defaultCatalogAndRendererShareCaches() async {
    let defaultCatalog = BluemojiCatalog()
    let secondCatalog = BluemojiCatalog()
    let defaultRenderer = BluemojiRenderer()
    let rendererCatalog = await defaultRenderer.catalog

    #expect(defaultCatalog.sharesCaches(with: secondCatalog))
    #expect(defaultCatalog.sharesCaches(with: rendererCatalog))

    let otherHost = URL(string: "https://other.test")!
    let otherHostCatalog = BluemojiCatalog(configuration: .init(host: otherHost))
    let otherHostRenderer = BluemojiRenderer(configuration: .init(host: otherHost))
    let otherHostRendererCatalog = await otherHostRenderer.catalog
    #expect(defaultCatalog.sharesCaches(with: otherHostCatalog))
    #expect(defaultCatalog.sharesCaches(with: otherHostRendererCatalog))

    let customSession = TestFixtures.makeSession(protocolClasses: [CatalogProtocol.self])
    defer { customSession.invalidateAndCancel() }
    let customSessionCatalog = BluemojiCatalog(session: customSession)
    let customSessionRenderer = BluemojiRenderer(session: customSession)
    let customSessionRendererCatalog = await customSessionRenderer.catalog
    #expect(!defaultCatalog.sharesCaches(with: customSessionCatalog))
    #expect(!defaultCatalog.sharesCaches(with: customSessionRendererCatalog))
    #expect(!customSessionCatalog.sharesCaches(with: customSessionRendererCatalog))

    let customLimitCatalog = BluemojiCatalog(
      recordCacheLimit: 128,
      recordLifetime: BluemojiCatalog.defaultRecordLifetime)
    #expect(!defaultCatalog.sharesCaches(with: customLimitCatalog))

    let customRecordLifetimeCatalog = BluemojiCatalog(recordLifetime: .seconds(5))
    #expect(!defaultCatalog.sharesCaches(with: customRecordLifetimeCatalog))

    let customFailureLifetimeCatalog = BluemojiCatalog(
      recordLifetime: BluemojiCatalog.defaultRecordLifetime,
      failureLifetime: .seconds(5))
    #expect(!defaultCatalog.sharesCaches(with: customFailureLifetimeCatalog))

    let customVerificationRenderer = BluemojiRenderer(
      session: BluemojiTransport.defaultSession,
      verificationLifetime: .seconds(5))
    let customVerificationRendererCatalog = await customVerificationRenderer.catalog
    #expect(!defaultCatalog.sharesCaches(with: customVerificationRendererCatalog))

    let customFailureRenderer = BluemojiRenderer(
      session: BluemojiTransport.defaultSession,
      verificationLifetime: BluemojiCatalog.defaultRecordLifetime,
      failureLifetime: .seconds(5))
    let customFailureRendererCatalog = await customFailureRenderer.catalog
    #expect(!defaultCatalog.sharesCaches(with: customFailureRendererCatalog))
  }

  @Test func defaultRendererSeesSeededUploadFromDefaultCatalog() async throws {
    let syntheticHost = URL(string: "https://seeded-\(UUID().uuidString.lowercased()).invalid")!
    let config = BluemojiConfiguration(host: syntheticHost)
    let defaultCatalog = BluemojiCatalog(configuration: config)
    let defaultRenderer = BluemojiRenderer(configuration: config)

    let stickerData = Self.tamperedPNG
    let stickerCID = TestFixtures.rawSHA256CID(for: stickerData)
    let stickerBlob = """
      {"ref":{"$link":"\(stickerCID)"},"size":\(stickerData.count),"$type":"blob",\
      "mimeType":"image/png"}
      """
    let fixtureJSON = """
      {"uri":"\(Self.uri)","did":"\(Self.did)","name":":test1:","cid":"\(Self.cid)",\
      "adultOnly":false,\
      "formats":{"$type":"blue.moji.collection.item#formats_v1","png_128":\(Self.blob)},\
      "stickerFormats":{"$type":"blue.moji.collection.item#stickerFormats_v0",\
      "png_512":\(stickerBlob)}}
      """
    let view = try JSONDecoder().decode(
      BlueMojiCollectionItem.ItemView.self, from: Data(fixtureJSON.utf8))
    let item = try #require(BluemojiItem(view, host: syntheticHost))
    let inlineData = EnrichTests.samplePNG()

    await defaultCatalog.seedUpload(item, inline: inlineData, sticker: stickerData)

    let rendererCatalog = await defaultRenderer.catalog
    let loadedInline = try await rendererCatalog.imageData(for: item)
    let loadedSticker = try await rendererCatalog.imageData(for: item, sticker: true)
    #expect(loadedInline == inlineData)
    #expect(loadedSticker == stickerData)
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

  @Test func customSessionRefusesRedirects() async {
    CustomSessionRedirectProtocol.followedRedirect.withLock { $0 = false }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [CustomSessionRedirectProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    #expect(session.delegate == nil)

    let host = URL(string: "https://custom-redirect.test")!
    let client = BluemojiCatalog(configuration: .init(host: host), session: session)
    await #expect {
      _ = try await client.item(did: Self.did, name: ":test1:")
    } throws: { error in
      (error as? URLError)?.code == .badServerResponse
    }

    let renderer = BluemojiRenderer(configuration: .init(host: host), session: session)
    let verified = await renderer.verify(did: Self.did, name: ":test1:")
    #expect(verified == nil)
    #expect(CustomSessionRedirectProtocol.followedRedirect.withLock { $0 } == false)
  }

  @Test func customSessionSuppressesURLCache() async throws {
    CacheableResponseProtocol.observedRequests.withLock { $0.removeAll() }
    let cache = URLCache(memoryCapacity: 4 * 1024 * 1024, diskCapacity: 0, directory: nil)
    let config = URLSessionConfiguration.ephemeral
    config.urlCache = cache
    config.requestCachePolicy = .useProtocolCachePolicy
    config.protocolClasses = [CacheableResponseProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let host = URL(string: "https://cacheable.test")!
    let client = BluemojiCatalog(configuration: .init(host: host), session: session)
    let item = try await client.item(did: Self.did, name: ":test1:")
    let assetData = try await client.imageData(for: item)
    #expect(assetData == EnrichTests.samplePNG())

    let observed = CacheableResponseProtocol.observedRequests.withLock { $0 }
    #expect(observed.count == 2)
    for entry in observed {
      #expect(entry.ignoresLocalCache)
      #expect(cache.cachedResponse(for: URLRequest(url: entry.url)) == nil)
    }
    #expect(cache.currentMemoryUsage == 0)
  }

  @Test func customSessionBlocksCookies() async throws {
    CookieGuardProtocol.observedRequests.withLock { $0.removeAll() }
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = true
    config.httpCookieAcceptPolicy = .always
    config.protocolClasses = [CookieGuardProtocol.self]
    let cookieStorage = try #require(config.httpCookieStorage)

    let host = URL(string: "https://cookies.test")!
    let seedCookie = try #require(
      HTTPCookie(properties: [
        .domain: "cookies.test",
        .path: "/",
        .name: "session",
        .value: "secret",
        .secure: "TRUE",
      ]))
    cookieStorage.setCookie(seedCookie)
    #expect(cookieStorage.cookies(for: host)?.map(\.name) == ["session"])

    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }

    let client = BluemojiCatalog(configuration: .init(host: host), session: session)
    let item = try await client.item(did: Self.did, name: ":test1:")
    let assetData = try await client.imageData(for: item)
    #expect(assetData == EnrichTests.samplePNG())

    let observed = CookieGuardProtocol.observedRequests.withLock { $0 }
    #expect(observed.count == 2)
    for entry in observed {
      #expect(entry.httpShouldHandleCookies == false)
      #expect(entry.cookieHeader == nil)
    }
    #expect(cookieStorage.cookies(for: host)?.map(\.name) == ["session"])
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

    for statusPath in ["/status-404", "/status-410"] {
      await #expect(throws: BluemojiError.unavailable) {
        try await client.download(
          URL(string: "https://chunked.test\(statusPath)")!,
          maximumBytes: 1024)
      }
    }
    await #expect(throws: BluemojiError.serverError(statusCode: 404, reason: nil)) {
      try await client.download(
        URL(string: "https://chunked.test/status-404")!,
        maximumBytes: 1024,
        mapsMissingToUnavailable: false)
    }
    await #expect(throws: BluemojiError.serverError(statusCode: 410, reason: nil)) {
      try await client.download(
        URL(string: "https://chunked.test/status-410")!,
        maximumBytes: 1024,
        mapsMissingToUnavailable: false)
    }
    await #expect(throws: BluemojiError.serverError(statusCode: 400, reason: nil)) {
      try await client.download(
        URL(string: "https://chunked.test/status-400")!,
        maximumBytes: 1024)
    }
    await #expect(throws: BluemojiError.rateLimited) {
      try await client.download(
        URL(string: "https://chunked.test/status-429")!,
        maximumBytes: 1024)
    }
    await #expect(throws: BluemojiError.serverError(statusCode: 500, reason: nil)) {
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

  @Test func searchQueryTruncatesByUTF8BytesOnGraphemeBoundaries() async throws {
    let exactASCII = String(repeating: "a", count: 100)
    #expect(BluemojiCatalog.truncatedSearchQuery(exactASCII) == exactASCII)
    let longASCII = String(repeating: "a", count: 120)
    #expect(BluemojiCatalog.truncatedSearchQuery(longASCII) == exactASCII)

    let cjk33 = String(repeating: "漢", count: 33)
    #expect(cjk33.utf8.count == 99)
    #expect(BluemojiCatalog.truncatedSearchQuery(cjk33) == cjk33)
    let cjk40 = String(repeating: "漢", count: 40)
    let truncatedCJK = BluemojiCatalog.truncatedSearchQuery(cjk40)
    #expect(truncatedCJK == cjk33)
    #expect(truncatedCJK.utf8.count <= 100)

    let emoji25 = String(repeating: "😀", count: 25)
    #expect(emoji25.utf8.count == 100)
    #expect(BluemojiCatalog.truncatedSearchQuery(emoji25) == emoji25)
    let emoji30 = String(repeating: "😀", count: 30)
    let truncatedEmoji = BluemojiCatalog.truncatedSearchQuery(emoji30)
    #expect(truncatedEmoji == emoji25)
    #expect(truncatedEmoji.utf8.count <= 100)

    let zwj = "👨‍👩‍👧‍👦"
    #expect(zwj.utf8.count == 25)
    let boundaryZWJ = String(repeating: "a", count: 80) + zwj
    #expect(BluemojiCatalog.truncatedSearchQuery(boundaryZWJ) == String(repeating: "a", count: 80))
    let exactZWJ = String(repeating: "a", count: 75) + zwj
    #expect(BluemojiCatalog.truncatedSearchQuery(exactZWJ + "x") == exactZWJ)
    #expect(exactZWJ.utf8.count == 100)

    let oversizedCluster = "a" + String(repeating: "\u{0301}", count: 50)
    #expect(oversizedCluster.count == 1)
    #expect(oversizedCluster.utf8.count == 101)
    #expect(BluemojiCatalog.truncatedSearchQuery(oversizedCluster).isEmpty)

    SearchQueryCaptureProtocol.reset()
    let session = TestFixtures.makeSession(protocolClasses: [SearchQueryCaptureProtocol.self])
    defer { session.invalidateAndCancel() }
    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://capture.test")!),
      session: session)

    let emptyPage = try await client.search(query: oversizedCluster)
    #expect(emptyPage.items.isEmpty)
    #expect(emptyPage.cursor == nil)
    #expect(SearchQueryCaptureProtocol.capturedQueries.withLock { $0 }.isEmpty)

    _ = try await client.search(query: cjk40)
    _ = try await client.search(query: emoji30)
    let sent = SearchQueryCaptureProtocol.capturedQueries.withLock { $0 }
    #expect(sent == [cjk33, emoji25])
  }

  @Test func catalogReadsMapHTTPStatusCodesAndPreserveSingleItemNegativeCaching() async throws {
    StatusReadProtocol.reset()
    let session = TestFixtures.makeSession(protocolClasses: [StatusReadProtocol.self])
    defer { session.invalidateAndCancel() }
    func statusClient(_ code: Int) -> BluemojiCatalog {
      BluemojiCatalog(
        configuration: .init(host: URL(string: "https://status-\(code).test")!),
        session: session)
    }

    for (code, expected) in [
      (400, BluemojiError.serverError(statusCode: 400, reason: nil)),
      (404, BluemojiError.serverError(statusCode: 404, reason: nil)),
      (410, BluemojiError.serverError(statusCode: 410, reason: nil)),
      (429, BluemojiError.rateLimited),
      (500, BluemojiError.serverError(statusCode: 500, reason: nil)),
    ] {
      let client = statusClient(code)
      await #expect(throws: expected) { try await client.search(query: "cat") }
      await #expect(throws: expected) { try await client.collection(repo: Self.did) }
      await #expect(throws: expected) { try await client.search(query: "") }
    }

    for code in [404, 410] {
      let client = statusClient(code)
      let key = "status-\(code).test/blue.moji.collection.getItem"
      await #expect(throws: BluemojiError.unavailable) {
        try await client.item(did: Self.did, name: ":test1:")
      }
      await #expect(throws: BluemojiError.unavailable) {
        try await client.item(did: Self.did, name: ":test1:")
      }
      #expect(StatusReadProtocol.count(for: key) == 1)
    }

    for (code, expected) in [
      (400, BluemojiError.serverError(statusCode: 400, reason: nil)),
      (429, BluemojiError.rateLimited),
      (500, BluemojiError.serverError(statusCode: 500, reason: nil)),
    ] {
      let client = statusClient(code)
      let key = "status-\(code).test/blue.moji.collection.getItem"
      await #expect(throws: expected) {
        try await client.item(did: Self.did, name: ":test1:")
      }
      await #expect(throws: expected) {
        try await client.item(did: Self.did, name: ":test1:")
      }
      #expect(StatusReadProtocol.count(for: key) == 2)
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

  private static func makeItemView(
    png128: String? = nil,
    webp128: String? = nil,
    gif128: String? = nil,
    apng128: String? = nil,
    png512: String? = nil,
    webp512: String? = nil,
    gif512: String? = nil,
    apng512: String? = nil
  ) throws -> BlueMojiCollectionItem.ItemView {
    func blobJSON(_ cid: String, mimeType: String) -> String {
      """
      {"ref":{"$link":"\(cid)"},"size":128,"$type":"blob","mimeType":"\(mimeType)"}
      """
    }
    var inlineFields = [#""$type":"blue.moji.collection.item#formats_v1""#]
    if let png128 { inlineFields.append(#""png_128":\#(blobJSON(png128, mimeType: "image/png"))"#) }
    if let webp128 {
      inlineFields.append(#""webp_128":\#(blobJSON(webp128, mimeType: "image/webp"))"#)
    }
    if let gif128 { inlineFields.append(#""gif_128":\#(blobJSON(gif128, mimeType: "image/gif"))"#) }
    if let apng128 {
      inlineFields.append(#""apng_128":\#(blobJSON(apng128, mimeType: "image/apng"))"#)
    }

    var stickerSegment = ""
    let stickerPairs: [(String, String?, String)] = [
      ("png_512", png512, "image/png"),
      ("webp_512", webp512, "image/webp"),
      ("gif_512", gif512, "image/gif"),
      ("apng_512", apng512, "image/apng"),
    ]
    let stickerEntries = stickerPairs.compactMap { key, cid, mime -> String? in
      guard let cid else { return nil }
      return #""\#(key)":\#(blobJSON(cid, mimeType: mime))"#
    }
    if !stickerEntries.isEmpty {
      let fields =
        [#""$type":"blue.moji.collection.item#stickerFormats_v0""#] + stickerEntries
      stickerSegment = #","stickerFormats":{\#(fields.joined(separator: ","))}"#
    }

    let json = """
      {"uri":"\(Self.uri)","did":"\(Self.did)","name":":test1:","cid":"\(Self.cid)",\
      "adultOnly":false,"formats":{\(inlineFields.joined(separator: ","))}\(stickerSegment)}
      """
    return try JSONDecoder().decode(BlueMojiCollectionItem.ItemView.self, from: Data(json.utf8))
  }

  @Test func renditionPrecedenceAndMotionAccessors() throws {
    let host = URL(string: "https://example.test")!
    let png128 = Self.asset
    let webp128 = EnrichTests.webpCID
    let gif128 = TestFixtures.rawSHA256CID(for: Data("gif-128".utf8))
    let apng128 = TestFixtures.rawSHA256CID(for: Data("apng-128".utf8))
    let png512 = TestFixtures.rawSHA256CID(for: Data("png-512".utf8))
    let webp512 = TestFixtures.rawSHA256CID(for: Data("webp-512".utf8))
    let gif512 = TestFixtures.rawSHA256CID(for: Data("gif-512".utf8))
    let apng512 = TestFixtures.rawSHA256CID(for: Data("apng-512".utf8))

    // Full format set: WebP wins default inline/sticker, PNG wins static, GIF wins animated.
    let allFormats = try #require(
      BluemojiItem(
        try Self.makeItemView(
          png128: png128, webp128: webp128, gif128: gif128, apng128: apng128,
          png512: png512, webp512: webp512, gif512: gif512, apng512: apng512),
        host: host))
    #expect(allFormats.isAnimated)
    #expect(allFormats.inlineCID == webp128)
    #expect(allFormats.verifiedItem.inlineCID == webp128)
    #expect(allFormats.imageURL.path == "/img/\(Self.did)/\(webp128)")
    #expect(allFormats.staticImageURL.path == "/img/\(Self.did)/\(png128)")
    #expect(allFormats.animatedImageURL?.path == "/img/\(Self.did)/\(gif128)")
    #expect(allFormats.stickerCID == webp512)
    #expect(allFormats.stickerURL?.path == "/img/\(Self.did)/\(webp512)")
    #expect(allFormats.staticStickerURL?.path == "/img/\(Self.did)/\(png512)")
    #expect(allFormats.animatedStickerURL?.path == "/img/\(Self.did)/\(gif512)")

    // Animated inline without WebP: GIF beats APNG and PNG; static prefers PNG.
    let gifInline = try #require(
      BluemojiItem(
        try Self.makeItemView(
          png128: png128, gif128: gif128, apng128: apng128,
          png512: png512, gif512: gif512, apng512: apng512),
        host: host))
    #expect(gifInline.isAnimated)
    #expect(gifInline.inlineCID == gif128)
    #expect(gifInline.imageURL.path == "/img/\(Self.did)/\(gif128)")
    #expect(gifInline.animatedImageURL?.path == "/img/\(Self.did)/\(gif128)")
    #expect(gifInline.staticImageURL.path == "/img/\(Self.did)/\(png128)")
    #expect(gifInline.stickerCID == gif512)
    #expect(gifInline.stickerURL?.path == "/img/\(Self.did)/\(gif512)")
    #expect(gifInline.staticStickerURL?.path == "/img/\(Self.did)/\(png512)")
    #expect(gifInline.animatedStickerURL?.path == "/img/\(Self.did)/\(gif512)")

    // APNG beats PNG when neither WebP nor GIF is present.
    let apngOnly = try #require(
      BluemojiItem(
        try Self.makeItemView(png128: png128, apng128: apng128, png512: png512, apng512: apng512),
        host: host))
    #expect(apngOnly.isAnimated)
    #expect(apngOnly.inlineCID == apng128)
    #expect(apngOnly.imageURL.path == "/img/\(Self.did)/\(apng128)")
    #expect(apngOnly.animatedImageURL?.path == "/img/\(Self.did)/\(apng128)")
    #expect(apngOnly.staticImageURL.path == "/img/\(Self.did)/\(png128)")
    #expect(apngOnly.stickerCID == apng512)
    #expect(apngOnly.stickerURL?.path == "/img/\(Self.did)/\(apng512)")
    #expect(apngOnly.staticStickerURL?.path == "/img/\(Self.did)/\(png512)")
    #expect(apngOnly.animatedStickerURL?.path == "/img/\(Self.did)/\(apng512)")

    // Static PNG + WebP inline only: not animated, WebP default, PNG static, nil sticker URLs.
    let staticWebP = try #require(
      BluemojiItem(try Self.makeItemView(png128: png128, webp128: webp128), host: host))
    #expect(!staticWebP.isAnimated)
    #expect(staticWebP.inlineCID == webp128)
    #expect(staticWebP.verifiedItem.inlineCID == webp128)
    #expect(staticWebP.imageURL.path == "/img/\(Self.did)/\(webp128)")
    #expect(staticWebP.staticImageURL.path == "/img/\(Self.did)/\(png128)")
    #expect(staticWebP.animatedImageURL == nil)
    #expect(staticWebP.stickerURL == nil)
    #expect(staticWebP.staticStickerURL == nil)
    #expect(staticWebP.animatedStickerURL == nil)

    // Static fallback when PNG is absent: falls back to WebP, then animated.
    let webpOnly = try #require(
      BluemojiItem(try Self.makeItemView(webp128: webp128, webp512: webp512), host: host))
    #expect(!webpOnly.isAnimated)
    #expect(webpOnly.staticImageURL.path == "/img/\(Self.did)/\(webp128)")
    #expect(webpOnly.staticStickerURL?.path == "/img/\(Self.did)/\(webp512)")

    // Animated sticker alone still marks isAnimated == true.
    let animatedStickerOnly = try #require(
      BluemojiItem(try Self.makeItemView(png128: png128, gif512: gif512), host: host))
    #expect(animatedStickerOnly.isAnimated)
    #expect(animatedStickerOnly.animatedImageURL == nil)
    #expect(animatedStickerOnly.animatedStickerURL?.path == "/img/\(Self.did)/\(gif512)")
    #expect(animatedStickerOnly.staticStickerURL?.path == "/img/\(Self.did)/\(gif512)")
  }

  @Test func imageDataPrefersStaticAndSharesWebPCache() async throws {
    RenditionProtocol.reset()
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [RenditionProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel() }
    let client = BluemojiCatalog(
      configuration: .init(host: URL(string: "https://rendition.test")!),
      session: session)

    let item = try await client.item(did: Self.did, name: ":test1:")
    let verified = try #require(await client.verify(did: Self.did, name: ":test1:"))
    #expect(item.inlineCID == EnrichTests.webpCID)
    #expect(verified.inlineCID == EnrichTests.webpCID)
    #expect(item.imageURL.lastPathComponent == EnrichTests.webpCID)
    #expect(item.staticImageURL.lastPathComponent == Self.asset)

    // Default fetch downloads WebP and populates the asset cache shared with VerifiedItem.
    let preferredInline = try await client.imageData(for: item, sticker: false)
    #expect(preferredInline == EnrichTests.sampleWebPData)

    let verifiedCID = try #require(verified.inlineCID)
    let verifiedURL = try client.configuration.assetURL(did: verified.did, cid: verifiedCID)
    let sharedCached = try await client.rasterData(
      verifiedURL, expectedCID: verifiedCID, sticker: false)
    #expect(sharedCached == EnrichTests.sampleWebPData)

    // Reduce Motion fetch downloads and validates the static PNG rendition.
    let staticInline = try await client.imageData(for: item, sticker: false, prefersStatic: true)
    #expect(staticInline == EnrichTests.samplePNG())

    // Sticker fetch respects prefersStatic as well.
    let preferredSticker = try await client.imageData(for: item, sticker: true)
    #expect(preferredSticker == EnrichTests.sampleWebPData)
    let staticSticker = try await client.imageData(for: item, sticker: true, prefersStatic: true)
    #expect(staticSticker == EnrichTests.samplePNG())

    let imageFetches = RenditionProtocol.requestedPaths.withLock { paths in
      paths.filter { $0.hasPrefix("/img/") }
    }
    #expect(
      imageFetches == [
        "/img/\(Self.did)/\(EnrichTests.webpCID)",
        "/img/\(Self.did)/\(Self.asset)",
      ])
  }

  @Test func itemValidatesHostAndCIDsOnInitAndCodableDecode() throws {
    let validHost = URL(string: "https://example.test")!
    let gif128 = TestFixtures.rawSHA256CID(for: Data("gif-128-codable".utf8))
    let view = try Self.makeItemView(
      png128: Self.asset, webp128: EnrichTests.webpCID,
      gif128: gif128,
      png512: Self.asset, webp512: EnrichTests.webpCID)

    for badHost in [
      URL(string: "http://moji.blue")!,
      URL(string: "file:///etc/passwd")!,
      URL(string: "https:///no-host")!,
    ] {
      #expect(BluemojiItem(view, host: badHost) == nil)
    }

    // Invalid CID path segments are never retained: sole invalid inline formats fail init?,
    // while invalid optional secondary inline or sticker fields are stripped during decode.
    for badCID in ["../secret", "a/b", "a?x=1", "a#frag"] {
      let onlyBadInline = (try? Self.makeItemView(png128: badCID))
        .flatMap { BluemojiItem($0, host: validHost) }
      #expect(onlyBadInline == nil)

      let degradedInline = try #require(
        (try? Self.makeItemView(png128: badCID, webp128: EnrichTests.webpCID))
          .flatMap { BluemojiItem($0, host: validHost) })
      #expect(degradedInline.imageURL.path == "/img/\(Self.did)/\(EnrichTests.webpCID)")
      #expect(degradedInline.staticImageURL.path == "/img/\(Self.did)/\(EnrichTests.webpCID)")

      let degradedSticker = try #require(
        (try? Self.makeItemView(png128: Self.asset, png512: badCID))
          .flatMap { BluemojiItem($0, host: validHost) })
      #expect(degradedSticker.stickerURL == nil)
      #expect(degradedSticker.staticStickerURL == nil)
    }

    let item = try #require(BluemojiItem(view, host: validHost))
    #expect(item.imageURL != validHost)
    #expect(item.staticImageURL != validHost)

    // Codable round-trip preserves motion-aware accessors.
    let encoder = JSONEncoder()
    encoder.outputFormatting = .withoutEscapingSlashes
    let encoded = try encoder.encode(item)
    let restored = try JSONDecoder().decode(BluemojiItem.self, from: encoded)
    #expect(restored == item)
    #expect(restored.isAnimated == item.isAnimated)
    #expect(restored.imageURL == item.imageURL)
    #expect(restored.staticImageURL == item.staticImageURL)
    #expect(restored.animatedImageURL == item.animatedImageURL)
    #expect(restored.stickerURL == item.stickerURL)
    #expect(restored.staticStickerURL == item.staticStickerURL)

    // Legacy local drafts whose stored thumbnail was png_128 decode cleanly and prefer webp_128.
    let encodedJSON = String(decoding: encoded, as: UTF8.self)
    let legacyThumbnailJSON = encodedJSON.replacingOccurrences(
      of: #""thumbnail":"\#(EnrichTests.webpCID)""#,
      with: #""thumbnail":"\#(Self.asset)""#)
    #expect(legacyThumbnailJSON != encodedJSON)
    let legacyDraft = try JSONDecoder().decode(
      BluemojiItem.self, from: Data(legacyThumbnailJSON.utf8))
    #expect(legacyDraft.inlineCID == EnrichTests.webpCID)
    #expect(legacyDraft.imageURL.path == "/img/\(Self.did)/\(EnrichTests.webpCID)")
    #expect(legacyDraft.staticImageURL.path == "/img/\(Self.did)/\(Self.asset)")

    // Corrupted drafts with invalid host or invalid CID path segments fail decoding.
    for badHost in ["http://example.test", "file:///etc/passwd", "https:///no-host"] {
      let mutated = encodedJSON.replacingOccurrences(of: "https://example.test", with: badHost)
      #expect(mutated != encodedJSON)
      #expect(throws: DecodingError.self) {
        _ = try JSONDecoder().decode(BluemojiItem.self, from: Data(mutated.utf8))
      }
    }

    let invalidThumbnailDraft = encodedJSON.replacingOccurrences(
      of: #""thumbnail":"\#(EnrichTests.webpCID)""#,
      with: #""thumbnail":"../escape""#)
    #expect(invalidThumbnailDraft != encodedJSON)
    #expect(throws: Error.self) {
      _ = try JSONDecoder().decode(BluemojiItem.self, from: Data(invalidThumbnailDraft.utf8))
    }

    // Corrupting every inline CID leaves no valid inline formats and fails decoding.
    let allInvalidInlineDraft =
      encodedJSON
      .replacingOccurrences(of: #""png_128":"\#(Self.asset)""#, with: #""png_128":"../escape""#)
      .replacingOccurrences(
        of: #""webp_128":"\#(EnrichTests.webpCID)""#, with: #""webp_128":"../escape""#
      )
      .replacingOccurrences(of: #""gif_128":"\#(gif128)""#, with: #""gif_128":"../escape""#)
    #expect(allInvalidInlineDraft != encodedJSON)
    #expect(throws: DecodingError.self) {
      _ = try JSONDecoder().decode(BluemojiItem.self, from: Data(allInvalidInlineDraft.utf8))
    }

    // Corrupting one optional inline CID strips that format without exposing the bad path.
    let degradedDraftJSON = encodedJSON.replacingOccurrences(
      of: #""png_128":"\#(Self.asset)""#,
      with: #""png_128":"../escape""#)
    #expect(degradedDraftJSON != encodedJSON)
    let degradedDraft = try JSONDecoder().decode(
      BluemojiItem.self, from: Data(degradedDraftJSON.utf8))
    #expect(degradedDraft.staticImageURL.path == "/img/\(Self.did)/\(EnrichTests.webpCID)")
  }
}
