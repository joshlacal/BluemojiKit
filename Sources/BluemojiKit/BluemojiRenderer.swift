import AdaptiveGlyphKit
import CryptoKit
import Foundation
import Petrel
import PetrelBluemoji
import Synchronization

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

  private struct ValidatedClaim: Sendable {
    let key: ItemKey
    let charStart: Int
    let charEnd: Int
  }

  private struct Replacement {
    let charStart: Int
    let charEnd: Int
    let run: AttributedString
  }

  private struct CachedHit: Sendable {
    let charStart: Int
    let charEnd: Int
    let glyph: NSAdaptiveImageGlyph
  }

  private struct CacheState {
    var items: BoundedCache<ItemKey, (expires: ContinuousClock.Instant, value: VerifiedItem)>
    var glyphs: BoundedCache<GlyphKey, NSAdaptiveImageGlyph>

    init(itemLimit: Int = 1024, glyphLimit: Int = 256) {
      self.items = BoundedCache(limit: itemLimit)
      self.glyphs = BoundedCache(limit: glyphLimit)
    }
  }

  private let configuration: BluemojiConfiguration
  private let session: URLSession
  private let catalog: BluemojiCatalog
  private let verificationLifetime: Duration
  private let cache: Mutex<CacheState>
  private var itemTasks: [ItemKey: Task<VerifiedItem?, Never>] = [:]
  private var glyphTasks: [GlyphKey: Task<NSAdaptiveImageGlyph?, Never>] = [:]

  public init(configuration: BluemojiConfiguration = .default, session: URLSession = .shared) {
    self.init(configuration: configuration, session: session, verificationLifetime: .seconds(30))
  }

  init(configuration: BluemojiConfiguration = .default, session: URLSession, verificationLifetime: Duration) {
    self.configuration = configuration
    self.session = session
    self.catalog = BluemojiCatalog(configuration: configuration, session: session)
    self.verificationLifetime = verificationLifetime
    self.cache = Mutex(CacheState())
  }

  // MARK: Public

  /// Synchronously replace `blue.moji` facet ranges in `base` using only warm,
  /// unexpired verified items and cached glyphs.
  ///
  /// Returns the enriched string and `isComplete == true` when no valid claims
  /// still need asynchronous resolution. Unresolved or expired claims remain as
  /// `:alias:` text and set `isComplete == false`.
  ///
  /// - Important: `base` must be the attributed form of `text` (same characters);
  ///   facet byte offsets are computed against `text` and applied to `base`.
  public nonisolated func enrichCached(
    _ base: AttributedString,
    text: String,
    facets: [AppBskyRichtextFacet],
    allowAdult: Bool
  ) -> (attributedString: AttributedString, isComplete: Bool) {
    let claims = BluemojiFacet.claims(in: facets, allowAdult: allowAdult)
    guard !claims.isEmpty, String(base.characters).utf8.elementsEqual(text.utf8) else {
      return (base, true)
    }
    let validated = Self.validatedClaims(claims, in: text, facets: facets)
    guard !validated.isEmpty else { return (base, true) }

    let (hits, isComplete): ([CachedHit], Bool) = cache.withLock { state in
      let now = ContinuousClock.Instant.now
      var resolved: [CachedHit] = []
      var complete = true
      for claim in validated {
        guard let entry = state.items.value(forKey: claim.key), entry.expires > now else {
          complete = false
          continue
        }
        if entry.value.adultOnly && !allowAdult { continue }   // gate → keep :alias:
        guard let key = Self.glyphKey(for: entry.value) else { continue }
        guard let glyph = state.glyphs.value(forKey: key) else {
          complete = false
          continue
        }
        resolved.append(CachedHit(charStart: claim.charStart, charEnd: claim.charEnd, glyph: glyph))
      }
      return (resolved, complete)
    }

    var replacements: [Replacement] = []
    replacements.reserveCapacity(hits.count)
    for hit in hits {
      if let run = AttributedString(adaptiveImageGlyph: hit.glyph) {
        replacements.append(Replacement(charStart: hit.charStart, charEnd: hit.charEnd, run: run))
      }
    }
    return (Self.apply(replacements, to: base), isComplete)
  }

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
    let validated = Self.validatedClaims(claims, in: text, facets: facets)
    guard !validated.isEmpty else { return base }

    var replacements: [Replacement] = []

    // The AppView may not have indexed a recent upload yet. Deduplicate misses
    // within this post only, so the next render can retry.
    var missing: Set<ItemKey> = []
    for claim in validated {
      guard !missing.contains(claim.key) else { continue }
      guard let item = await verify(claim.key) else {
        missing.insert(claim.key)
        continue
      }
      if item.adultOnly && !allowAdult { continue }            // gate → keep :alias:
      guard let glyph = await glyph(for: item),
            let run = AttributedString(adaptiveImageGlyph: glyph)
      else { continue }
      replacements.append(Replacement(charStart: claim.charStart, charEnd: claim.charEnd, run: run))
    }
    return Self.apply(replacements, to: base)
  }

  /// Pre-warm verified items and glyphs for a single post so subsequent
  /// ``enrichCached(_:text:facets:allowAdult:)`` calls can resolve synchronously.
  public func prefetch(
    text: String,
    facets: [AppBskyRichtextFacet],
    allowAdult: Bool
  ) async {
    await prefetch(posts: [(text: text, facets: facets)], allowAdult: allowAdult)
  }

  /// Pre-warm verified items and glyphs for multiple posts so subsequent
  /// ``enrichCached(_:text:facets:allowAdult:)`` calls can resolve synchronously.
  public func prefetch(
    posts: [(text: String, facets: [AppBskyRichtextFacet])],
    allowAdult: Bool
  ) async {
    var seen: Set<ItemKey> = []
    var keys: [ItemKey] = []
    for post in posts {
      let claims = BluemojiFacet.claims(in: post.facets, allowAdult: allowAdult)
      guard !claims.isEmpty else { continue }
      for claim in Self.validatedClaims(claims, in: post.text, facets: post.facets) {
        if seen.insert(claim.key).inserted {
          keys.append(claim.key)
        }
      }
    }
    guard !keys.isEmpty else { return }

    for start in stride(from: 0, to: keys.count, by: 4) {
      if Task.isCancelled { return }
      let batch = keys[start..<min(start + 4, keys.count)]
      await withTaskGroup(of: Void.self) { group in
        for key in batch {
          group.addTask {
            await self.prefetchItem(key, allowAdult: allowAdult)
          }
        }
      }
    }
  }

  private func prefetchItem(_ key: ItemKey, allowAdult: Bool) async {
    guard !Task.isCancelled, let item = await verify(key) else { return }
    if item.adultOnly && !allowAdult { return }
    _ = await glyph(for: item)
  }

  // MARK: Verification

  func verify(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> VerifiedItem? {
    await verify(ItemKey(did: did, name: name, record: record))
  }

  private func verify(_ key: ItemKey) async -> VerifiedItem? {
    if Task.isCancelled { return nil }
    if let cached = cache.withLock({ state -> VerifiedItem? in
      guard let entry = state.items.value(forKey: key), entry.expires > .now else { return nil }
      return entry.value
    }) {
      return cached
    }
    if let inflight = itemTasks[key] {
      let result = await inflight.value
      return Task.isCancelled ? nil : result
    }
    let task = Task<VerifiedItem?, Never> {
      let item = await Self.fetchItem(key, configuration: self.configuration, session: self.session)
      if let item { self.cacheItem(item, for: key) }
      return item
    }
    itemTasks[key] = task
    defer { itemTasks[key] = nil }
    let result = await task.value
    return Task.isCancelled ? nil : result
  }

  private static func fetchItem(
    _ key: ItemKey,
    configuration: BluemojiConfiguration,
    session: URLSession
  ) async -> VerifiedItem? {
    guard let url = try? configuration.requestURL(BlueMojiCollectionGetItem.typeIdentifier, [
      "repo": key.did,
      "name": BluemojiCatalog.lookupName(key.name, key: key.record?.uri.recordKey),
    ]) else { return nil }
    // The local HTTP cache must not outlive our verification of labels and identity.
    let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    guard let (data, response) = try? await session.data(for: request),
          (response as? HTTPURLResponse)?.statusCode == 200,
          let item = decodeItem(data, record: key.record),
          item.did == key.did, item.name == key.name
    else { return nil }
    return item
  }

  private nonisolated func cacheItem(_ item: VerifiedItem, for key: ItemKey) {
    let expires: ContinuousClock.Instant = .now + verificationLifetime
    cache.withLock { $0.items.set((expires, item), forKey: key) }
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
    guard let key = Self.glyphKey(for: item) else { return nil }
    if let cached = cache.withLock({ $0.glyphs.value(forKey: key) }) { return cached }

    let glyph: NSAdaptiveImageGlyph?
    if let inflight = glyphTasks[key] {
      glyph = await inflight.value
    } else {
      let task = Task<NSAdaptiveImageGlyph?, Never> {
        let forged = await self.performGlyph(item: item, key: key)
        if let forged { self.cacheGlyph(forged, for: key) }      // cache successes only
        return forged
      }
      glyphTasks[key] = task
      defer { glyphTasks[key] = nil }
      glyph = await task.value
    }
    return glyph
  }

  private nonisolated func cacheGlyph(_ glyph: NSAdaptiveImageGlyph, for key: GlyphKey) {
    cache.withLock { $0.glyphs.set(glyph, forKey: key) }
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

  private static func glyphKey(for item: VerifiedItem) -> GlyphKey? {
    guard let cid = item.inlineCID, !item.did.isEmpty else { return nil }
    let alt = item.alt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return GlyphKey(identifier: "\(item.did)/\(cid)", description: alt.isEmpty ? item.name : alt)
  }

  private static func validatedClaims(
    _ claims: [BluemojiClaim],
    in text: String,
    facets: [AppBskyRichtextFacet]
  ) -> [ValidatedClaim] {
    var validated: [ValidatedClaim] = []
    validated.reserveCapacity(claims.count)
    for claim in claims {
      guard let cStart = characterOffset(claim.byteStart, in: text),
            let cEnd = characterOffset(claim.byteEnd, in: text), cStart < cEnd,
            text.utf8.dropFirst(claim.byteStart).prefix(claim.byteEnd - claim.byteStart)
              .elementsEqual(claim.name.utf8),
            facets.lazy.filter({ $0.index.byteStart < claim.byteEnd && $0.index.byteEnd > claim.byteStart })
              .prefix(2).count == 1
      else { continue }
      let key = ItemKey(did: claim.did, name: claim.name, record: claim.record)
      validated.append(ValidatedClaim(key: key, charStart: cStart, charEnd: cEnd))
    }
    return validated
  }

  private static func apply(_ replacements: [Replacement], to base: AttributedString) -> AttributedString {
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

  /// UTF-8 byte offset in `text` → character offset (for `AttributedString` indexing).
  static func characterOffset(_ byteOffset: Int, in text: String) -> Int? {
    guard byteOffset >= 0,
          let u = text.utf8.index(text.utf8.startIndex, offsetBy: byteOffset, limitedBy: text.utf8.endIndex),
          let c = u.samePosition(in: text) else { return nil }
    return text.distance(from: text.startIndex, to: c)
  }
}
