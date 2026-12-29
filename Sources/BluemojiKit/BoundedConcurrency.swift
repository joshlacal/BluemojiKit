/// Executes asynchronous work over a sequence using a bounded sliding window.
///
/// Up to `maxConcurrency` tasks run concurrently; each completion starts the
/// next item from the sequence. When the parent task is cancelled, no further
/// items are scheduled while already-started tasks drain cleanly.
enum BoundedConcurrency {
  static func map<Element: Sendable, Result: Sendable>(
    _ elements: some Sequence<Element>,
    maxConcurrency: Int,
    operation: @escaping @Sendable (Element) async -> Result
  ) async -> [Result] {
    let limit = max(1, maxConcurrency)
    return await withTaskGroup(of: Result.self) { group in
      var iterator = elements.makeIterator()
      var seeded = 0

      while seeded < limit, !Task.isCancelled, let next = iterator.next() {
        if group.addTaskUnlessCancelled(operation: { await operation(next) }) {
          seeded += 1
        } else {
          break
        }
      }

      var results: [Result] = []
      while let result = await group.next() {
        results.append(result)
        if !Task.isCancelled, let next = iterator.next() {
          _ = group.addTaskUnlessCancelled {
            await operation(next)
          }
        }
      }

      return results
    }
  }

  static func forEach<Element: Sendable>(
    _ elements: some Sequence<Element>,
    maxConcurrency: Int,
    operation: @escaping @Sendable (Element) async -> Void
  ) async {
    _ = await map(elements, maxConcurrency: maxConcurrency, operation: operation)
  }
}
