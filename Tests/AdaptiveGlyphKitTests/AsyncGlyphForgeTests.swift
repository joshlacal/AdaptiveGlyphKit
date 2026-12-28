import CoreGraphics
import Foundation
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

@Suite("Async Glyph Forging & Concurrency")
@MainActor
struct AsyncGlyphForgeTests {

  @Test("async pre-forged makeGlyph runs validation and construction off @MainActor and populates cache")
  func asyncPreForgedRunsOffMainActorAndCaches() async throws {
    let fixture = try GlyphFixture.data(named: "project-owned-blue-glyph", extension: "heic")
    let cache = AdaptiveGlyphCache()
    let recorder = StageRecorder()

    let glyph = await AdaptiveImageGlyphForge.$onStage.withValue({ stage in
      recorder.record(stage, isMainThread: isExecutingOnMainThread())
    }) {
      await AdaptiveImageGlyphForge.makeGlyph(imageContent: fixture, cache: cache)
    }

    let unwrapped = try #require(glyph)
    #expect(unwrapped.contentIdentifier == GlyphFixture.identifier)

    let snapshot = recorder.snapshot()
    #expect(snapshot.stages.contains(.beforeValidation))
    #expect(snapshot.stages.contains(.beforeSystemGlyph))
    #expect(snapshot.ranOnMainThread[.beforeValidation] == false)
    #expect(snapshot.ranOnMainThread[.beforeSystemGlyph] == false)

    #expect(await cache.imageContent(for: GlyphFixture.identifier) == fixture)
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
    #expect(await cache.imageContent(for: GlyphFixture.identifier) == fixture)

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

  #if !os(watchOS)
  @Test("async makeImageContent(imageData:) runs decode, resize, encode, and validation off @MainActor", .requiresHEICEncoder)
  func asyncMakeImageContentRunsOffMainActor() async throws {
    let png = AdaptiveImageGlyphForgeTests.samplePNG(size: 128)
    let recorder = StageRecorder()

    let content = try await AdaptiveImageGlyphForge.$onStage.withValue({ stage in
      recorder.record(stage, isMainThread: isExecutingOnMainThread())
    }) {
      try await AdaptiveImageGlyphForge.makeImageContent(
        imageData: png,
        contentIdentifier: "async-off-main-data",
        accessibilityDescription: "blue circle",
        maximumDimension: 128)
    }

    #expect(!content.isEmpty)
    let snapshot = recorder.snapshot()
    #expect(snapshot.stages == [.beforeDecode, .beforeResize, .beforeEncode, .beforeValidation])
    for stage in snapshot.stages {
      #expect(snapshot.ranOnMainThread[stage] == false)
    }
  }

  @Test("async makeImageContent(cgImage:) and makeGlyph(cgImage:) run off @MainActor", .requiresHEICEncoder)
  func asyncCGImagePathsRunOffMainActor() async throws {
    let cgImage = EncodingTestFixtures.solidImage(width: 96, height: 96)
    let cache = AdaptiveGlyphCache()
    let recorder = StageRecorder()

    let glyph = await AdaptiveImageGlyphForge.$onStage.withValue({ stage in
      recorder.record(stage, isMainThread: isExecutingOnMainThread())
    }) {
      await AdaptiveImageGlyphForge.makeGlyph(
        cgImage: cgImage,
        contentIdentifier: "async-off-main-cgimage",
        accessibilityDescription: "solid",
        maximumDimension: 64,
        cache: cache)
    }

    let unwrapped = try #require(glyph)
    #expect(unwrapped.contentIdentifier == "async-off-main-cgimage")
    #expect(await cache.imageContent(for: "async-off-main-cgimage", maximumDimension: 64) != nil)
    #expect(recorder.snapshot().ranOnMainThread[.beforeSystemGlyph] == false)
  }

  @Test("async AttributedString.adaptiveImageGlyph(from:cache:) succeeds from @MainActor and caches bytes", .requiresHEICEncoder)
  func asyncAttributedStringFromImageDataCaches() async throws {
    let png = AdaptiveImageGlyphForgeTests.samplePNG(size: 128)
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
        maximumDimension: AdaptiveImageGlyphForge.defaultMaximumDimension))
    #expect(!cachedBytes.isEmpty)

    // Subsequent call hits the cache and skips HEIC encoding.
    let counter = EncodeCounter()
    let second = await AdaptiveImageGlyphForge.$onStage.withValue({ stage in
      if stage == .beforeEncode {
        counter.increment()
      }
    }) {
      await AttributedString.adaptiveImageGlyph(
        from: png,
        contentIdentifier: id,
        accessibilityDescription: "cat",
        fallback: ":blobcat:",
        cache: cache)
    }
    #expect(String(second.characters) == "\u{FFFC}")
    #expect(counter.value() == 0)
  }

  @Test("pre-cancelled task exits before decode and never reaches HEIC encode")
  func preCancelledTaskSkipsDecodeAndEncode() async {
    let png = AdaptiveImageGlyphForgeTests.samplePNG(size: 64)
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
          contentIdentifier: "cancelled-before-start")
      }
    }
    task.cancel()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }
    #expect(recorder.snapshot().stages.isEmpty)
  }

  @Test("cancelling before resize aborts before HEIC encoding")
  func cancellingBeforeResizeAbortsBeforeEncode() async {
    let png = AdaptiveImageGlyphForgeTests.samplePNG(size: 64)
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
          contentIdentifier: "cancel-before-resize")
      }
    }
    taskBox.set(task)
    readyContinuation.finish()

    await #expect(throws: CancellationError.self) {
      _ = try await task.value
    }

    let stages = recorder.snapshot().stages
    #expect(stages.contains(.beforeDecode))
    #expect(stages.contains(.beforeResize))
    #expect(!stages.contains(.beforeEncode))
  }

  @Test("concurrent makeImageContent calls with shared cache return identical bytes", .requiresHEICEncoder)
  func concurrentMakeImageContentSharesCache() async throws {
    let png = AdaptiveImageGlyphForgeTests.samplePNG(size: 128)
    let cache = AdaptiveGlyphCache()
    let id = "concurrent-forge-id"

    let results = try await withThrowingTaskGroup(of: Data.self) { group in
      for _ in 0 ..< 8 {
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
    #expect(await cache.imageContent(for: id, maximumDimension: 128) == first)
  }
  #endif
}
