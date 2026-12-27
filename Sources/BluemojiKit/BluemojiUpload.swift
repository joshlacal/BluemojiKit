import CoreGraphics
import Foundation
import ImageIO
import Petrel
import PetrelBluemoji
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
    client: ATProtoClient, did: String, name: String, alt: String, imageData: Data, sticker: Bool
  ) async throws -> BluemojiItem {
    try await publish(
      did: did, name: name, alt: alt, imageData: imageData, sticker: sticker,
      uploadBlob: { data in
        guard try await client.getDid() == did else { throw BluemojiError.accountChanged }
        let (code, result) = try await client.com.atproto.repo.uploadBlob(
          data: data, mimeType: "image/png", stripMetadata: false)
        guard (200..<300).contains(code), let result else { throw BluemojiError.uploadFailed }
        return result.blob
      },
      createRecord: { input in
        guard try await client.getDid() == did else { throw BluemojiError.accountChanged }
        let (code, result) = try await client.com.atproto.repo.createRecord(input: input)
        guard (200..<300).contains(code), let result else { throw BluemojiError.uploadFailed }
        return result
      })
  }

  func publish(
    did: String, name: String, alt: String, imageData: Data, sticker: Bool,
    uploadBlob: (Data) async throws -> Blob,
    createRecord: (ComAtprotoRepoCreateRecord.Input) async throws -> ComAtprotoRepoCreateRecord.Output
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
    guard imageData.count <= Self.maxUploadBytes else { throw BluemojiError.tooLarge }
    let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let source = CGImageSourceCreateWithData(imageData as CFData, sourceOptions as CFDictionary) else {
      throw BluemojiError.invalidImage
    }
    try Self.validateImageSource(source)

    // Decode once and check both renditions before any network calls.
    let decoded = try Self.thumbnail(source, edge: sticker ? 512 : 128)
    let small = try Self.png(from: decoded, edge: 128, limit: 128_000)
    let large = sticker
      ? try Self.png(from: decoded, edge: 512, limit: 512_000, fallbackEdges: [448, 384, 352])
      : nil
    func send(_ data: Data) async throws -> Blob {
      try Task.checkCancellation()
      let blob = try await uploadBlob(data)
      guard blob.ref != nil, blob.mimeType == "image/png", blob.size == data.count else {
        throw BluemojiError.uploadFailed
      }
      return blob
    }

    let inline = BlueMojiCollectionItem.Formats_v1(png_128: try await send(small))
    var full: BlueMojiCollectionItem.StickerFormats_v0?
    if let large { full = .init(png_512: try await send(large)) }
    let record = BlueMojiCollectionItem(
      name: ":\(alias):", alt: description, createdAt: ATProtocolDate(date: Date()),
      formats: .blueMojiCollectionItemFormatsV1(inline),
      stickerFormats: full.map { .blueMojiCollectionItemStickerFormatsV0($0) })
    try Task.checkCancellation()
    let output = try await createRecord(.init(
      repo: .did(owner), collection: collection, rkey: key, record: .record(record)))
    let view = BlueMojiCollectionItem.ItemView(
      uri: output.uri, cid: output.cid, did: owner, name: record.name, alt: description,
      formats: .blueMojiCollectionItemFormatsV1(inline),
      stickerFormats: full.map { .blueMojiCollectionItemStickerFormatsV0($0) })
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
          !value.dropFirst(2).hasPrefix("--") else { throw BluemojiError.invalidName }
    return value
  }

  private static func validateImageSource(_ source: CGImageSource) throws {
    guard let type = CGImageSourceGetType(source) as String?,
          Self.allowedImageTypes.contains(type),
          CGImageSourceGetCount(source) > 0
    else { throw BluemojiError.invalidImage }
    let options: [CFString: Any] = [kCGImageSourceShouldCache: false]
    guard let metadata = CGImageSourceCopyPropertiesAtIndex(source, 0, options as CFDictionary) as? [CFString: Any],
          let width = metadata[kCGImagePropertyPixelWidth] as? Int,
          let height = metadata[kCGImagePropertyPixelHeight] as? Int,
          width >= 1, height >= 1
    else { throw BluemojiError.invalidImage }
    guard width <= Self.maxUploadEdge, height <= Self.maxUploadEdge else {
      throw BluemojiError.tooLarge
    }
    let (pixels, overflow) = width.multipliedReportingOverflow(by: height)
    guard !overflow, pixels <= Self.maxUploadPixels else {
      throw BluemojiError.tooLarge
    }
  }

  /// Downsample first with caching disabled to bound working memory.
  private static func thumbnail(_ source: CGImageSource, edge: Int) throws -> CGImage {
    try Task.checkCancellation()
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

  /// Redraw onto a fresh sRGB canvas to drop source metadata and fit the size budget.
  private static func png(
    from image: CGImage, edge: Int, limit: Int, fallbackEdges: [Int] = []
  ) throws -> Data {
    // stickerFormats_v0 prefers 512 px but permits smaller renditions. Always
    // redraw from this upright thumbnail, never from an earlier reduction.
    // The final 352 px square needs just 495,616 raw RGBA bytes before encoding.
    for target in [edge] + fallbackEdges {
      try Task.checkCancellation()
      let data = try renderPNG(image, edge: target)
      if data.count <= limit { return data }
    }
    throw BluemojiError.tooLarge
  }

  private static func renderPNG(_ image: CGImage, edge: Int) throws -> Data {
    let scale = Double(edge) / Double(max(image.width, image.height))
    let width = max(1, Int((Double(image.width) * scale).rounded()))
    let height = max(1, Int((Double(image.height) * scale).rounded()))
    guard let color = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: color, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { throw BluemojiError.invalidImage }
    context.interpolationQuality = .high
    context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    let buffer = NSMutableData()
    guard let rendered = context.makeImage(), let destination = CGImageDestinationCreateWithData(
      buffer, UTType.png.identifier as CFString, 1, nil) else { throw BluemojiError.invalidImage }
    CGImageDestinationAddImage(destination, rendered, nil)
    guard CGImageDestinationFinalize(destination) else { throw BluemojiError.invalidImage }
    return buffer as Data
  }
}
