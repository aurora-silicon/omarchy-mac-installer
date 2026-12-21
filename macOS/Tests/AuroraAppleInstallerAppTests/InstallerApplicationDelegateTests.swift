import AppKit
import XCTest

@testable import AuroraAppleInstallerApp

@MainActor
final class InstallerApplicationDelegateTests: XCTestCase {
  private func resetDelegateFlags() {
    InstallerApplicationDelegate.installationInProgress = false
    InstallerApplicationDelegate.removalInProgress = false
    InstallerApplicationDelegate.confirmedExitDuringInstall = false
  }

  func testApplicationShouldTerminatePromptsDuringInstallAndHonorsChoice() {
    defer { resetDelegateFlags() }
    resetDelegateFlags()

    let delegate = InstallerApplicationDelegate()
    var prompts = [ActiveInstallExitAction]()
    var allowExit = false
    delegate.confirmActiveInstallExit = { action in
      prompts.append(action)
      return allowExit
    }

    // Idle: terminates immediately without prompting.
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
    XCTAssertTrue(prompts.isEmpty)

    // Active install + user chooses Keep Open: cancels termination.
    InstallerApplicationDelegate.installationInProgress = true
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
    XCTAssertEqual(prompts, [.quit])
    XCTAssertFalse(InstallerApplicationDelegate.confirmedExitDuringInstall)

    // Active install + user chooses Quit Anyway: terminates cleanly while helper continues.
    allowExit = true
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
    XCTAssertEqual(prompts, [.quit, .quit])
    XCTAssertTrue(InstallerApplicationDelegate.confirmedExitDuringInstall)

    // Removal in progress still refuses unconditionally without prompting.
    InstallerApplicationDelegate.installationInProgress = false
    InstallerApplicationDelegate.removalInProgress = true
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
    XCTAssertEqual(prompts, [.quit, .quit])
  }

  func testApplicationShouldTerminateAfterLastWindowClosedRequiresConfirmationWhileInstalling() {
    defer { resetDelegateFlags() }
    resetDelegateFlags()

    let delegate = InstallerApplicationDelegate()
    XCTAssertTrue(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))

    InstallerApplicationDelegate.installationInProgress = true
    XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))

    // Confirmed window close permits the GUI app to exit while the helper keeps running.
    InstallerApplicationDelegate.confirmedExitDuringInstall = true
    XCTAssertTrue(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))

    // Ending installation resets the confirmation latch.
    InstallerApplicationDelegate.installationInProgress = false
    XCTAssertFalse(InstallerApplicationDelegate.confirmedExitDuringInstall)

    InstallerApplicationDelegate.removalInProgress = true
    XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
  }

  func testWindowShouldClosePromptsDuringInstallAndDoesNotDoublePromptOnQuit() {
    defer { resetDelegateFlags() }
    resetDelegateFlags()

    let delegate = InstallerApplicationDelegate()
    var prompts = [ActiveInstallExitAction]()
    var allowClose = false
    delegate.confirmActiveInstallExit = { action in
      prompts.append(action)
      return allowClose
    }

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    let wrapped = RecordingWindowDelegate()
    window.delegate = wrapped
    delegate.attachCloseGuard(to: window)
    guard let closeGuard = window.delegate else {
      return XCTFail("Expected a close guard delegate on the window")
    }

    // Active install + user clicks Keep Open: refuses close without calling wrapped delegate.
    InstallerApplicationDelegate.installationInProgress = true
    XCTAssertFalse(closeGuard.windowShouldClose?(window) ?? true)
    XCTAssertEqual(prompts, [.closeWindow])
    XCTAssertEqual(wrapped.shouldCloseCalls, 0)

    // Active install + user clicks Close Window: allows close and subsequent terminate without a second prompt.
    allowClose = true
    XCTAssertTrue(closeGuard.windowShouldClose?(window) ?? false)
    XCTAssertEqual(prompts, [.closeWindow, .closeWindow])
    XCTAssertEqual(wrapped.shouldCloseCalls, 1)
    XCTAssertTrue(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
    XCTAssertEqual(prompts, [.closeWindow, .closeWindow])

    // Removal in progress refuses unconditionally without prompting.
    InstallerApplicationDelegate.installationInProgress = false
    InstallerApplicationDelegate.removalInProgress = true
    XCTAssertFalse(closeGuard.windowShouldClose?(window) ?? true)
    XCTAssertEqual(prompts, [.closeWindow, .closeWindow])
    XCTAssertEqual(wrapped.shouldCloseCalls, 1)

    // Idle: delegates directly to wrapped window delegate.
    InstallerApplicationDelegate.removalInProgress = false
    XCTAssertTrue(closeGuard.windowShouldClose?(window) ?? false)
    XCTAssertEqual(wrapped.shouldCloseCalls, 2)

    wrapped.allowClose = false
    XCTAssertFalse(closeGuard.windowShouldClose?(window) ?? true)
    XCTAssertEqual(wrapped.shouldCloseCalls, 3)
  }

  func testVetoedWindowCloseDuringInstallDoesNotSuppressLaterQuitPrompt() {
    defer { resetDelegateFlags() }
    resetDelegateFlags()

    let delegate = InstallerApplicationDelegate()
    var prompts = [ActiveInstallExitAction]()
    var allowExit = true
    delegate.confirmActiveInstallExit = { action in
      prompts.append(action)
      return allowExit
    }

    let window = NSWindow(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    let wrapped = RecordingWindowDelegate()
    wrapped.allowClose = false
    window.delegate = wrapped
    delegate.attachCloseGuard(to: window)
    guard let closeGuard = window.delegate else {
      return XCTFail("Expected a close guard delegate on the window")
    }

    // User confirms Close Window during an active install, but the wrapped delegate vetoes it.
    InstallerApplicationDelegate.installationInProgress = true
    XCTAssertFalse(closeGuard.windowShouldClose?(window) ?? true)
    XCTAssertEqual(prompts, [.closeWindow])
    XCTAssertEqual(wrapped.shouldCloseCalls, 1)
    XCTAssertFalse(InstallerApplicationDelegate.confirmedExitDuringInstall)
    XCTAssertFalse(delegate.applicationShouldTerminateAfterLastWindowClosed(NSApplication.shared))

    // Because the window did not close, a later Cmd-Q must still prompt rather than silently quitting.
    allowExit = false
    XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateCancel)
    XCTAssertEqual(prompts, [.closeWindow, .quit])
    XCTAssertFalse(InstallerApplicationDelegate.confirmedExitDuringInstall)
  }
}

@MainActor
private final class RecordingWindowDelegate: NSObject, NSWindowDelegate {
  var allowClose = true
  private(set) var shouldCloseCalls = 0

  func windowShouldClose(_ sender: NSWindow) -> Bool {
    shouldCloseCalls += 1
    return allowClose
  }
}
