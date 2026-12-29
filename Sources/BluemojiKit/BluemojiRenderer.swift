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

    var replacements: [Replacement] = []
    var isComplete = true
    for claim in validated {
      guard
        let itemResult = catalog.cachedVerifiedItemResult(
          did: claim.key.did, name: claim.key.name, record: claim.key.record)
      else {
        isComplete = false
        continue
      }
      guard case .success(let item) = itemResult else { continue }
      if item.adultOnly && !allowAdult { continue }  // gate → keep :alias:
      guard let key = Self.glyphKey(for: item) else { continue }
      guard let glyphResult = glyphCache.cachedResult(for: key) else {
        isComplete = false
        continue
      }
      guard case .success(let glyph) = glyphResult else { continue }
      if let run = AttributedString(adaptiveImageGlyph: glyph) {
        replacements.append(
          Replacement(charStart: claim.charStart, charEnd: claim.charEnd, run: run))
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
    await Self.performEnrich(
      base,
      text: text,
      facets: facets,
      allowAdult: allowAdult,
      glyphCache: glyphCache,
      configuration: configuration,
      catalog: catalog,
      operationLimiter: operationLimiter,
      forgeQueue: forgeQueue,
      makeGlyph: makeGlyph)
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
    allowAdult: Bool,
    glyphCache: BluemojiReadCache<GlyphKey, NSAdaptiveImageGlyph>,
    configuration: BluemojiConfiguration,
    catalog: BluemojiCatalog,
    operationLimiter: AsyncConcurrencyLimiter,
    forgeQueue: GlyphForgeQueue,
    makeGlyph: @escaping GlyphForge
  ) async -> AttributedString {
    guard !Task.isCancelled else { return base }
    let claims = BluemojiFacet.claims(in: facets, allowAdult: allowAdult)
      .prefix(maximumClaimsPerPost)
    guard !claims.isEmpty, String(base.characters).utf8.elementsEqual(text.utf8) else {
      return base
    }
    let validClaims = validatedClaims(claims, in: text, facets: facets)
    guard !validClaims.isEmpty else { return base }

    // Deduplicate lookups within this post; permanent misses stay cached for a
    // short TTL while transient failures retry on the next render.
    var uniqueKeys: [ItemKey] = []
    var seenKeys: Set<ItemKey> = []
    for claim in validClaims where seenKeys.insert(claim.key).inserted {
      uniqueKeys.append(claim.key)
    }

    // Resolve warm cache hits immediately without consuming limiter permits.
    var resolved: [ItemKey: NSAdaptiveImageGlyph] = [:]
    var uncachedKeys: [ItemKey] = []
    for key in uniqueKeys {
      if let itemResult = catalog.cachedVerifiedItemResult(
        did: key.did, name: key.name, record: key.record)
      {
        guard case .success(let item) = itemResult else { continue }
        if item.adultOnly && !allowAdult { continue }
        guard let glyphKey = glyphKey(for: item) else { continue }
        if let glyphResult = glyphCache.cachedResult(for: glyphKey) {
          if case .success(let glyph) = glyphResult {
            resolved[key] = glyph
          }
          continue
        }
      }
      uncachedKeys.append(key)
    }

    let batchSize = max(1, configuration.maximumConcurrentOperations)
    for start in stride(from: 0, to: uncachedKeys.count, by: batchSize) {
      guard !Task.isCancelled else { return base }
      let batch = uncachedKeys[start..<min(start + batchSize, uncachedKeys.count)]
      let batchResults = await withTaskGroup(of: (ItemKey, NSAdaptiveImageGlyph?).self) { group in
        for key in batch {
          group.addTask {
            guard !Task.isCancelled else { return (key, nil) }
            guard let item = await verify(key, catalog: catalog),
              !item.adultOnly || allowAdult
            else { return (key, nil) }
            guard !Task.isCancelled else { return (key, nil) }
            let resolvedGlyph = await glyph(
              for: item,
              glyphCache: glyphCache,
              configuration: configuration,
              catalog: catalog,
              operationLimiter: operationLimiter,
              forgeQueue: forgeQueue,
              makeGlyph: makeGlyph)
            return (key, resolvedGlyph)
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
    return splice(base, claims: validClaims, resolved: resolved)
  }

  private static func splice(
    _ base: AttributedString,
    claims: [ValidatedClaim],
    resolved: [ItemKey: NSAdaptiveImageGlyph]
  ) -> AttributedString {
    var replacements: [Replacement] = []
    for claim in claims {
      guard let glyph = resolved[claim.key],
        let run = AttributedString(adaptiveImageGlyph: glyph)
      else { continue }
      replacements.append(Replacement(charStart: claim.charStart, charEnd: claim.charEnd, run: run))
    }
    return apply(replacements, to: base)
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
      }
    }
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
    if item.adultOnly && !allowAdult { return }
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

  private static func verify(
    _ key: ItemKey,
    catalog: BluemojiCatalog
  ) async -> VerifiedItem? {
    await catalog.verify(did: key.did, name: key.name, record: key.record)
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
    let parsed = view.inlineFormats
    return VerifiedItem(
      did: did, name: view.name, alt: view.alt,
      adultOnly: view.adultOnly ?? false,
      png128CID: parsed?.png128?.string,
      webp128CID: parsed?.webp128?.string,
      animated128CID: parsed?.animated128?.string)
  }

  nonisolated func pendingVerificationWaiterCount(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> Int {
    await catalog.pendingVerificationWaiterCount(did: did, name: name, record: record)
  }

  nonisolated func pendingOperationWaiterCount() -> Int {
    operationLimiter.pendingWaiterCount
  }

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
    // NSAdaptiveImageGlyph also interns descriptions by identifier. Keep
    // separate descriptions for the same blob without embedding alt text in IDs.
    let version = Data(SHA256.hash(data: Data(key.description.utf8))).base64EncodedString()
    let identifier = "\(key.identifier)/\(version)"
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
      validated.append(ValidatedClaim(key: key, charStart: start.offset, charEnd: end.offset))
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
