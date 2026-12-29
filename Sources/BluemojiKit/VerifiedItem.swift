/// Shared rendition precedence helpers for ``BluemojiItem`` and ``VerifiedItem``.
enum BluemojiRenditionSelector {
  /// Default rendition precedence for pickers, search results, and stickers:
  /// WebP first, then GIF, then APNG, then PNG.
  static func preferred<T>(png: T?, webp: T?, gif: T?, apng: T?) -> T? {
    webp ?? gif ?? apng ?? png
  }

  /// Inline glyph rendition precedence compatible with `NSAdaptiveImageGlyph`:
  /// WebP first (matching ``preferred(png:webp:gif:apng:)`` so pickers and posts
  /// share cached WebP blobs), then PNG, then animated.
  static func inlineGlyph<T>(png: T?, webp: T?, animated: T?) -> T? {
    webp ?? png ?? animated
  }

  /// Reduce Motion static rendition precedence:
  /// PNG first, then WebP, then GIF, then APNG.
  static func staticPreferred<T>(png: T?, webp: T?, gif: T?, apng: T?) -> T? {
    png ?? webp ?? gif ?? apng
  }

  /// Animated rendition precedence: GIF first, then APNG.
  static func animated<T>(gif: T?, apng: T?) -> T? {
    gif ?? apng
  }
}

/// A `blue.moji.collection.item` as returned by the AppView's verified
/// `getItem` read — the trust anchor for rendering. Never construct this from a
/// self-attested facet; only from ``BluemojiRenderer`` verification.
public struct VerifiedItem: Sendable, Equatable {
  public let did: String
  public let name: String
  public let alt: String?
  public let adultOnly: Bool
  public let png128CID: String?
  public let webp128CID: String?
  public let animated128CID: String?

  /// Preferred inline blob CID (WebP first, falling back to PNG then animated).
  public var inlineCID: String? {
    BluemojiRenditionSelector.inlineGlyph(
      png: png128CID, webp: webp128CID, animated: animated128CID)
  }
}
