import CoreGraphics
import Foundation
import Testing

@testable import AdaptiveGlyphKit

@Suite("AdaptiveGlyphCache")
struct AdaptiveGlyphCacheTests {

  private actor TestGate {
    private(set) var enteredCount = 0
    private(set) var cancelledCount = 0
    private var isReleased = false
    private var enteredWaiters: [CheckedContinuation<Void, Never>] = []
    private var releaseWaiters: [UInt64: CheckedContinuation<Void, any Error>] = [:]
    private var pendingReleaseWaiters: Set<UInt64> = []
    private var cancelledReleaseWaiters: Set<UInt64> = []
    private var nextID: UInt64 = 0

    func enterAndWaitForRelease() async throws {
      enteredCount += 1
      let waiters = enteredWaiters
      enteredWaiters.removeAll()
      for waiter in waiters {
        waiter.resume()
      }

      if Task.isCancelled {
        cancelledCount += 1
        throw CancellationError()
      }
      if isReleased { return }

      nextID &+= 1
      let id = nextID
      pendingReleaseWaiters.insert(id)

      try await withTaskCancellationHandler {
        try await withCheckedThrowingContinuation { continuation in
          self.registerReleaseWaiter(id: id, continuation: continuation)
        }
      } onCancel: {
        Task {
          await self.cancelReleaseWaiter(id: id)
        }
      }
    }

    func waitUntilEntered() async {
      if enteredCount > 0 { return }
      await withCheckedContinuation { continuation in
        if enteredCount > 0 {
          continuation.resume()
        } else {
          enteredWaiters.append(continuation)
        }
      }
    }

    func release() {
      isReleased = true
      let waiters = releaseWaiters
      releaseWaiters.removeAll()
      for waiter in waiters.values {
        waiter.resume()
      }
    }

    private func registerReleaseWaiter(
      id: UInt64,
      continuation: CheckedContinuation<Void, any Error>
    ) {
      pendingReleaseWaiters.remove(id)
      if cancelledReleaseWaiters.remove(id) != nil || Task.isCancelled {
        cancelledCount += 1
        continuation.resume(throwing: CancellationError())
        return
      }
      if isReleased {
        continuation.resume()
        return
      }
      releaseWaiters[id] = continuation
    }

    private func cancelReleaseWaiter(id: UInt64) {
      if let continuation = releaseWaiters.removeValue(forKey: id) {
        cancelledCount += 1
        continuation.resume(throwing: CancellationError())
      } else if pendingReleaseWaiters.contains(id) {
        cancelledReleaseWaiters.insert(id)
      }
    }
  }

  private func validFixtureData() throws -> Data {
    try GlyphFixture.data(named: "project-owned-blue-glyph", extension: "heic")
  }

  private func distinctValidFixtureData(paddingBytes: Int) throws -> Data {
    var data = try validFixtureData()
    data.append(Data(repeating: 0, count: paddingBytes))
    return data
  }

  @Test("enforces countLimit with deterministic LRU eviction and recency promotion")
  func enforcesCountLimitLRU() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache(countLimit: 2, totalByteLimit: payload.count * 10)
    let keyA = AdaptiveGlyphCache.Key(contentIdentifier: "a", maximumPixelDimension: 128)
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "b", maximumPixelDimension: 128)
    let keyC = AdaptiveGlyphCache.Key(contentIdentifier: "c", maximumPixelDimension: 128)

    #expect(await cache.insert(payload, for: keyA))
    #expect(await cache.insert(payload, for: keyB))
    #expect(await cache.count == 2)
    #expect(await cache.totalByteCount == payload.count * 2)

    // Touch A so B becomes least-recently-used.
    #expect(await cache.imageContent(for: keyA) == payload)

    // Inserting C must evict B, keeping A and C.
    #expect(await cache.insert(payload, for: keyC))
    #expect(await cache.count == 2)
    #expect(await cache.totalByteCount == payload.count * 2)
    #expect(await cache.imageContent(for: keyB) == nil)
    #expect(await cache.imageContent(for: keyA) == payload)
    #expect(await cache.imageContent(for: keyC) == payload)
  }

  @Test("enforces totalByteLimit and rejects entries exceeding the byte budget")
  func enforcesByteBudget() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache(countLimit: 10, totalByteLimit: payload.count * 2)
    let keyA = AdaptiveGlyphCache.Key(contentIdentifier: "a")
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "b")
    let keyC = AdaptiveGlyphCache.Key(contentIdentifier: "c")

    #expect(await cache.insert(payload, for: keyA))
    #expect(await cache.insert(payload, for: keyB))
    #expect(await cache.totalByteCount == payload.count * 2)

    // Inserting a third entry must evict the LRU entry to stay within totalByteLimit.
    #expect(await cache.insert(payload, for: keyC))
    #expect(await cache.count == 2)
    #expect(await cache.totalByteCount <= payload.count * 2)
    #expect(await cache.imageContent(for: keyA) == nil)
    #expect(await cache.imageContent(for: keyB) == payload)
    #expect(await cache.imageContent(for: keyC) == payload)

    // A cache whose byte limit is smaller than the payload rejects it cleanly.
    let tinyCache = AdaptiveGlyphCache(countLimit: 10, totalByteLimit: payload.count - 1)
    #expect(await tinyCache.insert(payload, for: keyA) == false)
    #expect(await tinyCache.count == 0)
    #expect(await tinyCache.totalByteCount == 0)
  }

  @Test("rejects invalid imageContent bytes on insert and produce")
  func rejectsInvalidBytes() async {
    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "bad")
    let garbage = Data([0x00, 0x01, 0x02, 0x03])

    #expect(await cache.insert(garbage, for: key) == false)
    #expect(await cache.count == 0)

    await #expect(throws: GlyphForgeError.outputExceedsConsumerLimits) {
      _ = try await cache.imageContent(for: key) {
        garbage
      }
    }
    #expect(await cache.count == 0)
  }

  @Test("removeValue and removeAll clear entries and reset byte count")
  func removeValueAndRemoveAll() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache()
    let keyA = AdaptiveGlyphCache.Key(contentIdentifier: "a")
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "b")

    #expect(await cache.insert(payload, for: keyA))
    #expect(await cache.insert(payload, for: keyB))
    #expect(await cache.count == 2)

    await cache.removeValue(for: keyA)
    #expect(await cache.count == 1)
    #expect(await cache.totalByteCount == payload.count)
    #expect(await cache.imageContent(for: keyA) == nil)
    #expect(await cache.imageContent(for: keyB) == payload)

    await cache.removeAll()
    #expect(await cache.count == 0)
    #expect(await cache.totalByteCount == 0)
    #expect(await cache.imageContent(for: keyB) == nil)
  }

  @Test(
    "key differentiates by normalized maximumDimension, accessibilityDescription, and compressionQuality"
  )
  func keyNormalization() {
    let key512 = AdaptiveGlyphCache.Key(contentIdentifier: "cat", maximumDimension: 512)
    let key256 = AdaptiveGlyphCache.Key(contentIdentifier: "cat", maximumDimension: 256)
    let keyClampedA = AdaptiveGlyphCache.Key(contentIdentifier: "cat", maximumDimension: 1024)
    let keyClampedB = AdaptiveGlyphCache.Key(contentIdentifier: "cat", maximumDimension: 4096)
    let keyInfinity = AdaptiveGlyphCache.Key(contentIdentifier: "cat", maximumDimension: .infinity)
    let keyPreForged = AdaptiveGlyphCache.Key(contentIdentifier: "cat")

    #expect(key512 != key256)
    #expect(key512 != keyPreForged)
    #expect(key512.compressionQuality == AdaptiveImageGlyphForge.defaultCompressionQuality)
    #expect(keyPreForged.compressionQuality == nil)
    #expect(keyClampedA == keyClampedB)
    #expect(keyClampedA == keyInfinity)

    let keyDescA = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      accessibilityDescription: "blue cat")
    let keyDescAPadded = AdaptiveGlyphCache.Key(
      contentIdentifier: "  cat  ",
      maximumDimension: 128,
      accessibilityDescription: "  blue cat \n")
    let keyDescB = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      accessibilityDescription: "orange cat")
    let keyNoDesc = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      accessibilityDescription: nil)
    let keyBlankDesc = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      accessibilityDescription: "   \t\n ")

    #expect(keyDescA == keyDescAPadded)
    #expect(keyDescA != keyDescB)
    #expect(keyDescA != keyNoDesc)
    #expect(keyNoDesc == keyBlankDesc)
    #expect(keyDescAPadded.contentIdentifier == "cat")
    #expect(keyDescAPadded.accessibilityDescription == "blue cat")
    #expect(keyBlankDesc.accessibilityDescription == nil)

    let keyDefaultQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128)
    let keyNaNQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      compressionQuality: .nan)
    let keyLowQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      compressionQuality: 0.3)
    let keyMaxQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      compressionQuality: 1.0)
    let keyOverMaxQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      compressionQuality: 1.5)
    let keyZeroQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      compressionQuality: 0.0)
    let keyNegZeroQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      compressionQuality: -0.0)
    let keyUnderZeroQuality = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      compressionQuality: -0.5)

    #expect(keyDefaultQuality == keyNaNQuality)
    #expect(keyDefaultQuality != keyLowQuality)
    #expect(keyDefaultQuality != keyMaxQuality)
    #expect(keyLowQuality != keyMaxQuality)
    #expect(keyMaxQuality == keyOverMaxQuality)
    #expect(keyZeroQuality == keyNegZeroQuality)
    #expect(keyZeroQuality == keyUnderZeroQuality)
    #expect(keyZeroQuality.compressionQuality == 0.0)
    #expect(keyMaxQuality.compressionQuality == 1.0)

    let keyScopedPolicy = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      accessibilityDescription: "blue cat",
      identifierPolicy: .descriptionScoped)
    let keyExactPolicy = AdaptiveGlyphCache.Key(
      contentIdentifier: "cat",
      maximumDimension: 128,
      accessibilityDescription: "blue cat",
      identifierPolicy: .exact)
    #expect(keyScopedPolicy == keyDescA)
    #expect(keyScopedPolicy != keyExactPolicy)
    #expect(keyScopedPolicy.identifierPolicy == .descriptionScoped)
    #expect(keyExactPolicy.identifierPolicy == .exact)
    #expect(keyPreForged.identifierPolicy == nil)
  }

  @Test("cache separates entries with different normalized compressionQuality values")
  func separatesEntriesByCompressionQuality() async throws {
    let defaultPayload = try validFixtureData()
    let lowQualityPayload = try distinctValidFixtureData(paddingBytes: 1)
    let maxQualityPayload = try distinctValidFixtureData(paddingBytes: 2)
    let cache = AdaptiveGlyphCache()

    let defaultKey = AdaptiveGlyphCache.Key(
      contentIdentifier: "quality-sep",
      maximumDimension: 128)
    let lowKey = AdaptiveGlyphCache.Key(
      contentIdentifier: "quality-sep",
      maximumDimension: 128,
      compressionQuality: 0.3)
    let maxKey = AdaptiveGlyphCache.Key(
      contentIdentifier: "quality-sep",
      maximumDimension: 128,
      compressionQuality: 1.0)

    #expect(await cache.insert(defaultPayload, for: defaultKey))
    #expect(await cache.insert(lowQualityPayload, for: lowKey))
    #expect(await cache.insert(maxQualityPayload, for: maxKey))
    #expect(await cache.count == 3)

    #expect(
      await cache.imageContent(
        for: "quality-sep",
        maximumDimension: 128) == defaultPayload)
    #expect(
      await cache.imageContent(
        for: "quality-sep",
        maximumDimension: 128,
        compressionQuality: .nan) == defaultPayload)
    #expect(
      await cache.imageContent(
        for: "quality-sep",
        maximumDimension: 128,
        compressionQuality: 0.3) == lowQualityPayload)
    #expect(
      await cache.imageContent(
        for: "quality-sep",
        maximumDimension: 128,
        compressionQuality: 1.5) == maxQualityPayload)
  }

  @Test("coalesces concurrent requests for the same key into a single produce call")
  func coalescesConcurrentRequests() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "shared", maximumDimension: 256)
    let gate = TestGate()

    let results = try await withThrowingTaskGroup(of: Data.self) { group in
      for _ in 0..<6 {
        group.addTask {
          try await cache.imageContent(for: key) {
            try await gate.enterAndWaitForRelease()
            return payload
          }
        }
      }

      await gate.waitUntilEntered()
      // Give sibling tasks a brief yield to attach to the in-flight entry.
      await Task.yield()
      await gate.release()

      var collected: [Data] = []
      for try await data in group {
        collected.append(data)
      }
      return collected
    }

    #expect(results.count == 6)
    #expect(await gate.enteredCount == 1)
    for data in results {
      #expect(data == payload)
    }
    #expect(await cache.imageContent(for: key) == payload)
  }

  @Test("cancelling one waiter does not cancel a shared in-flight task needed by another waiter")
  func partialWaiterCancellationPreservesSharedTask() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "shared-cancel", maximumDimension: 256)
    let gate = TestGate()

    let waiter1 = Task {
      try await cache.imageContent(for: key) {
        try await gate.enterAndWaitForRelease()
        return payload
      }
    }
    await gate.waitUntilEntered()

    let waiter2 = Task {
      try await cache.imageContent(for: key) {
        try await gate.enterAndWaitForRelease()
        return payload
      }
    }
    // Let waiter2 attach to the existing in-flight entry before cancelling waiter1.
    await Task.yield()
    await Task.yield()

    waiter1.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await waiter1.value
    }

    // Shared producer must still be alive for waiter2.
    #expect(await gate.cancelledCount == 0)
    await gate.release()

    let result2 = try await waiter2.value
    #expect(result2 == payload)
    #expect(await gate.enteredCount == 1)
    #expect(await cache.imageContent(for: key) == payload)
  }

  @Test("cancelling the last active waiter cancels the shared in-flight producer task")
  func cancellingLastWaiterCancelsProducer() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "all-cancel", maximumDimension: 256)
    let gate = TestGate()

    let waiter = Task {
      try await cache.imageContent(for: key) {
        try await gate.enterAndWaitForRelease()
        return payload
      }
    }
    await gate.waitUntilEntered()

    waiter.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await waiter.value
    }

    // Wait briefly for the detached producer task to observe cancellation.
    for _ in 0..<50 {
      if await gate.cancelledCount > 0 { break }
      await Task.yield()
    }
    #expect(await gate.cancelledCount == 1)
    #expect(await cache.imageContent(for: key) == nil)
  }

  @Test("removeAll during in-flight produce prevents repopulating the cleared cache")
  func removeAllDuringInFlightDoesNotRepopulate() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "stale-inflight")
    let gate = TestGate()

    let waiter = Task {
      try await cache.imageContent(for: key) {
        try await gate.enterAndWaitForRelease()
        return payload
      }
    }
    await gate.waitUntilEntered()

    await cache.removeAll()
    await gate.release()

    let result = try await waiter.value
    #expect(result == payload)
    #expect(await cache.count == 0)
    #expect(await cache.imageContent(for: key) == nil)
  }

  @Test("concurrent in-flight requests with different accessibility descriptions do not coalesce")
  func concurrentInFlightDifferentAccessibilityDescriptionsDoNotCoalesce() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache()
    let keyAlpha = AdaptiveGlyphCache.Key(
      contentIdentifier: "shared-id",
      maximumDimension: 128,
      accessibilityDescription: "alpha")
    let keyBeta = AdaptiveGlyphCache.Key(
      contentIdentifier: "shared-id",
      maximumDimension: 128,
      accessibilityDescription: "beta")
    let gateAlpha = TestGate()
    let gateBeta = TestGate()

    let alphaTask = Task {
      try await cache.imageContent(for: keyAlpha) {
        try await gateAlpha.enterAndWaitForRelease()
        return payload
      }
    }
    await gateAlpha.waitUntilEntered()

    // While keyAlpha is blocked in-flight, keyBeta must run independently
    // and finish without waiting for gateAlpha.
    let betaResult = try await cache.imageContent(for: keyBeta) {
      await gateBeta.release()
      try await gateBeta.enterAndWaitForRelease()
      return payload
    }
    #expect(betaResult == payload)
    #expect(await gateBeta.enteredCount == 1)
    #expect(await cache.imageContent(for: keyBeta) == payload)
    #expect(await cache.imageContent(for: keyAlpha) == nil)

    await gateAlpha.release()
    let alphaResult = try await alphaTask.value
    #expect(alphaResult == payload)
    #expect(await gateAlpha.enteredCount == 1)
    #expect(await cache.count == 2)
  }

  @Test("insert during in-flight produce prevents stale producer from overwriting inserted value")
  func insertDuringInFlightDoesNotOverwriteInsertedValue() async throws {
    let stalePayload = try validFixtureData()
    let insertedPayload = try distinctValidFixtureData(paddingBytes: 1)
    #expect(stalePayload != insertedPayload)

    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "stale-insert", maximumDimension: 128)
    let gate = TestGate()

    let waiter = Task {
      try await cache.imageContent(for: key) {
        try await gate.enterAndWaitForRelease()
        return stalePayload
      }
    }
    await gate.waitUntilEntered()

    #expect(await cache.insert(insertedPayload, for: key))
    #expect(await cache.imageContent(for: key) == insertedPayload)

    await gate.release()
    let waiterResult = try await waiter.value
    #expect(waiterResult == stalePayload)
    #expect(await cache.imageContent(for: key) == insertedPayload)
    #expect(await cache.count == 1)
    #expect(await cache.totalByteCount == insertedPayload.count)
  }

  @Test("removeValue during in-flight produce prevents delayed completion from repopulating key")
  func removeValueDuringInFlightDoesNotRepopulate() async throws {
    let stalePayload = try validFixtureData()
    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "stale-remove", maximumDimension: 128)
    let gate = TestGate()

    let waiter = Task {
      try await cache.imageContent(for: key) {
        try await gate.enterAndWaitForRelease()
        return stalePayload
      }
    }
    await gate.waitUntilEntered()

    await cache.removeValue(for: key)
    await gate.release()

    let waiterResult = try await waiter.value
    #expect(waiterResult == stalePayload)
    #expect(await cache.imageContent(for: key) == nil)
    #expect(await cache.count == 0)
    #expect(await cache.totalByteCount == 0)
  }

  @Test("removeValue during in-flight produce allows a fresh producer to populate the key")
  func removeValueDuringInFlightAllowsFreshProducer() async throws {
    let stalePayload = try validFixtureData()
    let freshPayload = try distinctValidFixtureData(paddingBytes: 2)
    #expect(stalePayload != freshPayload)

    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "stale-then-fresh", maximumDimension: 128)
    let staleGate = TestGate()

    let staleWaiter = Task {
      try await cache.imageContent(for: key) {
        try await staleGate.enterAndWaitForRelease()
        return stalePayload
      }
    }
    await staleGate.waitUntilEntered()

    await cache.removeValue(for: key)

    // A new caller after removeValue must not coalesce onto the invalidated producer.
    let freshResult = try await cache.imageContent(for: key) {
      freshPayload
    }
    #expect(freshResult == freshPayload)
    #expect(await cache.imageContent(for: key) == freshPayload)

    await staleGate.release()
    let staleResult = try await staleWaiter.value
    #expect(staleResult == stalePayload)
    #expect(await cache.imageContent(for: key) == freshPayload)
    #expect(await cache.count == 1)
    #expect(await cache.totalByteCount == freshPayload.count)
  }

  @Test("insert and removeValue on one key preserve independent in-flight keys")
  func sameKeyMutationsPreserveIndependentInFlightKeys() async throws {
    let stalePayloadA = try validFixtureData()
    let insertedPayloadA = try distinctValidFixtureData(paddingBytes: 1)
    let payloadB = try distinctValidFixtureData(paddingBytes: 2)
    let stalePayloadC = try distinctValidFixtureData(paddingBytes: 3)

    let cache = AdaptiveGlyphCache()
    let keyA = AdaptiveGlyphCache.Key(contentIdentifier: "key-a", maximumDimension: 128)
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "key-b", maximumDimension: 128)
    let keyC = AdaptiveGlyphCache.Key(contentIdentifier: "key-c", maximumDimension: 128)
    let gateA = TestGate()
    let gateB = TestGate()
    let gateC = TestGate()

    let waiterA = Task {
      try await cache.imageContent(for: keyA) {
        try await gateA.enterAndWaitForRelease()
        return stalePayloadA
      }
    }
    let waiterB = Task {
      try await cache.imageContent(for: keyB) {
        try await gateB.enterAndWaitForRelease()
        return payloadB
      }
    }
    let waiterC = Task {
      try await cache.imageContent(for: keyC) {
        try await gateC.enterAndWaitForRelease()
        return stalePayloadC
      }
    }

    await gateA.waitUntilEntered()
    await gateB.waitUntilEntered()
    await gateC.waitUntilEntered()

    #expect(await cache.insert(insertedPayloadA, for: keyA))
    await cache.removeValue(for: keyC)

    await gateA.release()
    await gateB.release()
    await gateC.release()

    #expect(try await waiterA.value == stalePayloadA)
    #expect(try await waiterB.value == payloadB)
    #expect(try await waiterC.value == stalePayloadC)

    #expect(await cache.imageContent(for: keyA) == insertedPayloadA)
    #expect(await cache.imageContent(for: keyB) == payloadB)
    #expect(await cache.imageContent(for: keyC) == nil)
    #expect(await cache.count == 2)
    #expect(await cache.totalByteCount == insertedPayloadA.count + payloadB.count)
  }

  @Test("cancelling an existing waiter after insert still cancels cleanly without hanging")
  func cancellingWaiterAfterInsertCancelsDetachedProducer() async throws {
    let stalePayload = try validFixtureData()
    let insertedPayload = try distinctValidFixtureData(paddingBytes: 1)

    let cache = AdaptiveGlyphCache()
    let key = AdaptiveGlyphCache.Key(contentIdentifier: "cancel-detached", maximumDimension: 128)
    let gate = TestGate()

    let waiter = Task {
      try await cache.imageContent(for: key) {
        try await gate.enterAndWaitForRelease()
        return stalePayload
      }
    }
    await gate.waitUntilEntered()

    #expect(await cache.insert(insertedPayload, for: key))

    waiter.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await waiter.value
    }

    for _ in 0..<50 {
      if await gate.cancelledCount > 0 { break }
      await Task.yield()
    }
    #expect(await gate.cancelledCount == 1)
    #expect(await cache.imageContent(for: key) == insertedPayload)
  }

  private actor ConcurrencyTracker {
    private(set) var activeCount = 0
    private(set) var peakActiveCount = 0
    private(set) var totalStarted = 0

    func enter() {
      activeCount += 1
      totalStarted += 1
      if activeCount > peakActiveCount {
        peakActiveCount = activeCount
      }
    }

    func exit() {
      activeCount -= 1
    }
  }

  @Test("clamps non-positive maxConcurrentProductions to 1 and bounds default")
  func clampsMaxConcurrentProductions() async {
    let zeroCache = AdaptiveGlyphCache(maxConcurrentProductions: 0)
    let negativeCache = AdaptiveGlyphCache(maxConcurrentProductions: -4)
    let explicitCache = AdaptiveGlyphCache(maxConcurrentProductions: 2)

    let clampedZero = await zeroCache.maxConcurrentProductions
    let clampedNegative = await negativeCache.maxConcurrentProductions
    let explicit = await explicitCache.maxConcurrentProductions

    #expect((3...4).contains(AdaptiveGlyphCache.defaultMaxConcurrentProductions))
    #expect(clampedZero == 1)
    #expect(clampedNegative == 1)
    #expect(explicit == 2)
  }

  @Test("burst of distinct misses never exceeds maxConcurrentProductions")
  func boundsConcurrentProductionsUnderBurst() async throws {
    let payload = try validFixtureData()
    let maxConcurrency = 2
    let burstCount = 24
    let cache = AdaptiveGlyphCache(
      countLimit: burstCount,
      totalByteLimit: payload.count * burstCount,
      maxConcurrentProductions: maxConcurrency)
    let tracker = ConcurrencyTracker()

    let results = try await withThrowingTaskGroup(of: Data.self) { group in
      for index in 0..<burstCount {
        let key = AdaptiveGlyphCache.Key(
          contentIdentifier: "burst-\(index)",
          maximumDimension: 128)
        group.addTask {
          try await cache.imageContent(for: key) {
            await tracker.enter()
            await Task.yield()
            await Task.yield()
            await tracker.exit()
            return payload
          }
        }
      }

      var collected: [Data] = []
      for try await data in group {
        collected.append(data)
      }
      return collected
    }

    #expect(results.count == burstCount)
    for data in results {
      #expect(data == payload)
    }
    #expect(await tracker.totalStarted == burstCount)
    #expect(await tracker.peakActiveCount <= maxConcurrency)
    #expect(await tracker.activeCount == 0)
    #expect(await cache.count == burstCount)
  }

  @Test("cancelling a queued miss before a slot opens throws immediately and never runs produce")
  func cancellingQueuedMissNeverInvokesProduce() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache(maxConcurrentProductions: 1)
    let keyA = AdaptiveGlyphCache.Key(contentIdentifier: "active-slot", maximumDimension: 128)
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "queued-cancel", maximumDimension: 128)
    let gateA = TestGate()
    let gateB = TestGate()

    let waiterA = Task {
      try await cache.imageContent(for: keyA) {
        try await gateA.enterAndWaitForRelease()
        return payload
      }
    }
    await gateA.waitUntilEntered()

    let waiterB = Task {
      try await cache.imageContent(for: keyB) {
        try await gateB.enterAndWaitForRelease()
        return payload
      }
    }
    for _ in 0..<5 {
      await Task.yield()
    }

    waiterB.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await waiterB.value
    }

    await gateA.release()
    #expect(try await waiterA.value == payload)
    #expect(await gateB.enteredCount == 0)
    #expect(await cache.imageContent(for: keyB) == nil)
  }

  @Test("queued miss coalesces waiters and survives partial waiter cancellation")
  func queuedMissCoalescesAndSurvivesPartialCancellation() async throws {
    let payload = try validFixtureData()
    let cache = AdaptiveGlyphCache(maxConcurrentProductions: 1)
    let keyA = AdaptiveGlyphCache.Key(contentIdentifier: "active-for-q", maximumDimension: 128)
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "queued-shared", maximumDimension: 128)
    let gateA = TestGate()
    let trackerB = ConcurrencyTracker()

    let waiterA = Task {
      try await cache.imageContent(for: keyA) {
        try await gateA.enterAndWaitForRelease()
        return payload
      }
    }
    await gateA.waitUntilEntered()

    let waiterB1 = Task {
      try await cache.imageContent(for: keyB) {
        await trackerB.enter()
        await trackerB.exit()
        return payload
      }
    }
    let waiterB2 = Task {
      try await cache.imageContent(for: keyB) {
        await trackerB.enter()
        await trackerB.exit()
        return payload
      }
    }
    for _ in 0..<5 {
      await Task.yield()
    }

    waiterB1.cancel()
    await #expect(throws: CancellationError.self) {
      _ = try await waiterB1.value
    }

    await gateA.release()
    #expect(try await waiterA.value == payload)
    #expect(try await waiterB2.value == payload)
    #expect(await trackerB.totalStarted == 1)
    #expect(await cache.imageContent(for: keyB) == payload)
  }

  @Test("insert during queued miss delivers waiter result without overwriting inserted value")
  func insertDuringQueuedMissDoesNotOverwriteInsertedValue() async throws {
    let stalePayload = try validFixtureData()
    let insertedPayload = try distinctValidFixtureData(paddingBytes: 1)
    let cache = AdaptiveGlyphCache(maxConcurrentProductions: 1)
    let keyA = AdaptiveGlyphCache.Key(contentIdentifier: "active-for-inv", maximumDimension: 128)
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "queued-inv", maximumDimension: 128)
    let gateA = TestGate()

    let waiterA = Task {
      try await cache.imageContent(for: keyA) {
        try await gateA.enterAndWaitForRelease()
        return stalePayload
      }
    }
    await gateA.waitUntilEntered()

    let waiterB = Task {
      try await cache.imageContent(for: keyB) {
        stalePayload
      }
    }
    for _ in 0..<5 {
      await Task.yield()
    }

    #expect(await cache.insert(insertedPayload, for: keyB))
    await gateA.release()

    #expect(try await waiterA.value == stalePayload)
    #expect(try await waiterB.value == stalePayload)
    #expect(await cache.imageContent(for: keyB) == insertedPayload)
  @Test("parsed glyph and attributed string attachment keeps byte budget tied to raw HEIC bytes")
  func parsedArtifactsDoNotChangeByteBudgetAndSyncOnMutations() async throws {
    let payloadA = try validFixtureData()
    let payloadB = try distinctValidFixtureData(paddingBytes: 1)
    let digestA = AdaptiveGlyphCache.digest(for: payloadA)
    let digestB = AdaptiveGlyphCache.digest(for: payloadB)

    let cache = AdaptiveGlyphCache(countLimit: 2, totalByteLimit: payloadA.count + payloadB.count)
    let keyA = AdaptiveGlyphCache.Key(
      contentIdentifier: GlyphFixture.identifier,
      accessibilityDescription: GlyphFixture.accessibilityDescription)
    let keyB = AdaptiveGlyphCache.Key(contentIdentifier: "other-key")
    let keyC = AdaptiveGlyphCache.Key(contentIdentifier: "evictor-key")

    // Pre-forged lookup populates data, glyph, and attributed string.
    let rendered = await AttributedString.adaptiveImageGlyph(
      imageContent: payloadA,
      fallback: ":fallback:",
      cache: cache)
    #expect(String(rendered.characters) == "\u{FFFC}")
    #expect(await cache.count == 1)
    #expect(await cache.totalByteCount == payloadA.count)
    #expect(await cache.glyph(for: keyA) != nil)
    #expect(await cache.attributedString(for: keyA) != nil)
    let hitA = try #require(await cache.validatedEntry(matching: payloadA, digest: digestA))
    #expect(hitA.glyph != nil)
    #expect(hitA.attributedString != nil)

    // Stale attachment with mismatched bytes must not overwrite or repopulate.
    let parsedGlyph = try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: payloadA))
    let parsedRun = try #require(AttributedString(adaptiveImageGlyph: parsedGlyph))
    await cache.attachParsedArtifacts(
      glyph: parsedGlyph,
      attributedString: parsedRun,
      for: keyB,
      matching: payloadA)
    #expect(await cache.count == 1)
    #expect(await cache.glyph(for: keyB) == nil)

    // Replacing an entry via insert clears stale parsed artifacts and old digest index.
    #expect(await cache.insert(payloadB, for: keyA))
    #expect(await cache.totalByteCount == payloadB.count)
    #expect(await cache.glyph(for: keyA) == nil)
    #expect(await cache.attributedString(for: keyA) == nil)
    #expect(await cache.validatedEntry(matching: payloadA, digest: digestA) == nil)
    let hitB = try #require(await cache.validatedEntry(matching: payloadB, digest: digestB))
    #expect(hitB.glyph == nil)
    #expect(hitB.attributedString == nil)

    // Stale attachment matching old bytes must not attach to the replaced entry.
    await cache.attachParsedArtifacts(
      glyph: parsedGlyph,
      attributedString: parsedRun,
      for: keyA,
      matching: payloadA)
    #expect(await cache.glyph(for: keyA) == nil)
    #expect(await cache.attributedString(for: keyA) == nil)

    // LRU eviction clears evicted entry's digest index and parsed artifacts.
    #expect(await cache.insert(payloadA, for: keyB))
    #expect(await cache.insert(payloadA, for: keyC))
    #expect(await cache.imageContent(for: keyA) == nil)
    #expect(await cache.validatedEntry(matching: payloadB, digest: digestB) == nil)

    // Removing one key sharing payloadA keeps the other key indexed; removing both clears it.
    await cache.removeValue(for: keyB)
    #expect(await cache.validatedEntry(matching: payloadA, digest: digestA) != nil)
    await cache.removeValue(for: keyC)
    #expect(await cache.validatedEntry(matching: payloadA, digest: digestA) == nil)

    // removeAll clears digest index and parsed artifacts.
    _ = await AttributedString.adaptiveImageGlyph(
      imageContent: payloadA,
      fallback: ":fallback:",
      cache: cache)
    #expect(await cache.validatedEntry(matching: payloadA, digest: digestA) != nil)
    await cache.removeAll()
    #expect(await cache.validatedEntry(matching: payloadA, digest: digestA) == nil)
    #expect(await cache.glyph(for: keyA) == nil)
    #expect(await cache.attributedString(for: keyA) == nil)
  }

  @Test("warm pre-forged makeGlyph hit does not invalidate in-flight work")
  func warmPreForgedHitDoesNotInvalidateInFlightWork() async throws {
    let fixture = try validFixtureData()
    let inFlightPayload = try distinctValidFixtureData(paddingBytes: 1)
    let cache = AdaptiveGlyphCache()

    // Seed cache under a forged key and warm its parsed glyph via pre-forged lookup.
    let forgedKey = AdaptiveGlyphCache.Key(
      contentIdentifier: GlyphFixture.identifier,
      maximumDimension: 128,
      accessibilityDescription: GlyphFixture.accessibilityDescription)
    #expect(await cache.insert(fixture, for: forgedKey))
    let firstGlyph = try #require(
      await AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture, cache: cache))
    #expect(firstGlyph.contentIdentifier == GlyphFixture.identifier)

    // Start an in-flight producer for the pre-forged key with the same contentIdentifier.
    let preForgedKey = AdaptiveGlyphCache.Key(
      contentIdentifier: GlyphFixture.identifier,
      accessibilityDescription: GlyphFixture.accessibilityDescription)
    let gate = TestGate()
    let waiter = Task {
      try await cache.imageContent(for: preForgedKey) {
        try await gate.enterAndWaitForRelease()
        return inFlightPayload
      }
    }
    await gate.waitUntilEntered()

    // A warm pre-forged makeGlyph hit must return the cached glyph without calling
    // storeValidated or invalidating the in-flight producer.
    let warmGlyph = try #require(
      await AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture, cache: cache))
    #expect(warmGlyph.contentIdentifier == GlyphFixture.identifier)

    await gate.release()
    #expect(try await waiter.value == inFlightPayload)
    #expect(await cache.imageContent(for: preForgedKey) == inFlightPayload)
  }
}
