import Foundation

/// Configuration for a ``BluemojiRenderer`` — which AppView to verify against
/// and how large forged glyph images may be.
public struct BluemojiConfiguration: Sendable {
  /// AppView + blob-CDN host (default `https://moji.blue`).
  public var host: URL
  /// Longer-edge pixel cap passed to the glyph forge.
  public var maximumDimension: CGFloat
  /// Shared maximum number of concurrent uncached verification/glyph operations across
  /// `enrich` and `prefetch` calls on a single ``BluemojiRenderer`` (default `4`).
  public var maximumConcurrentOperations: Int
  /// Maximum number of concurrent synchronous glyph forges executed on the dedicated
  /// non-cooperative worker queue (default `2`).
  public var maximumConcurrentGlyphForges: Int

  public init(
    host: URL = URL(string: "https://moji.blue")!,
    maximumDimension: CGFloat = 512,
    maximumConcurrentOperations: Int = 4,
    maximumConcurrentGlyphForges: Int = 2
  ) {
    self.host = host
    self.maximumDimension = maximumDimension
    self.maximumConcurrentOperations = max(1, maximumConcurrentOperations)
    self.maximumConcurrentGlyphForges = max(1, maximumConcurrentGlyphForges)
  }

  func validatedHost() throws -> URL {
    guard host.scheme?.lowercased() == "https",
      let hostName = host.host, !hostName.isEmpty
    else {
      throw BluemojiError.unavailable
    }
    return host
  }

  func assetURL(did: String, cid: String) throws -> URL {
    let baseHost = try validatedHost()
    guard let url = BluemojiMediaValidation.assetURL(host: baseHost, did: did, cid: cid) else {
      throw BluemojiError.unavailable
    }
    return url
  }

  func requestURL(_ method: String, _ parameters: [String: String?]) throws -> URL {
    let baseHost = try validatedHost()
    let endpoint = baseHost.appending(path: "xrpc").appending(component: method)
    guard var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else {
      throw BluemojiError.unavailable
    }
    let items = parameters.compactMapValues { $0 }.sorted { $0.key < $1.key }
    components.queryItems =
      items.isEmpty ? nil : items.map { URLQueryItem(name: $0.key, value: $0.value) }
    // Foundation leaves '+' literal, but the AppView decodes it as a space.
    components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(
      of: "+", with: "%2B")
    guard let url = components.url else { throw BluemojiError.unavailable }
    return url
  }

  public static let `default` = BluemojiConfiguration()
}
