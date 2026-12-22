// swift-tools-version: 6.2

import PackageDescription

// Not the app: that is macOS/Package.swift. The image pipeline's Recovery
// build (Recovery/build-app.sh) runs RecoveryAccountQualification from here
// to write its app inventory. See docs/image-pipeline.md.
let package = Package(
  name: "OmarchyImageRecovery",
  platforms: [
    .macOS(.v15)
  ],
  targets: [
    .target(name: "RecoveryAuthorization", path: "Recovery/Native", publicHeadersPath: "."),
    .target(
      name: "RecoveryAccountCore", dependencies: ["RecoveryAuthorization"],
      path: "Recovery/Sources/Account"),
    .executableTarget(
      name: "RecoveryAccountQualification",
      dependencies: ["RecoveryAccountCore"],
      path: "Development/RecoveryAccountQualification"
    ),
  ]
)
