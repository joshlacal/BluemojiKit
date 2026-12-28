import Dispatch
import Foundation
import Synchronization
import Testing
import UniformTypeIdentifiers

@testable import BluemojiKit

extension EnrichTests {
  @Test("cached lookups complete while an uncached glyph forge is blocked")
  func cachedLookupsCompleteWhileUncachedForgeBlocks() async throws {
    let png2 = TestFixtures.sampleImage(type: .png, red: 0.9, green: 0.5, blue: 0.1)
    let cid2 = TestFixtures.rawSHA256CID(for: png2)
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") { return (200, Self.getItemJSON(adult: false)) }
      if url.path.contains(cid2) { return (200, png2) }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }

    let forgeEntered = Mutex(false)
    let forgeTimedOut = Mutex(false)
    let allowForgeToFinish = DispatchSemaphore(value: 0)
    defer { allowForgeToFinish.signal() }

    let renderer = BluemojiRenderer(
      session: Self.session(),
      verificationLifetime: .seconds(30),
      makeGlyph: { data, id, description, maxDimension in
        if description == "blocked-forge" {
          forgeEntered.withLock { $0 = true }
          if allowForgeToFinish.wait(timeout: .now() + .seconds(5)) != .success {
            forgeTimedOut.withLock { $0 = true }
          }
        }
        return BluemojiRenderer.defaultMakeGlyph(
          imageData: data,
          contentIdentifier: id,
          accessibilityDescription: description,
          maximumDimension: maxDimension)
      })

    let text = "hi :test1:"
    let warmed = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(warmed.characters) == "hi \u{FFFC}")
    let cachedItem = try #require(await renderer.verify(did: Self.did, name: ":test1:"))

    let uncachedItem = VerifiedItem(
      did: Self.did, name: ":test2:", alt: "blocked-forge", adultOnly: false,
      png128CID: cid2, webp128CID: nil, animated128CID: nil)
    let uncachedTask = Task { await renderer.glyph(for: uncachedItem) }

    while !forgeEntered.withLock({ $0 }) {
      try await Task.sleep(for: .milliseconds(5))
    }

    // While the uncached glyph forge is synchronously blocked, cached verify,
    // glyph, and enrich lookups must all complete without waiting for it.
    let verifiedAgain = await renderer.verify(did: Self.did, name: ":test1:")
    #expect(verifiedAgain == cachedItem)
    let cachedGlyph = await renderer.glyph(for: cachedItem)
    #expect(cachedGlyph != nil)
    let enrichedAgain = await renderer.enrich(
      AttributedString(text), text: text, facets: [Self.facet()], allowAdult: false)
    #expect(String(enrichedAgain.characters) == "hi \u{FFFC}")

    allowForgeToFinish.signal()
    let forged = try #require(await uncachedTask.value)
    #expect(forged.contentDescription == "blocked-forge")
    #expect(!forgeTimedOut.withLock { $0 })
  }

  @Test("multiple uncached glyph forges execute concurrently")
  func uncachedGlyphForgesRunConcurrently() async throws {
    let pngA = TestFixtures.sampleImage(type: .png, red: 0.2, green: 0.8, blue: 0.2)
    let cidA = TestFixtures.rawSHA256CID(for: pngA)
    let pngB = TestFixtures.sampleImage(type: .png, red: 0.8, green: 0.2, blue: 0.8)
    let cidB = TestFixtures.rawSHA256CID(for: pngB)
    StubURLProtocol.handler = { url in
      if url.path.contains(cidA) { return (200, pngA) }
      if url.path.contains(cidB) { return (200, pngB) }
      return (404, Data())
    }

    let activeForges = Mutex(0)
    let timedOut = Mutex(false)
    let bothEntered = DispatchSemaphore(value: 0)
    defer {
      bothEntered.signal()
      bothEntered.signal()
    }

    let renderer = BluemojiRenderer(
      session: Self.session(),
      verificationLifetime: .seconds(30),
      makeGlyph: { data, id, description, maxDimension in
        let count = activeForges.withLock { value -> Int in
          value += 1
          return value
        }
        if count >= 2 {
          bothEntered.signal()
        }
        if bothEntered.wait(timeout: .now() + .seconds(5)) == .success {
          bothEntered.signal()
        } else {
          timedOut.withLock { $0 = true }
        }
        return BluemojiRenderer.defaultMakeGlyph(
          imageData: data,
          contentIdentifier: id,
          accessibilityDescription: description,
          maximumDimension: maxDimension)
      })

    let itemA = VerifiedItem(
      did: Self.did, name: ":a:", alt: "alpha", adultOnly: false,
      png128CID: cidA, webp128CID: nil, animated128CID: nil)
    let itemB = VerifiedItem(
      did: Self.did, name: ":b:", alt: "beta", adultOnly: false,
      png128CID: cidB, webp128CID: nil, animated128CID: nil)

    async let glyphA = renderer.glyph(for: itemA)
    async let glyphB = renderer.glyph(for: itemB)
    let (a, b) = await (glyphA, glyphB)

    #expect(a?.contentDescription == "alpha")
    #expect(b?.contentDescription == "beta")
    #expect(!timedOut.withLock { $0 })
    #expect(activeForges.withLock { $0 } == 2)
  }
}
