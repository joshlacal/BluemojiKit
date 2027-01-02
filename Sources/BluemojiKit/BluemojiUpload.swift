import CoreGraphics
import Dispatch
import Foundation
import ImageIO
import Petrel
import PetrelBluemoji
import Synchronization
import UniformTypeIdentifiers

extension BluemojiCatalog {
  private static let maxUploadBytes = 32_000_000
  private static let maxUploadEdge = 8192
  private static let maxUploadPixels = 50_000_000
  private static let maxAltCharacters = 1000
  private static let maxAltUTF8Bytes = 3000
  private static let allowedImageTypes: Set<String> = [
    UTType.png.identifier,
    UTType.jpeg.identifier,
    UTType.heic.identifier,
    UTType.webP.identifier,
    UTType.gif.identifier,
  ]

  /// Create a public collection record on the signed-in account's personal data
  /// server. The original file stays local. Only freshly rendered PNGs are sent.
  public func upload(
    client: ATProtoClient, did: String, name: String, alt: String, imageData: Data, sticker: Bool,
    adultOnly: Bool = false, allowStaticFrameFallback: Bool = false
  ) async throws -> BluemojiItem {
    try await publish(
      did: did, name: name, alt: alt, imageData: imageData, sticker: sticker, adultOnly: adultOnly,
      allowStaticFrameFallback: allowStaticFrameFallback,
      uploadBlob: { data in
        guard try await client.getDid() == did else { throw BluemojiError.accountChanged }
        let response: (responseCode: Int, data: ComAtprotoRepoUploadBlob.Output?)
        do {
          response = try await client.com.atproto.repo.uploadBlob(
            data: data, mimeType: "image/png", stripMetadata: false)
        } catch {
          throw Self.uploadError(from: error, isCreateRecord: false)
        }
        guard (200..<300).contains(response.responseCode) else {
          throw Self.uploadError(statusCode: response.responseCode, isCreateRecord: false)
        }
        guard let result = response.data else { throw BluemojiError.uploadFailed }
        return result.blob
      },
      createRecord: { input in
        guard try await client.getDid() == did else { throw BluemojiError.accountChanged }
        let response: (responseCode: Int, data: ComAtprotoRepoCreateRecord.Output?)
        do {
          response = try await client.com.atproto.repo.createRecord(input: input)
        } catch {
          throw Self.uploadError(from: error, isCreateRecord: true)
        }
        guard (200..<300).contains(response.responseCode) else {
          throw Self.uploadError(statusCode: response.responseCode, isCreateRecord: true)
        }
        guard let result = response.data else { throw BluemojiError.uploadFailed }
        return result
      })
  }

  static func uploadError(
    statusCode: Int, reason: String? = nil, isCreateRecord: Bool = false
  ) -> BluemojiError {
    let trimmed = reason?.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanReason = trimmed?.isEmpty == false ? trimmed : nil
    switch statusCode {
    case 401, 403:
      return .unauthorized
    case 409:
      return .duplicateName
    case 429:
      return .rateLimited
    case 400 where isCreateRecord && isDuplicateRecordReason(cleanReason):
      return .duplicateName
    default:
      return .serverError(statusCode: statusCode, reason: cleanReason)
    }
  }

  static func uploadError(from error: any Error, isCreateRecord: Bool) -> any Error {
    if let xrpcError = error as? ATProtoXRPCError {
      let reason: String?
      if xrpcError.error == "HTTP \(xrpcError.statusCode)" {
        reason = xrpcError.message
      } else {
        reason = xrpcError.errorDescription
      }
      return uploadError(
        statusCode: xrpcError.statusCode, reason: reason, isCreateRecord: isCreateRecord)
    }
    if let recordError = error as? ATProtoError<ComAtprotoRepoCreateRecord.Error> {
      return uploadError(
        statusCode: recordError.statusCode, reason: recordError.errorDescription,
        isCreateRecord: isCreateRecord)
    }
    if error is XRPCResponseDecodingError {
      return BluemojiError.uploadFailed
    }
    if let networkError = error as? NetworkError {
      switch networkError {
      case .unauthorized, .authenticationRequired, .authenticationFailed, .expiredToken:
        return BluemojiError.unauthorized
      case .responseError(let statusCode):
        return uploadError(statusCode: statusCode, isCreateRecord: isCreateRecord)
      case .serverError(let code, let message):
        return uploadError(statusCode: code, reason: message, isCreateRecord: isCreateRecord)
      default:
        return error
      }
    }
    return error
  }

  private static func isDuplicateRecordReason(_ reason: String?) -> Bool {
    guard let lower = reason?.lowercased() else { return false }
    return lower.contains("already exists")
      || lower.contains("duplicate")
      || lower.contains("record exists")
      || lower.contains("rkey exists")
      || lower.contains("key exists")
      || lower.contains("conflict")
  }

  private static func sendBlob(
    _ data: Data,
    using uploadBlob: @Sendable (Data) async throws -> Blob
  ) async throws -> Blob {
    try Task.checkCancellation()
    let blob = try await uploadBlob(data)
    guard blob.ref != nil, blob.mimeType == "image/png", blob.size == data.count else {
      throw BluemojiError.uploadFailed
    }
    return blob
  }

  func publish(
    did: String, name: String, alt: String, imageData: Data, sticker: Bool,
    adultOnly: Bool = false,
    allowStaticFrameFallback: Bool = false,
    uploadBlob: @Sendable (Data) async throws -> Blob,
    createRecord: (ComAtprotoRepoCreateRecord.Input) async throws ->
      ComAtprotoRepoCreateRecord.Output
  ) async throws -> BluemojiItem {
    let owner = try DID(didString: did)
    let alias = try Self.alias(name)
    let description = alt.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !description.isEmpty else { throw BluemojiError.missingAlt }
    guard description.count <= Self.maxAltCharacters,
      description.utf8.count <= Self.maxAltUTF8Bytes
    else { throw BluemojiError.altTooLong }
    let key = try RecordKey(keyString: alias)
    let collection = try NSID(nsidString: BlueMojiCollectionItem.typeIdentifier)
    guard imageData.count <= Self.maxUploadBytes else { throw BluemojiError.fileTooLarge }

    // Validate, decode once, and encode renditions off the cooperative pool before any network calls.
    let (small, large) = try await Self.prepareRenditions(
      imageData: imageData,
      sticker: sticker,
      allowStaticFrameFallback: allowStaticFrameFallback)

    let inline: BlueMojiCollectionItem.Formats_v1
    let full: BlueMojiCollectionItem.StickerFormats_v0?
    if let large {
      let (inlineBlob, stickerBlob) = try await withoutActuallyEscaping(uploadBlob) {
        uploadBlob in
        enum UploadedRendition: Sendable {
          case inline(Blob)
          case sticker(Blob)
        }
        return try await withThrowingTaskGroup(of: UploadedRendition.self) { group in
          group.addTask { .inline(try await Self.sendBlob(small, using: uploadBlob)) }
          group.addTask { .sticker(try await Self.sendBlob(large, using: uploadBlob)) }
          var inlineBlob: Blob?
          var stickerBlob: Blob?
          for try await rendition in group {
            switch rendition {
            case .inline(let blob):
              inlineBlob = blob
            case .sticker(let blob):
              stickerBlob = blob
            }
          }
          guard let inlineBlob, let stickerBlob else { throw BluemojiError.uploadFailed }
          return (inlineBlob, stickerBlob)
        }
      }
      inline = BlueMojiCollectionItem.Formats_v1(png_128: inlineBlob)
      full = .init(png_512: stickerBlob)
    } else {
      inline = BlueMojiCollectionItem.Formats_v1(
        png_128: try await Self.sendBlob(small, using: uploadBlob))
      full = nil
    }
    let record = BlueMojiCollectionItem(
      name: ":\(alias):", alt: description, createdAt: ATProtocolDate(date: Date()),
      formats: .blueMojiCollectionItemFormatsV1(inline),
      stickerFormats: full.map { .blueMojiCollectionItemStickerFormatsV0($0) },
      adultOnly: adultOnly)
    try Task.checkCancellation()
    let output = try await createRecord(
      .init(
        repo: .did(owner), collection: collection, rkey: key, record: .record(record)))
    let view = BlueMojiCollectionItem.ItemView(
      uri: output.uri, cid: output.cid, did: owner, name: record.name, alt: description,
      formats: .blueMojiCollectionItemFormatsV1(inline),
      stickerFormats: full.map { .blueMojiCollectionItemStickerFormatsV0($0) },
      adultOnly: adultOnly)
    guard output.uri.recordKey == alias, let item = BluemojiItem(view, host: configuration.host)
    else { throw BluemojiError.uploadFailed }
    await seedUpload(item, inline: small, sticker: large)
    return item
  }

  /// Validate an upload name before requesting account access. Returns the
  /// lowercase record key, without wrapping colons. Accepts the ASCII subset
  /// of RFC 0005. Throws BluemojiError.invalidName for invalid names.
  public static func alias(_ raw: String) throws -> String {
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: ":"))
    guard trimmed.utf8.allSatisfy({ $0 < 128 }) else { throw BluemojiError.invalidName }
    let value = trimmed.lowercased()
    guard (1...64).contains(value.utf8.count),
      value.wholeMatch(of: /[a-z0-9](?:[a-z0-9._-]*[a-z0-9])?/) != nil,
      !value.dropFirst(2).hasPrefix("--")
    else { throw BluemojiError.invalidName }
    return value
  }

  private static func validateImageSource(
    _ source: CGImageSource, data: Data, allowStaticFrameFallback: Bool
  ) throws {
    guard let type = CGImageSourceGetType(source) as String? else {
      throw BluemojiError.invalidImage
    }
    guard Self.allowedImageTypes.contains(type) else {
      throw BluemojiError.unsupportedImageFormat
    }
    let frameCount = CGImageSourceGetCount(source)
    guard frameCount > 0 else {
      throw BluemojiError.invalidImage
    }
    if frameCount > 1 && !allowStaticFrameFallback {
      throw BluemojiError.animatedImageUnsupported
    }
    let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
    let metadata =
      CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary)
      as? [CFString: Any]
    let dimensions: (width: Int, height: Int)?
    if let width = metadata?[kCGImagePropertyPixelWidth] as? Int,
      let height = metadata?[kCGImagePropertyPixelHeight] as? Int
    {
      dimensions = (width, height)
    } else if type == UTType.png.identifier {
      dimensions = Self.pngHeaderDimensions(data)
    } else {
      dimensions = nil
    }
    guard let dimensions, dimensions.width >= 1, dimensions.height >= 1 else {
      throw BluemojiError.invalidImage
    }
    guard dimensions.width <= Self.maxUploadEdge, dimensions.height <= Self.maxUploadEdge else {
      throw BluemojiError.imageDimensionsTooLarge
    }
    let (pixels, overflow) = dimensions.width.multipliedReportingOverflow(by: dimensions.height)
    guard !overflow, pixels <= Self.maxUploadPixels else {
      throw BluemojiError.imagePixelCountTooLarge
    }
  }

  /// Fallback PNG IHDR dimension parser for oversized PNGs whose dimensions
  /// exceed ImageIO's metadata limit and cause `CGImageSourceCopyPropertiesAtIndex`
  /// to omit pixel dimensions.
  private static func pngHeaderDimensions(_ data: Data) -> (width: Int, height: Int)? {
    let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
    let ihdrHeader: [UInt8] = [0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52]
    guard data.count >= 24 else { return nil }
    let bytes = Array(data.prefix(24))
    guard bytes.starts(with: pngSignature),
      Array(bytes[8..<16]) == ihdrHeader
    else { return nil }
    let width =
      (UInt32(bytes[16]) << 24)
      | (UInt32(bytes[17]) << 16)
      | (UInt32(bytes[18]) << 8)
      | UInt32(bytes[19])
    let height =
      (UInt32(bytes[20]) << 24)
      | (UInt32(bytes[21]) << 16)
      | (UInt32(bytes[22]) << 8)
      | UInt32(bytes[23])
    guard width > 0, height > 0 else { return nil }
    return (Int(width), Int(height))
  }

  private static let encodingQueue = DispatchQueue(
    label: "blue.moji.bluemojikit.upload-encoding",
    qos: .userInitiated,
    attributes: .concurrent)

  private struct SendableImage: @unchecked Sendable {
    let value: CGImage
  }

  private final class CancellationFlag: Sendable {
    private let state = Mutex<(taskCancelled: Bool, aborted: Bool)>((false, false))

    var isTaskCancelled: Bool {
      state.withLock { $0.taskCancelled }
    }

    var isCancelled: Bool {
      state.withLock { $0.taskCancelled || $0.aborted }
    }

    func cancel() {
      state.withLock { $0.taskCancelled = true }
    }

    func abort() {
      state.withLock { $0.aborted = true }
    }

    func checkCancellation() throws {
      if isCancelled {
        throw CancellationError()
      }
    }
  }

  private final class ConcurrentResults: Sendable {
    private let state = Mutex<(small: Result<Data, Error>?, large: Result<Data, Error>?)>(
      (nil, nil))

    func setSmall(_ result: Result<Data, Error>) {
      state.withLock { $0.small = result }
    }

    func setLarge(_ result: Result<Data, Error>) {
      state.withLock { $0.large = result }
    }

    func snapshot() -> (small: Result<Data, Error>?, large: Result<Data, Error>?) {
      state.withLock { ($0.small, $0.large) }
    }
  }

  private static func checkCancellation(_ flag: CancellationFlag?) throws {
    if let flag {
      try flag.checkCancellation()
    } else {
      try Task.checkCancellation()
    }
  }

  private static func unwrapConcurrentResult(
    primary: Result<Data, Error>?, secondary: Result<Data, Error>?
  ) throws -> Data {
    switch primary {
    case .success(let data):
      return data
    case .failure(let error):
      if error is CancellationError, case .failure(let otherError) = secondary,
        !(otherError is CancellationError)
      {
        throw otherError
      }
      throw error
    case nil:
      throw BluemojiError.invalidImage
    }
  }

  /// Validate, decode, inspect opacity once, and encode upload renditions off
  /// the cooperative thread pool. When `sticker` is true, encodes both 128px
  /// and 512px renditions concurrently from the shared decoded `CGImage`.
  static func prepareRenditions(
    imageData: Data,
    sticker: Bool,
    allowStaticFrameFallback: Bool = false,
    onBeforePass: (@Sendable () -> Void)? = nil
  ) async throws -> (small: Data, large: Data?) {
    try Task.checkCancellation()
    let flag = CancellationFlag()
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        if flag.isCancelled {
          continuation.resume(throwing: CancellationError())
          return
        }
        Self.encodingQueue.async {
          do {
            try flag.checkCancellation()
            let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
            guard
              let source = CGImageSourceCreateWithData(
                imageData as CFData, sourceOptions as CFDictionary)
            else {
              throw BluemojiError.invalidImage
            }
            try Self.validateImageSource(
              source, data: imageData, allowStaticFrameFallback: allowStaticFrameFallback)
            let decoded = try Self.thumbnail(
              source, edge: sticker ? 512 : 128, cancellation: flag)
            try flag.checkCancellation()
            let isOpaque = Self.isOpaqueImage(decoded)
            try flag.checkCancellation()

            if !sticker {
              let small = try Self.png(
                from: decoded, edge: 128, minimumEdge: 32, limit: 128_000,
                isOpaque: isOpaque, cancellation: flag, onBeforePass: onBeforePass)
              try flag.checkCancellation()
              continuation.resume(returning: (small, nil))
              return
            }

            let sharedImage = SendableImage(value: decoded)
            let group = DispatchGroup()
            let results = ConcurrentResults()

            group.enter()
            Self.encodingQueue.async {
              defer { group.leave() }
              let result = Result<Data, Error> {
                try Self.png(
                  from: sharedImage.value, edge: 128, minimumEdge: 32, limit: 128_000,
                  isOpaque: isOpaque, cancellation: flag, onBeforePass: onBeforePass)
              }
              if case .failure = result {
                flag.abort()
              }
              results.setSmall(result)
            }

            group.enter()
            Self.encodingQueue.async {
              defer { group.leave() }
              let result = Result<Data, Error> {
                try Self.png(
                  from: sharedImage.value, edge: 512, minimumEdge: 64, limit: 512_000,
                  isOpaque: isOpaque, cancellation: flag, onBeforePass: onBeforePass)
              }
              if case .failure = result {
                flag.abort()
              }
              results.setLarge(result)
            }

            group.notify(queue: Self.encodingQueue) {
              if flag.isTaskCancelled {
                continuation.resume(throwing: CancellationError())
                return
              }
              let (smallResult, largeResult) = results.snapshot()
              do {
                let small = try Self.unwrapConcurrentResult(
                  primary: smallResult, secondary: largeResult)
                let large = try Self.unwrapConcurrentResult(
                  primary: largeResult, secondary: smallResult)
                continuation.resume(returning: (small, large))
              } catch {
                continuation.resume(throwing: error)
              }
            }
          } catch {
            continuation.resume(throwing: error)
          }
        }
      }
    } onCancel: {
      flag.cancel()
    }
  }

  /// Downsample first with caching disabled to bound working memory.
  private static func thumbnail(
    _ source: CGImageSource, edge: Int, cancellation: CancellationFlag? = nil
  ) throws -> CGImage {
    try checkCancellation(cancellation)
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: edge,
      kCGImageSourceShouldCache: false,
      kCGImageSourceShouldCacheImmediately: false,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      throw BluemojiError.invalidImage
    }
    return image
  }

  /// Compute source opacity once on the decoded image before any downsampling
  /// or step-down passes.
  private static func isOpaqueImage(_ image: CGImage) -> Bool {
    switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast:
      return true
    default:
      break
    }
    guard image.width > 0, image.height > 0,
      let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
      let context = makeContext(
        width: image.width, height: image.height, colorSpace: colorSpace,
        alphaInfo: .premultipliedLast)
    else { return false }
    context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
    return isOpaqueBuffer(context)
  }

  /// Build the descending 0.85x rounded-to-8 candidate edge progression below
  /// `target` down to `floor`.
  static func candidateEdges(from target: Int, floor: Int) -> [Int] {
    var edges = [Int]()
    var current = target
    while current > floor {
      let stepped = Int((Double(current) * 0.85 / 8.0).rounded()) * 8
      let next = max(floor, min(current - 1, stepped))
      edges.append(next)
      current = next
    }
    return edges
  }

  /// Select the largest candidate edge from `target` down to `floor` whose
  /// encoded payload fits within `limit`. Because PNG compression size is not
  /// guaranteed to be monotonic with pixel dimensions, candidates are evaluated
  /// in descending order so the first fitting candidate is always the largest.
  static func selectLargestFittingPNG(
    target: Int,
    floor: Int,
    limit: Int,
    beforePass: () throws -> Void = {},
    render: (Int) throws -> Data
  ) throws -> Data {
    let candidates = [target] + candidateEdges(from: target, floor: floor)
    for candidate in candidates {
      try beforePass()
      let data = try render(candidate)
      if data.count <= limit {
        return data
      }
    }
    throw BluemojiError.encodedImageTooLarge(limitBytes: limit)
  }

  /// Downsample first to bound working memory. Redrawing onto a fresh canvas
  /// respects orientation, transparency, and wide-gamut Display P3 color while
  /// dropping all source metadata and avoiding upscaling smaller artwork.
  static func png(
    _ source: CGImageSource, edge: Int, minimumEdge: Int, limit: Int
  ) throws -> Data {
    let image = try thumbnail(source, edge: edge)
    let isOpaque = isOpaqueImage(image)
    return try png(
      from: image, edge: edge, minimumEdge: minimumEdge, limit: limit, isOpaque: isOpaque)
  }

  static func png(
    from image: CGImage, edge: Int, minimumEdge: Int, limit: Int, isOpaque: Bool
  ) throws -> Data {
    try png(
      from: image, edge: edge, minimumEdge: minimumEdge, limit: limit, isOpaque: isOpaque,
      cancellation: nil, onBeforePass: nil)
  }

  /// Redraw onto a fresh canvas to respect orientation, transparency, and
  /// wide-gamut Display P3 color while dropping source metadata and fitting
  /// the size budget without upscaling smaller artwork.
  private static func png(
    from image: CGImage,
    edge: Int,
    minimumEdge: Int,
    limit: Int,
    isOpaque: Bool,
    cancellation: CancellationFlag?,
    onBeforePass: (@Sendable () -> Void)?
  ) throws -> Data {
    let longestEdge = max(image.width, image.height)
    guard longestEdge > 0 else { throw BluemojiError.invalidImage }
    // Always redraw from this upright thumbnail, never from an earlier
    // reduction. Never upscale artwork smaller than edge or minimumEdge.
    let target = min(edge, longestEdge)
    let floor = min(target, minimumEdge)
    return try selectLargestFittingPNG(
      target: target,
      floor: floor,
      limit: limit,
      beforePass: {
        onBeforePass?()
        try checkCancellation(cancellation)
      },
      render: { candidate in
        try renderPNG(image, edge: candidate, isOpaque: isOpaque)
      })
  }

  private static func renderPNG(_ image: CGImage, edge: Int, isOpaque: Bool) throws -> Data {
    let scale = min(1.0, Double(edge) / Double(max(image.width, image.height)))
    let width = max(1, Int((Double(image.width) * scale).rounded()))
    let height = max(1, Int((Double(image.height) * scale).rounded()))
    let colorSpaceName =
      (image.colorSpace?.isWideGamutRGB == true)
      ? CGColorSpace.displayP3
      : CGColorSpace.sRGB
    guard let color = CGColorSpace(name: colorSpaceName) ?? CGColorSpace(name: CGColorSpace.sRGB)
    else { throw BluemojiError.invalidImage }

    let alphaInfo: CGImageAlphaInfo = isOpaque ? .noneSkipLast : .premultipliedLast
    guard
      let context = makeContext(
        width: width, height: height, colorSpace: color, alphaInfo: alphaInfo)
    else { throw BluemojiError.invalidImage }
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    guard let rendered = context.makeImage() else { throw BluemojiError.invalidImage }

    let buffer = NSMutableData()
    guard
      let destination = CGImageDestinationCreateWithData(
        buffer, UTType.png.identifier as CFString, 1, nil)
    else { throw BluemojiError.invalidImage }
    CGImageDestinationAddImage(destination, rendered, nil)
    guard CGImageDestinationFinalize(destination) else { throw BluemojiError.invalidImage }
    return buffer as Data
  }

  private static func makeContext(
    width: Int, height: Int, colorSpace: CGColorSpace, alphaInfo: CGImageAlphaInfo
  ) -> CGContext? {
    let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard
      let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: bitmapInfo)
    else { return nil }
    context.interpolationQuality = .high
    return context
  }

  private static func isOpaqueBuffer(_ context: CGContext) -> Bool {
    guard let data = context.data else { return false }
    let bytes = data.assumingMemoryBound(to: UInt8.self)
    let width = context.width
    let height = context.height
    let bytesPerRow = context.bytesPerRow
    for y in 0..<height {
      let row = y * bytesPerRow
      for x in 0..<width {
        if bytes[row + x * 4 + 3] != 255 { return false }
      }
    }
    return true
  }
}
