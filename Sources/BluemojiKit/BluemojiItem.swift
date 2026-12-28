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

  public var imageURL: URL { asset(thumbnail) ?? host }
  public var stickerURL: URL? {
    guard let cid = stickerCID else { return nil }
    return BluemojiMediaValidation.assetURL(host: host, did: did, cid: cid)
  }

  var inlineCID: String { thumbnail.string }
  var stickerCID: String? {
    guard let f = fullSize, let cid = f.png_512 ?? f.webp_512 ?? f.gif_512 ?? f.apng_512 else {
      return nil
    }
    return cid.string
  }

  private func asset(_ cid: CIDString) -> URL? {
    BluemojiMediaValidation.assetURL(host: host, did: did, cid: cid.string)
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

  init?(_ view: BlueMojiCollectionItem.ItemView, host: URL) {
    guard view.allowsDisplay, let uri = view.uri, let cid = view.cid,
      uri.collection == BlueMojiCollectionItem.typeIdentifier, uri.recordKey != nil,
      let did = try? DID(didString: uri.authority), view.did == nil || view.did == did,
      BluemojiMediaValidation.isValidPathSegment(did.didString()),
      view.name.hasPrefix(":"), view.name.hasSuffix(":"),
      view.name.count > 2, view.name.utf8.count <= 258,
      !view.name.dropFirst().dropLast().contains(":"),
      !view.name.contains(where: { $0.isWhitespace || $0.isNewline })
    else { return nil }

    let inline: BlueMojiRichtextFacet.Formats_v1
    switch view.formats {
    case .blueMojiCollectionItemFormatsV0(let f):
      inline = .init(
        png_128: f.png_128?.assetCID, webp_128: f.webp_128?.assetCID,
        gif_128: f.gif_128?.assetCID)
    case .blueMojiCollectionItemFormatsV1(let f):
      inline = .init(
        png_128: f.png_128?.assetCID, webp_128: f.webp_128?.assetCID,
        gif_128: f.gif_128?.assetCID, apng_128: f.apng_128?.assetCID)
    case .unexpected:
      return nil
    }
    guard let thumbnail = inline.png_128 ?? inline.webp_128 ?? inline.gif_128 ?? inline.apng_128,
      BluemojiMediaValidation.isValidPathSegment(thumbnail.string)
    else { return nil }
    if case .blueMojiCollectionItemStickerFormatsV0(let f) = view.stickerFormats {
      fullSize = .init(
        png_512: f.png_512?.assetCID, webp_512: f.webp_512?.assetCID,
        gif_512: f.gif_512?.assetCID, apng_512: f.apng_512?.assetCID)
    } else {
      fullSize = nil
    }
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
