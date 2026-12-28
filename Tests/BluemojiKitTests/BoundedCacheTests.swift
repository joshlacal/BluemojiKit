import Synchronization
import Testing

@testable import BluemojiKit

@Suite("BoundedCache")
struct BoundedCacheTests {
  private final class TrackedObject {}

  @Test func hitPromotesEntryAndEvictsLeastRecentlyUsedTail() {
    var cache = BoundedCache<String, Int>(limit: 3)
    cache.set(1, forKey: "a")
    cache.set(2, forKey: "b")
    cache.set(3, forKey: "c")

    // Access "a" so order from MRU to LRU becomes ["a", "c", "b"].
    #expect(cache.value(forKey: "a") == 1)

    // Inserting "d" must evict "b", not "a".
    cache.set(4, forKey: "d")

    #expect(cache.value(forKey: "b") == nil)
    #expect(cache.value(forKey: "a") == 1)
    #expect(cache.value(forKey: "c") == 3)
    #expect(cache.value(forKey: "d") == 4)

    // Order is now ["d", "c", "a"]; inserting "e" evicts "a".
    cache.set(5, forKey: "e")
    #expect(cache.value(forKey: "a") == nil)
    #expect(cache.value(forKey: "c") == 3)
    #expect(cache.value(forKey: "d") == 4)
    #expect(cache.value(forKey: "e") == 5)
  }

  @Test func evictsTailInStrictLRUOrderAtCapacity() {
    var cache = BoundedCache<Int, String>(limit: 2)
    cache.set("one", forKey: 1)
    cache.set("two", forKey: 2)

    // Touch 1 -> MRU: [1, 2], so 3 evicts 2.
    #expect(cache.value(forKey: 1) == "one")
    cache.set("three", forKey: 3)
    #expect(cache.value(forKey: 2) == nil)
    #expect(cache.value(forKey: 1) == "one")
    #expect(cache.value(forKey: 3) == "three")

    // MRU is now [3, 1], so 4 evicts 1.
    cache.set("four", forKey: 4)
    #expect(cache.value(forKey: 1) == nil)
    #expect(cache.value(forKey: 3) == "three")
    #expect(cache.value(forKey: 4) == "four")
  }

  @Test func overwritingExistingKeyUpdatesValueAndPromotesToHead() {
    var cache = BoundedCache<String, Int>(limit: 3)
    cache.set(1, forKey: "a")
    cache.set(2, forKey: "b")
    cache.set(3, forKey: "c")

    // Overwrite oldest key "a"; it should move to MRU and not evict anything.
    cache.set(10, forKey: "a")
    #expect(cache.value(forKey: "a") == 10)
    #expect(cache.value(forKey: "b") == 2)
    #expect(cache.value(forKey: "c") == 3)

    // Order is now ["c", "b", "a"]; overwrite "a" again -> ["a", "c", "b"].
    cache.set(100, forKey: "a")

    // Inserting "d" should evict "b", keeping "a" with its updated value.
    cache.set(4, forKey: "d")
    #expect(cache.value(forKey: "b") == nil)
    #expect(cache.value(forKey: "a") == 100)
    #expect(cache.value(forKey: "c") == 3)
    #expect(cache.value(forKey: "d") == 4)
  }

  @Test func limitLessThanOrEqualToOneClampsToOne() {
    for limit in [-5, 0, 1] {
      var cache = BoundedCache<String, Int>(limit: limit)
      cache.set(1, forKey: "a")
      #expect(cache.value(forKey: "a") == 1)

      // Overwriting the sole entry keeps head and tail consistent.
      cache.set(2, forKey: "a")
      #expect(cache.value(forKey: "a") == 2)

      // Inserting a second key evicts the first.
      cache.set(3, forKey: "b")
      #expect(cache.value(forKey: "a") == nil)
      #expect(cache.value(forKey: "b") == 3)

      // Repeated lookups and subsequent eviction continue to work.
      #expect(cache.value(forKey: "b") == 3)
      cache.set(4, forKey: "c")
      #expect(cache.value(forKey: "b") == nil)
      #expect(cache.value(forKey: "c") == 4)
    }
  }

  @Test func preservesOptionalVerifiedItemValuesIncludingCachedNil() {
    let item = VerifiedItem(
      did: "did:plc:example",
      name: ":wave:",
      alt: "wave",
      adultOnly: false,
      png128CID: "bafyexample",
      webp128CID: nil,
      animated128CID: nil)

    var cache = BoundedCache<String, VerifiedItem?>(limit: 2)
    cache.set(nil, forKey: "missing")
    cache.set(item, forKey: "present")

    // A cached nil returns `.some(nil)`, distinct from a miss (`.none`).
    let missingHit = cache.value(forKey: "missing")
    #expect(missingHit != nil)
    #expect(missingHit! == nil)
    #expect(cache.value(forKey: "absent") == nil)

    // Accessing "missing" promoted it ahead of "present", so a new insert evicts "present".
    cache.set(nil, forKey: "other-missing")
    #expect(cache.value(forKey: "present") == nil)
    let stillCachedNil = cache.value(forKey: "missing")
    #expect(stillCachedNil != nil)
    #expect(stillCachedNil! == nil)

    // Overwriting a cached nil with a verified item updates the entry in place.
    cache.set(item, forKey: "missing")
    let updatedHit = cache.value(forKey: "missing")
    #expect(updatedHit != nil)
    #expect(updatedHit! == item)
  }

  @Test func evictedAndReleasedEntriesDoNotLeak() {
    weak var firstRef: TrackedObject?
    weak var secondRef: TrackedObject?

    do {
      var cache = BoundedCache<Int, TrackedObject>(limit: 2)
      do {
        let first = TrackedObject()
        let second = TrackedObject()
        firstRef = first
        secondRef = second
        cache.set(first, forKey: 1)
        cache.set(second, forKey: 2)
      }
      #expect(firstRef != nil)
      #expect(secondRef != nil)

      // Evict key 1; its object should be released immediately.
      cache.set(TrackedObject(), forKey: 3)
      #expect(firstRef == nil)
      #expect(secondRef != nil)
    }

    // Releasing the cache itself should not leak remaining nodes via retain cycles.
    #expect(secondRef == nil)
  }

  @Test func noncopyableCacheOperatesUnderMutex() {
    let lockedCache = Mutex(BoundedCache<String, Int>(limit: 2))

    lockedCache.withLock { cache in
      cache.set(1, forKey: "a")
      cache.set(2, forKey: "b")
    }

    // Touch "a" through the mutex so "b" becomes the LRU entry.
    let aValue = lockedCache.withLock { $0.value(forKey: "a") }
    #expect(aValue == 1)

    lockedCache.withLock { $0.set(3, forKey: "c") }

    #expect(lockedCache.withLock { $0.value(forKey: "b") } == nil)
    #expect(lockedCache.withLock { $0.value(forKey: "a") } == 1)
    #expect(lockedCache.withLock { $0.value(forKey: "c") } == 3)
  }
}
