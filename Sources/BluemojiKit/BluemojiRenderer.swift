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
  private struct GlyphKey: Hashable, Sendable {
    let identifier: String
    let description: String
  }

  static let maximumVerificationBytes = 65_536
  static let maximumClaimsPerPost = 32
  static let enrichBatchSize = 4

  private let configuration: BluemojiConfiguration
  let session: URLSession
  private let catalog: BluemojiCatalog
  private let itemCache: BluemojiReadCache<ItemKey, VerifiedItem>
  private let glyphCache = BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>(limit: 256)

  public init(
    configuration: BluemojiConfiguration = .default,
    session: URLSession = BluemojiTransport.defaultSession
  ) {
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
    guard !Task.isCancelled else { return base }
    let claims = BluemojiFacet.claims(in: facets, allowAdult: allowAdult)
      .prefix(Self.maximumClaimsPerPost)
    guard !claims.isEmpty, String(base.characters).utf8.elementsEqual(text.utf8) else { return base }

    struct ValidClaim {
      let key: ItemKey
      let charStart: Int
      let charEnd: Int
    }
    var validClaims: [ValidClaim] = []
    // The AppView may not have indexed a recent upload yet. Deduplicate lookups
    // within this post only, so the next render can retry misses.
    var uniqueKeys: [ItemKey] = []
    var seenKeys: Set<ItemKey> = []

    for claim in claims {
      guard let cStart = Self.characterOffset(claim.byteStart, in: text),
            let cEnd = Self.characterOffset(claim.byteEnd, in: text), cStart < cEnd,
            text.utf8.dropFirst(claim.byteStart).prefix(claim.byteEnd - claim.byteStart)
              .elementsEqual(claim.name.utf8),
            facets.lazy.filter({ $0.index.byteStart < claim.byteEnd && $0.index.byteEnd > claim.byteStart })
              .prefix(2).count == 1
      else { continue }
      let key = ItemKey(did: claim.did, name: claim.name, record: claim.record)
      validClaims.append(ValidClaim(key: key, charStart: cStart, charEnd: cEnd))
      if seenKeys.insert(key).inserted {
        uniqueKeys.append(key)
      }
    }
    guard !validClaims.isEmpty else { return base }

    var resolved: [ItemKey: NSAdaptiveImageGlyph] = [:]
    for start in stride(from: 0, to: uniqueKeys.count, by: Self.enrichBatchSize) {
      guard !Task.isCancelled else { return base }
      let batch = uniqueKeys[start..<min(start + Self.enrichBatchSize, uniqueKeys.count)]
      let batchResults = await withTaskGroup(of: (ItemKey, NSAdaptiveImageGlyph?).self) { group in
        for key in batch {
          group.addTask {
            guard !Task.isCancelled,
                  let item = await self.verify(key),
                  !item.adultOnly || allowAdult,
                  !Task.isCancelled,
                  let glyph = await self.glyph(for: item)
            else { return (key, nil) }
            return (key, glyph)
          }
        }
        var results: [(ItemKey, NSAdaptiveImageGlyph?)] = []
        for await result in group {
          results.append(result)
        }
        return results
      }
      for (key, glyph) in batchResults {
        if let glyph {
          resolved[key] = glyph
        }
      }
    }

    guard !Task.isCancelled else { return base }
    struct Replacement { let charStart: Int; let charEnd: Int; let run: AttributedString }
    var replacements: [Replacement] = []
    for claim in validClaims {
      guard let glyph = resolved[claim.key],
            let run = AttributedString(adaptiveImageGlyph: glyph)
      else { continue }
      replacements.append(Replacement(charStart: claim.charStart, charEnd: claim.charEnd, run: run))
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
    try? await itemCache.value(for: key) { [configuration, catalog] in
      let url = try configuration.requestURL(BlueMojiCollectionGetItem.typeIdentifier, [
        "repo": key.did,
        "name": BluemojiCatalog.lookupName(key.name, key: key.record?.uri.recordKey),
      ])
      // The local HTTP cache must not outlive our verification of labels and identity.
      let data = try await catalog.download(url, maximumBytes: Self.maximumVerificationBytes)
      guard let item = Self.decodeItem(data, record: key.record), item.did == key.did, item.name == key.name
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
    return try? await glyphCache.value(for: key) { [configuration, catalog] in
      try await Self.performGlyph(item: item, key: key, configuration: configuration, catalog: catalog)
    }
  }

  private static func performGlyph(
    item: VerifiedItem,
    key: GlyphKey,
    configuration: BluemojiConfiguration,
    catalog: BluemojiCatalog
  ) async throws -> NSAdaptiveImageGlyph {
    try Task.checkCancellation()
    guard let cid = item.inlineCID else { throw BluemojiError.unavailable }
    let baseHost = try configuration.validatedHost()
    let url = baseHost
      .appending(path: "img")
      .appending(component: item.did)
      .appending(component: cid)
    let data = try await catalog.rasterData(url, sticker: false)
    try Task.checkCancellation()
    // NSAdaptiveImageGlyph also interns descriptions by identifier. Keep
    // separate descriptions for the same blob without embedding alt text in IDs.
    let version = Data(SHA256.hash(data: Data(key.description.utf8))).base64EncodedString()
    guard let glyph = AdaptiveImageGlyphForge.makeGlyph(
      imageData: data, contentIdentifier: "\(key.identifier)/\(version)",
      accessibilityDescription: key.description,
      maximumDimension: configuration.maximumDimension)
    else { throw BluemojiError.invalidImage }
    return glyph
  }

  // MARK: Helpers

  /// UTF-8 byte offset in `text` → character offset (for `AttributedString` indexing).
  static func characterOffset(_ byteOffset: Int, in text: String) -> Int? {
    guard byteOffset >= 0,
          let u = text.utf8.index(text.utf8.startIndex, offsetBy: byteOffset, limitedBy: text.utf8.endIndex),
          let c = u.samePosition(in: text) else { return nil }
    return text.distance(from: text.startIndex, to: c)
  }
}
