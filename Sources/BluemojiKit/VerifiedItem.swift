import Foundation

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
  public var inlineCID: String? { webp128CID ?? png128CID ?? animated128CID }
}
