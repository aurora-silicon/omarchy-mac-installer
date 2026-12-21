#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import XCTest

  final class DeveloperModesTests: XCTestCase {
    func testDeveloperInstallModeFlagsMatchDesignContract() {
      XCTAssertTrue(DeveloperInstallMode.proxyOnly.writesAuraProxyMarker)
      XCTAssertFalse(DeveloperInstallMode.proxyOnly.installsStage2)
      XCTAssertFalse(DeveloperInstallMode.proxyOnly.installsLinuxRoot)
      XCTAssertTrue(DeveloperInstallMode.proxyOnly.permitsHostProxy)

      XCTAssertTrue(DeveloperInstallMode.chainload.writesAuraProxyMarker)
      XCTAssertTrue(DeveloperInstallMode.chainload.installsStage2)
      XCTAssertFalse(DeveloperInstallMode.chainload.installsLinuxRoot)

      XCTAssertTrue(DeveloperInstallMode.installWithProxyMarker.writesAuraProxyMarker)
      XCTAssertTrue(DeveloperInstallMode.installWithProxyMarker.installsStage2)
      XCTAssertTrue(DeveloperInstallMode.installWithProxyMarker.installsLinuxRoot)
    }

    func testDeveloperModeParsesCLIFlagsAndStubName() {
      XCTAssertEqual(
        DeveloperMode.installModeArgument(["app", "--proxy-marker"]), .installWithProxyMarker)
      XCTAssertNil(DeveloperMode.installModeArgument(["app", "--proxy"]))
      XCTAssertNil(DeveloperMode.installModeArgument(["app", "--chainload"]))
      XCTAssertNil(DeveloperMode.installModeArgument(["app"]))

      XCTAssertEqual(
        DeveloperMode.stubNameArgument(["app", "--stub-name", "Aurora Dev 27"]),
        "Aurora Dev 27")
      XCTAssertEqual(
        DeveloperMode.stubNameArgument(["app", "--stub-name=MyStub"]), "MyStub")
      XCTAssertNil(DeveloperMode.stubNameArgument(["app", "--stub-name", "bad/name"]))
      XCTAssertNil(DeveloperMode.stubNameArgument(["app", "--stub-name", ""]))
      XCTAssertEqual(DeveloperStubLayout.defaultStubName, "Aurora Developer")
    }

    func testLeavingDeveloperModeClearsInstallModeAndStubName() {
      let dev = DeveloperMode()
      dev.isOn = true
      dev.installMode = .chainload
      dev.stubName = "Custom Dev"
      XCTAssertEqual(dev.installMode, .chainload)
      XCTAssertEqual(dev.stubName, "Custom Dev")

      dev.isOn = false
      XCTAssertNil(dev.installMode)
      XCTAssertNil(dev.stubName)
    }
  }
#endif
