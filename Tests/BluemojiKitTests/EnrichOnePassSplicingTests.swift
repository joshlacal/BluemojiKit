import Foundation
import Petrel
import Testing

@testable import BluemojiKit

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

private enum OnePassTagAttribute: AttributedStringKey {
  typealias Value = String
  static let name = "BluemojiKitTests.OnePassTag"
}

extension EnrichTests {
  private static func byteRange(of substring: String, in text: String) throws -> (Int, Int) {
    let range = try #require(text.range(of: substring))
    let start = text.utf8.distance(from: text.utf8.startIndex, to: range.lowerBound)
    let end = text.utf8.distance(from: text.utf8.startIndex, to: range.upperBound)
    return (start, end)
  }

  private static func glyphDescriptions(in attributed: AttributedString) -> [String] {
    var descriptions: [String] = []
    for run in attributed.runs {
      #if canImport(UIKit)
        if let glyph = run.uiKit.adaptiveImageGlyph {
          descriptions.append(glyph.contentDescription)
        }
      #elseif canImport(AppKit)
        if let glyph = run.appKit.adaptiveImageGlyph {
          descriptions.append(glyph.contentDescription)
        }
      #endif
    }
    return descriptions
  }

  private static func multiItemHandler() -> @Sendable (URL) -> (Int, Data) {
    { url in
      if url.path.contains("getItem") {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let name = query.first(where: { $0.name == "name" })?.value ?? ":test1:"
        let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return (200, Self.getItemJSON(name: name, recordKey: key, adult: false))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }
  }

  @Test("splices multiple custom emoji including adjacent runs while preserving attributes")
  func splicesMultipleEmojiPreservingAttributes() async throws {
    StubURLProtocol.handler = Self.multiItemHandler()
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "hi :test1: mid :test2::test1: end"
    var base = AttributedString(text)

    let firstRange = try #require(base.range(of: ":test1:"))
    let midRange = try #require(base.range(of: " mid "))
    let secondRange = try #require(base.range(of: ":test2:"))
    let thirdRange = try #require(base[secondRange.upperBound...].range(of: ":test1:"))
    let suffixRange = thirdRange.upperBound..<base.endIndex

    base[base.startIndex..<firstRange.lowerBound][OnePassTagAttribute.self] = "prefix"
    base[firstRange][OnePassTagAttribute.self] = "emoji1"
    base[midRange][OnePassTagAttribute.self] = "mid"
    base[secondRange][OnePassTagAttribute.self] = "emoji2"
    base[thirdRange][OnePassTagAttribute.self] = "emoji3"
    base[suffixRange][OnePassTagAttribute.self] = "suffix"

    let firstBytes = try Self.byteRange(of: ":test1:", in: text)
    let secondBytes = try Self.byteRange(of: ":test2:", in: text)
    let thirdStart = secondBytes.1
    let thirdEnd = thirdStart + ":test1:".utf8.count
    let facets = [
      Self.facet(name: ":test1:", byteStart: firstBytes.0, byteEnd: firstBytes.1),
      Self.facet(name: ":test2:", byteStart: secondBytes.0, byteEnd: secondBytes.1),
      Self.facet(name: ":test1:", byteStart: thirdStart, byteEnd: thirdEnd),
    ]

    let out = await renderer.enrich(base, text: text, facets: facets, allowAdult: false)
    #expect(String(out.characters) == "hi \u{FFFC} mid \u{FFFC}\u{FFFC} end")
    #expect(Self.glyphDescriptions(in: out) == ["test1", "test2", "test1"])

    let tags = out.runs.map { $0[OnePassTagAttribute.self] }
    #expect(tags == ["prefix", "emoji1", "mid", "emoji2", "emoji3", "suffix"])

    StubURLProtocol.handler = { _ in
      Issue.record("enrichCached should not perform network calls")
      return (404, Data())
    }
    let cached = renderer.enrichCached(base, text: text, facets: facets, allowAdult: false)
    #expect(cached.isComplete)
    #expect(String(cached.attributedString.characters) == "hi \u{FFFC} mid \u{FFFC}\u{FFFC} end")
    #expect(Self.glyphDescriptions(in: cached.attributedString) == ["test1", "test2", "test1"])
  }

  @Test("splices custom emoji accurately after multi-byte UTF-8 prefixes and grapheme clusters")
  func splicesAfterMultiByteUTF8Prefixes() async throws {
    StubURLProtocol.handler = Self.multiItemHandler()
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "👨‍👩‍👧‍👦 café :test1: 🚀 e\u{0301} :test2:!"
    let firstBytes = try Self.byteRange(of: ":test1:", in: text)
    let secondBytes = try Self.byteRange(of: ":test2:", in: text)
    let facets = [
      Self.facet(name: ":test1:", byteStart: firstBytes.0, byteEnd: firstBytes.1),
      Self.facet(name: ":test2:", byteStart: secondBytes.0, byteEnd: secondBytes.1),
    ]

    let out = await renderer.enrich(
      AttributedString(text), text: text, facets: facets, allowAdult: false)
    #expect(String(out.characters) == "👨‍👩‍👧‍👦 café \u{FFFC} 🚀 e\u{0301} \u{FFFC}!")
    #expect(Self.glyphDescriptions(in: out) == ["test1", "test2"])
  }

  @Test("splices unsorted facets in document order")
  func splicesUnsortedFacets() async throws {
    StubURLProtocol.handler = Self.multiItemHandler()
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "a :test1: b :test2: c :test3: d"
    let firstBytes = try Self.byteRange(of: ":test1:", in: text)
    let secondBytes = try Self.byteRange(of: ":test2:", in: text)
    let thirdBytes = try Self.byteRange(of: ":test3:", in: text)
    let unsortedFacets = [
      Self.facet(name: ":test3:", byteStart: thirdBytes.0, byteEnd: thirdBytes.1),
      Self.facet(name: ":test1:", byteStart: firstBytes.0, byteEnd: firstBytes.1),
      Self.facet(name: ":test2:", byteStart: secondBytes.0, byteEnd: secondBytes.1),
    ]

    let out = await renderer.enrich(
      AttributedString(text), text: text, facets: unsortedFacets, allowAdult: false)
    #expect(String(out.characters) == "a \u{FFFC} b \u{FFFC} c \u{FFFC} d")
    #expect(Self.glyphDescriptions(in: out) == ["test1", "test2", "test3"])
  }

  @Test("skips invalid and overlapping byte ranges while splicing remaining valid claims")
  func skipsInvalidAndOverlappingRangesKeepingValidClaims() async throws {
    StubURLProtocol.handler = Self.multiItemHandler()
    let renderer = BluemojiRenderer(session: Self.session())
    let text = "😸 :test1: :test2:"
    let firstBytes = try Self.byteRange(of: ":test1:", in: text)
    let secondBytes = try Self.byteRange(of: ":test2:", in: text)

    let facets = [
      // Negative byteStart.
      Self.facet(name: ":test1:", byteStart: -5, byteEnd: -1),
      // Mid-grapheme offset inside the 4-byte emoji.
      Self.facet(name: ":test1:", byteStart: 1, byteEnd: 3),
      // Empty range.
      Self.facet(name: ":test1:", byteStart: 4, byteEnd: 4),
      // Overlapping pair over ":test1:" — both must be rejected.
      Self.facet(name: ":test1:", byteStart: firstBytes.0, byteEnd: firstBytes.1),
      AppBskyRichtextFacet(
        index: .init(byteStart: firstBytes.0 + 1, byteEnd: firstBytes.1),
        features: [.appBskyRichtextFacetTag(.init(tag: "overlap"))]),
      // Exceeds text.utf8.endIndex.
      Self.facet(name: ":test3:", byteStart: text.utf8.count, byteEnd: text.utf8.count + 7),
      // Valid non-overlapping claim.
      Self.facet(name: ":test2:", byteStart: secondBytes.0, byteEnd: secondBytes.1),
    ]

    let out = await renderer.enrich(
      AttributedString(text), text: text, facets: facets, allowAdult: false)
    #expect(String(out.characters) == "😸 :test1: \u{FFFC}")
    #expect(Self.glyphDescriptions(in: out) == ["test2"])

    // When no claim is valid, base is returned unchanged without network calls.
    StubURLProtocol.handler = { _ in
      Issue.record("Invalid claims should not reach the network")
      return (404, Data())
    }
    var attributed = AttributedString(text)
    attributed[OnePassTagAttribute.self] = "untouched"
    let invalidOnly = Array(facets.dropLast())
    let unchanged = await renderer.enrich(
      attributed, text: text, facets: invalidOnly, allowAdult: false)
    #expect(unchanged == attributed)
  }
}
