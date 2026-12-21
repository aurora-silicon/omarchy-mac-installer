#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class FeaturedTargetCardTests: XCTestCase {
    func testAccessibilitySummaryIncludesNamePitchAndNote() {
      let summary = FeaturedTargetCard.accessibilitySummary(
        target: .omarchy, note: "Our flagship, tuned for Apple silicon.")
      XCTAssertTrue(summary.contains(DistributionDescriptor.omarchy.shortTitle))
      XCTAssertTrue(summary.contains("recommended"))
      if let pitch = DistributionDescriptor.omarchy.pitch {
        XCTAssertTrue(summary.contains(pitch))
      }
      XCTAssertTrue(summary.contains("Our flagship, tuned for Apple silicon."))
    }

    func testAccessibilitySummaryOmitsEmptyNote() {
      let summary = FeaturedTargetCard.accessibilitySummary(target: .omarchy, note: "")
      XCTAssertFalse(summary.hasSuffix(". "))
    }
  }
#endif
