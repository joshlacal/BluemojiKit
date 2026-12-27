import CoreGraphics
import Foundation
import ImageIO
import Petrel
import PetrelBluemoji
import UniformTypeIdentifiers

extension BluemojiCatalog {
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
    let key = try RecordKey(keyString: alias)
    let collection = try NSID(nsidString: BlueMojiCollectionItem.typeIdentifier)
    guard imageData.count <= 32_000_000 else { throw BluemojiError.tooLarge }
    guard let source = CGImageSourceCreateWithData(imageData as CFData, nil) else {
      throw BluemojiError.invalidImage
    }

    // Check both renditions before any network calls.
    let small = try Self.png(source, edge: 128, minimumEdge: 32, limit: 128_000)
    let large = sticker ? try Self.png(source, edge: 512, minimumEdge: 64, limit: 512_000) : nil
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

  /// Downsample first to bound working memory. Redrawing onto a fresh canvas
  /// respects orientation, transparency, and wide-gamut Display P3 color while
  /// dropping all source metadata and avoiding upscaling smaller artwork.
  static func png(
    _ source: CGImageSource, edge: Int, minimumEdge: Int, limit: Int
  ) throws -> Data {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: edge,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      throw BluemojiError.invalidImage
    }
    let longestEdge = max(image.width, image.height)
    guard longestEdge > 0 else { throw BluemojiError.invalidImage }
    // Always redraw from this upright thumbnail, never from an earlier
    // reduction. Never upscale artwork smaller than edge or minimumEdge.
    var target = min(edge, longestEdge)
    let floor = min(target, minimumEdge)
    while true {
      try Task.checkCancellation()
      let data = try renderPNG(image, edge: target)
      if data.count <= limit { return data }
      if target <= floor { throw BluemojiError.tooLarge }
      let stepped = Int((Double(target) * 0.85 / 8.0).rounded()) * 8
      target = max(floor, min(target - 1, stepped))
    }
  }

  private static func renderPNG(_ image: CGImage, edge: Int) throws -> Data {
    let scale = min(1.0, Double(edge) / Double(max(image.width, image.height)))
    let width = max(1, Int((Double(image.width) * scale).rounded()))
    let height = max(1, Int((Double(image.height) * scale).rounded()))
    let colorSpaceName = (image.colorSpace?.isWideGamutRGB == true)
      ? CGColorSpace.displayP3
      : CGColorSpace.sRGB
    guard let color = CGColorSpace(name: colorSpaceName) ?? CGColorSpace(name: CGColorSpace.sRGB)
    else { throw BluemojiError.invalidImage }

    let sourceIsOpaque: Bool = switch image.alphaInfo {
    case .none, .noneSkipFirst, .noneSkipLast: true
    default: false
    }

    let rendered: CGImage
    if sourceIsOpaque {
      guard let context = makeContext(
        width: width, height: height, colorSpace: color, alphaInfo: .noneSkipLast)
      else { throw BluemojiError.invalidImage }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      guard let output = context.makeImage() else { throw BluemojiError.invalidImage }
      rendered = output
    } else {
      guard let context = makeContext(
        width: width, height: height, colorSpace: color, alphaInfo: .premultipliedLast)
      else { throw BluemojiError.invalidImage }
      context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
      guard let rgbaImage = context.makeImage() else { throw BluemojiError.invalidImage }
      if isOpaqueBuffer(context),
         let rgbContext = makeContext(
           width: width, height: height, colorSpace: color, alphaInfo: .noneSkipLast)
      {
        rgbContext.draw(rgbaImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let rgbImage = rgbContext.makeImage() else { throw BluemojiError.invalidImage }
        rendered = rgbImage
      } else {
        rendered = rgbaImage
      }
    }

    let buffer = NSMutableData()
    guard let destination = CGImageDestinationCreateWithData(
      buffer, UTType.png.identifier as CFString, 1, nil) else { throw BluemojiError.invalidImage }
    CGImageDestinationAddImage(destination, rendered, nil)
    guard CGImageDestinationFinalize(destination) else { throw BluemojiError.invalidImage }
    return buffer as Data
  }

  private static func makeContext(
    width: Int, height: Int, colorSpace: CGColorSpace, alphaInfo: CGImageAlphaInfo
  ) -> CGContext? {
    let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
    guard let context = CGContext(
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
