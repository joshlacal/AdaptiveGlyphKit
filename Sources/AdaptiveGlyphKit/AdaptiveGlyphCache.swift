import CoreGraphics
import Foundation

/// An actor-backed, bounded in-memory cache of validated adaptive-image-glyph
/// `imageContent` bytes with in-flight request deduplication.
///
/// Entries are keyed by ``Key`` (the glyph's normalized `contentIdentifier`,
/// optional normalized maximum pixel dimension, and optional normalized
/// accessibility description) and evicted in least-recently-used order
/// whenever either ``countLimit`` or ``totalByteLimit`` would be exceeded.
///
/// Concurrent requests for the same key share a single in-flight producer task.
/// Cancelling one waiter throws `CancellationError` for that waiter without
/// cancelling the shared producer while another active waiter still needs the
/// result; cancelling the last active waiter cancels the shared producer task.
///
/// `AdaptiveGlyphCache` is available on every supported platform, including
/// watchOS, and performs no disk persistence.
public actor AdaptiveGlyphCache {

  /// Cache key identifying a glyph's encoded `imageContent` bytes.
  public struct Key: Hashable, Sendable {
    /// Normalized stable identifier for the glyph artwork.
    public let contentIdentifier: String

    /// Normalized longer-edge pixel cap for forged source images, or `nil` for
    /// pre-forged `imageContent` entries.
    public let maximumPixelDimension: Int?

    /// Normalized accessibility description embedded in the glyph's TIFF
    /// `ImageDescription`, or `nil` when unlabeled.
    public let accessibilityDescription: String?

    /// Creates a cache key from a content identifier, an optional normalized
    /// pixel dimension, and an optional accessibility description.
    public init(
      contentIdentifier: String,
      maximumPixelDimension: Int? = nil,
      accessibilityDescription: String? = nil
    ) {
      self.contentIdentifier = contentIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
      self.maximumPixelDimension = maximumPixelDimension
      self.accessibilityDescription = AdaptiveImageGlyphForge.normalizedAccessibilityDescription(
        accessibilityDescription)
    }

    /// Creates a cache key from a content identifier, a caller-supplied
    /// `maximumDimension` normalized using the package's forge clamping policy,
    /// and an optional accessibility description.
    public init(
      contentIdentifier: String,
      maximumDimension: CGFloat,
      accessibilityDescription: String? = nil
    ) {
      self.contentIdentifier = contentIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
      self.maximumPixelDimension = AdaptiveImageGlyphForge.normalizedPixelDimension(
        maximumDimension)
      self.accessibilityDescription = AdaptiveImageGlyphForge.normalizedAccessibilityDescription(
        accessibilityDescription)
    }
  }

  /// Default maximum number of cached glyph entries.
  public static let defaultCountLimit: Int = 128

  /// Default maximum total byte budget across all cached glyph entries (16 MiB).
  public static let defaultTotalByteLimit: Int = 16 * 1_048_576

  /// Maximum number of entries retained in the cache.
  public let countLimit: Int

  /// Maximum cumulative size in bytes of all entries retained in the cache.
  public let totalByteLimit: Int

  private struct CacheNode {
    var data: Data
    var previous: Key?
    var next: Key?
  }

  private struct InFlightEntry {
    let id: UInt64
    let task: Task<Void, Never>
    var waiters: [UInt64: CheckedContinuation<Data, any Error>]
  }

  private var nodes: [Key: CacheNode] = [:]
  private var head: Key?
  private var tail: Key?

  /// Current cumulative byte count of all cached entries.
  public private(set) var totalByteCount: Int = 0

  /// Current number of cached entries.
  public var count: Int {
    nodes.count
  }

  private var inFlight: [Key: InFlightEntry] = [:]
  private var pendingWaiters: Set<UInt64> = []
  private var cancelledWaiters: Set<UInt64> = []
  private var tokenSequence: UInt64 = 0
  private var generation: UInt64 = 0

  /// Creates a bounded glyph cache.
  ///
  /// - Parameters:
  ///   - countLimit: Maximum number of cached entries. Negative values clamp to `0`.
  ///   - totalByteLimit: Maximum total bytes across all cached entries. Negative values clamp to `0`.
  public init(
    countLimit: Int = defaultCountLimit,
    totalByteLimit: Int = defaultTotalByteLimit
  ) {
    self.countLimit = max(0, countLimit)
    self.totalByteLimit = max(0, totalByteLimit)
  }

  /// Returns cached `imageContent` bytes for `key`, updating its recency, or
  /// `nil` on a cache miss.
  public func imageContent(for key: Key) -> Data? {
    guard let node = nodes[key] else { return nil }
    moveToHead(key)
    return node.data
  }

  /// Convenience lookup by `contentIdentifier`, optional `maximumDimension`,
  /// and optional `accessibilityDescription`.
  public func imageContent(
    for contentIdentifier: String,
    maximumDimension: CGFloat? = nil,
    accessibilityDescription: String? = nil
  ) -> Data? {
    let key: Key = if let maximumDimension {
      Key(
        contentIdentifier: contentIdentifier,
        maximumDimension: maximumDimension,
        accessibilityDescription: accessibilityDescription)
    } else {
      Key(
        contentIdentifier: contentIdentifier,
        accessibilityDescription: accessibilityDescription)
    }
    return imageContent(for: key)
  }

  /// Validates and stores pre-forged `imageContent` bytes under `key`.
  ///
  /// The bytes must satisfy the package's bounded content policy and fit within
  /// the cache's configured ``countLimit`` and ``totalByteLimit``.
  ///
  /// - Returns: `true` if `imageContent` passed validation and was stored;
  ///   `false` otherwise.
  @discardableResult
  public func insert(_ imageContent: Data, for key: Key) -> Bool {
    guard AdaptiveImageGlyphContentValidator.accepts(imageContent) else {
      return false
    }
    return storeValidated(imageContent, for: key)
  }

  /// Removes the cached entry for `key`, if present.
  public func removeValue(for key: Key) {
    removeNode(for: key)
  }

  /// Removes all cached entries from memory.
  ///
  /// In-flight producer tasks started before `removeAll()` still deliver their
  /// results to active waiters, but their output is not inserted into the
  /// cleared cache.
  public func removeAll() {
    nodes.removeAll()
    head = nil
    tail = nil
    totalByteCount = 0
    generation &+= 1
  }

  /// Returns cached validated `imageContent` bytes for `key`, or runs `produce`
  /// off-actor to generate them while coalescing concurrent callers for the same
  /// key.
  ///
  /// If `produce` returns bytes that violate the package's bounded content
  /// policy, this method throws ``GlyphForgeError/outputExceedsConsumerLimits``
  /// without caching the rejected bytes.
  public func imageContent(
    for key: Key,
    produce: @Sendable @escaping () async throws -> Data
  ) async throws -> Data {
    try await cachedOrProduce(for: key, validateResult: true, produce: produce)
  }

  // MARK: Internal

  @discardableResult
  func storeValidated(_ imageContent: Data, for key: Key) -> Bool {
    guard countLimit > 0, imageContent.count <= totalByteLimit else {
      removeNode(for: key)
      return false
    }

    if var existing = nodes[key] {
      totalByteCount -= existing.data.count
      existing.data = imageContent
      nodes[key] = existing
      totalByteCount += imageContent.count
      moveToHead(key)
    } else {
      insertAtHead(key: key, data: imageContent)
    }

    evictIfNeeded()
    return true
  }

  func cachedOrProduce(
    for key: Key,
    validateResult: Bool,
    produce: @Sendable @escaping () async throws -> Data
  ) async throws -> Data {
    try Task.checkCancellation()

    if let cached = imageContent(for: key) {
      return cached
    }

    let waiterID = nextToken()
    pendingWaiters.insert(waiterID)

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        self.attachWaiter(
          waiterID: waiterID,
          for: key,
          validateResult: validateResult,
          produce: produce,
          continuation: continuation)
      }
    } onCancel: {
      Task {
        await self.cancelWaiter(waiterID, for: key)
      }
    }
  }

  // MARK: Private — In-flight coordination

  private func nextToken() -> UInt64 {
    tokenSequence &+= 1
    return tokenSequence
  }

  private func attachWaiter(
    waiterID: UInt64,
    for key: Key,
    validateResult: Bool,
    produce: @Sendable @escaping () async throws -> Data,
    continuation: CheckedContinuation<Data, any Error>
  ) {
    pendingWaiters.remove(waiterID)

    if cancelledWaiters.remove(waiterID) != nil || Task.isCancelled {
      continuation.resume(throwing: CancellationError())
      return
    }

    if let cached = imageContent(for: key) {
      continuation.resume(returning: cached)
      return
    }

    if var entry = inFlight[key] {
      entry.waiters[waiterID] = continuation
      inFlight[key] = entry
      return
    }

    let entryID = nextToken()
    let startGeneration = generation
    let task = Task.detached(priority: Task.currentPriority) { [weak self] in
      let result: Result<Data, any Error>
      do {
        try Task.checkCancellation()
        let produced = try await produce()
        try Task.checkCancellation()
        if validateResult {
          result = .success(try AdaptiveImageGlyphForge.validatedEncodedOutput(produced))
        } else {
          result = .success(produced)
        }
      } catch {
        result = .failure(error)
      }
      await self?.finishInFlight(
        key: key,
        entryID: entryID,
        startGeneration: startGeneration,
        result: result)
    }

    inFlight[key] = InFlightEntry(
      id: entryID,
      task: task,
      waiters: [waiterID: continuation])
  }

  private func cancelWaiter(_ waiterID: UInt64, for key: Key) {
    if var entry = inFlight[key],
      let continuation = entry.waiters.removeValue(forKey: waiterID)
    {
      continuation.resume(throwing: CancellationError())
      if entry.waiters.isEmpty {
        inFlight.removeValue(forKey: key)
        entry.task.cancel()
      } else {
        inFlight[key] = entry
      }
    } else if pendingWaiters.contains(waiterID) {
      cancelledWaiters.insert(waiterID)
    }
  }

  private func finishInFlight(
    key: Key,
    entryID: UInt64,
    startGeneration: UInt64,
    result: Result<Data, any Error>
  ) {
    guard let entry = inFlight[key], entry.id == entryID else {
      return
    }
    inFlight.removeValue(forKey: key)

    if case .success(let data) = result, generation == startGeneration {
      storeValidated(data, for: key)
    }

    for continuation in entry.waiters.values {
      continuation.resume(with: result)
    }
  }

  // MARK: Private — LRU storage

  private func insertAtHead(key: Key, data: Data) {
    let oldHead = head
    nodes[key] = CacheNode(data: data, previous: nil, next: oldHead)
    if let oldHead {
      nodes[oldHead]?.previous = key
    } else {
      tail = key
    }
    head = key
    totalByteCount += data.count
  }

  private func moveToHead(_ key: Key) {
    guard head != key, let node = nodes[key] else { return }

    if let previous = node.previous {
      nodes[previous]?.next = node.next
    }
    if let next = node.next {
      nodes[next]?.previous = node.previous
    } else {
      tail = node.previous
    }

    let oldHead = head
    nodes[key]?.previous = nil
    nodes[key]?.next = oldHead
    if let oldHead {
      nodes[oldHead]?.previous = key
    } else {
      tail = key
    }
    head = key
  }

  private func removeNode(for key: Key) {
    guard let node = nodes.removeValue(forKey: key) else { return }
    totalByteCount -= node.data.count

    if let previous = node.previous {
      nodes[previous]?.next = node.next
    } else {
      head = node.next
    }
    if let next = node.next {
      nodes[next]?.previous = node.previous
    } else {
      tail = node.previous
    }
  }

  private func evictIfNeeded() {
    while nodes.count > countLimit || totalByteCount > totalByteLimit {
      guard let lruKey = tail else { break }
      removeNode(for: lruKey)
    }
  }
}
