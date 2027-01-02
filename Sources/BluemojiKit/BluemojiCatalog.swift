import Foundation
import ImageIO
import Petrel
import PetrelBluemoji
import Synchronization

public struct BluemojiPage: Sendable {
  public let items: [BluemojiItem]
  public let cursor: String?
}

public enum BluemojiError: Error, LocalizedError, Equatable, Sendable {
  case unavailable, invalidName, missingAlt, altTooLong, invalidImage, unsupportedImageFormat,
    animatedImageUnsupported, tooLarge, fileTooLarge, imageDimensionsTooLarge,
    imagePixelCountTooLarge
  case encodedImageTooLarge(limitBytes: Int)
  case uploadFailed, accountChanged
  case unauthorized, duplicateName, rateLimited
  case serverError(statusCode: Int, reason: String?)

  public var errorDescription: String? {
    switch self {
    case .unavailable: "This Bluemoji isn’t available."
    case .invalidName:
      "Use 1–64 letters (a–z), numbers, dots, underscores or hyphens. Start and end with a letter or number. Don’t use two hyphens in positions 3 and 4."
    case .missingAlt: "Add a description of your image."
    case .altTooLong: "Keep your description to 1,000 characters and 3,000 UTF-8 bytes or fewer."
    case .invalidImage: "Choose a readable image."
    case .unsupportedImageFormat:
      "Unsupported image format. Choose a PNG, JPEG, HEIC, WebP, or GIF image."
    case .animatedImageUnsupported:
      "Animated images aren’t supported yet. Choose a still image."
    case .tooLarge: "This image is too large. Choose a smaller or simpler image."
    case .fileTooLarge: "This image file is too large. Keep uploads to 32 MB or smaller."
    case .imageDimensionsTooLarge:
      "This image is too wide or tall. Keep the longest edge to 8,192 px or fewer."
    case .imagePixelCountTooLarge:
      "This image has too many pixels. Keep the total size to 50 megapixels or fewer."
    case .encodedImageTooLarge(let limitBytes):
      "This image couldn’t fit within the \(Self.formattedByteLimit(limitBytes)) PNG output limit. Choose a simpler image."
    case .uploadFailed:
      "Couldn’t create this Bluemoji. Check your account permissions and try an unused name."
    case .accountChanged: "Your active account has changed. Try again."
    case .unauthorized:
      "Your account doesn’t have permission to create this Bluemoji. Sign in again or check your account permissions."
    case .duplicateName: "You already have a Bluemoji with this name. Choose a different name."
    case .rateLimited: "Too many requests. Wait a moment and try again."
    case .serverError(let statusCode, let reason):
      if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
        "The Bluemoji service returned an error (HTTP \(statusCode): \(reason))."
      } else {
        "The Bluemoji service returned an error (HTTP \(statusCode))."
      }
    }
  }

  private static func formattedByteLimit(_ bytes: Int) -> String {
    if bytes >= 1_000 && bytes.isMultiple(of: 1_000) {
      return "\(bytes / 1_000) KB"
    }
    return "\(bytes) bytes"
  }

  static func isPermanentReadFailure(_ error: Error) -> Bool {
    guard let error = error as? BluemojiError else { return false }
    switch error {
    case .unavailable, .invalidImage, .tooLarge:
      return true
    default:
      return false
    }
  }
}

/// Public, unauthenticated AppView reads. Writes go directly to the account's PDS.
public struct BluemojiCatalog: Sendable {
  static let maximumMetadataBytes = 2_000_000
  static let maximumVerificationBytes = 65_536
  static let maximumSearchQueryUTF8Bytes = 100
  static let defaultRecordCacheLimit = 1024
  static let defaultRecordLifetime: Duration = .seconds(30)
  static let defaultFailureLifetime: Duration = .seconds(15)

  let configuration: BluemojiConfiguration
  let session: URLSession

  static func truncatedSearchQuery(
    _ query: String, maxUTF8Bytes: Int = maximumSearchQueryUTF8Bytes
  ) -> String {
    guard maxUTF8Bytes > 0 else { return "" }
    if query.utf8.count <= maxUTF8Bytes { return query }
    var result = ""
    var byteCount = 0
    for character in query {
      let characterBytes = character.utf8.count
      if byteCount + characterBytes > maxUTF8Bytes {
        break
      }
      result.append(character)
      byteCount += characterBytes
    }
    return result
  }

  // getItem consumes an alias and derives its record key. Literal xn-- keys
  // are reserved and fail validation. Keep historical noncanonical keys intact.
  static func lookupName(_ name: String, key: String?) -> String {
    guard let key, !key.hasPrefix("xn--") else { return name }
    return key
  }

  private struct Lookup: Hashable, Sendable {
    let host: URL
    let did: String
    let name: String
    let key: String
  }

  private struct ResolvedRecord: Sendable {
    let item: BluemojiItem?
    let verifiedItem: VerifiedItem?
    let uri: ATProtocolURI
    let cid: CIDString?
  }

  private struct Caches: Sendable {
    static let shared = Caches()
    let records: BluemojiReadCache<Lookup, ResolvedRecord>
    let assets: BluemojiReadCache<URL, Data>

    init(
      recordCacheLimit: Int = BluemojiCatalog.defaultRecordCacheLimit,
      recordLifetime: Duration = BluemojiCatalog.defaultRecordLifetime,
      failureLifetime: Duration = BluemojiCatalog.defaultFailureLifetime
    ) {
      self.records = BluemojiReadCache(
        limit: recordCacheLimit,
        lifetime: recordLifetime,
        failureLifetime: failureLifetime,
        shouldCacheError: { BluemojiError.isPermanentReadFailure($0) })
      self.assets = BluemojiReadCache(
        limit: 24,
        lifetime: .seconds(120),
        failureLifetime: failureLifetime,
        shouldCacheError: { BluemojiError.isPermanentReadFailure($0) })
    }
  }

  private let caches: Caches
  private let operationLimiter: AsyncConcurrencyLimiter?

  public init(
    configuration: BluemojiConfiguration = .default,
    session: URLSession = BluemojiTransport.defaultSession
  ) {
    self.init(
      configuration: configuration, session: session,
      recordCacheLimit: Self.defaultRecordCacheLimit,
      recordLifetime: Self.defaultRecordLifetime,
      failureLifetime: Self.defaultFailureLifetime)
  }

  init(
    configuration: BluemojiConfiguration = .default,
    session: URLSession = BluemojiTransport.defaultSession,
    recordCacheLimit: Int = Self.defaultRecordCacheLimit,
    recordLifetime: Duration,
    failureLifetime: Duration = Self.defaultFailureLifetime,
    operationLimiter: AsyncConcurrencyLimiter? = nil
  ) {
    self.configuration = configuration
    self.session = session
    let usesSharedCaches =
      session === BluemojiTransport.defaultSession
      && recordCacheLimit == Self.defaultRecordCacheLimit
      && recordLifetime == Self.defaultRecordLifetime
      && failureLifetime == Self.defaultFailureLifetime
    self.caches =
      usesSharedCaches
      ? .shared
      : Caches(
        recordCacheLimit: recordCacheLimit,
        recordLifetime: recordLifetime,
        failureLifetime: failureLifetime)
    self.operationLimiter = operationLimiter
  }

  func sharesCaches(with other: BluemojiCatalog) -> Bool {
    caches.records === other.caches.records && caches.assets === other.caches.assets
  }

  /// An empty query browses the requested account, or weekly trending items.
  public func search(
    query: String, repo: String? = nil, cursor: String? = nil, allowAdult: Bool = false
  ) async throws -> BluemojiPage {
    let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
    if q.isEmpty {
      if let repo {
        return try await collection(repo: repo, cursor: cursor, allowAdult: allowAdult)
      }
      return try await trending(allowAdult: allowAdult)
    }
    let truncated = Self.truncatedSearchQuery(q)
    guard !truncated.isEmpty else {
      return BluemojiPage(items: [], cursor: nil)
    }
    let output: BlueMojiCollectionSearchItems.Output = try await read(
      BlueMojiCollectionSearchItems.typeIdentifier,
      ["q": truncated, "repo": repo, "cursor": cursor, "limit": "50"],
      mapsMissingToUnavailable: false)
    return page(output.items, repo: repo, cursor: output.cursor, allowAdult: allowAdult)
  }

  public func collection(
    repo: String, cursor: String? = nil, allowAdult: Bool = false
  ) async throws -> BluemojiPage {
    let output: BlueMojiCollectionListCollection.Output = try await read(
      BlueMojiCollectionListCollection.typeIdentifier,
      ["repo": repo, "cursor": cursor, "reverse": "true", "limit": "50"],
      mapsMissingToUnavailable: false)
    return page(output.items, repo: repo, cursor: output.cursor, allowAdult: allowAdult)
  }

  private func page(
    _ views: [BlueMojiCollectionItem.ItemView], repo: String?, cursor: String?, allowAdult: Bool
  ) -> BluemojiPage {
    let requestedDID = repo.flatMap { try? DID(didString: $0) }
    var seen = Set<String>()
    let items = views.compactMap { view -> BluemojiItem? in
      guard allowAdult || view.adultOnly != true,
        let item = BluemojiItem(view, host: configuration.host),
        requestedDID == nil || item.did == requestedDID?.didString(),
        seen.insert(item.id).inserted
      else { return nil }
      return item
    }
    return BluemojiPage(items: items, cursor: cursor)
  }

  private struct TrendingCandidate: Sendable {
    let index: Int
    let did: String
    let name: String
    let key: String
    let uri: ATProtocolURI
  }

  // Trending returns reaction references without sticker metadata. Hydrate a
  // small, bounded window in parallel and preserve the server's ranking.
  private func trending(allowAdult: Bool) async throws -> BluemojiPage {
    let output: BlueMojiFeedGetTrending.Output = try await read(
      BlueMojiFeedGetTrending.typeIdentifier, ["limit": "12"],
      mapsMissingToUnavailable: false)
    try Task.checkCancellation()
    let candidates: [TrendingCandidate] = output.items.prefix(12).enumerated().compactMap {
      index, row in
      let ref = row.emoji
      guard allowAdult || ref.adultOnly != true,
        ref.extraFields["adultOnly"] == nil,
        ref.extraFields["labels"] == nil,
        (ref.labels ?? []).activeLabelValues.isEmpty,
        ref.uri.collection == BlueMojiCollectionItem.typeIdentifier,
        let key = ref.uri.recordKey
      else { return nil }
      return TrendingCandidate(
        index: index, did: ref.uri.authority, name: ref.name, key: key, uri: ref.uri)
    }

    let results = await BoundedConcurrency.map(candidates, maxConcurrency: 4) {
      candidate -> (Int, Result<BluemojiItem, Error>) in
      do {
        let item = try await self.resolve(
          did: candidate.did, name: candidate.name, key: candidate.key, allowAdult: allowAdult)
        guard item.reference.uri == candidate.uri else { throw BluemojiError.unavailable }
        return (candidate.index, .success(item))
      } catch {
        return (candidate.index, .failure(error))
      }
    }
    try Task.checkCancellation()

    var items = [BluemojiItem]()
    var firstError: Error?
    for (_, result) in results.sorted(by: { $0.0 < $1.0 }) {
      switch result {
      case .success(let item): items.append(item)
      case .failure(BluemojiError.unavailable): continue
      case .failure(let error): firstError = firstError ?? error
      }
    }
    if items.isEmpty, let firstError { throw firstError }
    return BluemojiPage(items: items, cursor: nil)
  }

  public func item(did: String, name: String, allowAdult: Bool = false) async throws -> BluemojiItem
  {
    try await resolve(did: did, name: name, key: name, allowAdult: allowAdult)
  }

  func verify(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> VerifiedItem? {
    try? await verifyItem(did: did, name: name, record: record)
  }

  func verifyItem(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async throws -> VerifiedItem {
    if let record, !record.isValidBluemojiItem(for: did) {
      throw BluemojiError.unavailable
    }
    let key = record?.uri.recordKey ?? name
    let resolved = try await resolveRecord(did: did, name: name, key: key)
    guard let item = resolved.verifiedItem,
      record == nil || (record?.uri == resolved.uri && record?.cid == resolved.cid)
    else { throw BluemojiError.unavailable }
    return item
  }

  func cachedVerifiedItemResult(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) -> Result<VerifiedItem, Error>? {
    if let record, !record.isValidBluemojiItem(for: did) {
      return .failure(BluemojiError.unavailable)
    }
    let lookup = Lookup(
      host: configuration.host, did: did, name: name, key: record?.uri.recordKey ?? name)
    guard let result = caches.records.cachedResult(for: lookup) else { return nil }
    switch result {
    case .failure(let error):
      return .failure(error)
    case .success(let resolved):
      guard let item = resolved.verifiedItem,
        record == nil || (record?.uri == resolved.uri && record?.cid == resolved.cid)
      else { return .failure(BluemojiError.unavailable) }
      return .success(item)
    }
  }

  private func resolveRecord(
    did: String, name: String, key: String
  ) async throws -> ResolvedRecord {
    let lookup = Lookup(host: configuration.host, did: did, name: name, key: key)
    return try await caches.records.value(for: lookup) {
      let loadRecord: @Sendable () async throws -> ResolvedRecord = {
        let output: BlueMojiCollectionGetItem.Output = try await read(
          BlueMojiCollectionGetItem.typeIdentifier,
          ["repo": did, "name": Self.lookupName(name, key: key)],
          maximumBytes: Self.maximumVerificationBytes,
          mapsMissingToUnavailable: true)
        let catalogItem: BluemojiItem? = {
          guard let item = BluemojiItem(output.item, host: configuration.host),
            output.uri == item.reference.uri, item.did == did, item.name == name
          else { return nil }
          return item
        }()
        let verifiedItem: VerifiedItem? = {
          guard let verified = BluemojiRenderer.decodeItem(output),
            verified.did == did, verified.name == name
          else { return nil }
          return verified
        }()
        guard catalogItem != nil || verifiedItem != nil else {
          throw BluemojiError.unavailable
        }
        return ResolvedRecord(
          item: catalogItem,
          verifiedItem: verifiedItem,
          uri: output.uri,
          cid: output.item.cid)
      }
      if let operationLimiter {
        return try await operationLimiter.withPermit(loadRecord)
      }
      return try await loadRecord()
    }
  }

  func pendingVerificationWaiterCount(
    did: String, name: String, record: ComAtprotoRepoStrongRef? = nil
  ) async -> Int {
    let lookup = Lookup(
      host: configuration.host, did: did, name: name, key: record?.uri.recordKey ?? name)
    return await caches.records.waiterCount(for: lookup)
  }

  private func resolve(
    did: String, name: String, key: String, allowAdult: Bool
  ) async throws -> BluemojiItem {
    let resolved = try await resolveRecord(did: did, name: name, key: key)
    guard let item = resolved.item, allowAdult || !item.adultOnly else {
      throw BluemojiError.unavailable
    }
    return item
  }

  /// Fetch only media from the verified source. A labeled AppView projection
  /// also stays hidden until the client can handle those warnings. Resolve the
  /// exact record when a strong reference exists, including legacy record keys.
  public func sticker(from embed: ATProtocolUnknown, allowAdult: Bool = false) async throws
    -> BluemojiItem
  {
    let did: String
    let name: String
    let record: ComAtprotoRepoStrongRef?
    switch embed.typeIdentifier {
    case BlueMojiEmbedSticker.typeIdentifier:
      let claim = try embed.decode(as: BlueMojiEmbedSticker.self).sticker
      guard BluemojiFacet.allowsDisplay(claim.extraFields, allowAdult: allowAdult) else {
        throw BluemojiError.unavailable
      }
      (did, name, record) = (claim.did.didString(), claim.name, claim.record)
    case BlueMojiEmbedSticker.View.typeIdentifier:
      let view = try embed.decode(as: BlueMojiEmbedSticker.View.self).sticker
      guard let ref = view.record, view.labels?.isEmpty != false,
        BluemojiFacet.allowsDisplay(view.extraFields, allowAdult: allowAdult)
      else { throw BluemojiError.unavailable }
      (did, name, record) = (ref.uri.authority, view.name, ref)
    default:
      throw BluemojiError.unavailable
    }
    if let record {
      guard record.isValidBluemojiItem(for: did) else { throw BluemojiError.unavailable }
    }
    let item = try await resolve(
      did: did, name: name, key: record?.uri.recordKey ?? name, allowAdult: allowAdult)
    guard item.stickerURL != nil,
      record == nil || (record?.uri == item.reference.uri && record?.cid == item.reference.cid)
    else { throw BluemojiError.unavailable }
    return item
  }

  /// Make the just-published record and pixels usable while the AppView indexes the record.
  func seedUpload(_ item: BluemojiItem, inline: Data, sticker: Data?) async {
    let resolved = ResolvedRecord(
      item: item,
      verifiedItem: item.asVerifiedItem,
      uri: item.reference.uri,
      cid: item.reference.cid)
    let nameLookup = Lookup(
      host: configuration.host, did: item.did, name: item.name, key: item.name)
    await caches.records.insert(resolved, for: nameLookup)
    if let recordKey = item.reference.uri.recordKey, recordKey != item.name {
      let recordLookup = Lookup(
        host: configuration.host, did: item.did, name: item.name, key: recordKey)
      await caches.records.insert(resolved, for: recordLookup)
    }
    await caches.assets.insert(inline, for: item.imageURL)
    if let sticker, let url = item.stickerURL {
      await caches.assets.insert(sticker, for: url)
    }
  }

  /// Download a raster rendition for a local canvas or attachment.
  public func imageData(
    for item: BluemojiItem, sticker: Bool = false, prefersStatic: Bool = false
  ) async throws -> Data {
    let baseHost = try configuration.validatedHost()
    let expectedCID =
      sticker
      ? (prefersStatic ? item.staticStickerCID : item.stickerCID)
      : (prefersStatic ? item.staticInlineCID : item.inlineCID)
    let url =
      sticker
      ? (prefersStatic ? item.staticStickerURL : item.stickerURL)
      : (prefersStatic ? item.staticImageURL : item.imageURL)
    guard let expectedCID, let url,
      BluemojiMediaValidation.isValidAssetURL(
        url, host: baseHost, did: item.did, expectedCID: expectedCID)
    else { throw BluemojiError.unavailable }
    return try await rasterData(url, expectedCID: expectedCID, sticker: sticker)
  }

  func rasterData(_ url: URL, expectedCID: String, sticker: Bool) async throws -> Data {
    let baseHost = try configuration.validatedHost()
    guard url.scheme?.lowercased() == "https",
      url.host?.lowercased() == baseHost.host?.lowercased(),
      url.port == baseHost.port
    else { throw BluemojiError.unavailable }
    let limit = sticker ? 512_000 : 262_144
    let data = try await caches.assets.value(for: url) {
      try await checkedRaster(url, expectedCID: expectedCID, limit: limit)
    }
    guard data.count <= limit else { throw BluemojiError.tooLarge }
    return data
  }

  private func checkedRaster(_ url: URL, expectedCID: String, limit: Int) async throws -> Data {
    let data = try await download(
      url, maximumBytes: limit,
      allowedContentTypes: BluemojiMediaValidation.allowedRasterContentTypes,
      mapsMissingToUnavailable: true)
    guard BluemojiMediaValidation.matchesCID(data, expectedCID: expectedCID),
      let source = CGImageSourceCreateWithData(data as CFData, nil),
      let imageType = CGImageSourceGetType(source),
      BluemojiMediaValidation.allowedImageTypes.contains(imageType as String),
      let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
      let width = metadata[kCGImagePropertyPixelWidth] as? Int,
      let height = metadata[kCGImagePropertyPixelHeight] as? Int,
      (1...1024).contains(width), (1...1024).contains(height)
    else { throw BluemojiError.invalidImage }
    return data
  }

  private func read<T: Decodable>(
    _ method: String,
    _ params: [String: String?],
    maximumBytes: Int = Self.maximumMetadataBytes,
    mapsMissingToUnavailable: Bool = false
  ) async throws -> T {
    let url = try configuration.requestURL(method, params)
    let data = try await download(
      url, maximumBytes: maximumBytes, mapsMissingToUnavailable: mapsMissingToUnavailable)
    return try JSONDecoder().decode(T.self, from: data)
  }

  func download(
    _ url: URL,
    maximumBytes: Int,
    allowedContentTypes: Set<String>? = nil,
    mapsMissingToUnavailable: Bool = true
  ) async throws -> Data {
    try Task.checkCancellation()
    guard maximumBytes >= 0 else { throw BluemojiError.tooLarge }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
    request.httpShouldHandleCookies = false
    let delegate = ChunkedDownloadDelegate(
      maximumBytes: maximumBytes,
      allowedContentTypes: allowedContentTypes,
      mapsMissingToUnavailable: mapsMissingToUnavailable)
    let task = session.dataTask(with: request)
    task.delegate = delegate

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if delegate.start(continuation: continuation) {
          task.resume()
        } else {
          task.cancel()
          continuation.resume(throwing: CancellationError())
        }
      }
    } onCancel: {
      delegate.cancel()
      task.cancel()
    }
  }
}

private final class ChunkedDownloadDelegate: NSObject, URLSessionDataDelegate, Sendable {
  private struct State: Sendable {
    var data = Data()
    var continuation: CheckedContinuation<Data, Error>?
    var responseAccepted = false
    var finished = false
    var cancelled = false
  }

  private let maximumBytes: Int
  private let allowedContentTypes: Set<String>?
  private let mapsMissingToUnavailable: Bool
  private let state = Mutex(State())

  init(
    maximumBytes: Int,
    allowedContentTypes: Set<String>?,
    mapsMissingToUnavailable: Bool
  ) {
    self.maximumBytes = maximumBytes
    self.allowedContentTypes = allowedContentTypes
    self.mapsMissingToUnavailable = mapsMissingToUnavailable
  }

  func start(continuation: CheckedContinuation<Data, Error>) -> Bool {
    state.withLock { state in
      guard !state.cancelled, !state.finished else {
        state.finished = true
        return false
      }
      state.continuation = continuation
      return true
    }
  }

  func cancel() {
    let continuation = state.withLock { state -> CheckedContinuation<Data, Error>? in
      state.cancelled = true
      guard !state.finished else { return nil }
      state.finished = true
      state.data = Data()
      let cont = state.continuation
      state.continuation = nil
      return cont
    }
    continuation?.resume(throwing: CancellationError())
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest
  ) async -> URLRequest? {
    nil
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    willCacheResponse proposedResponse: CachedURLResponse
  ) async -> CachedURLResponse? {
    nil
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive response: URLResponse
  ) async -> URLSession.ResponseDisposition {
    let validationResult: Result<Int64, Error> = {
      guard let response = response as? HTTPURLResponse else {
        return .failure(URLError(.badServerResponse))
      }
      if response.statusCode != 200 {
        if mapsMissingToUnavailable && (response.statusCode == 404 || response.statusCode == 410) {
          return .failure(BluemojiError.unavailable)
        }
        if response.statusCode == 429 {
          return .failure(BluemojiError.rateLimited)
        }
        return .failure(BluemojiError.serverError(statusCode: response.statusCode, reason: nil))
      }
      if let allowedContentTypes {
        guard
          let mimeType = BluemojiMediaValidation.normalizedMIMEType(
            response.value(forHTTPHeaderField: "Content-Type")),
          allowedContentTypes.contains(mimeType)
        else { return .failure(BluemojiError.invalidImage) }
      }
      guard response.expectedContentLength <= Int64(maximumBytes) else {
        return .failure(BluemojiError.tooLarge)
      }
      return .success(response.expectedContentLength)
    }()

    let outcome = state.withLock {
      state -> (URLSession.ResponseDisposition, CheckedContinuation<Data, Error>?, Error?) in
      guard !state.finished, !state.cancelled else {
        return (.cancel, nil, nil)
      }
      switch validationResult {
      case .success(let expectedLength):
        state.responseAccepted = true
        if expectedLength > 0 {
          state.data.reserveCapacity(min(Int(expectedLength), maximumBytes))
        }
        return (.allow, nil, nil)
      case .failure(let error):
        state.finished = true
        state.data = Data()
        let cont = state.continuation
        state.continuation = nil
        return (.cancel, cont, error)
      }
    }
    if let continuation = outcome.1, let error = outcome.2 {
      continuation.resume(throwing: error)
    }
    return outcome.0
  }

  func urlSession(
    _ session: URLSession,
    dataTask: URLSessionDataTask,
    didReceive data: Data
  ) {
    let outcome = state.withLock { state -> (Bool, CheckedContinuation<Data, Error>?, Error?) in
      guard !state.finished, !state.cancelled else {
        return (true, nil, nil)
      }
      guard state.responseAccepted else {
        state.finished = true
        state.data = Data()
        let cont = state.continuation
        state.continuation = nil
        return (true, cont, URLError(.badServerResponse))
      }
      if data.count > maximumBytes - state.data.count {
        state.finished = true
        state.data = Data()
        let cont = state.continuation
        state.continuation = nil
        return (true, cont, BluemojiError.tooLarge)
      }
      state.data.append(data)
      return (false, nil, nil)
    }
    if outcome.0 {
      dataTask.cancel()
    }
    if let continuation = outcome.1, let error = outcome.2 {
      continuation.resume(throwing: error)
    }
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    didCompleteWithError error: Error?
  ) {
    let outcome = state.withLock {
      state -> (CheckedContinuation<Data, Error>?, Result<Data, Error>)? in
      guard !state.finished else { return nil }
      state.finished = true
      let cont = state.continuation
      state.continuation = nil
      let result: Result<Data, Error>
      if state.cancelled {
        result = .failure(CancellationError())
      } else if let error {
        result = .failure(error)
      } else if !state.responseAccepted {
        result = .failure(URLError(.badServerResponse))
      } else {
        result = .success(state.data)
      }
      state.data = Data()
      return (cont, result)
    }
    if let (continuation, result) = outcome {
      continuation?.resume(with: result)
    }
  }
}
