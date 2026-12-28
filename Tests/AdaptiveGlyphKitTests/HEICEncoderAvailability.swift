import Testing

/// Whether this test runtime can run the system HEIC encoder.
///
/// On hosted CI runners, the iOS-family simulators stall inside the system
/// HEIC encoder (VCPHEVC waits on a semaphore that is never signalled), so a
/// test that forges glyph content hangs until the job times out. The same
/// encodes finish on macOS and on devices, which keep running these tests.
/// Tests that only decode or validate existing HEIC content run everywhere.
enum HEICEncoderAvailability {
  static let isAvailable: Bool = {
    #if targetEnvironment(simulator)
      false
    #else
      true
    #endif
  }()
}

extension Trait where Self == ConditionTrait {
  /// Skips a test that encodes HEIC on runtimes where the encoder hangs.
  static var requiresHEICEncoder: Self {
    .enabled(
      if: HEICEncoderAvailability.isAvailable,
      "The simulator's HEIC encoder hangs on hosted runners; this encode runs on macOS and devices."
    )
  }
}
