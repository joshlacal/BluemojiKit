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

/// Decision produced by evaluating a ``BluemojiLabelPolicy`` against a verified item.
public enum BluemojiModerationDecision: Sendable, Equatable {
  /// The item may be rendered as an inline glyph.
  case allow
  /// The item is gated by moderation policy with the matching reason(s).
  case gate(BluemojiGatingReason)
}

/// Why a verified Bluemoji item was gated instead of rendered.
public struct BluemojiGatingReason: Sendable, Equatable {
  /// Whether `adultOnly` on the verified item triggered gating.
  public let adultOnly: Bool
  /// Active label values (from ``VerifiedItem/labels``) that triggered gating.
  public let matchedLabels: [String]

  public init(adultOnly: Bool = false, matchedLabels: [String] = []) {
    self.adultOnly = adultOnly
    self.matchedLabels = matchedLabels
  }
}

/// Caller-provided moderation policy evaluated against each verified Bluemoji item.
public struct BluemojiLabelPolicy: Sendable {
  private let evaluator: @Sendable (VerifiedItem) -> BluemojiModerationDecision

  /// Create a policy from a custom evaluator closure.
  public init(_ evaluator: @escaping @Sendable (VerifiedItem) -> BluemojiModerationDecision) {
    self.evaluator = evaluator
  }

  /// Evaluate whether `item` may be rendered or should be gated.
  public func evaluate(_ item: VerifiedItem) -> BluemojiModerationDecision {
    evaluator(item)
  }

  /// Default policy: gates `adultOnly` items unless `allowAdult` is `true`, and gates
  /// any item carrying active moderation labels not in `allowedLabels`.
  public static func `default`(
    allowAdult: Bool = false,
    allowedLabels: Set<String> = []
  ) -> BluemojiLabelPolicy {
    BluemojiLabelPolicy { item in
      let gatedByAdult = item.adultOnly && !allowAdult
      let matched = item.activeLabelValues.filter { !allowedLabels.contains($0) }
      if gatedByAdult || !matched.isEmpty {
        return .gate(BluemojiGatingReason(adultOnly: gatedByAdult, matchedLabels: matched))
      }
      return .allow
    }
  }
}

/// Per-facet resolution outcome returned by ``BluemojiRenderer/enrich(_:text:facets:policy:placeholder:)``.
public struct BluemojiFacetOutcome: Sendable, Equatable {
  public enum Status: Sendable, Equatable {
    /// The emoji was verified, allowed by policy, and spliced as an adaptive image glyph.
    case rendered(VerifiedItem)
    /// The emoji was verified but gated by policy and replaced with fallback or placeholder text.
    case gated(VerifiedItem, reason: BluemojiGatingReason, fallbackText: String)
    /// The emoji could not be found (e.g. 404/410) or failed verification against the source record.
    case notFound
    /// A transient network, server (5xx/429), or glyph-forging failure prevented rendering.
    case transientFailure
  }

  /// The facet claim this outcome corresponds to.
  public let claim: BluemojiClaim
  /// The outcome for this facet claim.
  public let status: Status

  public init(claim: BluemojiClaim, status: Status) {
    self.claim = claim
    self.status = status
  }
}

/// Structured result from enriching post text with verified Bluemoji glyphs.
public struct BluemojiEnrichmentResult: Sendable, Equatable {
  /// The updated attributed string with rendered glyphs and gated placeholders applied.
  public let attributedString: AttributedString
  /// One outcome record per valid Bluemoji facet claim processed in the post.
  public let outcomes: [BluemojiFacetOutcome]

  public init(attributedString: AttributedString, outcomes: [BluemojiFacetOutcome]) {
    self.attributedString = attributedString
    self.outcomes = outcomes
  }
}

/// Renders verified Bluemoji glyphs into post text.
///
/// Detects `blue.moji.richtext.facet` claims, verifies each against the AppView
/// (`blue.moji.collection.getItem`), evaluates the caller's ``BluemojiLabelPolicy``
/// against the verified item's `adultOnly` flag and moderation `labels`, fetches the
/// verified blob when allowed, forges an adaptive image glyph, and splices it into
/// the post's `AttributedString`. Gated items are replaced with safe fallback text
/// (`fallbackText` or `"◌"`) or a caller-styled placeholder; lookup and transient
/// failures leave the `:alias:` text intact. Nothing renders from a self-attested facet.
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

  /// Replace `blue.moji` facet ranges in `base` with verified glyph runs or gated
  /// placeholders according to `policy`, returning both the updated `AttributedString`
  /// and per-facet outcome records.
  ///
  /// - Important: `base` must be the attributed form of `text` (same characters);
  ///   facet byte offsets are computed against `text` and applied to `base`.
  public func enrich(
    _ base: AttributedString,
    text: String,
    facets: [AppBskyRichtextFacet],
    policy: BluemojiLabelPolicy,
    placeholder: (@Sendable (VerifiedItem, BluemojiGatingReason) -> AttributedString)? = nil
  ) async -> BluemojiEnrichmentResult {
    let claims = BluemojiFacet.allClaims(in: facets)
    guard !claims.isEmpty, String(base.characters).utf8.elementsEqual(text.utf8) else {
      return BluemojiEnrichmentResult(attributedString: base, outcomes: [])
    }

    struct Replacement { let charStart: Int; let charEnd: Int; let run: AttributedString }
    var replacements: [Replacement] = []
    var outcomes: [BluemojiFacetOutcome] = []

    // The AppView may not have indexed a recent upload yet. Deduplicate failures
    // within this post only, so the next render can retry.
    var failed: [ItemKey: BluemojiFacetOutcome.Status] = [:]
    for claim in claims {
      let key = ItemKey(did: claim.did, name: claim.name, record: claim.record)
      guard let cStart = Self.characterOffset(claim.byteStart, in: text),
            let cEnd = Self.characterOffset(claim.byteEnd, in: text), cStart < cEnd,
            text.utf8.dropFirst(claim.byteStart).prefix(claim.byteEnd - claim.byteStart)
              .elementsEqual(claim.name.utf8),
            facets.lazy.filter({ $0.index.byteStart < claim.byteEnd && $0.index.byteEnd > claim.byteStart })
              .prefix(2).count == 1
      else { continue }

      if let cachedFailure = failed[key] {
        outcomes.append(BluemojiFacetOutcome(claim: claim, status: cachedFailure))
        continue
      }

      let item: VerifiedItem
      switch await verifyOutcome(key) {
      case let .success(verified):
        item = verified
      case let .failure(failureStatus):
        failed[key] = failureStatus
        outcomes.append(BluemojiFacetOutcome(claim: claim, status: failureStatus))
        continue
      }

      switch policy.evaluate(item) {
      case let .gate(reason):
        let fallback = item.effectiveFallbackText
        let run = placeholder?(item, reason) ?? AttributedString(fallback)
        replacements.append(Replacement(charStart: cStart, charEnd: cEnd, run: run))
        outcomes.append(BluemojiFacetOutcome(
          claim: claim,
          status: .gated(item, reason: reason, fallbackText: fallback)))
      case .allow:
        guard item.inlineCID != nil else {
          outcomes.append(BluemojiFacetOutcome(claim: claim, status: .notFound))
          continue
        }
        guard let glyph = await glyph(for: item),
              let run = AttributedString(adaptiveImageGlyph: glyph)
        else {
          outcomes.append(BluemojiFacetOutcome(claim: claim, status: .transientFailure))
          continue
        }
        replacements.append(Replacement(charStart: cStart, charEnd: cEnd, run: run))
        outcomes.append(BluemojiFacetOutcome(claim: claim, status: .rendered(item)))
      }
    }

    guard !replacements.isEmpty else {
      return BluemojiEnrichmentResult(attributedString: base, outcomes: outcomes)
    }

    // Apply highest-offset-first so earlier character offsets stay valid.
    var enriched = base
    for r in replacements.sorted(by: { $0.charStart > $1.charStart }) {
      let count = enriched.characters.count
      guard r.charStart >= 0, r.charStart < r.charEnd, r.charEnd <= count else { continue }
      let s = enriched.index(enriched.startIndex, offsetByCharacters: r.charStart)
      let e = enriched.index(enriched.startIndex, offsetByCharacters: r.charEnd)
      enriched.replaceSubrange(s..<e, with: r.run)
    }
    return BluemojiEnrichmentResult(attributedString: enriched, outcomes: outcomes)
  }

  /// Replace `blue.moji` facet ranges in `base` with verified glyph runs.
  /// Gated items are replaced with safe fallback text; unresolved items remain unchanged.
  ///
  /// - Important: `base` must be the attributed form of `text` (same characters);
  ///   facet byte offsets are computed against `text` and applied to `base`.
  public func enrich(
    _ base: AttributedString,
    text: String,
    facets: [AppBskyRichtextFacet],
    allowAdult: Bool
  ) async -> AttributedString {
    await enrich(
      base,
      text: text,
      facets: facets,
      policy: .default(allowAdult: allowAdult)
    ).attributedString
  }

  // MARK: Verification

  func verify(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> VerifiedItem? {
    await verify(ItemKey(did: did, name: name, record: record))
  }

  private func verify(_ key: ItemKey) async -> VerifiedItem? {
    guard case let .success(item) = await verifyOutcome(key) else { return nil }
    return item
  }

  private enum VerifyResult {
    case success(VerifiedItem)
    case failure(BluemojiFacetOutcome.Status)
  }

  private func verifyOutcome(_ key: ItemKey) async -> VerifyResult {
    do {
      let item = try await itemCache.value(for: key) { [configuration, session] in
        let url = try configuration.requestURL(BlueMojiCollectionGetItem.typeIdentifier, [
          "repo": key.did,
          "name": BluemojiCatalog.lookupName(key.name, key: key.record?.uri.recordKey),
        ])
        // The local HTTP cache must not outlive our verification of labels and identity.
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
          throw URLError(.badServerResponse)
        }
        if [400, 404, 410].contains(http.statusCode) {
          throw BluemojiError.unavailable
        }
        guard http.statusCode == 200 else {
          throw URLError(.badServerResponse)
        }
        guard let item = Self.decodeItem(data, record: key.record),
              item.did == key.did, item.name == key.name
        else { throw BluemojiError.unavailable }
        return item
      }
      return .success(item)
    } catch BluemojiError.unavailable {
      return .failure(.notFound)
    } catch {
      return .failure(.transientFailure)
    }
  }

  /// Decode a `getItem` response body into a ``VerifiedItem``. Returns `nil` if the
  /// body is unusable, has malformed moderation fields, or lacks a concrete `did` (unverifiable).
  static func decodeItem(_ data: Data, record: ComAtprotoRepoStrongRef? = nil) -> VerifiedItem? {
    guard let output = try? JSONDecoder().decode(BlueMojiCollectionGetItem.Output.self, from: data)
    else { return nil }
    let view = output.item
    guard view.hasValidModerationFields, let did = view.did?.didString(), output.uri.authority == did,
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
      labels: view.labels ?? [],
      fallbackText: view.fallbackText,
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

  /// UTF-8 byte offset in `text` → character offset (for `AttributedString` indexing).
  static func characterOffset(_ byteOffset: Int, in text: String) -> Int? {
    guard byteOffset >= 0,
          let u = text.utf8.index(text.utf8.startIndex, offsetBy: byteOffset, limitedBy: text.utf8.endIndex),
          let c = u.samePosition(in: text) else { return nil }
    return text.distance(from: text.startIndex, to: c)
  }
}
