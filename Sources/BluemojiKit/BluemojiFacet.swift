import Petrel
import PetrelBluemoji

/// A self-attested `blue.moji.richtext.facet` claim extracted from a post's
/// rich-text facets. **Not** yet verified — resolve it against the AppView
/// (``BluemojiRenderer``) before rendering anything.
public struct BluemojiClaim: Sendable, Equatable {
  public let did: String
  public let name: String
  public let byteStart: Int
  public let byteEnd: Int
  public internal(set) var record: ComAtprotoRepoStrongRef? = nil
}

public enum BluemojiFacet {
  public static let type = "blue.moji.richtext.facet"

  /// Extract Bluemoji claims from a post's facets.
  ///
  /// A `blue.moji.richtext.facet` feature is not a first-party Bluesky type, so
  /// Petrel decodes it into `.unexpected(unknown)`. `ATProtocolUnknown` holds a
  /// typed `BlueMojiRichtextFacet` when `PetrelBluemojiLexicons.register()` has
  /// run, or raw `ATProtoData` otherwise.
  public static func claims(in facets: [AppBskyRichtextFacet]) -> [BluemojiClaim] {
    var claims: [BluemojiClaim] = []
    for facet in facets {
      for feature in facet.features {
        guard case let .unexpected(container) = feature,
              let (did, name) = didAndName(from: container)
        else { continue }
        let fields = container.decoded(BlueMojiRichtextFacet.self)?.extraFields["record"]
          ?? container.rawData?["record"]
        var record: ComAtprotoRepoStrongRef?
        if let fields {
          guard let ref = try? fields.decode(as: ComAtprotoRepoStrongRef.self),
                ref.uri.collection == BlueMojiCollectionItem.typeIdentifier,
                ref.uri.authority == did, ref.uri.recordKey != nil else { continue }
          record = ref
        }
        claims.append(BluemojiClaim(
          did: did, name: name,
          byteStart: facet.index.byteStart, byteEnd: facet.index.byteEnd, record: record))
      }
    }
    return claims
  }

  private static func didAndName(from container: ATProtocolUnknown) -> (String, String)? {
    if let typed = container.decoded(BlueMojiRichtextFacet.self) {
      return (typed.did, typed.name)
    }
    guard container.typeIdentifier == type,
          let raw = container.rawData,
          let did = raw["did"]?.stringValue,
          let name = raw["name"]?.stringValue
    else { return nil }
    return (did, name)
  }
}
