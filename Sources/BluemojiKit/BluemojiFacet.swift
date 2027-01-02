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
    claims(in: facets, allowAdult: false)
  }

  static func claims(in facets: [AppBskyRichtextFacet], allowAdult: Bool) -> [BluemojiClaim] {
    extractClaims(in: facets, filterSelfAttested: true, allowAdult: allowAdult)
  }

  /// Extract all structurally valid Bluemoji facet claims without trusting
  /// self-attested `adultOnly` or `labels` on the facet. Used by verified
  /// renderers that always evaluate moderation against `blue.moji.collection.getItem`.
  static func allClaims(in facets: [AppBskyRichtextFacet]) -> [BluemojiClaim] {
    extractClaims(in: facets, filterSelfAttested: false, allowAdult: true)
  }

  private static func extractClaims(
    in facets: [AppBskyRichtextFacet],
    filterSelfAttested: Bool,
    allowAdult: Bool
  ) -> [BluemojiClaim] {
    var claims: [BluemojiClaim] = []
    for facet in facets {
      // A link, mention or another feature sharing this range must remain visible.
      guard facet.features.count == 1, case .unexpected(let container) = facet.features[0],
        let (did, name) = didAndName(
          from: container,
          filterSelfAttested: filterSelfAttested,
          allowAdult: allowAdult
        )
      else { continue }
      let fields =
        container.decoded(BlueMojiRichtextFacet.self)?.extraFields["record"]
        ?? container.rawData?["record"]
      var record: ComAtprotoRepoStrongRef?
      if let fields {
        guard let ref = try? fields.decode(as: ComAtprotoRepoStrongRef.self),
          ref.isValidBluemojiItem(for: did)
        else { continue }
        record = ref
      }
      claims.append(
        BluemojiClaim(
          did: did, name: name,
          byteStart: facet.index.byteStart, byteEnd: facet.index.byteEnd, record: record))
    }
    return claims
  }

  /// Defensive moderation check for unparsed `ATProtoData` fields.
  /// When `allowAdult` is `nil` (for typed models that already decoded `adultOnly`),
  /// any `"adultOnly"` entry in `extraFields` indicates malformed input and fails closed.
  static func allowsDisplay(_ fields: [String: ATProtoData], allowAdult: Bool?) -> Bool {
    if let adult = fields["adultOnly"] {
      guard let allowAdult,
        adult == .bool(false) || (allowAdult && adult == .bool(true))
      else { return false }
    }
    switch fields["labels"] {
    case nil, .array([]): return true
    default: return false
    }
  }

  private static func didAndName(
    from container: ATProtocolUnknown,
    filterSelfAttested: Bool,
    allowAdult: Bool
  ) -> (String, String)? {
    if let typed = container.decoded(BlueMojiRichtextFacet.self) {
      if filterSelfAttested {
        guard typed.labels == nil, allowAdult || typed.adultOnly != true,
          allowsDisplay(typed.extraFields, allowAdult: allowAdult)
        else { return nil }
      }
      return (typed.did, typed.name)
    }
    guard container.typeIdentifier == type,
      let raw = container.rawData, case .object(let fields) = raw,
      !filterSelfAttested || allowsDisplay(fields, allowAdult: allowAdult),
      let did = raw["did"]?.stringValue,
      let name = raw["name"]?.stringValue
    else { return nil }
    return (did, name)
  }
}

extension ComAtprotoRepoStrongRef {
  func isValidBluemojiItem(for did: String) -> Bool {
    uri.collection == BlueMojiCollectionItem.typeIdentifier
      && uri.authority == did
      && uri.recordKey != nil
  }
}
