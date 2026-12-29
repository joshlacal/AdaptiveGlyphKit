import Dispatch
import Synchronization

/// An actor-coordinated bounded GCD worker pool that executes synchronous
/// image decoding, resizing, HEIC encoding, validation, and glyph parsing off
/// Swift's cooperative thread pool without blocking any cooperative thread.
actor GlyphWorkerPool {

  private final class CancellationFlag: Sendable {
    private let state = Mutex(false)

    var isCancelled: Bool {
      state.withLock { $0 }
    }

    func cancel() {
      state.withLock { $0 = true }
    }
  }

  /// Thread-safe cancellation handle passed into synchronous worker closures.
  struct WorkerCancellation: Sendable {
    private let flag: CancellationFlag

    fileprivate init(flag: CancellationFlag) {
      self.flag = flag
    }

    var isCancelled: Bool {
      flag.isCancelled
    }

    func checkCancellation() throws {
      if flag.isCancelled {
        throw CancellationError()
      }
    }
  }

  private struct QueuedJob: Sendable {
    let flag: CancellationFlag
    let dispatch: @Sendable (DispatchQueue) -> Void
    let cancel: @Sendable () -> Void
  }

  nonisolated(unsafe) private static let queueKey = DispatchSpecificKey<Bool>()

  /// Shared bounded worker pool used by async `AdaptiveImageGlyphForge` and
  /// `AdaptiveGlyphCache` operations.
  static let shared = GlyphWorkerPool(
    maxConcurrentOperations: AdaptiveGlyphCache.defaultMaxConcurrentProductions)

  /// Returns `true` when called on a `GlyphWorkerPool` GCD worker queue.
  static var isOnWorkerQueue: Bool {
    DispatchQueue.getSpecific(key: queueKey) == true
  }

  let maxConcurrentOperations: Int

  private let queue: DispatchQueue
  private(set) var runningCount = 0
  private var queuedJobs: [UInt64: QueuedJob] = [:]
  private var queuedOrder: [UInt64] = []
  private var queuedHeadIndex = 0
  private var pendingJobs: Set<UInt64> = []
  private var cancelledJobs: Set<UInt64> = []
  private var jobSequence: UInt64 = 0

  init(
    maxConcurrentOperations: Int,
    label: String = "com.adaptiveglyphkit.worker"
  ) {
    self.maxConcurrentOperations = max(1, maxConcurrentOperations)
    let workerQueue = DispatchQueue(
      label: label,
      qos: .userInitiated,
      attributes: .concurrent)
    workerQueue.setSpecific(key: Self.queueKey, value: true)
    self.queue = workerQueue
  }

  func run<T: Sendable>(
    _ work: @Sendable @escaping (WorkerCancellation) throws -> T
  ) async throws -> T {
    try Task.checkCancellation()

    let jobID = nextJobID()
    let flag = CancellationFlag()
    pendingJobs.insert(jobID)

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        self.enqueueJob(
          id: jobID,
          flag: flag,
          work: work,
          continuation: continuation)
      }
    } onCancel: {
      flag.cancel()
      Task {
        await self.cancelQueuedJob(id: jobID)
      }
    }
  }

  func run<T: Sendable>(
    _ work: @Sendable @escaping () throws -> T
  ) async throws -> T {
    try await run { cancellation in
      try cancellation.checkCancellation()
      return try work()
    }
  }

  // MARK: Private

  private func nextJobID() -> UInt64 {
    jobSequence &+= 1
    return jobSequence
  }

  private func enqueueJob<T: Sendable>(
    id: UInt64,
    flag: CancellationFlag,
    work: @Sendable @escaping (WorkerCancellation) throws -> T,
    continuation: CheckedContinuation<T, any Error>
  ) {
    pendingJobs.remove(id)

    if cancelledJobs.remove(id) != nil || flag.isCancelled || Task.isCancelled {
      continuation.resume(throwing: CancellationError())
      return
    }

    let job = QueuedJob(
      flag: flag,
      dispatch: { queue in
        queue.async {
          let cancellation = WorkerCancellation(flag: flag)
          let result: Result<T, any Error>
          do {
            try cancellation.checkCancellation()
            result = .success(try work(cancellation))
          } catch {
            result = .failure(error)
          }
          Task {
            await self.finishJob(continuation: continuation, result: result)
          }
        }
      },
      cancel: {
        continuation.resume(throwing: CancellationError())
      })

    if runningCount < maxConcurrentOperations {
      runningCount += 1
      job.dispatch(queue)
    } else {
      queuedJobs[id] = job
      queuedOrder.append(id)
    }
  }

  private func cancelQueuedJob(id: UInt64) {
    if let job = queuedJobs.removeValue(forKey: id) {
      job.cancel()
    } else if pendingJobs.contains(id) {
      cancelledJobs.insert(id)
    }
  }

  private func finishJob<T: Sendable>(
    continuation: CheckedContinuation<T, any Error>,
    result: Result<T, any Error>
  ) {
    runningCount -= 1
    dispatchNextQueuedIfPossible()
    continuation.resume(with: result)
  }

  private func dispatchNextQueuedIfPossible() {
    while runningCount < maxConcurrentOperations, let jobID = dequeueNextJobID() {
      guard let job = queuedJobs.removeValue(forKey: jobID) else { continue }
      if job.flag.isCancelled {
        job.cancel()
        continue
      }
      runningCount += 1
      job.dispatch(queue)
    }
  }

  private func dequeueNextJobID() -> UInt64? {
    guard queuedHeadIndex < queuedOrder.count else {
      queuedOrder.removeAll(keepingCapacity: false)
      queuedHeadIndex = 0
      return nil
    }
    let jobID = queuedOrder[queuedHeadIndex]
    queuedHeadIndex += 1
    if queuedHeadIndex == queuedOrder.count {
      queuedOrder.removeAll(keepingCapacity: false)
      queuedHeadIndex = 0
    } else if queuedHeadIndex >= 64 && queuedHeadIndex * 2 >= queuedOrder.count {
      queuedOrder.removeFirst(queuedHeadIndex)
      queuedHeadIndex = 0
    }
    return jobID
  }
}
