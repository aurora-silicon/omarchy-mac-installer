#if os(macOS)
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class InstallerDetailsSheetTests: XCTestCase {
    func testDetailsButtonsEndInAnEllipsisOnce() {
      XCTAssertEqual(InstallerDetailsSheet.buttonTitle("Details"), "Details…")
      XCTAssertEqual(InstallerDetailsSheet.buttonTitle("Details…"), "Details…")
    }

    func testCopyShowsCopiedBriefly() {
      XCTAssertEqual(InstallerDetailsSheet.copyTitle(copied: false), "Copy")
      XCTAssertEqual(InstallerDetailsSheet.copyTitle(copied: true), "Copied")
      XCTAssertEqual(InstallerDetailsSheet.copiedFeedback, .milliseconds(1500))
    }

    func testTextScrollsInsteadOfBeingCut() {
      XCTAssertEqual(InstallerDetailsSheet.maxTextHeight, 320)
    }
  }
#endif
