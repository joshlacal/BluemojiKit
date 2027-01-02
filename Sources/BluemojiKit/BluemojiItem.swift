import Foundation
import Petrel
import PetrelBluemoji

/// A catalog selection or the result of an authenticated upload. Codable is for
/// local drafts. Resolve incoming embeds with BluemojiCatalog before using them.
public struct BluemojiItem: Identifiable, Hashable, Codable, Sendable {
  public var id: String { uri }
  public var uri: String { reference.uri.uriString() }
  public var cid: String { reference.cid.string }
  public var did: String { owner.didString() }
  public let name: String
  public let alt: String?
  public let adultOnly: Bool

  let reference: ComAtprotoRepoStrongRef
  private let owner: DID
  private let inline: BlueMojiRichtextFacet.Formats_v1
  private let thumbnail: CIDString
  private let fullSize: BlueMojiEmbedSticker.Formats_v0?
  private let host: URL

  private enum CodingKeys: String, CodingKey {
    case name, alt, adultOnly, reference, owner, inline, thumbnail, fullSize, host
  }

  /// Reports whether the record includes any animated inline or sticker format
  /// (`gif_128`, `apng_128`, `gif_512`, or `apng_512`).
  public var isAnimated: Bool {
    animatedInlineCID != nil || animatedStickerCID != nil
  }

  public var imageURL: URL { requiredAsset(inlineCID) }

  /// Static-first inline image URL for Reduce Motion (`png_128`, then `webp_128`, then animated).
  public var staticImageURL: URL { requiredAsset(staticInlineCID) }

  /// Animated inline image URL when available (`gif_128`, then `apng_128`).
  public var animatedImageURL: URL? { animatedInlineCID.flatMap(asset) }

  public var stickerURL: URL? { stickerCID.flatMap(asset) }

  /// Static-first sticker URL for Reduce Motion (`png_512`, then `webp_512`, then animated).
  public var staticStickerURL: URL? { staticStickerCID.flatMap(asset) }

  /// Animated sticker URL when available (`gif_512`, then `apng_512`).
  public var animatedStickerURL: URL? { animatedStickerCID.flatMap(asset) }

  var inlineCID: String {
    BluemojiRenditionSelector.preferred(
      png: inline.png_128?.string,
      webp: inline.webp_128?.string,
      gif: inline.gif_128?.string,
      apng: inline.apng_128?.string) ?? thumbnail.string
  }

  var staticInlineCID: String {
    BluemojiRenditionSelector.staticPreferred(
      png: inline.png_128?.string,
      webp: inline.webp_128?.string,
      gif: inline.gif_128?.string,
      apng: inline.apng_128?.string) ?? thumbnail.string
  }

  var asVerifiedItem: VerifiedItem {
    VerifiedItem(
      did: did,
      name: name,
      alt: alt,
      adultOnly: adultOnly,
      png128CID: inline.png_128?.string,
      webp128CID: inline.webp_128?.string,
      animated128CID: inline.gif_128?.string ?? inline.apng_128?.string)
  }

  var animatedInlineCID: String? {
    BluemojiRenditionSelector.animated(
      gif: inline.gif_128?.string,
      apng: inline.apng_128?.string)
  }

  var stickerCID: String? {
    guard let fullSize else { return nil }
    return BluemojiRenditionSelector.preferred(
      png: fullSize.png_512?.string,
      webp: fullSize.webp_512?.string,
      gif: fullSize.gif_512?.string,
      apng: fullSize.apng_512?.string)
  }

  var staticStickerCID: String? {
    guard let fullSize else { return nil }
    return BluemojiRenditionSelector.staticPreferred(
      png: fullSize.png_512?.string,
      webp: fullSize.webp_512?.string,
      gif: fullSize.gif_512?.string,
      apng: fullSize.apng_512?.string)
  }

  var animatedStickerCID: String? {
    guard let fullSize else { return nil }
    return BluemojiRenditionSelector.animated(
      gif: fullSize.gif_512?.string,
      apng: fullSize.apng_512?.string)
  }

  var verifiedItem: VerifiedItem {
    VerifiedItem(
      did: did,
      name: name,
      alt: alt,
      adultOnly: adultOnly,
      png128CID: inline.png_128?.string,
      webp128CID: inline.webp_128?.string,
      animated128CID: animatedInlineCID)
  }

  private func asset(_ cid: String) -> URL? {
    try? BluemojiConfiguration(host: host).assetURL(did: did, cid: cid)
  }

  private func requiredAsset(_ cid: String) -> URL {
    asset(cid)
      ?? host
      .appending(path: "img")
      .appending(component: did)
      .appending(component: cid)
  }

  private static func hasValidInlineCIDs(_ inline: BlueMojiRichtextFacet.Formats_v1) -> Bool {
    let cids = [
      inline.png_128, inline.webp_128, inline.gif_128, inline.apng_128,
    ].compactMap(\.self)
    return !cids.isEmpty
      && cids.allSatisfy { BluemojiMediaValidation.isValidPathSegment($0.string) }
  }

  private static func hasValidStickerCIDs(_ fullSize: BlueMojiEmbedSticker.Formats_v0?) -> Bool {
    guard let fullSize else { return true }
    let cids = [
      fullSize.png_512, fullSize.webp_512, fullSize.gif_512, fullSize.apng_512,
    ].compactMap(\.self)
    return cids.allSatisfy { BluemojiMediaValidation.isValidPathSegment($0.string) }
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let name = try container.decode(String.self, forKey: .name)
    let alt = try container.decodeIfPresent(String.self, forKey: .alt)
    let adultOnly = try container.decode(Bool.self, forKey: .adultOnly)
    let reference = try container.decode(ComAtprotoRepoStrongRef.self, forKey: .reference)
    let owner = try container.decode(DID.self, forKey: .owner)
    let inline = try container.decode(BlueMojiRichtextFacet.Formats_v1.self, forKey: .inline)
    let thumbnail = try container.decode(CIDString.self, forKey: .thumbnail)
    let fullSize = try container.decodeIfPresent(
      BlueMojiEmbedSticker.Formats_v0.self, forKey: .fullSize)
    let host = try container.decode(URL.self, forKey: .host)

    guard (try? BluemojiConfiguration(host: host).validatedHost()) != nil else {
      throw DecodingError.dataCorruptedError(
        forKey: .host, in: container,
        debugDescription: "BluemojiItem host must be an HTTPS URL with a non-empty host.")
    }
    guard BluemojiMediaValidation.isValidPathSegment(owner.didString()) else {
      throw DecodingError.dataCorruptedError(
        forKey: .owner, in: container,
        debugDescription: "BluemojiItem owner DID must be a valid path segment.")
    }
    guard BluemojiMediaValidation.isValidPathSegment(thumbnail.string) else {
      throw DecodingError.dataCorruptedError(
        forKey: .thumbnail, in: container,
        debugDescription: "BluemojiItem thumbnail CID must be a valid path segment.")
    }
    guard Self.hasValidInlineCIDs(inline) else {
      throw DecodingError.dataCorruptedError(
        forKey: .inline, in: container,
        debugDescription: "BluemojiItem inline formats must contain valid CID path segments.")
    }
    guard Self.hasValidStickerCIDs(fullSize) else {
      throw DecodingError.dataCorruptedError(
        forKey: .fullSize, in: container,
        debugDescription: "BluemojiItem sticker formats must contain valid CID path segments.")
    }

    self.name = name
    self.alt = alt
    self.adultOnly = adultOnly
    self.reference = reference
    self.owner = owner
    self.inline = inline
    self.thumbnail = thumbnail
    self.fullSize = fullSize
    self.host = host
  }

  /// Supply the actual byte count if you disambiguate two collections' identical aliases.
  ///
  /// Disambiguated tokens must be single colon-delimited tokens up to 258 UTF-8 bytes
  /// with no whitespace, newlines, or empty `::` segments, keeping the canonical alias
  /// stem with a non-empty prefix or suffix separated by `-`, `_`, `~`, `.`, `@`, `/`,
  /// or `:` (for example, `:alias-2:` or `:handle:alias:`).
  public func facet(byteStart: Int, byteCount: Int? = nil) -> AppBskyRichtextFacet {
    let feature = BlueMojiRichtextFacet(
      did: did, name: name, alt: alt, adultOnly: adultOnly,
      formats: .blueMojiRichtextFacetFormatsV1(inline),
      extraFields: reference.uri.recordKey == String(name.dropFirst().dropLast())
        ? [:]
        : [
          "record": .object(["uri": .string(uri), "cid": .string(cid)])
        ])
    return AppBskyRichtextFacet(
      index: .init(byteStart: byteStart, byteEnd: byteStart + (byteCount ?? name.utf8.count)),
      features: [.unexpected(.record(feature))])
  }

  /// A standalone post attachment. Inline-only items cannot be attached as stickers.
  public var stickerEmbed: ATProtocolUnknown? {
    guard let fullSize, stickerURL != nil else { return nil }
    return .record(
      BlueMojiEmbedSticker(
        sticker: .init(
          record: reference, did: owner, name: name, alt: alt,
          formats: .blueMojiEmbedStickerFormatsV0(fullSize))))
  }

  static func isValidCanonicalAlias(_ name: String) -> Bool {
    name.hasPrefix(":") && name.hasSuffix(":")
      && name.count > 2 && name.utf8.count <= 258
      && !name.dropFirst().dropLast().contains(":")
      && !name.contains(where: { $0.isWhitespace || $0.isNewline })
  }

  init?(_ view: BlueMojiCollectionItem.ItemView, host: URL) {
    guard (try? BluemojiConfiguration(host: host).validatedHost()) != nil,
      view.allowsDisplay, let uri = view.uri, let cid = view.cid,
      uri.collection == BlueMojiCollectionItem.typeIdentifier, uri.recordKey != nil,
      let did = try? DID(didString: uri.authority), view.did == nil || view.did == did,
      BluemojiMediaValidation.isValidPathSegment(did.didString()),
      Self.isValidCanonicalAlias(view.name)
    else { return nil }

    guard let parsed = view.inlineFormats,
      let thumbnail = parsed.preferred,
      BluemojiMediaValidation.isValidPathSegment(thumbnail.string)
    else { return nil }
    let inline = parsed.facetFormats
    guard Self.hasValidInlineCIDs(inline) else { return nil }

    let parsedFullSize: BlueMojiEmbedSticker.Formats_v0?
    if case .blueMojiCollectionItemStickerFormatsV0(let f) = view.stickerFormats {
      parsedFullSize = .init(
        png_512: f.png_512?.assetCID, webp_512: f.webp_512?.assetCID,
        gif_512: f.gif_512?.assetCID, apng_512: f.apng_512?.assetCID)
    } else {
      parsedFullSize = nil
    }
    guard Self.hasValidStickerCIDs(parsedFullSize) else { return nil }

    fullSize = parsedFullSize
    owner = did
    reference = ComAtprotoRepoStrongRef(uri: uri, cid: cid)
    name = view.name
    alt = view.alt
    adultOnly = view.adultOnly == true
    self.inline = inline
    self.thumbnail = thumbnail
    self.host = host
  }
}

extension Blob {
  fileprivate var assetCID: CIDString? { ref.map { CIDString($0.cid) } }
}

extension BlueMojiCollectionItem.ItemView {
  struct InlineFormats: Sendable {
    let png128: CIDString?
    let webp128: CIDString?
    let gif128: CIDString?
    let apng128: CIDString?

    var animated128: CIDString? {
      BluemojiRenditionSelector.animated(gif: gif128, apng: apng128)
    }

    var preferred: CIDString? {
      BluemojiRenditionSelector.preferred(
        png: png128, webp: webp128, gif: gif128, apng: apng128)
    }

    var facetFormats: BlueMojiRichtextFacet.Formats_v1 {
      BlueMojiRichtextFacet.Formats_v1(
        png_128: png128, webp_128: webp128, gif_128: gif128, apng_128: apng128)
    }
  }

  var inlineFormats: InlineFormats? {
    switch formats {
    case .blueMojiCollectionItemFormatsV0(let f):
      InlineFormats(
        png128: f.png_128?.assetCID,
        webp128: f.webp_128?.assetCID,
        gif128: f.gif_128?.assetCID,
        apng128: nil)
    case .blueMojiCollectionItemFormatsV1(let f):
      InlineFormats(
        png128: f.png_128?.assetCID,
        webp128: f.webp_128?.assetCID,
        gif128: f.gif_128?.assetCID,
        apng128: f.apng_128?.assetCID)
    case .unexpected:
      nil
    }
  }

  /// Whether wire moderation fields (`adultOnly`, `labels`) decoded cleanly without
  /// degrading into `extraFields`. Malformed moderation fields always fail closed.
  var hasValidModerationFields: Bool {
    extraFields["adultOnly"] == nil && extraFields["labels"] == nil
  }

  /// Conservative check for catalog surfaces that do not render label warnings:
  /// requires valid moderation fields and no active moderation labels.
  var allowsDisplay: Bool {
    guard hasValidModerationFields else { return false }
    return (labels ?? []).activeLabelValues.isEmpty
  }
}
