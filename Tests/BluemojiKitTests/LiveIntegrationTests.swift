import Foundation
import Petrel
import Testing

@testable import BluemojiKit

/// Opt-in live test against the real moji.blue AppView + CDN.
/// Run with: `BLUEMOJI_LIVE=1 xcrun --toolchain XcodeDefault swift test --filter LiveIntegrationTests`
@Suite(
  "Live integration", .enabled(if: ProcessInfo.processInfo.environment["BLUEMOJI_LIVE"] != nil))
struct LiveIntegrationTests {
  @Test("verifies + forges the seeded :test1: emoji from the live AppView")
  func liveForge() async throws {
    let renderer = BluemojiRenderer()
    let item = try #require(
      await renderer.verify(did: "did:plc:w5pfavrjij2ax3ur34tvbkg2", name: ":test1:"),
      "expected the live AppView to return the :test1: record")
    #expect(item.inlineCID != nil)
    let glyph = try #require(
      await renderer.glyph(for: item),
      "expected a forged glyph from the live blob")
    #expect(glyph.contentIdentifier.contains(item.did))
  }

  @Test("Search, browse and verify a full-size sticker without authentication")
  func liveCatalog() async throws {
    let catalog = BluemojiCatalog()
    let results = try await catalog.search(query: "heart")
    #expect(!results.items.isEmpty)
    let own = try await catalog.collection(repo: "did:plc:w5pfavrjij2ax3ur34tvbkg2")
    let item = try #require(own.items.first { $0.name == ":test1:" })
    let mine = try await catalog.search(query: "tes", repo: item.did)
    #expect(mine.items.contains { $0.uri == item.uri })
    #expect(mine.items.allSatisfy { $0.did == item.did })
    let embed = try #require(item.stickerEmbed)
    let verified = try await catalog.sticker(from: embed)
    #expect(verified.reference == item.reference)
    let bytes = try await catalog.imageData(for: verified, sticker: true)
    #expect(!bytes.isEmpty)
    let trending = try await catalog.search(query: "")
    #expect(!trending.items.isEmpty)
  }
}
