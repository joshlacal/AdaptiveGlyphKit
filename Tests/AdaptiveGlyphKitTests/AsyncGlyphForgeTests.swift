import CoreGraphics
import Dispatch
import Foundation
import ImageIO
import Synchronization
import Testing

@testable import AdaptiveGlyphKit

#if canImport(UIKit)
  import UIKit
#elseif canImport(AppKit)
  import AppKit
#endif

private func isExecutingOnMainThread() -> Bool {
  Thread.isMainThread
}

private final class StageRecorder: Sendable {
  struct Snapshot: Sendable {
    var stages: [AdaptiveImageGlyphForge.ForgeStage] = []
    var ranOnMainThread: [AdaptiveImageGlyphForge.ForgeStage: Bool] = [:]
  }

  private let state = Mutex(Snapshot())

  func record(_ stage: AdaptiveImageGlyphForge.ForgeStage, isMainThread: Bool) {
    state.withLock { snapshot in
      snapshot.stages.append(stage)
      snapshot.ranOnMainThread[stage] = isMainThread
    }
  }

  func snapshot() -> Snapshot {
    state.withLock { $0 }
  }
}

private final class EncodeCounter: Sendable {
  private let count = Mutex(0)

  func increment() {
    count.withLock { $0 += 1 }
  }

  func value() -> Int {
    count.withLock { $0 }
  }
}

private final class TaskBox: Sendable {
  private let task = Mutex<Task<Data, any Error>?>(nil)

  func set(_ value: Task<Data, any Error>) {
    task.withLock { $0 = value }
  }

  func cancel() {
    task.withLock { $0?.cancel() }
  }
}

private final class WorkerConcurrencyRecorder: Sendable {
  struct Snapshot: Sendable {
    var active = 0
    var peak = 0
    var completed = 0
    var allOnWorkerQueue = true
    var anyOnMainThread = false
  }

  private let state = Mutex(Snapshot())

  func enter(isOnWorkerQueue: Bool, isMainThread: Bool) {
    state.withLock { snapshot in
      snapshot.active += 1
      if snapshot.active > snapshot.peak {
        snapshot.peak = snapshot.active
      }
      if !isOnWorkerQueue {
        snapshot.allOnWorkerQueue = false
      }
      if isMainThread {
        snapshot.anyOnMainThread = true
      }
    }
  }

  func exit() {
    state.withLock { snapshot in
      snapshot.active -= 1
      snapshot.completed += 1
    }
  }

  func snapshot() -> Snapshot {
    state.withLock { $0 }
  }
}

private final class WorkerStageRecorder: Sendable {
  struct Entry: Sendable {
    let stage: AdaptiveImageGlyphForge.ForgeStage
    let isMainThread: Bool
    let isOnWorkerQueue: Bool
  }

  private let entries = Mutex<[Entry]>([])

  func record(
    _ stage: AdaptiveImageGlyphForge.ForgeStage,
    isMainThread: Bool,
    isOnWorkerQueue: Bool
  ) {
    entries.withLock {
      $0.append(
        Entry(
          stage: stage,
          isMainThread: isMainThread,
          isOnWorkerQueue: isOnWorkerQueue))
    }
  }

  func snapshot() -> [Entry] {
    entries.withLock { $0 }
  }
}

@Suite("Async Glyph Forging & Concurrency")
@MainActor
struct AsyncGlyphForgeTests {

  @Test(
    "async pre-forged makeGlyph runs validation and construction off @MainActor and populates cache"
  )
  func asyncPreForgedRunsOffMainActorAndCaches() async throws {
    let fixture = try GlyphFixture.data(named: "project-owned-blue-glyph", extension: "heic")
    let cache = AdaptiveGlyphCache()
    let recorder = StageRecorder()

    let glyph = await AdaptiveImageGlyphForge.$onStage.withValue(
      { stage in
        recorder.record(stage, isMainThread: isExecutingOnMainThread())
      },
      operation: {
        await AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture, cache: cache)
      })

    let unwrapped = try #require(glyph)
    #expect(unwrapped.contentIdentifier == GlyphFixture.identifier)

    let snapshot = recorder.snapshot()
    #expect(snapshot.stages.contains(.beforeValidation))
    #expect(snapshot.stages.contains(.beforeSystemGlyph))
    #expect(snapshot.ranOnMainThread[.beforeValidation] == false)
    #expect(snapshot.ranOnMainThread[.beforeSystemGlyph] == false)

    #expect(
      await cache.imageContent(
        for: GlyphFixture.identifier,
        accessibilityDescription: GlyphFixture.accessibilityDescription) == fixture)
  }

  @Test("async pre-forged AttributedString runs off @MainActor and falls back on cancellation")
  func asyncPreForgedAttributedString() async throws {
    let fixture = try GlyphFixture.data(named: "project-owned-blue-glyph", extension: "heic")
    let cache = AdaptiveGlyphCache()

    let rendered = await AttributedString.adaptiveImageGlyph(
      imageContent: fixture,
      fallback: ":blue-circle:",
      cache: cache)
    #expect(String(rendered.characters) == "\u{FFFC}")
    #expect(
      await cache.imageContent(
        for: GlyphFixture.identifier,
        accessibilityDescription: GlyphFixture.accessibilityDescription) == fixture)

    let cancelledTask = Task {
      while !Task.isCancelled {
        await Task.yield()
      }
      return await AttributedString.adaptiveImageGlyph(
        imageContent: fixture,
        fallback: ":blue-circle:",
        cache: cache)
    }
    cancelledTask.cancel()
    let fallback = await cancelledTask.value
    #expect(String(fallback.characters) == ":blue-circle:")
  }

  @Test("synchronous 0.1.0 pre-forged APIs compile and run inside async functions without await")
  func synchronousPreForgedAPIsCompileInAsyncContextWithoutAwait() async throws {
    let fixture = try GlyphFixture.data(named: "project-owned-blue-glyph", extension: "heic")
    let glyph = try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture))
    #expect(glyph.contentIdentifier == GlyphFixture.identifier)

    let rendered = AttributedString.adaptiveImageGlyph(
      imageContent: fixture,
      fallback: ":blue-circle:")
    #expect(String(rendered.characters) == "\u{FFFC}")
  }

  @Test("GlyphWorkerPool bounds concurrent GCD execution and drops cancelled queued jobs")
  func workerPoolBoundsConcurrencyAndDropsCancelledQueuedJobs() async throws {
    let pool = GlyphWorkerPool(maxConcurrentOperations: 2, label: "com.adaptiveglyphkit.test.burst")
    let recorder = WorkerConcurrencyRecorder()
    let totalJobs = 24

    let results = try await withThrowingTaskGroup(of: Int.self) { group in
      for index in 0..<totalJobs {
        group.addTask {
          try await pool.run {
            recorder.enter(
              isOnWorkerQueue: GlyphWorkerPool.isOnWorkerQueue,
              isMainThread: isExecutingOnMainThread())
            Thread.sleep(forTimeInterval: 0.002)
            recorder.exit()
            return index
          }
        }
      }

      var outputs: [Int] = []
      for try await value in group {
        outputs.append(value)
      }
      return outputs
    }

    let snapshot = recorder.snapshot()
    #expect(results.count == totalJobs)
    #expect(snapshot.completed == totalJobs)
    #expect(snapshot.peak <= 2)
    #expect(snapshot.allOnWorkerQueue)
    #expect(!snapshot.anyOnMainThread)

    // Cancelling a queued job before a slot opens throws immediately and never runs work.
    let singleSlotPool = GlyphWorkerPool(
      maxConcurrentOperations: 1,
      label: "com.adaptiveglyphkit.test.cancel")
    let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
    let releaseSemaphore = DispatchSemaphore(value: 0)
    let queuedJobCounter = EncodeCounter()

    let blockingJob = Task {
      try await singleSlotPool.run {
        startedContinuation.yield()
        releaseSemaphore.wait()
        return 1
      }
    }
    var startedIterator = startedStream.makeAsyncIterator()
    _ = await startedIterator.next()

    let queuedJob = Task {
      try await singleSlotPool.run {
        queuedJobCounter.increment()
        return 2
      }
    }
    for _ in 0..<5 {
      await Task.yield()
    }

    queuedJob.cancel()
    do {
      _ = try await queuedJob.value
      Issue.record("Expected CancellationError")
    } catch is CancellationError {
    } catch {
      Issue.record("Unexpected error: \(error)")
    }

    releaseSemaphore.signal()
    #expect(try await blockingJob.value == 1)
    #expect(queuedJobCounter.value() == 0)
  }

  @Test("unrelated Swift async tasks make progress while bounded GCD worker slots are saturated")
  func unrelatedAsyncTasksProgressWhileWorkerPoolSaturated() async throws {
    let pool = GlyphWorkerPool(
      maxConcurrentOperations: 2,
      label: "com.adaptiveglyphkit.test.saturation")
    let (startedStream, startedContinuation) = AsyncStream<Void>.makeStream()
    let releaseSemaphore = DispatchSemaphore(value: 0)

    let blockingTasks = (0..<2).map { index in
      Task {
        try await pool.run {
          startedContinuation.yield()
          releaseSemaphore.wait()
          return index
        }
      }
    }

    var startedIterator = startedStream.makeAsyncIterator()
    _ = await startedIterator.next()
    _ = await startedIterator.next()

    let queuedTasks = (0..<30).map { index in
      Task {
        try await pool.run {
          index
        }
      }
    }

    // While both worker slots are blocked on GCD threads and 30 jobs are queued,
    // unrelated cooperative async tasks must complete promptly.
    let unrelatedSum = await withTaskGroup(of: Int.self) { group in
      for value in 1...16 {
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
    #expect(unrelatedSum == 136)

    releaseSemaphore.signal()
    releaseSemaphore.signal()

    for task in blockingTasks {
      _ = try await task.value
    }
    for task in queuedTasks {
      _ = try await task.value
    }
  }

  @Test(
    "warm pre-forged makeGlyph and AttributedString hits skip validation, parsing, and bridging"
  )
  func warmPreForgedHitsSkipValidationParsingAndBridging() async throws {
    let fixture = try GlyphFixture.data(named: "project-owned-blue-glyph", extension: "heic")
    let cache = AdaptiveGlyphCache()

    // Empty and oversized inputs are rejected before validation.
    let rejectRecorder = StageRecorder()
    let emptyResult = await AdaptiveImageGlyphForge.$onStage.withValue(
      { stage in
        rejectRecorder.record(stage, isMainThread: isExecutingOnMainThread())
      },
      operation: {
        await AdaptiveImageGlyphForge.makeGlyph(imageContent: Data(), cache: cache)
      })
    let oversized = Data(
      repeating: 0,
      count: AdaptiveImageGlyphForge.maximumImageContentByteCount + 1)
    let oversizedResult = await AdaptiveImageGlyphForge.$onStage.withValue(
      { stage in
        rejectRecorder.record(stage, isMainThread: isExecutingOnMainThread())
      },
      operation: {
        await AdaptiveImageGlyphForge.makeGlyph(imageContent: oversized, cache: cache)
      })
    #expect(emptyResult == nil)
    #expect(oversizedResult == nil)
    #expect(rejectRecorder.snapshot().stages.isEmpty)

    // Cold makeGlyph runs validation and system glyph parsing off @MainActor.
    let coldGlyph = try #require(
      await AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture, cache: cache))
    #expect(coldGlyph.contentIdentifier == GlyphFixture.identifier)

    // Warm makeGlyph skips validation and system glyph parsing.
    let warmGlyphRecorder = StageRecorder()
    let warmGlyph = try #require(
      await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          warmGlyphRecorder.record(stage, isMainThread: isExecutingOnMainThread())
        },
        operation: {
          await AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture, cache: cache)
        }))
    #expect(warmGlyph.contentIdentifier == GlyphFixture.identifier)
    #expect(warmGlyphRecorder.snapshot().stages.isEmpty)

    // First AttributedString call reuses cached glyph and bridges once off @MainActor.
    let firstAttrRecorder = StageRecorder()
    let firstAttr = await AdaptiveImageGlyphForge.$onStage.withValue(
      { stage in
        firstAttrRecorder.record(stage, isMainThread: isExecutingOnMainThread())
      },
      operation: {
        await AttributedString.adaptiveImageGlyph(
          imageContent: fixture,
          fallback: ":blue-circle:",
          cache: cache)
      })
    #expect(String(firstAttr.characters) == "\u{FFFC}")
    let firstAttrSnapshot = firstAttrRecorder.snapshot()
    #expect(firstAttrSnapshot.stages == [.beforeAttributedStringBridge])
    #expect(firstAttrSnapshot.ranOnMainThread[.beforeAttributedStringBridge] == false)

    // Second AttributedString call returns cached run with zero stage work.
    let warmAttrRecorder = StageRecorder()
    let secondAttr = await AdaptiveImageGlyphForge.$onStage.withValue(
      { stage in
        warmAttrRecorder.record(stage, isMainThread: isExecutingOnMainThread())
      },
      operation: {
        await AttributedString.adaptiveImageGlyph(
          imageContent: fixture,
          fallback: ":blue-circle:",
          cache: cache)
      })
    #expect(String(secondAttr.characters) == "\u{FFFC}")
    #expect(warmAttrRecorder.snapshot().stages.isEmpty)

    // Modified invalid bytes miss the digest index and run full validation preflight.
    var corrupted = fixture
    corrupted[0] ^= 0xFF
    let invalidRecorder = StageRecorder()
    let rejected = await AdaptiveImageGlyphForge.$onStage.withValue(
      { stage in
        invalidRecorder.record(stage, isMainThread: isExecutingOnMainThread())
      },
      operation: {
        await AdaptiveImageGlyphForge.makeGlyph(imageContent: corrupted, cache: cache)
      })
    #expect(rejected == nil)
    #expect(invalidRecorder.snapshot().stages == [.beforeValidation])

    // Removing the key invalidates the digest index so the next call revalidates.
    let key = AdaptiveGlyphCache.Key(
      contentIdentifier: GlyphFixture.identifier,
      accessibilityDescription: GlyphFixture.accessibilityDescription)
    await cache.removeValue(for: key)
    let afterRemoveRecorder = StageRecorder()
    let reloaded = await AdaptiveImageGlyphForge.$onStage.withValue(
      { stage in
        afterRemoveRecorder.record(stage, isMainThread: isExecutingOnMainThread())
      },
      operation: {
        await AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture, cache: cache)
      })
    #expect(reloaded != nil)
    #expect(afterRemoveRecorder.snapshot().stages == [.beforeValidation, .beforeSystemGlyph])
  }

  #if !os(watchOS)
    @Test(
      "synchronous 0.1.0 source-image forging APIs compile and run inside async functions without await",
      .requiresHEICEncoder)
    func synchronousForgingAPIsCompileInAsyncContextWithoutAwait() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 64)
      let cgImage = EncodingTestFixtures.solidImage(width: 64, height: 64)

      let dataContent = try AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: "sync-in-async-data",
        accessibilityDescription: "sync data",
        maximumDimension: 64)
      #expect(!dataContent.isEmpty)

      let cgContent = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: cgImage,
        contentIdentifier: "sync-in-async-cg",
        accessibilityDescription: "sync cg",
        maximumDimension: 64)
      #expect(!cgContent.isEmpty)

      let dataGlyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          imageData: png,
          contentIdentifier: "sync-in-async-glyph-data",
          accessibilityDescription: "sync glyph data",
          maximumDimension: 64))
      #expect(
        dataGlyph.contentIdentifier
          == (try AdaptiveImageGlyphForge.resolvedContentIdentifier(
            for: "sync-in-async-glyph-data",
            accessibilityDescription: "sync glyph data")))

      let cgGlyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(
          cgImage: cgImage,
          contentIdentifier: "sync-in-async-glyph-cg",
          accessibilityDescription: "sync glyph cg",
          maximumDimension: 64))
      #expect(
        cgGlyph.contentIdentifier
          == (try AdaptiveImageGlyphForge.resolvedContentIdentifier(
            for: "sync-in-async-glyph-cg",
            accessibilityDescription: "sync glyph cg")))

      let preForgedGlyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(imageContent: dataContent))
      #expect(
        preForgedGlyph.contentIdentifier
          == (try AdaptiveImageGlyphForge.resolvedContentIdentifier(
            for: "sync-in-async-data",
            accessibilityDescription: "sync data")))

      let attributedFromData = AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: "sync-in-async-attr-data",
        accessibilityDescription: "sync attr data",
        fallback: ":fallback:",
        maximumDimension: 64)
      #expect(String(attributedFromData.characters) == "\u{FFFC}")

      let attributedWithQuality = AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: "sync-in-async-attr-quality",
        accessibilityDescription: "sync attr quality",
        fallback: ":fallback:",
        maximumDimension: 64,
        compressionQuality: 0.5)
      #expect(String(attributedWithQuality.characters) == "\u{FFFC}")
    }

    @Test(
      "async makeImageContent(imageData:) runs decode, resize, encode, and validation off @MainActor",
      .requiresHEICEncoder)
    func asyncMakeImageContentRunsOffMainActor() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 128)
      let recorder = StageRecorder()

      let content = try await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          recorder.record(stage, isMainThread: isExecutingOnMainThread())
        },
        operation: {
          try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: png,
            contentIdentifier: "async-off-main-data",
            accessibilityDescription: "blue circle",
            maximumDimension: 128,
            cache: nil)
        })

      #expect(!content.isEmpty)
      let snapshot = recorder.snapshot()
      #expect(snapshot.stages == [.beforeDecode, .beforeResize, .beforeEncode, .beforeValidation])
      for stage in snapshot.stages {
        #expect(snapshot.ranOnMainThread[stage] == false)
      }
    }

    @Test(
      "async makeImageContent(cgImage:) and makeGlyph(cgImage:) run off @MainActor",
      .requiresHEICEncoder)
    func asyncCGImagePathsRunOffMainActor() async throws {
      let cgImage = EncodingTestFixtures.solidImage(width: 96, height: 96)
      let cache = AdaptiveGlyphCache()
      let recorder = StageRecorder()

      let glyph = await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          recorder.record(stage, isMainThread: isExecutingOnMainThread())
        },
        operation: {
          await AdaptiveImageGlyphForge.makeGlyph(
            cgImage: cgImage,
            contentIdentifier: "async-off-main-cgimage",
            accessibilityDescription: "solid",
            maximumDimension: 64,
            cache: cache)
        })

      let unwrapped = try #require(glyph)
      #expect(
        unwrapped.contentIdentifier
          == (try AdaptiveImageGlyphForge.resolvedContentIdentifier(
            for: "async-off-main-cgimage",
            accessibilityDescription: "solid")))
      #expect(
        await cache.imageContent(
          for: "async-off-main-cgimage",
          maximumDimension: 64,
          accessibilityDescription: "solid") != nil)
      #expect(recorder.snapshot().ranOnMainThread[.beforeSystemGlyph] == false)
    }

    @Test(
      "async AttributedString.adaptiveImageGlyph(from:cache:) succeeds from @MainActor and caches bytes",
      .requiresHEICEncoder)
    func asyncAttributedStringFromImageDataCaches() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 128)
      let cache = AdaptiveGlyphCache()
      let id = "async-attributed-string-id"

      let first = await AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: id,
        accessibilityDescription: "cat",
        fallback: ":blobcat:",
        cache: cache)
      #expect(String(first.characters) == "\u{FFFC}")

      let cachedBytes = try #require(
        await cache.imageContent(
          for: id,
          maximumDimension: AdaptiveImageGlyphForge.defaultMaximumDimension,
          accessibilityDescription: "cat"))
      #expect(!cachedBytes.isEmpty)

      // Subsequent call hits the cache and skips HEIC encoding.
      let counter = EncodeCounter()
      let second = await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          if stage == .beforeEncode {
            counter.increment()
          }
        },
        operation: {
          await AttributedString.adaptiveImageGlyph(
            from: png,
            contentIdentifier: id,
            accessibilityDescription: "cat",
            fallback: ":blobcat:",
            cache: cache)
        })
      #expect(String(second.characters) == "\u{FFFC}")
      #expect(counter.value() == 0)
    }

    @Test("pre-cancelled task exits before decode and never reaches HEIC encode")
    func preCancelledTaskSkipsDecodeAndEncode() async {
      let png = TestImageSupport.blueCirclePNG(size: 64)
      let recorder = StageRecorder()

      let task = Task<Data, any Error> {
        while !Task.isCancelled {
          await Task.yield()
        }
        return try await AdaptiveImageGlyphForge.$onStage.withValue({ stage in
          recorder.record(stage, isMainThread: isExecutingOnMainThread())
        }) {
          try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: png,
            contentIdentifier: "cancelled-before-start",
            cache: nil)
        }
      }
      task.cancel()

      do {
        _ = try await task.value
        Issue.record("Expected CancellationError")
      } catch is CancellationError {
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
      #expect(recorder.snapshot().stages.isEmpty)
    }

    @Test("cancelling before resize aborts before HEIC encoding")
    func cancellingBeforeResizeAbortsBeforeEncode() async {
      let png = TestImageSupport.blueCirclePNG(size: 64)
      let recorder = StageRecorder()
      let taskBox = TaskBox()
      let (readyStream, readyContinuation) = AsyncStream<Void>.makeStream()

      let task = Task<Data, any Error> {
        for await _ in readyStream { break }
        return try await AdaptiveImageGlyphForge.$onStage.withValue({ stage in
          recorder.record(stage, isMainThread: isExecutingOnMainThread())
          if stage == .beforeResize {
            taskBox.cancel()
          }
        }) {
          try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: png,
            contentIdentifier: "cancel-before-resize",
            cache: nil)
        }
      }
      taskBox.set(task)
      readyContinuation.finish()

      do {
        _ = try await task.value
        Issue.record("Expected CancellationError")
      } catch is CancellationError {
      } catch {
        Issue.record("Unexpected error: \(error)")
      }

      let stages = recorder.snapshot().stages
      #expect(stages.contains(.beforeDecode))
      #expect(stages.contains(.beforeResize))
      #expect(!stages.contains(.beforeEncode))
    }

    @Test(
      "concurrent makeImageContent calls with shared cache return identical bytes",
      .requiresHEICEncoder)
    func concurrentMakeImageContentSharesCache() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 128)
      let cache = AdaptiveGlyphCache()
      let id = "concurrent-forge-id"

      let results = try await withThrowingTaskGroup(of: Data.self) { group in
        for _ in 0..<8 {
          group.addTask {
            try await AdaptiveImageGlyphForge.makeImageContent(
              imageData: png,
              contentIdentifier: id,
              accessibilityDescription: "shared",
              maximumDimension: 128,
              cache: cache)
          }
        }

        var outputs: [Data] = []
        for try await data in group {
          outputs.append(data)
        }
        return outputs
      }

      #expect(results.count == 8)
      let first = try #require(results.first)
      #expect(!first.isEmpty)
      for data in results {
        #expect(data == first)
      }
      #expect(
        await cache.imageContent(
          for: id,
          maximumDimension: 128,
          accessibilityDescription: "shared") == first)
    }

    private static func decodedTIFFMetadata(
      from imageContent: Data
    ) throws -> (documentName: String?, imageDescription: String?) {
      let source = try #require(CGImageSourceCreateWithData(imageContent as CFData, nil))
      let properties = try #require(
        CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])
      let tiff = try #require(properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any])
      return (
        documentName: tiff[kCGImagePropertyTIFFDocumentName] as? String,
        imageDescription: tiff[kCGImagePropertyTIFFImageDescription] as? String
      )
    }

    @Test(
      "sequential async forge requests with different accessibility descriptions do not share cached TIFF ImageDescription",
      .requiresHEICEncoder)
    func sequentialDifferentAccessibilityDescriptionsDoNotCollide() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 128)
      let cgImage = EncodingTestFixtures.solidImage(width: 128, height: 128)
      let cache = AdaptiveGlyphCache()
      let id = "seq-accessibility-id"

      let firstData = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: id,
        accessibilityDescription: "first description",
        maximumDimension: 128,
        cache: cache)
      let secondData = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: id,
        accessibilityDescription: "second description",
        maximumDimension: 128,
        cache: cache)
      let unlabeledData = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: id,
        accessibilityDescription: nil,
        maximumDimension: 128,
        cache: cache)

      let expectedFirstID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: id,
        accessibilityDescription: "first description")
      let expectedSecondID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: id,
        accessibilityDescription: "second description")
      let expectedUnlabeledID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: id,
        accessibilityDescription: nil)

      let firstTIFF = try Self.decodedTIFFMetadata(from: firstData)
      #expect(firstTIFF.documentName == expectedFirstID)
      #expect(firstTIFF.imageDescription == "first description")

      let secondTIFF = try Self.decodedTIFFMetadata(from: secondData)
      #expect(secondTIFF.documentName == expectedSecondID)
      #expect(secondTIFF.imageDescription == "second description")

      let unlabeledTIFF = try Self.decodedTIFFMetadata(from: unlabeledData)
      #expect(unlabeledTIFF.documentName == expectedUnlabeledID)
      #expect(unlabeledTIFF.imageDescription == nil)

      // Distinct normalized descriptions must produce distinct forged HEIC bytes
      // and occupy separate entries in AdaptiveGlyphCache.
      #expect(firstData != secondData)
      #expect(firstData != unlabeledData)
      #expect(secondData != unlabeledData)
      #expect(await cache.count == 3)
      #expect(
        await cache.imageContent(
          for: id,
          maximumDimension: 128,
          accessibilityDescription: "first description") == firstData)
      #expect(
        await cache.imageContent(
          for: id,
          maximumDimension: 128,
          accessibilityDescription: "second description") == secondData)
      #expect(
        await cache.imageContent(
          for: id,
          maximumDimension: 128,
          accessibilityDescription: nil) == unlabeledData)

      // Default description-scoped identifiers isolate NSAdaptiveImageGlyph
      // metadata per description even when constructed from the same base ID
      // in one process.
      let firstGlyph = try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: firstData))
      let secondGlyph = try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: secondData))
      let unlabeledGlyph = try #require(
        AdaptiveImageGlyphForge.makeGlyph(imageContent: unlabeledData))
      #expect(firstGlyph.contentIdentifier == expectedFirstID)
      #expect(firstGlyph.contentDescription == "first description")
      #expect(secondGlyph.contentIdentifier == expectedSecondID)
      #expect(secondGlyph.contentDescription == "second description")
      #expect(unlabeledGlyph.contentIdentifier == expectedUnlabeledID)
      #expect(unlabeledGlyph.contentDescription.isEmpty)

      // Selecting .exact policy isolates its cache entry from .descriptionScoped
      // and writes the verbatim base identifier into TIFF DocumentName.
      let exactFirstData = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: id,
        accessibilityDescription: "first description",
        maximumDimension: 128,
        identifierPolicy: .exact,
        cache: cache)
      let exactTIFF = try Self.decodedTIFFMetadata(from: exactFirstData)
      #expect(exactTIFF.documentName == id)
      #expect(exactTIFF.imageDescription == "first description")
      #expect(exactFirstData != firstData)
      #expect(await cache.count == 4)
      #expect(
        await cache.imageContent(
          for: id,
          maximumDimension: 128,
          accessibilityDescription: "first description",
          identifierPolicy: .exact) == exactFirstData)

      // Equivalent normalized metadata (padded identifier/description and blank description)
      // must hit the existing cache entries without re-encoding.
      let encodeCounter = EncodeCounter()
      let paddedFirstData = try await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          if stage == .beforeEncode {
            encodeCounter.increment()
          }
        },
        operation: {
          try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: png,
            contentIdentifier: "  \(id)  ",
            accessibilityDescription: "  first description \n",
            maximumDimension: 128,
            cache: cache)
        })
      let blankDescriptionData = try await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          if stage == .beforeEncode {
            encodeCounter.increment()
          }
        },
        operation: {
          try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: png,
            contentIdentifier: id,
            accessibilityDescription: "   \t\n ",
            maximumDimension: 128,
            cache: cache)
        })
      #expect(encodeCounter.value() == 0)
      #expect(paddedFirstData == firstData)
      #expect(blankDescriptionData == unlabeledData)

      // Verify NSAdaptiveImageGlyph.contentDescription round-trips when distinct
      // descriptions use distinct contentIdentifiers.
      let distinctFirst = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: "\(id)-roundtrip-first",
        accessibilityDescription: "first description",
        maximumDimension: 128,
        cache: cache)
      let distinctSecond = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: "\(id)-roundtrip-second",
        accessibilityDescription: "second description",
        maximumDimension: 128,
        cache: cache)
      #expect(
        try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: distinctFirst))
          .contentDescription == "first description")
      #expect(
        try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: distinctSecond))
          .contentDescription == "second description")

      // Also verify the CGImage async overload keeps distinct descriptions separate.
      let cgCache = AdaptiveGlyphCache()
      let cgFirst = try await AdaptiveImageGlyphForge.makeImageContent(
        cgImage: cgImage,
        contentIdentifier: id,
        accessibilityDescription: "cg first",
        maximumDimension: 64,
        cache: cgCache)
      let cgSecond = try await AdaptiveImageGlyphForge.makeImageContent(
        cgImage: cgImage,
        contentIdentifier: id,
        accessibilityDescription: "cg second",
        maximumDimension: 64,
        cache: cgCache)
      #expect(cgFirst != cgSecond)
      #expect(await cgCache.count == 2)
      #expect(try Self.decodedTIFFMetadata(from: cgFirst).imageDescription == "cg first")
      #expect(try Self.decodedTIFFMetadata(from: cgSecond).imageDescription == "cg second")
    }

    @Test(
      "concurrent in-flight async forge requests with different accessibility descriptions keep distinct TIFF ImageDescription",
      .requiresHEICEncoder)
    func concurrentDifferentAccessibilityDescriptionsDoNotCollide() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 128)
      let cgImage = EncodingTestFixtures.solidImage(width: 128, height: 128)
      let cache = AdaptiveGlyphCache()
      let id = "concurrent-accessibility-id"
      let cases: [(input: String?, expected: String?)] = [
        ("alpha", "alpha"),
        ("beta", "beta"),
        ("gamma", "gamma"),
        ("  alpha  ", "alpha"),
        (nil, nil),
        ("   \t\n ", nil),
      ]

      let dataResults = try await withThrowingTaskGroup(
        of: (index: Int, data: Data).self
      ) { group in
        for (index, testCase) in cases.enumerated() {
          group.addTask {
            let data = try await AdaptiveImageGlyphForge.makeImageContent(
              imageData: png,
              contentIdentifier: id,
              accessibilityDescription: testCase.input,
              maximumDimension: 128,
              cache: cache)
            return (index: index, data: data)
          }
        }

        var collected = [Int: Data]()
        for try await result in group {
          collected[result.index] = result.data
        }
        return collected
      }

      #expect(dataResults.count == cases.count)
      #expect(await cache.count == 4)
      for (index, testCase) in cases.enumerated() {
        let data = try #require(dataResults[index])
        let expectedID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
          for: id,
          accessibilityDescription: testCase.expected)
        let tiff = try Self.decodedTIFFMetadata(from: data)
        #expect(tiff.documentName == expectedID)
        #expect(tiff.imageDescription == testCase.expected)
        #expect(
          await cache.imageContent(
            for: id,
            maximumDimension: 128,
            accessibilityDescription: testCase.expected) == data)
        let glyph = try #require(AdaptiveImageGlyphForge.makeGlyph(imageContent: data))
        #expect(glyph.contentIdentifier == expectedID)
        #expect(glyph.contentDescription == (testCase.expected ?? ""))
      }
      #expect(dataResults[0] == dataResults[3])
      #expect(dataResults[4] == dataResults[5])
      #expect(dataResults[0] != dataResults[1])
      #expect(dataResults[1] != dataResults[2])
      #expect(dataResults[0] != dataResults[4])

      // Also verify concurrent CGImage makeGlyph calls with the same identifier
      // keep distinct TIFF ImageDescription bytes in AdaptiveGlyphCache without
      // colliding.
      let cgCache = AdaptiveGlyphCache()
      let cgID = "concurrent-cg-accessibility-id"
      let cgDescriptions = ["first cg", "second cg", "third cg"]
      let cgGlyphIdentifiers = try await withThrowingTaskGroup(
        of: (index: Int, identifier: String).self
      ) { group in
        for (index, description) in cgDescriptions.enumerated() {
          group.addTask {
            let glyph = try #require(
              await AdaptiveImageGlyphForge.makeGlyph(
                cgImage: cgImage,
                contentIdentifier: cgID,
                accessibilityDescription: description,
                maximumDimension: 64,
                cache: cgCache))
            return (index: index, identifier: glyph.contentIdentifier)
          }
        }

        var collected = [Int: String]()
        for try await result in group {
          collected[result.index] = result.identifier
        }
        return collected
      }

      #expect(await cgCache.count == cgDescriptions.count)
      for (index, expected) in cgDescriptions.enumerated() {
        let expectedID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
          for: cgID,
          accessibilityDescription: expected)
        #expect(cgGlyphIdentifiers[index] == expectedID)
        let cachedData = try #require(
          await cgCache.imageContent(
            for: cgID,
            maximumDimension: 64,
            accessibilityDescription: expected))
        let tiff = try Self.decodedTIFFMetadata(from: cachedData)
        #expect(tiff.documentName == expectedID)
        #expect(tiff.imageDescription == expected)
      }

      // Verify concurrent NSAdaptiveImageGlyph.contentDescription round-trips
      // when each distinct description uses its own contentIdentifier.
      let roundTripDescriptions = try await withThrowingTaskGroup(
        of: (index: Int, description: String).self
      ) { group in
        for (index, description) in cgDescriptions.enumerated() {
          group.addTask {
            let glyph = try #require(
              await AdaptiveImageGlyphForge.makeGlyph(
                cgImage: cgImage,
                contentIdentifier: "\(cgID)-roundtrip-\(index)",
                accessibilityDescription: description,
                maximumDimension: 64,
                cache: cgCache))
            return (index: index, description: glyph.contentDescription)
          }
        }

        var collected = [Int: String]()
        for try await result in group {
          collected[result.index] = result.description
        }
        return collected
      }

      for (index, expected) in cgDescriptions.enumerated() {
        #expect(roundTripDescriptions[index] == expected)
      }
    }

    @Test(
      "async forge rejects empty and whitespace-only content identifiers before caching or decoding"
    )
    func asyncRejectsBlankContentIdentifiers() async {
      let png = TestImageSupport.blueCirclePNG(size: 64)
      let cgImage = EncodingTestFixtures.solidImage(width: 64, height: 64)
      let cache = AdaptiveGlyphCache()

      for blank in ["", " ", "\t\n  "] {
        do {
          _ = try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: png,
            contentIdentifier: blank,
            cache: cache)
          Issue.record("Expected GlyphForgeError.invalidContentIdentifier")
        } catch GlyphForgeError.invalidContentIdentifier {
        } catch {
          Issue.record("Unexpected error: \(error)")
        }
        do {
          _ = try await AdaptiveImageGlyphForge.makeImageContent(
            cgImage: cgImage,
            contentIdentifier: blank,
            cache: cache)
          Issue.record("Expected GlyphForgeError.invalidContentIdentifier")
        } catch GlyphForgeError.invalidContentIdentifier {
        } catch {
          Issue.record("Unexpected error: \(error)")
        }
        #expect(
          await AdaptiveImageGlyphForge.makeGlyph(
            imageData: png,
            contentIdentifier: blank,
            cache: cache) == nil)
        #expect(
          await AdaptiveImageGlyphForge.makeGlyph(
            cgImage: cgImage,
            contentIdentifier: blank,
            cache: cache) == nil)
        let fallback = await AttributedString.adaptiveImageGlyph(
          from: png,
          contentIdentifier: blank,
          fallback: ":fallback:",
          cache: cache)
        #expect(String(fallback.characters) == ":fallback:")
      }

      do {
        _ = try await AdaptiveImageGlyphForge.makeImageContent(
          imageData: Data([0x00, 0x01, 0x02, 0x03]),
          contentIdentifier: "   ",
          cache: cache)
        Issue.record("Expected GlyphForgeError.invalidContentIdentifier")
      } catch GlyphForgeError.invalidContentIdentifier {
      } catch {
        Issue.record("Unexpected error: \(error)")
      }
      #expect(await cache.count == 0)
    }

    @Test(
      "async forging honors compressionQuality and never collides in AdaptiveGlyphCache",
      .requiresHEICEncoder)
    func asyncCompressionQualityDoesNotCollideInCache() async throws {
      let noise = EncodingTestFixtures.deterministicNoiseImage(size: 256, seed: 0xC0FFEE)
      let noisePNG = try EncodingTestFixtures.pngData(from: noise)
      let dataCache = AdaptiveGlyphCache()
      let id = "async-quality-id"

      let maxQuality = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: noisePNG,
        contentIdentifier: id,
        maximumDimension: 256,
        compressionQuality: 1.0,
        cache: dataCache)
      let defaultQuality = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: noisePNG,
        contentIdentifier: id,
        maximumDimension: 256,
        cache: dataCache)
      let lowQuality = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: noisePNG,
        contentIdentifier: id,
        maximumDimension: 256,
        compressionQuality: 0.3,
        cache: dataCache)

      #expect(defaultQuality.count < maxQuality.count)
      #expect(lowQuality.count < defaultQuality.count)
      #expect(await dataCache.count == 3)
      #expect(
        await dataCache.imageContent(
          for: id,
          maximumDimension: 256,
          compressionQuality: 1.0) == maxQuality)
      #expect(
        await dataCache.imageContent(
          for: id,
          maximumDimension: 256) == defaultQuality)
      #expect(
        await dataCache.imageContent(
          for: id,
          maximumDimension: 256,
          compressionQuality: 0.3) == lowQuality)

      // Clamped/normalized equivalent quality hits the cache without re-encoding.
      let encodeCounter = EncodeCounter()
      let clampedMax = try await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          if stage == .beforeEncode {
            encodeCounter.increment()
          }
        },
        operation: {
          try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: noisePNG,
            contentIdentifier: id,
            maximumDimension: 256,
            compressionQuality: 1.5,
            cache: dataCache)
        })
      #expect(encodeCounter.value() == 0)
      #expect(clampedMax == maxQuality)

      // Verify CGImage async path and AttributedString async path honor compressionQuality too.
      let cgCache = AdaptiveGlyphCache()
      let cgMax = try await AdaptiveImageGlyphForge.makeImageContent(
        cgImage: noise,
        contentIdentifier: id,
        maximumDimension: 256,
        compressionQuality: 1.0,
        cache: cgCache)
      let cgLow = try await AdaptiveImageGlyphForge.makeImageContent(
        cgImage: noise,
        contentIdentifier: id,
        maximumDimension: 256,
        compressionQuality: 0.3,
        cache: cgCache)
      #expect(cgLow.count < cgMax.count)
      #expect(await cgCache.count == 2)

      let glyphLow = await AdaptiveImageGlyphForge.makeGlyph(
        cgImage: noise,
        contentIdentifier: id,
        maximumDimension: 256,
        compressionQuality: 0.3,
        cache: cgCache)
      #expect(glyphLow != nil)

      let attrLow = await AttributedString.adaptiveImageGlyph(
        from: noisePNG,
        contentIdentifier: id,
        fallback: ":noise:",
        maximumDimension: 256,
        compressionQuality: 0.3,
        cache: dataCache)
      #expect(String(attrLow.characters) == "\u{FFFC}")
    }

    @Test(
      "async makeImageContent and makeGlyph execute ImageIO, CoreGraphics, and HEIC work on the bounded GCD worker queue",
      .requiresHEICEncoder)
    func asyncForgeExecutesOnBoundedWorkerQueue() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 96)
      let cgImage = EncodingTestFixtures.solidImage(width: 96, height: 96)
      let cache = AdaptiveGlyphCache(maxConcurrentProductions: 2)
      let recorder = WorkerStageRecorder()

      try await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          recorder.record(
            stage,
            isMainThread: isExecutingOnMainThread(),
            isOnWorkerQueue: GlyphWorkerPool.isOnWorkerQueue)
        },
        operation: {
          let uncachedData = try await AdaptiveImageGlyphForge.makeImageContent(
            imageData: png,
            contentIdentifier: "worker-queue-uncached-data",
            maximumDimension: 64,
            cache: nil)
          #expect(!uncachedData.isEmpty)

          let uncachedCG = try await AdaptiveImageGlyphForge.makeImageContent(
            cgImage: cgImage,
            contentIdentifier: "worker-queue-uncached-cg",
            maximumDimension: 64,
            cache: nil)
          #expect(!uncachedCG.isEmpty)

          let cachedGlyph = await AdaptiveImageGlyphForge.makeGlyph(
            imageData: png,
            contentIdentifier: "worker-queue-cached-glyph",
            maximumDimension: 64,
            cache: cache)
          #expect(cachedGlyph != nil)

          let preForgedGlyph = await AdaptiveImageGlyphForge.makeGlyph(
            imageContent: uncachedData,
            cache: cache)
          #expect(preForgedGlyph != nil)
        })

      let entries = recorder.snapshot()
      #expect(!entries.isEmpty)
      for entry in entries {
        #expect(!entry.isMainThread)
        #expect(entry.isOnWorkerQueue)
      }
    }

    @Test(
      "burst of 32 distinct uncached async encodes runs on worker queue while unrelated async tasks complete",
      .requiresHEICEncoder)
    func burstOf32UncachedEncodesKeepsCooperativePoolResponsive() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 96)
      let burstCount = 32
      let recorder = WorkerStageRecorder()

      let encodeCount = try await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          recorder.record(
            stage,
            isMainThread: isExecutingOnMainThread(),
            isOnWorkerQueue: GlyphWorkerPool.isOnWorkerQueue)
        },
        operation: {
          try await withThrowingTaskGroup(of: Data.self) { group in
            for index in 0..<burstCount {
              group.addTask {
                try await AdaptiveImageGlyphForge.makeImageContent(
                  imageData: png,
                  contentIdentifier: "uncached-burst-\(index)",
                  maximumDimension: 64,
                  cache: nil)
              }
            }

            let unrelatedCompleted = await withTaskGroup(of: Int.self) { unrelated in
              for value in 0..<16 {
                unrelated.addTask {
                  await Task.yield()
                  return value
                }
              }
              var count = 0
              for await _ in unrelated {
                count += 1
              }
              return count
            }
            #expect(unrelatedCompleted == 16)

            var completed = 0
            for try await data in group {
              #expect(!data.isEmpty)
              completed += 1
            }
            return completed
          }
        })

      #expect(encodeCount == burstCount)
      let entries = recorder.snapshot()
      #expect(!entries.isEmpty)
      for entry in entries {
        #expect(!entry.isMainThread)
        #expect(entry.isOnWorkerQueue)
      }
    }

    @Test(
      "warm makeGlyph(imageData:), makeGlyph(cgImage:), and AttributedString hits skip parsing and bridging",
      .requiresHEICEncoder)
    func warmSourceImageHitsSkipParsingAndBridging() async throws {
      let png = TestImageSupport.blueCirclePNG(size: 128)
      let cgImage = EncodingTestFixtures.solidImage(width: 96, height: 96)
      let cache = AdaptiveGlyphCache()

      // Byte-only makeImageContent stores raw bytes without parsing or bridging.
      let dataID = "warm-source-data"
      let expectedDataID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: dataID, accessibilityDescription: "blue")
      let rawBytes = try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: dataID,
        accessibilityDescription: "blue",
        maximumDimension: 128,
        cache: cache)
      #expect(!rawBytes.isEmpty)
      let dataKey = AdaptiveGlyphCache.Key(
        contentIdentifier: dataID,
        maximumDimension: 128,
        accessibilityDescription: "blue")
      #expect(await cache.glyph(for: dataKey) == nil)
      #expect(await cache.attributedString(for: dataKey) == nil)

      // First makeGlyph reuses raw bytes and parses NSAdaptiveImageGlyph once off @MainActor.
      let firstDataGlyphRecorder = StageRecorder()
      let firstDataGlyph = try #require(
        await AdaptiveImageGlyphForge.$onStage.withValue(
          { stage in
            firstDataGlyphRecorder.record(stage, isMainThread: isExecutingOnMainThread())
          },
          operation: {
            await AdaptiveImageGlyphForge.makeGlyph(
              imageData: png,
              contentIdentifier: dataID,
              accessibilityDescription: "blue",
              maximumDimension: 128,
              cache: cache)
          }))
      #expect(firstDataGlyph.contentIdentifier == expectedDataID)
      let firstDataGlyphSnapshot = firstDataGlyphRecorder.snapshot()
      #expect(firstDataGlyphSnapshot.stages == [.beforeSystemGlyph])
      #expect(firstDataGlyphSnapshot.ranOnMainThread[.beforeSystemGlyph] == false)

      // Second makeGlyph(imageData:) hits cached glyph with zero stage work.
      let secondDataGlyphRecorder = StageRecorder()
      let secondDataGlyph = try #require(
        await AdaptiveImageGlyphForge.$onStage.withValue(
          { stage in
            secondDataGlyphRecorder.record(stage, isMainThread: isExecutingOnMainThread())
          },
          operation: {
            await AdaptiveImageGlyphForge.makeGlyph(
              imageData: png,
              contentIdentifier: dataID,
              accessibilityDescription: "blue",
              maximumDimension: 128,
              cache: cache)
          }))
      #expect(secondDataGlyph.contentIdentifier == expectedDataID)
      #expect(secondDataGlyphRecorder.snapshot().stages.isEmpty)

      // First AttributedString(from:) reuses cached glyph and bridges once off @MainActor.
      let firstAttrRecorder = StageRecorder()
      let firstAttr = await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          firstAttrRecorder.record(stage, isMainThread: isExecutingOnMainThread())
        },
        operation: {
          await AttributedString.adaptiveImageGlyph(
            from: png,
            contentIdentifier: dataID,
            accessibilityDescription: "blue",
            fallback: ":blue:",
            maximumDimension: 128,
            cache: cache)
        })
      #expect(String(firstAttr.characters) == "\u{FFFC}")
      let firstAttrSnapshot = firstAttrRecorder.snapshot()
      #expect(firstAttrSnapshot.stages == [.beforeAttributedStringBridge])
      #expect(firstAttrSnapshot.ranOnMainThread[.beforeAttributedStringBridge] == false)

      // Second AttributedString(from:) hits cached AttributedString with zero stage work.
      let secondAttrRecorder = StageRecorder()
      let secondAttr = await AdaptiveImageGlyphForge.$onStage.withValue(
        { stage in
          secondAttrRecorder.record(stage, isMainThread: isExecutingOnMainThread())
        },
        operation: {
          await AttributedString.adaptiveImageGlyph(
            from: png,
            contentIdentifier: dataID,
            accessibilityDescription: "blue",
            fallback: ":blue:",
            maximumDimension: 128,
            cache: cache)
        })
      #expect(String(secondAttr.characters) == "\u{FFFC}")
      #expect(secondAttrRecorder.snapshot().stages.isEmpty)

      // CGImage makeGlyph caches and reuses parsed NSAdaptiveImageGlyph on warm hit.
      let cgID = "warm-source-cg"
      let expectedCGID = try AdaptiveImageGlyphForge.resolvedContentIdentifier(
        for: cgID, accessibilityDescription: "solid")
      let firstCGGlyph = try #require(
        await AdaptiveImageGlyphForge.makeGlyph(
          cgImage: cgImage,
          contentIdentifier: cgID,
          accessibilityDescription: "solid",
          maximumDimension: 64,
          cache: cache))
      #expect(firstCGGlyph.contentIdentifier == expectedCGID)

      let warmCGRecorder = StageRecorder()
      let secondCGGlyph = try #require(
        await AdaptiveImageGlyphForge.$onStage.withValue(
          { stage in
            warmCGRecorder.record(stage, isMainThread: isExecutingOnMainThread())
          },
          operation: {
            await AdaptiveImageGlyphForge.makeGlyph(
              cgImage: cgImage,
              contentIdentifier: cgID,
              accessibilityDescription: "solid",
              maximumDimension: 64,
              cache: cache)
          }))
      #expect(secondCGGlyph.contentIdentifier == expectedCGID)
      #expect(warmCGRecorder.snapshot().stages.isEmpty)

      // Modified valid bytes under an existing contentIdentifier miss the digest index.
      let altBytes = try AdaptiveImageGlyphForge.makeImageContent(
        cgImage: EncodingTestFixtures.solidImage(width: 64, height: 64),
        contentIdentifier: dataID,
        accessibilityDescription: "blue",
        maximumDimension: 64)
      #expect(altBytes != rawBytes)
      let modifiedRecorder = StageRecorder()
      let modifiedGlyph = try #require(
        await AdaptiveImageGlyphForge.$onStage.withValue(
          { stage in
            modifiedRecorder.record(stage, isMainThread: isExecutingOnMainThread())
          },
          operation: {
            await AdaptiveImageGlyphForge.makeGlyph(imageContent: altBytes, cache: cache)
          }))
      #expect(modifiedGlyph.contentIdentifier == expectedDataID)
      #expect(modifiedRecorder.snapshot().stages == [.beforeValidation, .beforeSystemGlyph])
    }
  #endif
}
