// swift-tools-version: 6.2

import Foundation
import PackageDescription

// A build-time opt-in, restricted to debug even if the environment is set for
// a release build. Installed applications never read this environment variable.
let localPayloadTestSettings: [SwiftSetting] =
  ProcessInfo.processInfo.environment["AURORA_LOCAL_PAYLOAD_TEST_BUILD"] == "1"
  ? [.define("AURORA_LOCAL_PAYLOAD_TEST_BUILD", .when(configuration: .debug))] : []

/// Which front end the app builds as. This repository builds the Omarchy Mac
/// Installer; `AURORA_FLAVOUR=aurora` builds the Aurora Installer instead. See
/// docs/making-a-flavour.md.
let omarchyFlavour =
  ProcessInfo.processInfo.environment["AURORA_FLAVOUR", default: "omarchy"] == "omarchy"

/// Omarchy is enabled by default; pass `AURORA_ENABLE_OMARCHY=0` (with a
/// non-Omarchy flavour) to opt out explicitly.
let omarchySettings: [SwiftSetting] =
  ProcessInfo.processInfo.environment["AURORA_ENABLE_OMARCHY"] != "0" || omarchyFlavour
  ? [.define("AURORA_ENABLE_OMARCHY")] : []

let flavourSettings: [SwiftSetting] =
  omarchyFlavour ? [.define("AURORA_FLAVOUR_OMARCHY")] : []

/// A playable build: `AURORA_PLAYGROUND=1` compiles the simulation into a
/// release build and starts in it. Never set for a shipping release.
let playgroundSettings: [SwiftSetting] =
  ProcessInfo.processInfo.environment["AURORA_PLAYGROUND"] == "1"
  ? [.define("AURORA_PLAYGROUND")] : []

let package = Package(
  name: "AuroraAppleInstallerTrustCore",
  platforms: [
    .macOS(.v15)
  ],
  products: [
    .library(name: "AuroraFirmware", targets: ["AuroraFirmware"]),
    .executable(name: "AuroraFirmwareCheck", targets: ["AuroraFirmwareCheck"]),
    .library(
      name: "AuroraAppleInstallerTrustCore",
      targets: ["AuroraAppleInstallerTrustCore"]
    ),
    .library(
      name: "AuroraInstallerUXCore",
      targets: ["AuroraInstallerUXCore"]
    ),
    .executable(
      name: "AuroraAppleInstallerApp",
      targets: ["AuroraAppleInstallerApp"]
    ),
    .executable(
      name: "AuroraAppleInstallerHelper",
      targets: ["AuroraAppleInstallerHelper"]
    ),
    .executable(
      name: "AuroraInstallerCLI",
      targets: ["AuroraInstallerCLI"]
    ),
  ],
  targets: [
    .executableTarget(name: "AuroraFirmwareRecipeGenerator"),
    .plugin(
      name: "AuroraFirmwareRecipePlugin", capability: .buildTool(),
      dependencies: ["AuroraFirmwareRecipeGenerator"]),
    .target(
      name: "AuroraFirmware", exclude: ["PROVENANCE.md", "Resources"],
      plugins: ["AuroraFirmwareRecipePlugin"]),
    .executableTarget(
      name: "AuroraFirmwareCheck", dependencies: ["AuroraFirmware"],
      path: "Development/NativeFirmwareCheck"),
    .testTarget(
      name: "AuroraFirmwareTests",
      dependencies: ["AuroraFirmware", "NativeFirmwareFixtureSupport"],
      resources: [.copy("Fixtures")]),
    .target(
      name: "NativeFirmwareFixtureSupport", path: "Tests/NativeFirmwareFixtureSupport",
      resources: [.copy("Fixtures")]),
    .target(name: "RecoveryAuthorization", path: "Recovery/Native", publicHeadersPath: "."),
    .target(
      name: "RecoveryAccountCore", dependencies: ["RecoveryAuthorization"],
      path: "Recovery/Sources/Account"),
    .target(
      name: "AuroraDesignTokens",
      path: "Recovery/Sources/Design",
      exclude: ["AuroraStyle.swift"],
      sources: ["AuroraDesign.swift"]
    ),
    .target(
      name: "AuroraInstallerSystem",
      path: "Sources/AuroraInstallerSystem",
      publicHeadersPath: "include"
    ),
    .executableTarget(
      name: "RecoveryAccountQualification",
      dependencies: ["RecoveryAccountCore"],
      path: "Development/RecoveryAccountQualification"
    ),
    .executableTarget(
      name: "InstallerReadinessCheck",
      dependencies: ["AuroraAppleInstallerTrustCore"],
      path: "Development/ReadinessCheck"
    ),
    .executableTarget(
      name: "InstallerDryRun",
      dependencies: ["AuroraAppleInstallerTrustCore", "AuroraFirmware", "AuroraInstallerUXCore"],
      path: "Development/InstallerDryRun"
    ),
    .executableTarget(
      name: "AuroraInstallerIdentityGenerator",
      path: "Sources/AuroraInstallerIdentityGenerator"
    ),
    .plugin(
      name: "AuroraInstallerIdentityPlugin",
      capability: .buildTool(),
      dependencies: ["AuroraInstallerIdentityGenerator"]
    ),
    .target(
      name: "AuroraAppleInstallerTrustCore",
      dependencies: ["AuroraInstallerSystem", "RecoveryAccountCore", "AuroraFirmware"],
      path: "Sources/AuroraAppleInstaller",
      swiftSettings: localPayloadTestSettings + omarchySettings + flavourSettings,
      plugins: ["AuroraInstallerIdentityPlugin"]
    ),
    .target(
      name: "AuroraInstallerUXCore",
      dependencies: ["AuroraAppleInstallerTrustCore", "RecoveryAccountCore"],
      path: "Sources/AuroraInstallerUXCore",
      swiftSettings: flavourSettings + playgroundSettings
    ),
    .executableTarget(
      name: "AuroraAppleInstallerApp",
      dependencies: [
        "AuroraAppleInstallerTrustCore",
        "AuroraDesignTokens",
        "AuroraInstallerUXCore",
        "RecoveryAccountCore",
      ],
      path: "Sources/AuroraAppleInstallerApp",
      swiftSettings: flavourSettings + playgroundSettings
    ),
    .executableTarget(
      name: "AuroraAppleInstallerHelper",
      dependencies: ["AuroraAppleInstallerTrustCore"],
      path: "Sources/AuroraAppleInstallerHelper"
    ),
    .executableTarget(
      name: "AuroraInstallerCLI",
      dependencies: ["AuroraAppleInstallerTrustCore"],
      path: "Sources/AuroraInstallerCLI"
    ),
    .testTarget(
      name: "AuroraAppleInstallerTrustCoreTests",
      dependencies: [
        "AuroraAppleInstallerTrustCore", "RecoveryAccountCore", "NativeFirmwareFixtureSupport",
      ],
      path: "Tests/AuroraAppleInstallerTrustCoreTests",
      resources: [.copy("Fixtures")],
      swiftSettings: localPayloadTestSettings + flavourSettings
    ),
    .testTarget(
      name: "AuroraInstallerLifecycleTests",
      dependencies: ["AuroraAppleInstallerTrustCore"],
      path: "Tests/AuroraInstallerLifecycleTests"
    ),
    .testTarget(
      name: "AuroraAppleInstallerAppTests",
      dependencies: ["AuroraAppleInstallerApp"],
      path: "Tests/AuroraAppleInstallerAppTests",
      swiftSettings: flavourSettings + playgroundSettings
    ),
    .testTarget(
      name: "AuroraInstallerUXCoreTests",
      dependencies: ["AuroraInstallerUXCore"],
      path: "Tests/AuroraInstallerUXCoreTests"
    ),
  ]
)
