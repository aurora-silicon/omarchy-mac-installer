#if os(macOS)
  import Carbon.HIToolbox
  import XCTest
  @testable import AuroraAppleInstallerApp

  final class KeyboardLayoutTests: XCTestCase {
    func testAKeymapReadOnAnExternalANSIKeyboardIsNotHandedToABuiltInISOOne() {
      XCTAssertFalse(keymapFitsFirstBoot(lastTyped: .ansi, firstBoot: .builtIn(.iso)))
      XCTAssertFalse(keymapFitsFirstBoot(lastTyped: .iso, firstBoot: .builtIn(.ansi)))
    }

    func testANSIAndJISKeyboardsAreNotInterchangeable() {
      XCTAssertFalse(keymapFitsFirstBoot(lastTyped: .ansi, firstBoot: .builtIn(.jis)))
      XCTAssertFalse(keymapFitsFirstBoot(lastTyped: .jis, firstBoot: .builtIn(.ansi)))
    }

    func testABuiltInKeyboardOfUnknownGeometryGetsNoKeymap() {
      for lastTyped in [KeyGeometry.ansi, .iso, .jis] {
        XCTAssertFalse(keymapFitsFirstBoot(lastTyped: lastTyped, firstBoot: .unknown))
      }
    }

    func testAKeymapFitsTheSameGeometryOrAMacWithoutABuiltInKeyboard() {
      for geometry in [KeyGeometry.ansi, .iso, .jis] {
        XCTAssertTrue(keymapFitsFirstBoot(lastTyped: geometry, firstBoot: .builtIn(geometry)))
        XCTAssertTrue(keymapFitsFirstBoot(lastTyped: geometry, firstBoot: .external))
      }
    }

    func testGeometriesFollowHIDCountryCodesAndMacOSLayoutTypes() {
      XCTAssertEqual(KeyGeometry(countryCode: 13), .iso)
      XCTAssertEqual(KeyGeometry(countryCode: 15), .jis)
      XCTAssertEqual(KeyGeometry(countryCode: 33), .ansi)
      // Not supported, a national code, reserved.
      for code in [0, 9, 36, 255] {
        XCTAssertNil(KeyGeometry(countryCode: code), "\(code)")
      }
      XCTAssertEqual(KeyGeometry(layoutType: PhysicalKeyboardLayoutType(kKeyboardISO)), .iso)
      XCTAssertEqual(KeyGeometry(layoutType: PhysicalKeyboardLayoutType(kKeyboardJIS)), .jis)
      XCTAssertEqual(KeyGeometry(layoutType: PhysicalKeyboardLayoutType(kKeyboardANSI)), .ansi)
      XCTAssertNil(KeyGeometry(layoutType: PhysicalKeyboardLayoutType(kKeyboardUnknown)))
    }
  }
#endif
