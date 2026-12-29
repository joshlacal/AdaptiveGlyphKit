// swift-tools-version: 6.0
import Foundation
import PackageDescription

let warningsAsErrors: [SwiftSetting] =
  ProcessInfo.processInfo.environment["SWIFT_WARNINGS_AS_ERRORS"] == "1"
  ? [.unsafeFlags(["-warnings-as-errors"])]
  : []

let sharedSwiftSettings: [SwiftSetting] =
  [.enableExperimentalFeature("StrictConcurrency")] + warningsAsErrors

let package = Package(
  name: "AdaptiveGlyphKit",
  platforms: [
    .iOS(.v18),
    .macOS(.v15),
    .macCatalyst(.v18),
    .tvOS(.v18),
    .visionOS(.v2),
    .watchOS(.v11),
  ],
  products: [
    .library(name: "AdaptiveGlyphKit", targets: ["AdaptiveGlyphKit"])
  ],
  targets: [
    .target(
      name: "AdaptiveGlyphKit",
      swiftSettings: sharedSwiftSettings
    ),
    .testTarget(
      name: "AdaptiveGlyphKitTests",
      dependencies: ["AdaptiveGlyphKit"],
      resources: [.process("Fixtures")],
      swiftSettings: sharedSwiftSettings
    ),
  ]
)
