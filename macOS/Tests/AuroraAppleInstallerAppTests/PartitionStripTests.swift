#if os(macOS)
  import XCTest
  @testable import AuroraAppleInstallerApp

  final class PartitionStripTests: XCTestCase {
    func testWidthsFillTheStripAndKeepSmallPartsVisible() {
      let bytes: [UInt64] = [
        524_288_000, 260_000_000_000, 80_000_000_000, 36_000_000_000, 5_368_709_120,
      ]
      let widths = PartitionStrip.widths(bytes, width: 640)
      let spacing = PartitionStrip.spacing * CGFloat(bytes.count - 1)
      XCTAssertEqual(widths.reduce(0, +) + spacing, 640, accuracy: 0.001)
      XCTAssertEqual(widths[0], PartitionStrip.minimumWidth)
      XCTAssertGreaterThan(widths[4], PartitionStrip.minimumWidth)
      // Larger parts stay in proportion to each other.
      XCTAssertEqual(widths[1] / widths[2], 260 / 80, accuracy: 0.001)
      XCTAssertTrue(PartitionStrip.widths([], width: 640).isEmpty)
    }
  }
#endif
