import Petrel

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
  /// Default single-character fallback when the source item omits `fallbackText`.
  public static let defaultFallbackText = "◌"

  public let did: String
  public let name: String
  public let alt: String?
  public let adultOnly: Bool
  public let labels: [ComAtprotoLabelDefs.Label]
  public let fallbackText: String?
  public let png128CID: String?
  public let webp128CID: String?
  public let animated128CID: String?

  public init(
    did: String,
    name: String,
    alt: String?,
    adultOnly: Bool,
    labels: [ComAtprotoLabelDefs.Label] = [],
    fallbackText: String? = nil,
    png128CID: String?,
    webp128CID: String?,
    animated128CID: String?
  ) {
    self.did = did
    self.name = name
    self.alt = alt
    self.adultOnly = adultOnly
    self.labels = labels
    self.fallbackText = fallbackText
    self.png128CID = png128CID
    self.webp128CID = webp128CID
    self.animated128CID = animated128CID
  }

  /// Active (non-negated) moderation label values on this item, matching negations by
  /// source, subject, and value in label order.
  public var activeLabelValues: [String] {
    labels.activeLabelValues
  }

  /// Safe fallback text to display when the emoji is gated (`fallbackText` if it satisfies
  /// the single-grapheme contract, else `"◌"`).
  public var effectiveFallbackText: String {
    guard let fallbackText, Self.isValidFallbackText(fallbackText) else {
      return Self.defaultFallbackText
    }
    return fallbackText
  }

  /// Validates `fallbackText` against the one-grapheme contract: exactly one visible
  /// extended grapheme cluster (within 64 UTF-8 bytes) with no whitespace, newlines,
  /// control characters, or invisible format-only scalars.
  static func isValidFallbackText(_ text: String) -> Bool {
    guard text.count == 1, text.utf8.count <= 64, let character = text.first else {
      return false
    }
    guard !character.isWhitespace, !character.isNewline else {
      return false
    }
    guard !character.unicodeScalars.contains(where: { $0.properties.generalCategory == .control })
    else {
      return false
    }
    return character.unicodeScalars.contains(where: { $0.properties.generalCategory != .format })
  }

  /// Preferred inline blob CID (WebP first, falling back to PNG then animated).
  public var inlineCID: String? {
    BluemojiRenditionSelector.inlineGlyph(
      png: png128CID, webp: webp128CID, animated: animated128CID)
  }
}

private struct ActiveLabelKey: Hashable {
  let src: String
  let uri: String
  let val: String

  init(_ label: ComAtprotoLabelDefs.Label) {
    self.src = label.src.didString()
    self.uri = label.uri.uriString()
    self.val = label.val
  }
}

private struct ResolvedLabel {
  let label: ComAtprotoLabelDefs.Label
  let order: Int
}

extension [ComAtprotoLabelDefs.Label] {
  var activeLabelValues: [String] {
    var latest: [ActiveLabelKey: ResolvedLabel] = [:]
    for (index, label) in enumerated() {
      let key = ActiveLabelKey(label)
      if let existing = latest[key], existing.label.cts.date > label.cts.date {
        continue
      }
      latest[key] = ResolvedLabel(label: label, order: index)
    }
    var seen: Set<String> = []
    var result: [String] = []
    for entry in latest.values.sorted(by: { $0.order < $1.order }) where entry.label.neg != true {
      if seen.insert(entry.label.val).inserted {
        result.append(entry.label.val)
      }
    }
    return result
  }
}
