import Foundation
import Petrel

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

  /// Active (non-negated) moderation label values on this item, preserving order.
  public var activeLabelValues: [String] {
    labels.activeLabelValues
  }

  /// Safe fallback text to display when the emoji is gated (`fallbackText` if non-empty,
  /// else `"◌"`).
  public var effectiveFallbackText: String {
    guard let fallbackText, !fallbackText.isEmpty else { return Self.defaultFallbackText }
    return fallbackText
  }

  /// Preferred inline blob CID (PNG first — simplest to decode).
  public var inlineCID: String? { png128CID ?? webp128CID ?? animated128CID }
}

extension [ComAtprotoLabelDefs.Label] {
  var activeLabelValues: [String] {
    var negated: Set<String> = []
    for label in self where label.neg == true {
      negated.insert(label.val)
    }
    var seen: Set<String> = []
    var result: [String] = []
    for label in self where label.neg != true {
      guard !negated.contains(label.val), seen.insert(label.val).inserted else { continue }
      result.append(label.val)
    }
    return result
  }
}
