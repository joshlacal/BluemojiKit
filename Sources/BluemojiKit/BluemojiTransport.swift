import Foundation

/// Isolated HTTP transport defaults for public, unauthenticated AppView and CDN reads.
@usableFromInline
enum BluemojiTransport {
  @usableFromInline
  static let defaultSession: URLSession = makeSession()

  static func makeSession(
    protocolClasses: [AnyClass]? = nil,
    timeoutIntervalForRequest: TimeInterval = 15,
    timeoutIntervalForResource: TimeInterval = 30
  ) -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieAcceptPolicy = .never
    configuration.httpShouldSetCookies = false
    configuration.httpCookieStorage = nil
    configuration.urlCache = nil
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.timeoutIntervalForRequest = timeoutIntervalForRequest
    configuration.timeoutIntervalForResource = timeoutIntervalForResource
    if let protocolClasses {
      configuration.protocolClasses = protocolClasses
    }
    return URLSession(
      configuration: configuration,
      delegate: NoRedirectDelegate.shared,
      delegateQueue: nil)
  }

  final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirectDelegate()

    func urlSession(
      _ session: URLSession,
      task: URLSessionTask,
      willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest
    ) async -> URLRequest? {
      nil
    }
  }
}
