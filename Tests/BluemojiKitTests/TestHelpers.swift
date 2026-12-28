import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

class BaseStubURLProtocol: URLProtocol {
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  func response(for request: URLRequest) -> (Int, Data, [String: String]?)? { nil }

  override func startLoading() {
    guard let url = request.url, let (status, data, headers) = response(for: request) else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let response = HTTPURLResponse(
      url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

final class StubURLProtocol: BaseStubURLProtocol {
  private struct State: Sendable {
    var requestHandler: (@Sendable (URLRequest) -> (Int, Data, [String: String]?)?)?
    var handler: (@Sendable (URL) -> (Int, Data))?
    var headersHandler: (@Sendable (URL) -> [String: String])?
  }

  private static let state = Mutex(State())

  static var requestHandler: (@Sendable (URLRequest) -> (Int, Data, [String: String]?)?)? {
    get { state.withLock { $0.requestHandler } }
    set { state.withLock { $0.requestHandler = newValue } }
  }

  static var handler: (@Sendable (URL) -> (Int, Data))? {
    get { state.withLock { $0.handler } }
    set { state.withLock { $0.handler = newValue } }
  }

  static var headersHandler: (@Sendable (URL) -> [String: String])? {
    get { state.withLock { $0.headersHandler } }
    set { state.withLock { $0.headersHandler = newValue } }
  }

  override func response(for request: URLRequest) -> (Int, Data, [String: String]?)? {
    let snapshot = Self.state.withLock { $0 }
    if let requestHandler = snapshot.requestHandler {
      return requestHandler(request)
    }
    guard let url = request.url, let (status, data) = snapshot.handler?(url) else {
      return nil
    }
    let headers =
      snapshot.headersHandler?(url)
      ?? (url.path.contains("/img/")
        ? ["Content-Type": "image/png"] : ["Content-Type": "application/json"])
    return (status, data, headers)
  }
}

enum TestFixtures {
  static let samplePNGData = sampleImage(type: .png)
  static let samplePNGCID = rawSHA256CID(for: samplePNGData)

  static func samplePNG() -> Data { samplePNGData }

  static func makeSession(protocolClasses: [AnyClass]) -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = protocolClasses
    return URLSession(configuration: config)
  }

  static func sampleImage(
    type: UTType,
    width: Int = 128,
    height: Int = 128,
    red: CGFloat = 0.1,
    green: CGFloat = 0.4,
    blue: CGFloat = 0.95
  ) -> Data {
    let alphaInfo: CGImageAlphaInfo = type == .jpeg ? .noneSkipLast : .premultipliedLast
    let ctx = CGContext(
      data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: alphaInfo.rawValue)!
    ctx.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
    let inset: CGFloat = width > 16 && height > 16 ? 8 : 0
    ctx.fillEllipse(
      in: CGRect(
        x: inset, y: inset, width: CGFloat(width) - inset * 2, height: CGFloat(height) - inset * 2))
    let out = NSMutableData()
    let dest = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
    CGImageDestinationFinalize(dest)
    return out as Data
  }

  static func makePNG(
    width: Int, height: Int, colorSpace: CGColorSpace, opaque: Bool
  ) -> Data? {
    let format = CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: format)
    else { return nil }
    if opaque {
      guard let color = CGColor(colorSpace: colorSpace, components: [0.95, 0.2, 0.1, 1.0]) else {
        return nil
      }
      context.setFillColor(color)
      context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    } else {
      context.clear(CGRect(x: 0, y: 0, width: width, height: height))
      guard let color = CGColor(colorSpace: colorSpace, components: [0.1, 0.4, 0.95, 1.0]) else {
        return nil
      }
      context.setFillColor(color)
      context.fillEllipse(
        in: CGRect(x: 2, y: 2, width: max(1, width - 4), height: max(1, height - 4)))
    }
    let out = NSMutableData()
    guard
      let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil),
      let image = context.makeImage()
    else { return nil }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else { return nil }
    return out as Data
  }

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
}
