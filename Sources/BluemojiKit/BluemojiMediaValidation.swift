import CryptoKit
import Foundation

/// Validation helpers for Bluemoji asset URLs, HTTP MIME types, ImageIO formats,
/// and CIDv1 raw SHA-256 multihashes.
enum BluemojiMediaValidation {
  static let allowedRasterContentTypes: Set<String> = [
    "image/png",
    "image/webp",
    "image/gif",
    "image/apng",
  ]

  static let allowedImageTypes: Set<String> = [
    "public.png",
    "org.webmproject.webp",
    "com.compuserve.gif",
  ]

  /// Normalize an HTTP `Content-Type` header to its lowercase media type,
  /// stripping any MIME parameters (e.g. `; charset=...`).
  static func normalizedMIMEType(_ headerValue: String?) -> String? {
    guard let headerValue else { return nil }
    let mediaType = headerValue.split(separator: ";", maxSplits: 1, omittingEmptySubsequences: false).first
    let trimmed = mediaType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    return trimmed.isEmpty ? nil : trimmed
  }

  /// Reject empty segments, `.` / `..`, path separators (`/` and `\`),
  /// percent-encoded characters (`%`), query/fragment delimiters, whitespace,
  /// and ASCII control characters.
  static func isValidPathSegment(_ segment: String) -> Bool {
    guard !segment.isEmpty, segment != ".", segment != ".." else { return false }
    guard !segment.contains(where: { $0.isWhitespace || $0.isNewline }) else { return false }
    return segment.utf8.allSatisfy { byte in
      byte >= 0x21 && byte != 0x7F &&
        byte != UInt8(ascii: "/") &&
        byte != UInt8(ascii: "\\") &&
        byte != UInt8(ascii: "%") &&
        byte != UInt8(ascii: "?") &&
        byte != UInt8(ascii: "#")
    }
  }

  /// Build a verified `/img/<did>/<cid>` asset URL under `host`.
  static func assetURL(host: URL, did: String, cid: String) -> URL? {
    guard isValidPathSegment(did), isValidPathSegment(cid) else { return nil }
    let url = host
      .appending(path: "img")
      .appending(component: did)
      .appending(component: cid)
    guard isValidAssetURL(url, host: host, did: did, expectedCID: cid) else { return nil }
    return url
  }

  /// Verify that `url` targets `host` with exact path segments
  /// `["/", "img", did, expectedCID]` and no traversal or extra components.
  static func isValidAssetURL(
    _ url: URL, host: URL, did: String, expectedCID: String
  ) -> Bool {
    guard isValidPathSegment(did), isValidPathSegment(expectedCID),
          url.scheme == host.scheme,
          url.host == host.host,
          url.port == host.port,
          url.query == nil,
          url.fragment == nil,
          !url.hasDirectoryPath
    else { return false }
    let expected = ["/", "img", did, expectedCID]
    return url.pathComponents == expected && url.standardized.pathComponents == expected
  }

  /// Verify that `data` hashes to the 32-byte SHA-256 digest encoded in a
  /// canonical base32lower CIDv1 raw multihash (`bafkrei...`).
  static func matchesCID(_ data: Data, expectedCID: String) -> Bool {
    guard let expected = sha256Digest(fromCID: expectedCID) else { return false }
    let actual = SHA256.hash(data: data)
    return actual.withUnsafeBytes { $0.elementsEqual(expected) }
  }

  /// Decode a canonical base32lower CIDv1 raw SHA-256 multihash into its 32-byte digest.
  static func sha256Digest(fromCID cid: String) -> Data? {
    guard cid.hasPrefix("b"),
          let raw = decodeBase32Lower(cid.dropFirst()),
          raw.count == 36,
          raw.starts(with: [0x01, 0x55, 0x12, 0x20])
    else { return nil }
    return Data(raw.dropFirst(4))
  }

  /// Decode unpadded RFC 4648 base32lower (`a-z`, `2-7`), rejecting non-zero
  /// trailing padding bits.
  private static func decodeBase32Lower(_ encoded: Substring) -> Data? {
    guard !encoded.isEmpty else { return nil }
    var bytes: [UInt8] = []
    bytes.reserveCapacity((encoded.utf8.count * 5) / 8)
    var buffer: UInt32 = 0
    var bits = 0
    for byte in encoded.utf8 {
      let value: UInt32
      switch byte {
      case UInt8(ascii: "a")...UInt8(ascii: "z"):
        value = UInt32(byte - UInt8(ascii: "a"))
      case UInt8(ascii: "2")...UInt8(ascii: "7"):
        value = UInt32(byte - UInt8(ascii: "2") + 26)
      default:
        return nil
      }
      buffer = (buffer << 5) | value
      bits += 5
      if bits >= 8 {
        bits -= 8
        bytes.append(UInt8((buffer >> bits) & 0xFF))
      }
    }
    guard bits < 5 else { return nil }
    if bits > 0, (buffer & ((1 << bits) - 1)) != 0 {
      return nil
    }
    return Data(bytes)
  }
}
