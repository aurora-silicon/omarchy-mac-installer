#if os(macOS)
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class RecoveryHandoffViewTests: XCTestCase {
    func testDeclinedShutdownIsAnInstructionWithOneLinePerIdea() {
      let lines = RecoveryHandoffView.declinedShutdownNote.split(separator: "\n")
      XCTAssertEqual(lines.count, 2)
      XCTAssertTrue(lines.last?.contains("Apple menu → Shut Down") ?? false)
    }

    func testResolvedPickNameKeepsActualAuroraTargetVolume() {
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "Aurora",
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: "80 GB · ABCD1234"),
        "Aurora (80 GB · ABCD1234)")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "Aurora",
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: nil),
        "Aurora")
    }

    func testResolvedPickNameFallsBackToDistributionOnlyWhenTargetIsUnknown() {
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: nil,
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: nil),
        "Fedora")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "",
          fallbackVolumeName: "Aurora",
          distributionName: "Arch",
          targetDetail: "64 GB · 11223344"),
        "Arch (64 GB · 11223344)")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: nil,
          fallbackVolumeName: "Aurora Fedora Remix",
          distributionName: "Fedora",
          targetDetail: nil),
        "Aurora Fedora Remix")
      XCTAssertEqual(
        RecoveryHandoffView.resolvedPickName(
          resolvedTargetVolumeName: "Fedora 2",
          fallbackVolumeName: "Aurora",
          distributionName: "Fedora",
          targetDetail: "96 GB · DEADBEEF"),
        "Fedora 2 (96 GB · DEADBEEF)")
    }
  }
#endif
