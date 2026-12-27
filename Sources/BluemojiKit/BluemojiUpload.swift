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
    client: ATProtoClient, did: String, name: String, alt: String, imageData: Data, sticker: Bool,
    adultOnly: Bool = false
  ) async throws -> BluemojiItem {
    try await publish(
      did: did, name: name, alt: alt, imageData: imageData, sticker: sticker, adultOnly: adultOnly,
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
      return uploadError(statusCode: xrpcError.statusCode, reason: reason, isCreateRecord: isCreateRecord)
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
      case let .responseError(statusCode):
        return uploadError(statusCode: statusCode, isCreateRecord: isCreateRecord)
      case let .serverError(code, message):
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

  func publish(
    did: String, name: String, alt: String, imageData: Data, sticker: Bool,
    adultOnly: Bool = false,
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
    let small = try Self.png(source, edge: 128, limit: 128_000)
    let large = sticker ? try Self.png(source, edge: 512, limit: 512_000, fallbackEdges: [448, 384, 352]) : nil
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
      stickerFormats: full.map { .blueMojiCollectionItemStickerFormatsV0($0) },
      adultOnly: adultOnly)
    try Task.checkCancellation()
    let output = try await createRecord(.init(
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
          !value.dropFirst(2).hasPrefix("--") else { throw BluemojiError.invalidName }
    return value
  }

  /// Downsample first to bound working memory. Redrawing onto a fresh sRGB
  /// canvas respects orientation and transparency and drops all source metadata.
  private static func png(
    _ source: CGImageSource, edge: Int, limit: Int, fallbackEdges: [Int] = []
  ) throws -> Data {
    let options: [CFString: Any] = [
      kCGImageSourceCreateThumbnailFromImageAlways: true,
      kCGImageSourceCreateThumbnailWithTransform: true,
      kCGImageSourceThumbnailMaxPixelSize: edge,
    ]
    guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
      throw BluemojiError.invalidImage
    }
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
