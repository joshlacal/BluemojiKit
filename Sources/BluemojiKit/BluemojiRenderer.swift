import AdaptiveGlyphKit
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

/// Per-facet resolution outcome returned by
/// ``BluemojiRenderer/enrich(_:text:facets:policy:placeholder:)``.
public struct BluemojiFacetOutcome: Sendable, Equatable {
  public enum Status: Sendable, Equatable {
    /// The emoji was verified, allowed by policy, and spliced as an adaptive image glyph.
    case rendered(VerifiedItem)
    /// The emoji was verified but gated by policy and replaced with fallback or placeholder text.
    case gated(VerifiedItem, reason: BluemojiGatingReason, fallbackText: String)
    /// The emoji could not be found (e.g. 404/410) or failed verification against the source
    /// record.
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
  private struct GlyphKey: Hashable, Sendable {
    let identifier: String
    let description: String
  }

  private struct ValidatedClaim: Sendable {
    let claim: BluemojiClaim
    let key: ItemKey
    let charStart: Int
    let charEnd: Int
  }

<<<<<<< HEAD
  private enum KeyResolution: Sendable {
    case rendered(VerifiedItem, NSAdaptiveImageGlyph)
    case gated(VerifiedItem, BluemojiGatingReason)
    case notFound
    case transientFailure
=======
  private enum CachedResolution {
    case hit(NSAdaptiveImageGlyph)
    case terminalMiss
    case needsFetch
>>>>>>> pr-52
  }

  private struct Replacement {
    let charStart: Int
    let charEnd: Int
    let run: AttributedString
  }

  static let maximumVerificationBytes = BluemojiCatalog.maximumVerificationBytes
  static let maximumClaimsPerPost = 32
  static let enrichBatchSize = 4

  typealias GlyphForge = @Sendable (Data, String, String, CGFloat) -> NSAdaptiveImageGlyph?

  private let configuration: BluemojiConfiguration
  let session: URLSession
  private let catalog: BluemojiCatalog
  private let glyphCache: BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>
  private let operationLimiter: AsyncConcurrencyLimiter
  private let forgeQueue: GlyphForgeQueue
  private let makeGlyph: GlyphForge

  public init(
    configuration: BluemojiConfiguration = .default,
    session: URLSession = BluemojiTransport.defaultSession
  ) {
    self.init(
      configuration: configuration, session: session,
      verificationLifetime: .seconds(30), failureLifetime: .seconds(15))
  }

  init(
    configuration: BluemojiConfiguration = .default,
    session: URLSession,
    verificationLifetime: Duration,
    failureLifetime: Duration = .seconds(15),
    makeGlyph: @escaping GlyphForge = BluemojiRenderer.defaultMakeGlyph
  ) {
    self.configuration = configuration
    self.session = session
    let operationLimiter = AsyncConcurrencyLimiter(
      limit: configuration.maximumConcurrentOperations)
    self.operationLimiter = operationLimiter
    self.catalog = BluemojiCatalog(
      configuration: configuration,
      session: session,
      recordCacheLimit: 1024,
      recordLifetime: verificationLifetime,
      failureLifetime: failureLifetime,
      operationLimiter: operationLimiter)
    self.glyphCache = BluemojiReadCache(
      limit: 256,
      failureLifetime: failureLifetime,
      shouldCacheError: { BluemojiError.isPermanentReadFailure($0) })
    self.forgeQueue = GlyphForgeQueue(
      maxConcurrentForges: configuration.maximumConcurrentGlyphForges)
    self.makeGlyph = makeGlyph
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
      .prefix(Self.maximumClaimsPerPost)
    guard !claims.isEmpty, String(base.characters).utf8.elementsEqual(text.utf8) else {
      return (base, true)
    }
    let validated = Self.validatedClaims(claims, in: text, facets: facets)
    guard !validated.isEmpty else { return (base, true) }

    let policy = BluemojiLabelPolicy.default(allowAdult: allowAdult)
    var replacements: [Replacement] = []
    var isComplete = true
    for claim in validated {
      switch Self.cachedResolution(
        for: claim.key, allowAdult: allowAdult, catalog: catalog, glyphCache: glyphCache)
      {
      case .hit(let glyph):
        if let run = AttributedString(adaptiveImageGlyph: glyph) {
          replacements.append(
            Replacement(charStart: claim.charStart, charEnd: claim.charEnd, run: run))
        }
      case .terminalMiss:
        continue
<<<<<<< HEAD
      }
      guard case .success(let item) = itemResult else { continue }
      if case .gate = policy.evaluate(item) { continue }  // gate → keep :alias:
      guard let key = Self.glyphKey(for: item) else { continue }
      guard let glyphResult = glyphCache.cachedResult(for: key) else {
=======
      case .needsFetch:
>>>>>>> pr-52
        isComplete = false
      }
    }
    return (Self.apply(replacements, to: base), isComplete)
  }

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
    await Self.performEnrich(
      base,
      text: text,
      facets: facets,
      policy: policy,
      placeholder: placeholder,
      glyphCache: glyphCache,
      configuration: configuration,
      catalog: catalog,
      makeGlyph: makeGlyph)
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
    await Self.performEnrich(
      base,
      text: text,
      facets: facets,
      policy: .default(allowAdult: allowAdult),
      placeholder: nil,
      glyphCache: glyphCache,
      configuration: configuration,
      catalog: catalog,
      operationLimiter: operationLimiter,
      forgeQueue: forgeQueue,
      makeGlyph: makeGlyph
    ).attributedString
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
    await Self.performPrefetch(
      posts: posts,
      allowAdult: allowAdult,
      glyphCache: glyphCache,
      configuration: configuration,
      catalog: catalog,
      operationLimiter: operationLimiter,
      forgeQueue: forgeQueue,
      makeGlyph: makeGlyph)
  }

  private static func performEnrich(
    _ base: AttributedString,
    text: String,
    facets: [AppBskyRichtextFacet],
    policy: BluemojiLabelPolicy,
    placeholder: (@Sendable (VerifiedItem, BluemojiGatingReason) -> AttributedString)?,
    glyphCache: BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>,
    configuration: BluemojiConfiguration,
    catalog: BluemojiCatalog,
    operationLimiter: AsyncConcurrencyLimiter,
    forgeQueue: GlyphForgeQueue,
    makeGlyph: @escaping GlyphForge
  ) async -> BluemojiEnrichmentResult {
    guard !Task.isCancelled else {
      return BluemojiEnrichmentResult(attributedString: base, outcomes: [])
    }
    let claims = BluemojiFacet.allClaims(in: facets).prefix(maximumClaimsPerPost)
    guard !claims.isEmpty, String(base.characters).utf8.elementsEqual(text.utf8) else {
      return BluemojiEnrichmentResult(attributedString: base, outcomes: [])
    }
    let validClaims = validatedClaims(claims, in: text, facets: facets)
    guard !validClaims.isEmpty else {
      return BluemojiEnrichmentResult(attributedString: base, outcomes: [])
    }

    // Deduplicate lookups within this post; permanent misses stay cached for a
    // short TTL while transient failures retry on the next render.
    var uniqueKeys: [ItemKey] = []
    var seenKeys: Set<ItemKey> = []
    for claim in validClaims where seenKeys.insert(claim.key).inserted {
      uniqueKeys.append(claim.key)
    }

<<<<<<< HEAD
    // Resolve warm cache hits immediately without consuming limiter permits.
    var resolved: [ItemKey: KeyResolution] = [:]
    var uncachedKeys: [ItemKey] = []
    for key in uniqueKeys {
      if let itemResult = catalog.cachedVerifiedItemResult(
        did: key.did, name: key.name, record: key.record)
      {
        switch itemResult {
        case .failure:
          resolved[key] = .notFound
          continue
        case .success(let item):
          switch policy.evaluate(item) {
          case .gate(let reason):
            resolved[key] = .gated(item, reason)
            continue
          case .allow:
            guard let glyphKey = glyphKey(for: item) else {
              resolved[key] = .notFound
              continue
            }
            if let glyphResult = glyphCache.cachedResult(for: glyphKey) {
              switch glyphResult {
              case .success(let glyph):
                resolved[key] = .rendered(item, glyph)
              case .failure:
                resolved[key] = .transientFailure
              }
              continue
            }
          }
        }
      }
      uncachedKeys.append(key)
    }

    let batchSize = max(1, configuration.maximumConcurrentOperations)
    for start in stride(from: 0, to: uncachedKeys.count, by: batchSize) {
      guard !Task.isCancelled else {
        return BluemojiEnrichmentResult(attributedString: base, outcomes: [])
      }
      let batch = uncachedKeys[start..<min(start + batchSize, uncachedKeys.count)]
      let batchResults = await withTaskGroup(of: (ItemKey, KeyResolution).self) { group in
        for key in batch {
          group.addTask {
            guard !Task.isCancelled else { return (key, .transientFailure) }
            let item: VerifiedItem
            switch await verifyOutcome(key, catalog: catalog) {
            case .success(let verified):
              item = verified
            case .failure(.notFound):
              return (key, .notFound)
            case .failure:
              return (key, .transientFailure)
            }
            switch policy.evaluate(item) {
            case .gate(let reason):
              return (key, .gated(item, reason))
            case .allow:
              guard item.inlineCID != nil else { return (key, .notFound) }
              guard !Task.isCancelled,
                let glyph = await glyph(
                  for: item,
                  glyphCache: glyphCache,
                  configuration: configuration,
                  catalog: catalog,
                  operationLimiter: operationLimiter,
                  forgeQueue: forgeQueue,
                  makeGlyph: makeGlyph)
              else {
                return (key, .transientFailure)
              }
              return (key, .rendered(item, glyph))
            }
          }
        }
        var results: [(ItemKey, KeyResolution)] = []
        for await result in group {
          results.append(result)
        }
        return results
      }
      for (key, resolution) in batchResults {
        resolved[key] = resolution
=======
    var resolved: [ItemKey: NSAdaptiveImageGlyph] = [:]
    var pendingKeys: [ItemKey] = []
    for key in uniqueKeys {
      switch cachedResolution(
        for: key, allowAdult: allowAdult, catalog: catalog, glyphCache: glyphCache)
      {
      case .hit(let glyph):
        resolved[key] = glyph
      case .terminalMiss:
        continue
      case .needsFetch:
        pendingKeys.append(key)
      }
    }

    if !pendingKeys.isEmpty {
      let fetched = await BoundedConcurrency.map(pendingKeys, maxConcurrency: enrichBatchSize) {
        key -> (ItemKey, NSAdaptiveImageGlyph?) in
        guard !Task.isCancelled,
          let item = await verify(key, catalog: catalog),
          !item.adultOnly || allowAdult,
          !Task.isCancelled,
          let glyph = await glyph(
            for: item, glyphCache: glyphCache, configuration: configuration, catalog: catalog,
            makeGlyph: makeGlyph)
        else { return (key, nil) }
        return (key, glyph)
      }
      for (key, glyph) in fetched {
        if let glyph {
          resolved[key] = glyph
        }
>>>>>>> pr-52
      }
    }

    guard !Task.isCancelled else {
      return BluemojiEnrichmentResult(attributedString: base, outcomes: [])
    }
    var replacements: [Replacement] = []
    var outcomes: [BluemojiFacetOutcome] = []
    for validated in validClaims {
      switch resolved[validated.key] {
      case .rendered(let item, let glyph):
        if let run = AttributedString(adaptiveImageGlyph: glyph) {
          replacements.append(
            Replacement(charStart: validated.charStart, charEnd: validated.charEnd, run: run))
          outcomes.append(BluemojiFacetOutcome(claim: validated.claim, status: .rendered(item)))
        } else {
          outcomes.append(BluemojiFacetOutcome(claim: validated.claim, status: .transientFailure))
        }
      case .gated(let item, let reason):
        let fallback = item.effectiveFallbackText
        let run = placeholder?(item, reason) ?? AttributedString(fallback)
        replacements.append(
          Replacement(charStart: validated.charStart, charEnd: validated.charEnd, run: run))
        outcomes.append(
          BluemojiFacetOutcome(
            claim: validated.claim,
            status: .gated(item, reason: reason, fallbackText: fallback)))
      case .notFound:
        outcomes.append(BluemojiFacetOutcome(claim: validated.claim, status: .notFound))
      case .transientFailure, nil:
        outcomes.append(BluemojiFacetOutcome(claim: validated.claim, status: .transientFailure))
      }
    }
    return BluemojiEnrichmentResult(
      attributedString: apply(replacements, to: base),
      outcomes: outcomes)
  }

  private static func performPrefetch(
    posts: [(text: String, facets: [AppBskyRichtextFacet])],
    allowAdult: Bool,
    glyphCache: BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>,
    configuration: BluemojiConfiguration,
    catalog: BluemojiCatalog,
    operationLimiter: AsyncConcurrencyLimiter,
    forgeQueue: GlyphForgeQueue,
    makeGlyph: @escaping GlyphForge
  ) async {
    var seen: Set<ItemKey> = []
    var keys: [ItemKey] = []
    for post in posts {
      let claims = BluemojiFacet.claims(in: post.facets, allowAdult: allowAdult)
        .prefix(maximumClaimsPerPost)
      guard !claims.isEmpty else { continue }
      for claim in validatedClaims(claims, in: post.text, facets: post.facets) {
        if seen.insert(claim.key).inserted {
          keys.append(claim.key)
        }
      }
    }
<<<<<<< HEAD

    // Skip keys that are already warm in both caches so prefetch never waits
    // on limiter permits for cached work.
    var uncachedKeys: [ItemKey] = []
    for key in keys {
      if let itemResult = catalog.cachedVerifiedItemResult(
        did: key.did, name: key.name, record: key.record)
      {
        guard case .success(let item) = itemResult else { continue }
        if item.adultOnly && !allowAdult { continue }
        guard let glyphKey = glyphKey(for: item) else { continue }
        if glyphCache.cachedResult(for: glyphKey) != nil { continue }
      }
      uncachedKeys.append(key)
    }
    guard !uncachedKeys.isEmpty else { return }

    let batchSize = max(1, configuration.maximumConcurrentOperations)
    for start in stride(from: 0, to: uncachedKeys.count, by: batchSize) {
      if Task.isCancelled { return }
      let batch = uncachedKeys[start..<min(start + batchSize, uncachedKeys.count)]
      await withTaskGroup(of: Void.self) { group in
        for key in batch {
          group.addTask {
            guard !Task.isCancelled else { return }
            await prefetchItem(
              key,
              allowAdult: allowAdult,
              glyphCache: glyphCache,
              configuration: configuration,
              catalog: catalog,
              operationLimiter: operationLimiter,
              forgeQueue: forgeQueue,
              makeGlyph: makeGlyph)
          }
        }
=======
    guard !Task.isCancelled else { return }
    let pendingKeys = keys.filter { key in
      switch cachedResolution(
        for: key, allowAdult: allowAdult, catalog: catalog, glyphCache: glyphCache)
      {
      case .hit, .terminalMiss:
        return false
      case .needsFetch:
        return true
>>>>>>> pr-52
      }
    }
    guard !pendingKeys.isEmpty else { return }

    await BoundedConcurrency.forEach(pendingKeys, maxConcurrency: enrichBatchSize) { key in
      await prefetchItem(
        key,
        allowAdult: allowAdult,
        glyphCache: glyphCache,
        configuration: configuration,
        catalog: catalog,
        makeGlyph: makeGlyph)
    }
  }

  private static func cachedResolution(
    for key: ItemKey,
    allowAdult: Bool,
    catalog: BluemojiCatalog,
    glyphCache: BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>
  ) -> CachedResolution {
    guard
      let itemResult = catalog.cachedVerifiedItemResult(
        did: key.did, name: key.name, record: key.record)
    else { return .needsFetch }
    guard case .success(let item) = itemResult else { return .terminalMiss }
    if item.adultOnly && !allowAdult { return .terminalMiss }  // gate → keep :alias:
    guard let glyphKey = glyphKey(for: item) else { return .terminalMiss }
    guard let glyphResult = glyphCache.cachedResult(for: glyphKey) else { return .needsFetch }
    guard case .success(let glyph) = glyphResult else { return .terminalMiss }
    return .hit(glyph)
  }

  private static func prefetchItem(
    _ key: ItemKey,
    allowAdult: Bool,
    glyphCache: BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>,
    configuration: BluemojiConfiguration,
    catalog: BluemojiCatalog,
    operationLimiter: AsyncConcurrencyLimiter,
    forgeQueue: GlyphForgeQueue,
    makeGlyph: @escaping GlyphForge
  ) async {
    guard !Task.isCancelled,
      let item = await verify(key, catalog: catalog)
    else { return }
    if case .gate = BluemojiLabelPolicy.default(allowAdult: allowAdult).evaluate(item) { return }
    _ = await glyph(
      for: item,
      glyphCache: glyphCache,
      configuration: configuration,
      catalog: catalog,
      operationLimiter: operationLimiter,
      forgeQueue: forgeQueue,
      makeGlyph: makeGlyph)
  }

  // MARK: Verification

  nonisolated func verify(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> VerifiedItem? {
    await Self.verify(
      ItemKey(did: did, name: name, record: record),
      catalog: catalog)
  }

  private enum VerifyResult: Sendable {
    case success(VerifiedItem)
    case failure(BluemojiFacetOutcome.Status)
  }

  private static func verify(
    _ key: ItemKey,
    catalog: BluemojiCatalog
  ) async -> VerifiedItem? {
    await catalog.verify(did: key.did, name: key.name, record: key.record)
  }

  private static func verifyOutcome(
    _ key: ItemKey,
    catalog: BluemojiCatalog
  ) async -> VerifyResult {
    do {
      let item = try await catalog.verifyItem(
        did: key.did, name: key.name, record: key.record)
      return .success(item)
    } catch BluemojiError.unavailable {
      return .failure(.notFound)
    } catch is DecodingError {
      return .failure(.notFound)
    } catch {
      return .failure(.transientFailure)
    }
  }

  /// Decode a `getItem` output into a ``VerifiedItem``. Returns `nil` if the
  /// view has malformed moderation fields or lacks a concrete `did` (unverifiable).
  static func decodeItem(
    _ output: BlueMojiCollectionGetItem.Output,
    record: ComAtprotoRepoStrongRef? = nil
  ) -> VerifiedItem? {
    let view = output.item
    guard view.hasValidModerationFields, let did = view.did?.didString(),
      output.uri.authority == did,
      output.uri.collection == BlueMojiCollectionItem.typeIdentifier,
      view.uri == nil || output.uri == view.uri,
      record == nil || (output.uri == record?.uri && view.cid == record?.cid)
    else { return nil }
    let parsed = view.inlineFormats
    return VerifiedItem(
      did: did, name: view.name, alt: view.alt,
      adultOnly: view.adultOnly ?? false,
      labels: view.labels ?? [],
      fallbackText: view.fallbackText,
      png128CID: parsed?.png128?.string,
      webp128CID: parsed?.webp128?.string,
      animated128CID: parsed?.animated128?.string)
  }

<<<<<<< HEAD
  /// Decode a `getItem` response body into a ``VerifiedItem``. Returns `nil` if the
  /// body is unusable, has malformed moderation fields, or lacks a concrete `did` (unverifiable).
  static func decodeItem(_ data: Data, record: ComAtprotoRepoStrongRef? = nil) -> VerifiedItem? {
    guard let output = try? JSONDecoder().decode(BlueMojiCollectionGetItem.Output.self, from: data)
    else { return nil }
    return decodeItem(output, record: record)
  }

=======
>>>>>>> pr-52
  nonisolated func pendingVerificationWaiterCount(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> Int {
    await catalog.pendingVerificationWaiterCount(did: did, name: name, record: record)
  }

<<<<<<< HEAD
  nonisolated func pendingOperationWaiterCount() -> Int {
    operationLimiter.pendingWaiterCount
  }

=======
>>>>>>> pr-52
  // MARK: Glyph

  nonisolated func glyph(for item: VerifiedItem) async -> NSAdaptiveImageGlyph? {
    await Self.glyph(
      for: item,
      glyphCache: glyphCache,
      configuration: configuration,
      catalog: catalog,
      operationLimiter: operationLimiter,
      forgeQueue: forgeQueue,
      makeGlyph: makeGlyph)
  }

  private static func glyph(
    for item: VerifiedItem,
    glyphCache: BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>,
    configuration: BluemojiConfiguration,
    catalog: BluemojiCatalog,
    operationLimiter: AsyncConcurrencyLimiter,
    forgeQueue: GlyphForgeQueue,
    makeGlyph: @escaping GlyphForge
  ) async -> NSAdaptiveImageGlyph? {
    guard let key = glyphKey(for: item) else { return nil }
    return try? await glyphCache.value(for: key) {
      try await operationLimiter.withPermit {
        try await performGlyph(
          item: item,
          key: key,
          configuration: configuration,
          catalog: catalog,
          forgeQueue: forgeQueue,
          makeGlyph: makeGlyph)
      }
    }
  }

  static func defaultMakeGlyph(
    imageData: Data,
    contentIdentifier: String,
    accessibilityDescription: String,
    maximumDimension: CGFloat
  ) -> NSAdaptiveImageGlyph? {
    AdaptiveImageGlyphForge.makeGlyph(
      imageData: imageData,
      contentIdentifier: contentIdentifier,
      accessibilityDescription: accessibilityDescription,
      maximumDimension: maximumDimension)
  }

  private static func performGlyph(
    item: VerifiedItem,
    key: GlyphKey,
    configuration: BluemojiConfiguration,
    catalog: BluemojiCatalog,
    forgeQueue: GlyphForgeQueue,
    makeGlyph: @escaping GlyphForge
  ) async throws -> NSAdaptiveImageGlyph {
    try Task.checkCancellation()
    guard let cid = item.inlineCID else { throw BluemojiError.unavailable }
    let url = try configuration.assetURL(did: item.did, cid: cid)
    let data = try await catalog.rasterData(url, expectedCID: cid, sticker: false)
    try Task.checkCancellation()
    // AdaptiveGlyphKit isolates TIFF DocumentName by accessibility description
    // by default, so passing the logical identifier preserves distinct labels.
    let identifier = key.identifier
    let description = key.description
    let maximumDimension = configuration.maximumDimension
    guard
      let glyph = try await forgeQueue.run({
        makeGlyph(data, identifier, description, maximumDimension)
      })
    else { throw BluemojiError.invalidImage }
    return glyph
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
        !suffix.dropFirst().isEmpty
      {
        return true
      }
    }
    if body.hasSuffix(stem) {
      let prefix = body.dropLast(stem.count)
      if let separator = prefix.last, disambiguationSeparators.contains(separator),
        !prefix.dropLast().isEmpty
      {
        return true
      }
    }
    return false
  }

  private static func glyphKey(for item: VerifiedItem) -> GlyphKey? {
    guard let cid = item.inlineCID, !item.did.isEmpty else { return nil }
    let alt = item.alt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return GlyphKey(identifier: "\(item.did)/\(cid)", description: alt.isEmpty ? item.name : alt)
  }

  private static func validatedClaims<S: Sequence>(
    _ claims: S,
    in text: String,
    facets: [AppBskyRichtextFacet]
  ) -> [ValidatedClaim] where S.Element == BluemojiClaim {
    let sortedClaims = claims.sorted {
      ($0.byteStart, $0.byteEnd) < ($1.byteStart, $1.byteEnd)
    }
    let utf8 = text.utf8
    let utf8End = utf8.endIndex
    var utf8Index = utf8.startIndex
    var utf8Offset = 0
    var charIndex = text.startIndex
    var charOffset = 0

    func advance(to targetByteOffset: Int) -> (index: String.Index, offset: Int)? {
      guard targetByteOffset >= utf8Offset,
        let nextUTF8 = utf8.index(
          utf8Index, offsetBy: targetByteOffset - utf8Offset, limitedBy: utf8End),
        let nextChar = nextUTF8.samePosition(in: text)
      else { return nil }
      charOffset += text.distance(from: charIndex, to: nextChar)
      charIndex = nextChar
      utf8Index = nextUTF8
      utf8Offset = targetByteOffset
      return (nextChar, charOffset)
    }

    var validated: [ValidatedClaim] = []
    for claim in sortedClaims {
      guard claim.byteStart >= utf8Offset,
        claim.byteStart < claim.byteEnd,
        facets.lazy.filter({
          $0.index.byteStart < claim.byteEnd && $0.index.byteEnd > claim.byteStart
        })
        .prefix(2).count == 1
      else { continue }
      guard let start = advance(to: claim.byteStart),
        let end = advance(to: claim.byteEnd),
        start.offset < end.offset,
        matchesAliasSpan(text[start.index..<end.index], claimName: claim.name)
      else { continue }
      let key = ItemKey(did: claim.did, name: claim.name, record: claim.record)
      validated.append(
        ValidatedClaim(claim: claim, key: key, charStart: start.offset, charEnd: end.offset))
    }
    return validated
  }

  private static func apply(_ replacements: [Replacement], to base: AttributedString)
    -> AttributedString
  {
    guard !replacements.isEmpty else { return base }
    let sorted = replacements.sorted {
      ($0.charStart, $0.charEnd) < ($1.charStart, $1.charEnd)
    }
    let characters = base.characters
    let endIndex = characters.endIndex
    var result = AttributedString()
    var cursorIndex = characters.startIndex
    var cursorOffset = 0
    var appliedAny = false

    for replacement in sorted {
      guard replacement.charStart >= cursorOffset,
        replacement.charStart < replacement.charEnd,
        let start = characters.index(
          cursorIndex, offsetBy: replacement.charStart - cursorOffset, limitedBy: endIndex),
        let end = characters.index(
          start, offsetBy: replacement.charEnd - replacement.charStart, limitedBy: endIndex)
      else { continue }

      if cursorIndex < start {
        result.append(base[cursorIndex..<start])
      }

      var run = replacement.run
      if let inherited = base[start..<end].runs.first?.attributes {
        run.mergeAttributes(inherited, mergePolicy: .keepCurrent)
      }
      result.append(run)

      cursorIndex = end
      cursorOffset = replacement.charEnd
      appliedAny = true
    }

    guard appliedAny else { return base }
    if cursorIndex < endIndex {
      result.append(base[cursorIndex..<endIndex])
    }
    return result
  }
}
