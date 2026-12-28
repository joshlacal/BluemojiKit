/// A size-bounded cache with O(1) LRU eviction — keeps memory bounded across a
/// long app session while retaining hot entries. Noncopyable and not thread-safe
/// on its own; use only from an actor or mutex.
struct BoundedCache<Key: Hashable, Value>: ~Copyable {
  private final class Node {
    let key: Key
    var value: Value
    weak var prev: Node?
    var next: Node?

    init(key: Key, value: Value) {
      self.key = key
      self.value = value
    }
  }

  private var storage: [Key: Node] = [:]
  private var head: Node?
  private var tail: Node?
  private let limit: Int

  init(limit: Int) { self.limit = max(1, limit) }

  mutating func value(forKey key: Key) -> Value? {
    guard let node = storage[key] else { return nil }
    moveToHead(node)
    return node.value
  }

  mutating func set(_ value: Value, forKey key: Key) {
    if let existing = storage[key] {
      existing.value = value
      moveToHead(existing)
      return
    }
    if storage.count >= limit {
      evictTail()
    }
    let node = Node(key: key, value: value)
    storage[key] = node
    insertAtHead(node)
  }

  private mutating func insertAtHead(_ node: Node) {
    node.prev = nil
    node.next = head
    head?.prev = node
    head = node
    if tail == nil {
      tail = node
    }
  }

  private mutating func moveToHead(_ node: Node) {
    guard node !== head else { return }
    let prev = node.prev
    let next = node.next
    prev?.next = next
    next?.prev = prev
    if node === tail {
      tail = prev
    }
    node.prev = nil
    node.next = head
    head?.prev = node
    head = node
  }

  private mutating func evictTail() {
    guard let evicted = tail else { return }
    storage.removeValue(forKey: evicted.key)
    let prev = evicted.prev
    prev?.next = nil
    tail = prev
    if head === evicted {
      head = nil
    }
    evicted.prev = nil
    evicted.next = nil
  }
}
