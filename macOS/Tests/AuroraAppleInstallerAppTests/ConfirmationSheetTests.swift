#if os(macOS)
  import AuroraInstallerUXCore
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class ConfirmationSheetTests: XCTestCase {
    func testReturnPressesTheActionOnlyWhenItIsNotDestructive() {
      let plain = ConfirmationSheet(
        title: "t", message: "m", action: "a", onConfirm: {}, onCancel: {})
      XCTAssertFalse(plain.destructive)
      XCTAssertEqual(plain.returnKeyChoice, .action)

      let destructive = ConfirmationSheet(
        title: "t", message: "m", action: "a", destructive: true, onConfirm: {}, onCancel: {})
      XCTAssertEqual(destructive.returnKeyChoice, .cancel)
    }

    func testStartOverIsDestructiveSoReturnCancels() {
      let sheet = ConfirmationSheet.startOver(onConfirm: {}, onCancel: {})
      XCTAssertTrue(sheet.destructive)
      XCTAssertEqual(sheet.returnKeyChoice, .cancel)
      XCTAssertEqual(sheet.title, PlainLanguage.startOverConfirmationTitle)
      XCTAssertEqual(sheet.action, PlainLanguage.startOverConfirmationAction)
    }

    func testInstallAndBootLoaderUpdateShareOneShutDownConfirmation() {
      let install = ConfirmationSheet.shutDown(
        volumeName: "Aurora Fedora Remix", onConfirm: {}, onCancel: {})
      let update = ConfirmationSheet.shutDown(
        updatingBootLoader: true, onConfirm: {}, onCancel: {})
      for sheet in [install, update] {
        XCTAssertFalse(sheet.destructive)
        XCTAssertEqual(sheet.returnKeyChoice, .action)
        XCTAssertEqual(sheet.title, PlainLanguage.shutdownConfirmationTitle)
        XCTAssertEqual(sheet.action, PlainLanguage.shutdownConfirmationAction)
      }
      XCTAssertEqual(
        install.message, PlainLanguage.shutdownConfirmationBody(volumeName: "Aurora Fedora Remix"))
      XCTAssertEqual(update.message, PlainLanguage.bootLoaderShutdownBody)
    }

    func testTheRecoveryHandoffNamesThePreparationItsActionRuns() {
      let handoff = ConfirmationSheet.shutDown(
        volumeName: "Aurora Fedora Remix",
        action: PlainLanguage.prepareAndShutDownConfirmationAction, onConfirm: {}, onCancel: {})
      XCTAssertEqual(handoff.action, "Prepare and Shut Down Now")
      XCTAssertEqual(handoff.returnKeyChoice, .action)
      XCTAssertEqual(
        handoff.message, PlainLanguage.shutdownConfirmationBody(volumeName: "Aurora Fedora Remix"))
    }

    func testTheButtonThatOpensTheConfirmationEndsInAnEllipsis() {
      XCTAssertEqual(PlainLanguage.recoveryShutDown, "Shut Down…")
      XCTAssertEqual(PlainLanguage.shutdownConfirmationAction, "Shut Down")
    }
  }
#endif
