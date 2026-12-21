#if os(macOS)
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class ProgressBytesTests: XCTestCase {
    func testNothingDownloadedYet() {
      XCTAssertEqual(ProgressBytes.text(completed: 0, total: 5_300_000_000), "0 MB of 5.3 GB")
      XCTAssertEqual(ProgressBytes.text(completed: 640_000, total: 5_300_000_000), "0 MB of 5.3 GB")
    }

    func testUnknownTotalShowsOnlyTheDownloadedAmount() {
      XCTAssertEqual(ProgressBytes.text(completed: 0, total: 0), "0 bytes")
      XCTAssertEqual(ProgressBytes.text(completed: 120_000_000, total: 0), "120 MB")
      XCTAssertEqual(ProgressBytes.text(completed: 1_590_000_000, total: 0), "1.5 GB")
    }

    func testUnderAGigabyteReadsInWholeMegabytes() {
      XCTAssertEqual(
        ProgressBytes.text(completed: 120_000_000, total: 5_300_000_000), "120 MB of 5.3 GB")
      XCTAssertEqual(
        ProgressBytes.text(completed: 999_999_999, total: 5_300_000_000), "999 MB of 5.3 GB")
      XCTAssertEqual(
        ProgressBytes.text(completed: 850_700_000, total: 900_000_000), "850 MB of 900 MB")
    }

    func testFromAGigabyteReadsWithOneDecimal() {
      XCTAssertEqual(
        ProgressBytes.text(completed: 1_000_000_000, total: 5_300_000_000), "1.0 GB of 5.3 GB")
      XCTAssertEqual(
        ProgressBytes.text(completed: 4_190_000_000, total: 5_349_000_000), "4.1 GB of 5.3 GB")
    }

    func testThePartDoneNeverReadsAsTheTotalBeforeTheEnd() {
      XCTAssertEqual(
        ProgressBytes.text(completed: 4_960_000_000, total: 5_000_000_000), "4.9 GB of 5.0 GB")
      // The total rounds down to the same text the part done floors to.
      XCTAssertEqual(
        ProgressBytes.text(completed: 5_010_000_000, total: 5_040_000_000), "4.9 GB of 5.0 GB")
      XCTAssertEqual(
        ProgressBytes.text(completed: 1_020_000_000, total: 1_040_000_000), "999 MB of 1.0 GB")
      XCTAssertEqual(
        ProgressBytes.text(completed: 500_200_000, total: 500_400_000), "499 MB of 500 MB")
    }

    func testCompleteReadsTheTotalTwice() {
      XCTAssertEqual(
        ProgressBytes.text(completed: 5_000_000_000, total: 5_000_000_000), "5.0 GB of 5.0 GB")
      XCTAssertEqual(
        ProgressBytes.text(completed: 4_960_000_000, total: 4_960_000_000), "5.0 GB of 5.0 GB")
    }

    func testAmountsRoundTheTotalAndPromoteAtTheGigabyte() {
      XCTAssertEqual(ProgressBytes.amount(5_349_000_000, roundingDown: false), "5.3 GB")
      XCTAssertEqual(ProgressBytes.amount(5_350_000_000, roundingDown: false), "5.4 GB")
      XCTAssertEqual(ProgressBytes.amount(5_399_000_000, roundingDown: true), "5.3 GB")
      XCTAssertEqual(ProgressBytes.amount(999_600_000, roundingDown: false), "1.0 GB")
      XCTAssertEqual(ProgressBytes.amount(999_600_000, roundingDown: true), "999 MB")
      XCTAssertEqual(ProgressBytes.amount(18_400_000, roundingDown: false), "18 MB")
      XCTAssertEqual(ProgressBytes.amount(512, roundingDown: false), "512 bytes")
    }

    func testDeferredPayloadStatusUsesTheSameReadout() {
      let progress = ArtifactStagingProgress(
        role: "payload", fileName: "aurora.img.zst", phase: .downloading,
        bytesCompleted: 4_960_000_000, totalBytes: 5_000_000_000)
      XCTAssertEqual(
        NativeDeferredPayloadStager.statusDetail(for: progress),
        "Downloading OS image (4.9 GB of 5.0 GB)…")
    }
  }
#endif
