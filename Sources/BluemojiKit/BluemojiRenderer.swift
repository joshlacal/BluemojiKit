import AdaptiveGlyphKit
import CryptoKit
import Foundation
import Petrel
import PetrelBluemoji

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

/// Renders verified Bluemoji glyphs into post text.
///
/// Detects `blue.moji.richtext.facet` claims, verifies each against the AppView
/// (`blue.moji.collection.getItem`), fetches the verified blob, forges an
/// adaptive image glyph, and splices it into the post's `AttributedString`.
/// Every failure falls back to the `:alias:` text; nothing renders from a
/// self-attested facet.
public actor BluemojiRenderer {
  private struct ItemKey: Hashable, Sendable {
    let did: String
    let name: String
    let record: ComAtprotoRepoStrongRef?
  }

  /// Image bytes can stay unchanged while their accessible description changes.
  private struct GlyphKey: Hashable {
    let identifier: String
    let description: String
  }

  private let configuration: BluemojiConfiguration
  private let session: URLSession
  private let catalog: BluemojiCatalog
  private let itemCache: BluemojiReadCache<ItemKey, VerifiedItem>
  private var glyphCache = BoundedCache<GlyphKey, NSAdaptiveImageGlyph>(limit: 256)
  private var glyphTasks: [GlyphKey: Task<NSAdaptiveImageGlyph?, Never>] = [:]

  public init(configuration: BluemojiConfiguration = .default, session: URLSession = .shared) {
    self.init(configuration: configuration, session: session, verificationLifetime: .seconds(30))
  }

  init(configuration: BluemojiConfiguration = .default, session: URLSession, verificationLifetime: Duration) {
    self.configuration = configuration
    self.session = session
    self.catalog = BluemojiCatalog(configuration: configuration, session: session)
    self.itemCache = BluemojiReadCache(limit: 1024, lifetime: verificationLifetime)
  }

  // MARK: Public

  /// Replace `blue.moji` facet ranges in `base` with verified glyph runs.
  /// Returns `base` unchanged if nothing resolves.
  ///
  /// - Important: `base` must be the attributed form of `text` (same characters);
  ///   facet byte offsets are computed against `text` and applied to `base`.
  public func enrich(
    _ base: AttributedString,
    text: String,
    facets: [AppBskyRichtextFacet],
    allowAdult: Bool
  ) async -> AttributedString {
    let claims = BluemojiFacet.claims(in: facets, allowAdult: allowAdult)
    guard !claims.isEmpty, String(base.characters).utf8.elementsEqual(text.utf8) else { return base }

    struct Replacement { let charStart: Int; let charEnd: Int; let run: AttributedString }
    var replacements: [Replacement] = []

    // The AppView may not have indexed a recent upload yet. Deduplicate misses
    // within this post only, so the next render can retry.
    var missing: Set<ItemKey> = []
    for claim in claims {
      let key = ItemKey(did: claim.did, name: claim.name, record: claim.record)
      guard let cStart = Self.characterOffset(claim.byteStart, in: text),
            let cEnd = Self.characterOffset(claim.byteEnd, in: text), cStart < cEnd,
            let uStart = text.utf8.index(text.utf8.startIndex, offsetBy: claim.byteStart, limitedBy: text.utf8.endIndex),
            let uEnd = text.utf8.index(text.utf8.startIndex, offsetBy: claim.byteEnd, limitedBy: text.utf8.endIndex),
            Self.matchesAliasSpan(text[uStart..<uEnd], claimName: claim.name),
            facets.lazy.filter({ $0.index.byteStart < claim.byteEnd && $0.index.byteEnd > claim.byteStart })
              .prefix(2).count == 1,
            !missing.contains(key)
      else { continue }
      guard let item = await verify(key) else {
        missing.insert(key)
        continue
      }
      if item.adultOnly && !allowAdult { continue }            // gate → keep :alias:
      guard let glyph = await glyph(for: item),
            let run = AttributedString(adaptiveImageGlyph: glyph)
      else { continue }
      replacements.append(Replacement(charStart: cStart, charEnd: cEnd, run: run))
    }
    guard !replacements.isEmpty else { return base }

    // Apply highest-offset-first so earlier character offsets stay valid.
    var enriched = base
    for r in replacements.sorted(by: { $0.charStart > $1.charStart }) {
      let count = enriched.characters.count
      guard r.charStart >= 0, r.charStart < r.charEnd, r.charEnd <= count else { continue }
      let s = enriched.index(enriched.startIndex, offsetByCharacters: r.charStart)
      let e = enriched.index(enriched.startIndex, offsetByCharacters: r.charEnd)
      enriched.replaceSubrange(s..<e, with: r.run)
    }
    return enriched
  }

  // MARK: Verification

  func verify(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> VerifiedItem? {
    await verify(ItemKey(did: did, name: name, record: record))
  }

  private func verify(_ key: ItemKey) async -> VerifiedItem? {
    try? await itemCache.value(for: key) { [configuration, session] in
      let url = try configuration.requestURL(BlueMojiCollectionGetItem.typeIdentifier, [
        "repo": key.did,
        "name": BluemojiCatalog.lookupName(key.name, key: key.record?.uri.recordKey),
      ])
      // The local HTTP cache must not outlive our verification of labels and identity.
      let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
      let (data, response) = try await session.data(for: request)
      guard (response as? HTTPURLResponse)?.statusCode == 200,
            let item = Self.decodeItem(data, record: key.record), item.did == key.did, item.name == key.name
      else { throw BluemojiError.unavailable }
      return item
    }
  }

  /// Decode a `getItem` response body into a ``VerifiedItem``. Returns `nil` if the
  /// body is unusable or the record lacks a concrete `did` (unverifiable).
  static func decodeItem(_ data: Data, record: ComAtprotoRepoStrongRef? = nil) -> VerifiedItem? {
    guard let output = try? JSONDecoder().decode(BlueMojiCollectionGetItem.Output.self, from: data)
    else { return nil }
    let view = output.item
    guard view.allowsDisplay, let did = view.did?.didString(), output.uri.authority == did,
          output.uri.collection == BlueMojiCollectionItem.typeIdentifier,
          view.uri == nil || output.uri == view.uri,
          record == nil || (output.uri == record?.uri && view.cid == record?.cid)
    else { return nil }
    var png: String?, webp: String?, animated: String?
    switch view.formats {
    case let .blueMojiCollectionItemFormatsV1(f):
      png = f.png_128?.ref?.cid.string; webp = f.webp_128?.ref?.cid.string
      animated = f.gif_128?.ref?.cid.string ?? f.apng_128?.ref?.cid.string
    case let .blueMojiCollectionItemFormatsV0(f):
      png = f.png_128?.ref?.cid.string; webp = f.webp_128?.ref?.cid.string
      animated = f.gif_128?.ref?.cid.string
    case .unexpected:
      break
    }
    return VerifiedItem(
      did: did, name: view.name, alt: view.alt,
      adultOnly: view.adultOnly ?? false,
      png128CID: png, webp128CID: webp, animated128CID: animated)
  }

  // MARK: Glyph

  func glyph(for item: VerifiedItem) async -> NSAdaptiveImageGlyph? {
    guard let cid = item.inlineCID, !item.did.isEmpty else { return nil }
    let alt = item.alt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let key = GlyphKey(identifier: "\(item.did)/\(cid)", description: alt.isEmpty ? item.name : alt)
    if let cached = glyphCache.value(forKey: key) { return cached }

    let glyph: NSAdaptiveImageGlyph?
    if let inflight = glyphTasks[key] {
      glyph = await inflight.value
    } else {
      let task = Task<NSAdaptiveImageGlyph?, Never> { await self.performGlyph(item: item, key: key) }
      glyphTasks[key] = task
      glyph = await task.value
      glyphTasks[key] = nil
    }
    if let glyph { glyphCache.set(glyph, forKey: key) }           // cache successes only
    return glyph
  }

  private func performGlyph(item: VerifiedItem, key: GlyphKey) async -> NSAdaptiveImageGlyph? {
    guard let cid = item.inlineCID else { return nil }
    let url = configuration.host
      .appendingPathComponent("img")
      .appendingPathComponent(item.did)
      .appendingPathComponent(cid)
    guard let data = try? await catalog.rasterData(url, sticker: false) else { return nil }
    // NSAdaptiveImageGlyph also interns descriptions by identifier. Keep
    // separate descriptions for the same blob without embedding alt text in IDs.
    let version = Data(SHA256.hash(data: Data(key.description.utf8))).base64EncodedString()
    return AdaptiveImageGlyphForge.makeGlyph(
      imageData: data, contentIdentifier: "\(key.identifier)/\(version)",
      accessibilityDescription: key.description,
      maximumDimension: configuration.maximumDimension)
  }

  // MARK: Helpers

  private static let disambiguationSeparators: Set<Character> = ["-", "_", "~", ".", "@", "/", ":"]

  /// Accepts exact canonical alias matches and single colon-delimited disambiguated
  /// tokens that preserve the canonical stem with a separator-delimited prefix or suffix.
  static func matchesAliasSpan(_ span: Substring, claimName: String) -> Bool {
    guard claimName.hasPrefix(":"), claimName.hasSuffix(":"),
          claimName.count > 2, claimName.utf8.count <= 258,
          !claimName.dropFirst().dropLast().contains(":"),
          !claimName.contains(where: { $0.isWhitespace || $0.isNewline })
    else { return false }

    if span.utf8.elementsEqual(claimName.utf8) { return true }

    guard span.hasPrefix(":"), span.hasSuffix(":"),
          span.count > 2, span.utf8.count <= 258,
          !span.contains("::"),
          !span.contains(where: { $0.isWhitespace || $0.isNewline })
    else { return false }

    let stem = claimName.dropFirst().dropLast()
    let body = span.dropFirst().dropLast()

    if body.hasPrefix(stem) {
      let suffix = body.dropFirst(stem.count)
      if let separator = suffix.first, disambiguationSeparators.contains(separator),
         !suffix.dropFirst().isEmpty {
        return true
      }
    }
    if body.hasSuffix(stem) {
      let prefix = body.dropLast(stem.count)
      if let separator = prefix.last, disambiguationSeparators.contains(separator),
         !prefix.dropLast().isEmpty {
        return true
      }
    }
    return false
  }

  /// UTF-8 byte offset in `text` → character offset (for `AttributedString` indexing).
  static func characterOffset(_ byteOffset: Int, in text: String) -> Int? {
    guard byteOffset >= 0,
          let u = text.utf8.index(text.utf8.startIndex, offsetBy: byteOffset, limitedBy: text.utf8.endIndex),
          let c = u.samePosition(in: text) else { return nil }
    return text.distance(from: text.startIndex, to: c)
  }
}
