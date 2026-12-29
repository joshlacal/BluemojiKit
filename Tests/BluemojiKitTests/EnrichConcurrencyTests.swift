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

  @Test("concurrent enrich and prefetch cap in-flight glyph forges at configured worker width")
  func concurrentEnrichAndPrefetchCapForgeWorkers() async throws {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let name = query.first(where: { $0.name == "name" })?.value ?? ":f1:"
        let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return (200, Self.getItemJSON(name: name, recordKey: key, adult: false))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }

    let activeForges = Mutex(0)
    let maxActiveForges = Mutex(0)
    let totalForges = Mutex(0)
    let firstPairReached = DispatchSemaphore(value: 0)
    let timedOut = Mutex(false)
    defer {
      firstPairReached.signal()
      firstPairReached.signal()
    }

    let configuration = BluemojiConfiguration(
      maximumConcurrentOperations: 4,
      maximumConcurrentGlyphForges: 2)
    let renderer = BluemojiRenderer(
      configuration: configuration,
      session: Self.session(),
      verificationLifetime: .seconds(30),
      makeGlyph: { data, id, description, maxDimension in
        let current = activeForges.withLock { value -> Int in
          value += 1
          return value
        }
        maxActiveForges.withLock { $0 = max($0, current) }
        let seen = totalForges.withLock { value -> Int in
          value += 1
          return value
        }
        if seen == 2 {
          firstPairReached.signal()
          firstPairReached.signal()
        } else if seen == 1 {
          if firstPairReached.wait(timeout: .now() + .seconds(5)) != .success {
            timedOut.withLock { $0 = true }
          }
        } else {
          Thread.sleep(forTimeInterval: 0.02)
        }
        defer { activeForges.withLock { $0 -= 1 } }
        return BluemojiRenderer.defaultMakeGlyph(
          imageData: data,
          contentIdentifier: id,
          accessibilityDescription: description,
          maximumDimension: maxDimension)
      })

    let enrichNames = [":f1:", ":f2:", ":f3:"]
    let prefetchNames = [":f4:", ":f5:", ":f6:"]

    await withTaskGroup(of: Void.self) { group in
      for name in enrichNames {
        let text = "hi \(name)"
        let facet = Self.facet(name: name, byteStart: 3, byteEnd: 3 + name.utf8.count)
        group.addTask {
          let result = await renderer.enrich(
            AttributedString(text), text: text, facets: [facet], allowAdult: false)
          #expect(String(result.characters) == "hi \u{FFFC}")
        }
      }
      for name in prefetchNames {
        let text = "hi \(name)"
        let facet = Self.facet(name: name, byteStart: 3, byteEnd: 3 + name.utf8.count)
        group.addTask {
          await renderer.prefetch(text: text, facets: [facet], allowAdult: false)
        }
      }
    }

    for name in prefetchNames {
      let text = "hi \(name)"
      let facet = Self.facet(name: name, byteStart: 3, byteEnd: 3 + name.utf8.count)
      let cached = renderer.enrichCached(
        AttributedString(text), text: text, facets: [facet], allowAdult: false)
      #expect(cached.isComplete)
      #expect(String(cached.attributedString.characters) == "hi \u{FFFC}")
    }

    #expect(!timedOut.withLock { $0 })
    #expect(totalForges.withLock { $0 } == 6)
    #expect(maxActiveForges.withLock { $0 } == 2)
  }

  @Test("cooperative pool and warm cache reads stay responsive while all forge workers block")
  func cooperativePoolAndWarmReadsResponsiveWhileForgeWorkersBlocked() async throws {
    StubURLProtocol.handler = { url in
      if url.path.contains("getItem") {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let name = query.first(where: { $0.name == "name" })?.value ?? ":warm:"
        let key = name.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
        return (200, Self.getItemJSON(name: name, recordKey: key, adult: false))
      }
      if url.path.contains("/img/") { return (200, Self.samplePNG()) }
      return (404, Data())
    }

    let blockedForges = Mutex(0)
    let maxActiveForges = Mutex(0)
    let activeForges = Mutex(0)
    let releaseForges = DispatchSemaphore(value: 0)
    let forgeTimedOut = Mutex(false)
    defer {
      for _ in 0..<4 {
        releaseForges.signal()
      }
    }

    let configuration = BluemojiConfiguration(
      maximumConcurrentOperations: 4,
      maximumConcurrentGlyphForges: 2)
    let renderer = BluemojiRenderer(
      configuration: configuration,
      session: Self.session(),
      verificationLifetime: .seconds(30),
      makeGlyph: { data, id, description, maxDimension in
        let current = activeForges.withLock { value -> Int in
          value += 1
          return value
        }
        maxActiveForges.withLock { $0 = max($0, current) }
        defer { activeForges.withLock { $0 -= 1 } }

        if description.hasPrefix("block") {
          blockedForges.withLock { $0 += 1 }
          if releaseForges.wait(timeout: .now() + .seconds(5)) != .success {
            forgeTimedOut.withLock { $0 = true }
          }
        }
        return BluemojiRenderer.defaultMakeGlyph(
          imageData: data,
          contentIdentifier: id,
          accessibilityDescription: description,
          maximumDimension: maxDimension)
      })

    let warmText = "hi :warm:"
    let warmFacet = Self.facet(name: ":warm:", byteStart: 3, byteEnd: 3 + ":warm:".utf8.count)
    let warmed = await renderer.enrich(
      AttributedString(warmText), text: warmText, facets: [warmFacet], allowAdult: false)
    #expect(String(warmed.characters) == "hi \u{FFFC}")
    let warmItem = try #require(await renderer.verify(did: Self.did, name: ":warm:"))

    // Saturate all 2 forge workers and queue a 3rd uncached enrich behind them.
    let blockedTasks = [":block1:", ":block2:", ":block3:"].map { name in
      let text = "hi \(name)"
      let facet = Self.facet(name: name, byteStart: 3, byteEnd: 3 + name.utf8.count)
      return Task {
        await renderer.enrich(
          AttributedString(text), text: text, facets: [facet], allowAdult: false)
      }
    }

    let blockedDeadline = ContinuousClock.now + .seconds(5)
    while blockedForges.withLock({ $0 }) < 2 {
      try #require(ContinuousClock.now < blockedDeadline)
      try await Task.sleep(for: .milliseconds(5))
    }

    // Unrelated cooperative-pool tasks must execute promptly while all forge workers block.
    let cooperativeSum = await withTaskGroup(of: Int.self) { group in
      for value in 0..<16 {
        group.addTask {
          await Task.yield()
          return value
        }
      }
      var total = 0
      for await value in group {
        total += value
      }
      return total
    }
    #expect(cooperativeSum == 120)

    // Warm cache reads must bypass both the limiter and the blocked forge queue.
    let cachedSync = renderer.enrichCached(
      AttributedString(warmText), text: warmText, facets: [warmFacet], allowAdult: false)
    #expect(cachedSync.isComplete)
    #expect(String(cachedSync.attributedString.characters) == "hi \u{FFFC}")
    #expect(await renderer.verify(did: Self.did, name: ":warm:") == warmItem)
    #expect(await renderer.glyph(for: warmItem) != nil)
    let warmEnriched = await renderer.enrich(
      AttributedString(warmText), text: warmText, facets: [warmFacet], allowAdult: false)
    #expect(String(warmEnriched.characters) == "hi \u{FFFC}")

    for _ in 0..<3 {
      releaseForges.signal()
    }
    for task in blockedTasks {
      let result = await task.value
      #expect(String(result.characters) == "hi \u{FFFC}")
    }
    #expect(maxActiveForges.withLock { $0 } == 2)
    #expect(!forgeTimedOut.withLock { $0 })
  }
}
