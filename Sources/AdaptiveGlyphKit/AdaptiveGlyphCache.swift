import CoreGraphics
import CryptoKit
import Foundation

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

/// An actor-backed, bounded in-memory cache of validated adaptive-image-glyph
/// `imageContent` bytes, lazily retained parsed `NSAdaptiveImageGlyph`
/// instances, and bridged `AttributedString` runs with in-flight request
/// deduplication.
///
/// Entries are keyed by ``Key`` (the glyph's normalized `contentIdentifier`,
/// optional normalized maximum pixel dimension, optional normalized
/// accessibility description, optional normalized compression quality, and
/// optional identifier policy) and evicted in least-recently-used order
/// whenever either ``countLimit`` or ``totalByteLimit`` would be exceeded.
///
/// Concurrent requests for the same key share a single in-flight producer task.
/// Distinct cache misses beyond ``maxConcurrentProductions`` wait in a
/// lightweight queue until a slot opens rather than spawning unbounded tasks.
/// Cancelling one waiter throws `CancellationError` for that waiter without
/// cancelling the shared producer while another active waiter still needs the
/// result; cancelling the last active waiter cancels or drops the shared
/// producer immediately.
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
    ///
    /// Including this property in ``Key`` guarantees that `AdaptiveGlyphCache`
    /// never shares forged HEIC bytes across distinct accessibility
    /// descriptions. Combined with
    /// ``AdaptiveImageGlyphForge/IdentifierPolicy/descriptionScoped`` (the
    /// default), distinct descriptions for the same base `contentIdentifier`
    /// also receive distinct TIFF `DocumentName` values so
    /// `NSAdaptiveImageGlyph` does not reuse stale metadata process-wide.
    public let accessibilityDescription: String?

    /// Normalized lossy HEIC compression quality (`0.0...1.0`) for forged
    /// source images, or `nil` for pre-forged `imageContent` entries.
    public let compressionQuality: CGFloat?

    /// Identifier policy used when forging TIFF `DocumentName` values, or `nil`
    /// for pre-forged `imageContent` entries.
    public let identifierPolicy: AdaptiveImageGlyphForge.IdentifierPolicy?

    /// Creates a cache key from a content identifier, an optional normalized
    /// pixel dimension, an optional accessibility description, an optional
    /// HEIC compression quality, and an optional identifier policy.
    public init(
      contentIdentifier: String,
      maximumPixelDimension: Int? = nil,
      accessibilityDescription: String? = nil,
      compressionQuality: CGFloat? = nil,
      identifierPolicy: AdaptiveImageGlyphForge.IdentifierPolicy? = nil
    ) {
      self.contentIdentifier = contentIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
      self.maximumPixelDimension = maximumPixelDimension
      self.accessibilityDescription = AdaptiveImageGlyphForge.normalizedAccessibilityDescription(
        accessibilityDescription)
      self.compressionQuality = compressionQuality.map(
        AdaptiveImageGlyphForge.normalizedCompressionQuality)
      self.identifierPolicy = identifierPolicy
    }

    /// Creates a cache key from a content identifier, a caller-supplied
    /// `maximumDimension` normalized using the package's forge clamping policy,
    /// an optional accessibility description, a `compressionQuality`
    /// normalized to `0.0...1.0`, and an `identifierPolicy`.
    public init(
      contentIdentifier: String,
      maximumDimension: CGFloat,
      accessibilityDescription: String? = nil,
      compressionQuality: CGFloat = AdaptiveImageGlyphForge.defaultCompressionQuality,
      identifierPolicy: AdaptiveImageGlyphForge.IdentifierPolicy = .descriptionScoped
    ) {
      self.contentIdentifier = contentIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
      self.maximumPixelDimension = AdaptiveImageGlyphForge.normalizedPixelDimension(
        maximumDimension)
      self.accessibilityDescription = AdaptiveImageGlyphForge.normalizedAccessibilityDescription(
        accessibilityDescription)
      self.compressionQuality = AdaptiveImageGlyphForge.normalizedCompressionQuality(
        compressionQuality)
      self.identifierPolicy = identifierPolicy
    }
  }

  /// Default maximum number of cached glyph entries.
  public static let defaultCountLimit: Int = 128

  /// Default maximum total byte budget across all cached glyph entries (16 MiB).
  public static let defaultTotalByteLimit: Int = 16 * 1_048_576

  /// Default maximum number of distinct cache-miss producers executed
  /// concurrently.
  ///
  /// Derived from `ProcessInfo.processInfo.activeProcessorCount` and clamped to
  /// `3...4` so burst loads stay bounded across mobile and desktop devices.
  public static let defaultMaxConcurrentProductions: Int = min(
    max(ProcessInfo.processInfo.activeProcessorCount, 3),
    4)

  /// Maximum number of entries retained in the cache.
  public let countLimit: Int

  /// Maximum cumulative size in bytes of all entries retained in the cache.
  public let totalByteLimit: Int

  /// Maximum number of distinct cache-miss producers allowed to execute
  /// concurrently.
  public let maxConcurrentProductions: Int

  private struct CacheNode {
    var data: Data
    var digest: ContentDigest
    var glyph: NSAdaptiveImageGlyph?
    var attributedString: AttributedString?
    var previous: Key?
    var next: Key?
  }

  private enum InFlightState {
    case queued(
      priority: TaskPriority,
      validateResult: Bool,
      produce: @Sendable () async throws -> Data
    )
    case running(Task<Void, Never>)
  }

  private struct InFlightEntry {
    let id: UInt64
    let key: Key
    var state: InFlightState
    var waiters: [UInt64: CheckedContinuation<Data, any Error>]
    var isInvalidated: Bool
  }

  struct ContentDigest: Hashable, Sendable {
    let bytes: Data
  }

  struct GlyphEntryHit: Sendable {
    let data: Data
    let glyph: NSAdaptiveImageGlyph
  }

  struct ValidatedEntryHit: Sendable {
    let key: Key
    let glyph: NSAdaptiveImageGlyph?
    let attributedString: AttributedString?
  }

  private var nodes: [Key: CacheNode] = [:]
  private var keysByDigest: [ContentDigest: [Key]] = [:]
  private var head: Key?
  private var tail: Key?

  /// Current cumulative byte count of all cached entries.
  public private(set) var totalByteCount: Int = 0

  /// Current number of cached entries.
  public var count: Int {
    nodes.count
  }

  private var inFlightEntries: [UInt64: InFlightEntry] = [:]
  private var activeInFlightByKey: [Key: UInt64] = [:]
  private var runningEntryIDs: Set<UInt64> = []
  private var queuedEntryIDs: [UInt64] = []
  private var queuedHeadIndex = 0
  private var waiterToEntryID: [UInt64: UInt64] = [:]
  private var pendingWaiters: Set<UInt64> = []
  private var cancelledWaiters: Set<UInt64> = []
  private var tokenSequence: UInt64 = 0

  /// Creates a bounded glyph cache.
  ///
  /// - Parameters:
  ///   - countLimit: Maximum number of cached entries. Negative values clamp to `0`.
  ///   - totalByteLimit: Maximum total bytes across all cached entries. Negative values clamp to `0`.
  ///   - maxConcurrentProductions: Maximum number of distinct cache-miss
  ///     producers allowed to execute concurrently. Non-positive values clamp
  ///     to `1`.
  public init(
    countLimit: Int = defaultCountLimit,
    totalByteLimit: Int = defaultTotalByteLimit,
    maxConcurrentProductions: Int = defaultMaxConcurrentProductions
  ) {
    self.countLimit = max(0, countLimit)
    self.totalByteLimit = max(0, totalByteLimit)
    self.maxConcurrentProductions = max(1, maxConcurrentProductions)
  }

  /// Returns cached `imageContent` bytes for `key`, updating its recency, or
  /// `nil` on a cache miss.
  public func imageContent(for key: Key) -> Data? {
    guard let node = nodes[key] else { return nil }
    moveToHead(key)
    return node.data
  }

  /// Convenience lookup by `contentIdentifier`, optional `maximumDimension`,
  /// optional `accessibilityDescription`, optional `compressionQuality`, and
  /// optional `identifierPolicy`.
  ///
  /// When `maximumDimension` is provided and `compressionQuality` or
  /// `identifierPolicy` is omitted, they default to
  /// ``AdaptiveImageGlyphForge/defaultCompressionQuality`` and
  /// ``AdaptiveImageGlyphForge/IdentifierPolicy/descriptionScoped`` to match
  /// forged entries. When `maximumDimension` is `nil`, both remain `nil`
  /// unless explicitly supplied to match pre-forged entries.
  public func imageContent(
    for contentIdentifier: String,
    maximumDimension: CGFloat? = nil,
    accessibilityDescription: String? = nil,
    compressionQuality: CGFloat? = nil,
    identifierPolicy: AdaptiveImageGlyphForge.IdentifierPolicy? = nil
  ) -> Data? {
    let key: Key =
      if let maximumDimension {
        Key(
          contentIdentifier: contentIdentifier,
          maximumDimension: maximumDimension,
          accessibilityDescription: accessibilityDescription,
          compressionQuality: compressionQuality
            ?? AdaptiveImageGlyphForge.defaultCompressionQuality,
          identifierPolicy: identifierPolicy ?? .descriptionScoped)
      } else {
        Key(
          contentIdentifier: contentIdentifier,
          accessibilityDescription: accessibilityDescription,
          compressionQuality: compressionQuality,
          identifierPolicy: identifierPolicy)
      }
    return imageContent(for: key)
  }

  /// Validates and stores pre-forged `imageContent` bytes under `key`.
  ///
  /// The bytes must satisfy the package's bounded content policy and fit within
  /// the cache's configured ``countLimit`` and ``totalByteLimit``.
  ///
  /// In-flight producer tasks for `key` started before `insert(_:for:)` still
  /// deliver their results to existing waiters, but do not overwrite the
  /// explicitly inserted entry.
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
  ///
  /// In-flight producer tasks for `key` started before `removeValue(for:)`
  /// still deliver their results to existing waiters, but do not repopulate
  /// the removed key.
  public func removeValue(for key: Key) {
    invalidateInFlight(for: key)
    removeNode(for: key)
  }

  /// Removes all cached entries from memory.
  ///
  /// In-flight producer tasks started before `removeAll()` still deliver their
  /// results to active waiters, but their output is not inserted into the
  /// cleared cache.
  public func removeAll() {
    nodes.removeAll()
    keysByDigest.removeAll()
    head = nil
    tail = nil
    totalByteCount = 0
    for entryID in activeInFlightByKey.values {
      inFlightEntries[entryID]?.isInvalidated = true
    }
    activeInFlightByKey.removeAll()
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

  static func digest(for data: Data) -> ContentDigest {
    ContentDigest(bytes: Data(SHA256.hash(data: data)))
  }

  func glyph(for key: Key) -> NSAdaptiveImageGlyph? {
    guard let node = nodes[key], let glyph = node.glyph else { return nil }
    moveToHead(key)
    return glyph
  }

  func glyphEntry(for key: Key) -> GlyphEntryHit? {
    guard let node = nodes[key], let glyph = node.glyph else { return nil }
    moveToHead(key)
    return GlyphEntryHit(data: node.data, glyph: glyph)
  }

  func attributedString(for key: Key) -> AttributedString? {
    guard let node = nodes[key], let attributedString = node.attributedString else {
      return nil
    }
    moveToHead(key)
    return attributedString
  }

  func validatedEntry(
    matching imageContent: Data,
    digest: ContentDigest
  ) -> ValidatedEntryHit? {
    guard let candidateKeys = keysByDigest[digest] else { return nil }
    var bestKey: Key?
    var bestNode: CacheNode?
    var bestScore = -1

    for key in candidateKeys {
      guard let node = nodes[key], node.data == imageContent else { continue }
      let score: Int =
        if node.attributedString != nil {
          2
        } else if node.glyph != nil {
          1
        } else {
          0
        }
      if score > bestScore {
        bestScore = score
        bestKey = key
        bestNode = node
        if score == 2 { break }
      }
    }

    guard let matchedKey = bestKey, let matchedNode = bestNode else { return nil }
    moveToHead(matchedKey)
    return ValidatedEntryHit(
      key: matchedKey,
      glyph: matchedNode.glyph,
      attributedString: matchedNode.attributedString)
  }

  func attachGlyph(
    _ glyph: NSAdaptiveImageGlyph,
    for key: Key,
    matching data: Data
  ) {
    guard var node = nodes[key], node.data == data else { return }
    if node.glyph == nil {
      node.glyph = glyph
      nodes[key] = node
    }
  }

  func attachAttributedString(
    _ attributedString: AttributedString,
    for key: Key,
    matching data: Data
  ) {
    guard var node = nodes[key], node.data == data else { return }
    if node.attributedString == nil {
      node.attributedString = attributedString
      nodes[key] = node
    }
  }

  func attachParsedArtifacts(
    glyph: NSAdaptiveImageGlyph,
    attributedString: AttributedString,
    for key: Key,
    matching data: Data
  ) {
    guard var node = nodes[key], node.data == data else { return }
    var modified = false
    if node.glyph == nil {
      node.glyph = glyph
      modified = true
    }
    if node.attributedString == nil {
      node.attributedString = attributedString
      modified = true
    }
    if modified {
      nodes[key] = node
    }
  }

  @discardableResult
  func storeValidated(
    _ imageContent: Data,
    digest: ContentDigest? = nil,
    glyph: NSAdaptiveImageGlyph? = nil,
    attributedString: AttributedString? = nil,
    for key: Key
  ) -> Bool {
    invalidateInFlight(for: key)
    return storeValidatedEntry(
      imageContent,
      digest: digest,
      glyph: glyph,
      attributedString: attributedString,
      for: key)
  }

  @discardableResult
  private func storeValidatedEntry(
    _ imageContent: Data,
    digest: ContentDigest? = nil,
    glyph: NSAdaptiveImageGlyph? = nil,
    attributedString: AttributedString? = nil,
    for key: Key
  ) -> Bool {
    guard countLimit > 0, imageContent.count <= totalByteLimit else {
      removeNode(for: key)
      return false
    }

    let resolvedDigest = digest ?? Self.digest(for: imageContent)
    if var existing = nodes[key] {
      removeDigestIndex(key: key, digest: existing.digest)
      totalByteCount -= existing.data.count
      existing.data = imageContent
      existing.digest = resolvedDigest
      existing.glyph = glyph
      existing.attributedString = attributedString
      nodes[key] = existing
      totalByteCount += imageContent.count
      addDigestIndex(key: key, digest: resolvedDigest)
      moveToHead(key)
    } else {
      insertAtHead(
        key: key,
        data: imageContent,
        digest: resolvedDigest,
        glyph: glyph,
        attributedString: attributedString)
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
        await self.cancelWaiter(waiterID)
      }
    }
  }

  // MARK: Private — In-flight coordination

  private func nextToken() -> UInt64 {
    tokenSequence &+= 1
    return tokenSequence
  }

  private func invalidateInFlight(for key: Key) {
    guard let entryID = activeInFlightByKey.removeValue(forKey: key) else { return }
    inFlightEntries[entryID]?.isInvalidated = true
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

    if let entryID = activeInFlightByKey[key], var entry = inFlightEntries[entryID] {
      entry.waiters[waiterID] = continuation
      inFlightEntries[entryID] = entry
      waiterToEntryID[waiterID] = entryID
      return
    }

    let entryID = nextToken()
    inFlightEntries[entryID] = InFlightEntry(
      id: entryID,
      key: key,
      state: .queued(
        priority: Task.currentPriority,
        validateResult: validateResult,
        produce: produce),
      waiters: [waiterID: continuation],
      isInvalidated: false)
    activeInFlightByKey[key] = entryID
    waiterToEntryID[waiterID] = entryID

    if runningEntryIDs.count < maxConcurrentProductions {
      startEntry(entryID)
    } else {
      queuedEntryIDs.append(entryID)
    }
  }

  private func startEntry(_ entryID: UInt64) {
    guard
      var entry = inFlightEntries[entryID],
      case .queued(let priority, let validateResult, let produce) = entry.state
    else {
      return
    }

    let task = Task.detached(priority: priority) { [weak self] in
      let result: Result<Data, any Error>
      do {
        try Task.checkCancellation()
        let produced = try await produce()
        try Task.checkCancellation()
        if validateResult {
          result = .success(
            try await GlyphWorkerPool.shared.run {
              try AdaptiveImageGlyphForge.validatedEncodedOutput(produced)
            })
        } else {
          result = .success(produced)
        }
      } catch {
        result = .failure(error)
      }
      await self?.finishInFlight(entryID: entryID, result: result)
    }

    entry.state = .running(task)
    inFlightEntries[entryID] = entry
    runningEntryIDs.insert(entryID)
  }

  private func startNextQueuedIfPossible() {
    while runningEntryIDs.count < maxConcurrentProductions,
      let entryID = dequeueNextEntryID()
    {
      guard inFlightEntries[entryID] != nil else { continue }
      startEntry(entryID)
    }
  }

  private func dequeueNextEntryID() -> UInt64? {
    guard queuedHeadIndex < queuedEntryIDs.count else {
      queuedEntryIDs.removeAll(keepingCapacity: false)
      queuedHeadIndex = 0
      return nil
    }
    let entryID = queuedEntryIDs[queuedHeadIndex]
    queuedHeadIndex += 1
    if queuedHeadIndex == queuedEntryIDs.count {
      queuedEntryIDs.removeAll(keepingCapacity: false)
      queuedHeadIndex = 0
    } else if queuedHeadIndex >= 64 && queuedHeadIndex * 2 >= queuedEntryIDs.count {
      queuedEntryIDs.removeFirst(queuedHeadIndex)
      queuedHeadIndex = 0
    }
    return entryID
  }

  private func cancelWaiter(_ waiterID: UInt64) {
    if let entryID = waiterToEntryID.removeValue(forKey: waiterID),
      var entry = inFlightEntries[entryID],
      let continuation = entry.waiters.removeValue(forKey: waiterID)
    {
      continuation.resume(throwing: CancellationError())
      if entry.waiters.isEmpty {
        inFlightEntries.removeValue(forKey: entryID)
        if activeInFlightByKey[entry.key] == entryID {
          activeInFlightByKey.removeValue(forKey: entry.key)
        }
        switch entry.state {
        case .queued:
          break
        case .running(let task):
          task.cancel()
        }
      } else {
        inFlightEntries[entryID] = entry
      }
    } else if pendingWaiters.contains(waiterID) {
      cancelledWaiters.insert(waiterID)
    }
  }

  private func finishInFlight(
    entryID: UInt64,
    result: Result<Data, any Error>
  ) {
    let wasRunning = runningEntryIDs.remove(entryID) != nil
    if let entry = inFlightEntries.removeValue(forKey: entryID) {
      for waiterID in entry.waiters.keys {
        waiterToEntryID.removeValue(forKey: waiterID)
      }
      if activeInFlightByKey[entry.key] == entryID {
        activeInFlightByKey.removeValue(forKey: entry.key)
      }

      if case .success(let data) = result, !entry.isInvalidated {
        storeValidatedEntry(data, for: entry.key)
      }

      for continuation in entry.waiters.values {
        continuation.resume(with: result)
      }
    }

    if wasRunning {
      startNextQueuedIfPossible()
    }
  }

  // MARK: Private — LRU storage

  private func addDigestIndex(key: Key, digest: ContentDigest) {
    keysByDigest[digest, default: []].append(key)
  }

  private func removeDigestIndex(key: Key, digest: ContentDigest) {
    guard var keys = keysByDigest[digest] else { return }
    if let index = keys.firstIndex(of: key) {
      keys.remove(at: index)
    }
    if keys.isEmpty {
      keysByDigest.removeValue(forKey: digest)
    } else {
      keysByDigest[digest] = keys
    }
  }

  private func insertAtHead(
    key: Key,
    data: Data,
    digest: ContentDigest,
    glyph: NSAdaptiveImageGlyph?,
    attributedString: AttributedString?
  ) {
    let oldHead = head
    nodes[key] = CacheNode(
      data: data,
      digest: digest,
      glyph: glyph,
      attributedString: attributedString,
      previous: nil,
      next: oldHead)
    if let oldHead {
      nodes[oldHead]?.previous = key
    } else {
      tail = key
    }
    head = key
    totalByteCount += data.count
    addDigestIndex(key: key, digest: digest)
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
    removeDigestIndex(key: key, digest: node.digest)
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
