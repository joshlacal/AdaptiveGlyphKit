import Synchronization

/// Runs HEIC encodes one at a time across the process.
///
/// ImageIO's HEIF writer passes each encode to the HEVC encoder. On the iOS
/// 26.2 simulator, overlapping encodes from several threads all block forever
/// inside that encoder, each waiting on an internal semaphore that no other
/// encode releases. Holding one process-wide lock around the whole
/// create, add, finalize sequence keeps encodes from overlapping. Each encode
/// is bounded to the package's 1,024-pixel forge ceiling, so the wait stays
/// short.
enum HEICEncodingGate {
  private static let lock = Mutex(())

  /// Runs `body` while no other HEIC encode in this process is running.
  static func withExclusiveEncoding<Result: Sendable>(
    _ body: () throws -> Result
  ) throws -> Result {
    try lock.withLock { _ in try body() }
  }
}
