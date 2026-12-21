#if os(macOS)
  import AuroraInstallerUXCore
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class DeveloperSetupCopyTests: XCTestCase {
    func testShellQuotedPreservesEmbeddedQuotesAndMetacharacters() {
      XCTAssertEqual(DeveloperSetupView.shellQuoted("26.6.2"), "26.6.2")
      XCTAssertEqual(
        DeveloperSetupView.shellQuoted(#"Lab "A" Setup"#),
        #"'Lab "A" Setup'"#
      )
      XCTAssertEqual(
        DeveloperSetupView.shellQuoted("Lab 'A' Setup"),
        #"'Lab '\''A'\'' Setup'"#
      )
    }

    func testCopyableCommandLineShellQuotesStubNameAndCustomStub() {
      let request = DeveloperSetupRequest(
        stub: .custom,
        customStub: #"26.6 "test""#,
        mode: .chainload,
        stubName: #"Lab "A" Setup"#,
        stubSize: "6.0 GB"
      )
      XCTAssertEqual(
        DeveloperSetupView.copyableCommandLine(for: request),
        #"aurora-installer --stub-version '26.6 "test"' --chainload --stub-name 'Lab "A" Setup'"#
      )
    }

    func testCopyableCommandLineCarriesTheChosenStage1LikeTheScreen() {
      let request = DeveloperSetupRequest(
        stub: .custom,
        customStub: "27.2",
        mode: .chainload,
        stubName: "Aurora Developer",
        stubSize: "6.0 GB",
        customStage1Path: " /Users/dev/aura builds/dev's stage1.macho "
      )
      let copied = DeveloperSetupView.copyableCommandLine(for: request)
      XCTAssertEqual(
        copied,
        #"aurora-installer --stub-version 27.2 --chainload --stage1 '/Users/dev/aura builds/dev'\''s stage1.macho'"#
      )
      // The screen shows the same serialization the Copy action puts on the clipboard.
      XCTAssertEqual(copied, "aurora-installer " + request.commandLine)
      XCTAssertEqual(
        request.commandArguments,
        [
          "--stub-version", "27.2", "--chainload", "--stage1",
          "/Users/dev/aura builds/dev's stage1.macho",
        ])
      // The bundled Stage 1 adds no flag.
      var bundled = request
      bundled.customStage1Path = "  "
      XCTAssertEqual(
        DeveloperSetupView.copyableCommandLine(for: bundled),
        "aurora-installer --stub-version 27.2 --chainload")
    }
  }
#endif
