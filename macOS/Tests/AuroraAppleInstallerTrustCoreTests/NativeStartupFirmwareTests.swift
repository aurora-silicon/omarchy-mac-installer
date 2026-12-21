#if os(macOS)
  import AuroraFirmware
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class NativeStartupFirmwareTests: XCTestCase {
    private static let build = "26B123"
    private static let manifest = Data("fixture manifest".utf8)

    private func policy(models: [String]?) throws -> NativeInspectionPolicy {
      var object =
        try JSONSerialization.jsonObject(with: Data(NativeInspectionPolicySource.json.utf8))
        as! [String: Any]
      var entries = object["firmware"] as! [[String: Any]]
      let index = try XCTUnwrap(
        entries.firstIndex { ($0["pin"] as? [String: Any])?["build"] as? String == Self.build })
      entries[index]["models"] = models ?? NSNull()
      object["firmware"] = entries
      return try JSONDecoder().decode(
        NativeInspectionPolicy.self, from: JSONSerialization.data(withJSONObject: object))
    }

    private func choose(
      _ device: String, _ hardware: NativeInspectionHardware, policy: NativeInspectionPolicy,
      supported: [String]? = nil
    ) throws -> NativeFirmwareSelection {
      var template: [String: Any] = [
        "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
        "partitions": [["size": "1GiB"]],
      ]
      if let supported { template["supported_fw"] = supported }
      return try NativeFirmwareSelection.choose(
        deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: hardware),
        metadata: NativeInstallationMetadata(
          data: JSONSerialization.data(withJSONObject: ["os_list": [template]])),
        policy: policy)
    }

    /// An M2 MacBook Air on macOS 27.2 (26B123).
    private let air272 = NativeInspectionHardware(
      chipID: 0x8112, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
      recoveryVersion: "26.2.123.0.0,0")

    // MARK: Policy

    func testTheSealedPinNamesTheUniversal26B123ImageAndItsExperimentalBoards() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let pinned = sealed.firmware.filter { $0.pin != nil }
      XCTAssertEqual(pinned.map { $0.pin?.build }, ["25G83", Self.build])
      let entry = try XCTUnwrap(pinned.first { $0.pin?.build == Self.build })
      XCTAssertEqual(entry.version, "27.2")
      XCTAssertEqual(entry.pin?.build, Self.build)
      XCTAssertEqual(entry.pin?.sourceBytes, 25_595_669_503)
      XCTAssertEqual(
        entry.sourceURL,
        "https://updates.cdn-apple.com/2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d/"
          + "UniversalMac_27.2_26B123_Restore.ipsw")
      XCTAssertEqual(entry.minimumBoot, "mBoot-20457.41.3")
      XCTAssertEqual(entry.minimumMacOS, "27.2")
      XCTAssertEqual(
        entry.models,
        [
          "j180d", "j274", "j293", "j313", "j314c", "j314s", "j316c", "j316s", "j375c", "j375d",
          "j413", "j414c", "j414s", "j415", "j416c", "j416s", "j433", "j434", "j456", "j457",
          "j473", "j474s", "j475c", "j475d", "j493", "j504", "j514c", "j514m", "j514s", "j516c",
          "j516m", "j516s", "j575c", "j575d", "j604", "j613", "j614c", "j614s", "j615", "j616c",
          "j616s", "j623", "j624", "j700", "j704", "j713", "j714c", "j714s", "j715", "j716c",
          "j716s", "j773g", "j773s", "j775c", "j775d", "j813", "j815", "j873g", "j873s",
        ])
      // It is last, so it wins wherever a board qualifies for it.
      XCTAssertEqual(sealed.firmware.last?.pin?.build, Self.build)
      let m2Pro272 = NativeInspectionHardware(
        chipID: 0x6020, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      XCTAssertEqual(try choose("apple,j414s", m2Pro272, policy: sealed).pin?.build, Self.build)
    }

    func testJ613TakesThePinned25G83StubOnMacOS26AndHonorsOlderReleases() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let entry = try XCTUnwrap(sealed.firmware.first { $0.pin?.build == "25G83" })
      XCTAssertEqual(entry.version, "26.6.2")
      XCTAssertEqual(entry.models, ["j613"])
      XCTAssertEqual(entry.pin?.sourceBytes, 19_772_231_540)
      for (boot, macOS, recovery) in [
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
        ("mBoot-20457.41.3", "27.2", "26.2.123.0.0,0"),
      ] {
        let j613 = NativeInspectionHardware(
          chipID: 0x8122, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertTrue(sealed.supports("apple,j613", hardware: j613), macOS)
        let selection = try choose("apple,j613", j613, policy: sealed, supported: ["26.6.2"])
        XCTAssertEqual(selection.version, "26.6.2", macOS)
        XCTAssertEqual(selection.pin?.build, "25G83", macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_26.6.2_25G83_Restore.ipsw", macOS)
        // A release that restricts supported_fw to 14.8.3 keeps 14.8.3.
        XCTAssertEqual(
          try choose("apple,j613", j613, policy: sealed, supported: ["14.8.3"]).version, "14.8.3",
          macOS)
      }
      // Older release metadata still restricts the offered firmware.
      for (boot, macOS, recovery) in [
        ("iBoot-10151.140.19", "14.8.3", "23.10.220.0.0,0"),
        ("iBoot-11881.1.1", "15.1", "24.1.0.0.0,0"),
        ("mBoot-18000.120.36", "26.5.1", "25.6.80.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x8122, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j613", older, policy: sealed)) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
        let selection = try choose("apple,j613", older, policy: sealed, supported: ["14.8.3"])
        XCTAssertEqual(selection.version, "14.8.3", macOS)
        XCTAssertNil(selection.pin, macOS)
        XCTAssertEqual(selection.stubBytes, 2_499_805_184, macOS)
      }
    }

    func testJ313TakesThePinned26B123StubOnMacOS272AndHonorsOlderReleases() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j313 = NativeInspectionHardware(
          chipID: 0x8103, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j313", hardware: j313), macOS)
        let selection = try choose("apple,j313", j313, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw", macOS)
        // A release that restricts supported_fw to 13.5 keeps 13.5.
        XCTAssertEqual(
          try choose("apple,j313", j313, policy: sealed, supported: ["13.5"]).version, "13.5",
          macOS)
      }
      // Older release metadata still restricts the offered firmware.
      for (boot, macOS, recovery) in [
        ("iBoot-8422.141.2", "13.5", "22.7.74.0.0,0"),
        ("iBoot-11881.1.1", "15.1", "24.1.0.0.0,0"),
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x8103, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j313", older, policy: sealed)) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
        let selection = try choose("apple,j313", older, policy: sealed, supported: ["13.5"])
        XCTAssertEqual(selection.version, "13.5", macOS)
        XCTAssertNil(selection.pin, macOS)
        XCTAssertEqual(selection.stubBytes, 2_499_805_184, macOS)
      }
    }

    func testJ274TakesThePinned26B123StubOnMacOS272AndHonorsOlderReleases() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j274 = NativeInspectionHardware(
          chipID: 0x8103, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j274", hardware: j274), macOS)
        let selection = try choose("apple,j274", j274, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw", macOS)
        // A release that restricts supported_fw to 13.5 keeps 13.5.
        XCTAssertEqual(
          try choose("apple,j274", j274, policy: sealed, supported: ["13.5"]).version, "13.5",
          macOS)
      }
      // Older release metadata still restricts the offered firmware.
      for (boot, macOS, recovery) in [
        ("iBoot-8422.141.2", "13.5", "22.7.74.0.0,0"),
        ("iBoot-11881.1.1", "15.1", "24.1.0.0.0,0"),
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x8103, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j274", older, policy: sealed)) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
        let selection = try choose("apple,j274", older, policy: sealed, supported: ["13.5"])
        XCTAssertEqual(selection.version, "13.5", macOS)
        XCTAssertNil(selection.pin, macOS)
        XCTAssertEqual(selection.stubBytes, 2_499_805_184, macOS)
      }
    }

    /// A 15-inch M3 MacBook Air on macOS 26.6.2.
    private let j615On2662 = NativeInspectionHardware(
      chipID: 0x8122, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
      recoveryVersion: "25.7.83.0.0,0")

    func testAdmittedBoardsOnMacOS272TakeTheSealedPin() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      // 15-inch M3 Air and 13-inch M4 Air, which boot on the 26B123 stub.
      for (board, chip): (String, UInt64) in [("apple,j615", 0x8122), ("apple,j713", 0x8132)] {
        for (macOS, recovery) in [("27.2", "26.2.123.0.0,0"), ("27.2.1", "26.2.131.0.0,0")] {
          let mac = NativeInspectionHardware(
            chipID: chip, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
            recoveryVersion: recovery)
          let selection = try choose(board, mac, policy: sealed)
          XCTAssertEqual(selection.version, "27.2", board)
          XCTAssertEqual(selection.pin?.build, Self.build, board)
          XCTAssertEqual(selection.stubBytes, 5_999_951_872, board)
          XCTAssertEqual(
            selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw", board)
        }
      }
    }

    func testAnAdmittedBoardBelowTheFloorIsToldToUpdateMacOSFirst() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      func assertUpdate(
        _ board: String, _ hardware: NativeInspectionHardware, supported: [String]? = nil,
        line: UInt = #line
      ) {
        XCTAssertThrowsError(
          try choose(board, hardware, policy: sealed, supported: supported), line: line
        ) {
          XCTAssertEqual(
            $0 as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"),
            board, line: line)
        }
      }
      // An older macOS needs an update before it can install the default stub.
      assertUpdate("apple,j615", j615On2662)
      // A release that deliberately excludes 27.2 keeps its older choice.
      XCTAssertEqual(
        try choose("apple,j615", j615On2662, policy: sealed, supported: ["14.8.3"]).version,
        "14.8.3")
      // A release that lists 27.2 among others still asks the owner to update.
      assertUpdate("apple,j615", j615On2662, supported: ["14.8.3", "26.6.2", "27.2"])
      // macOS 27.2 without the 27.2 system firmware is still below the floor,
      // but updating to the macOS it runs can't help: it is told the system
      // firmware is short, not handed an older stub.
      XCTAssertThrowsError(
        try choose(
          "apple,j615",
          NativeInspectionHardware(
            chipID: 0x8122, bootVersion: "mBoot-18000.161.10", macOSVersion: "27.2",
            recoveryVersion: "26.2.123.0.0,0"), policy: sealed)
      ) {
        XCTAssertEqual(
          $0 as? NativeFirmwareSelectionError,
          .firmwareBelowRelease(
            NativeFirmwareShortfall(
              version: "27.2", check: .boot, detected: "mBoot-18000.161.10",
              required: "mBoot-20457.41.3")))
      }
      // An Air on 27.2 with an older Recovery is told Recovery is short.
      XCTAssertThrowsError(
        try choose(
          "apple,j713",
          NativeInspectionHardware(
            chipID: 0x8132, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
            recoveryVersion: "26.2.119.0.0,0"), policy: sealed)
      ) {
        XCTAssertEqual(
          $0 as? NativeFirmwareSelectionError,
          .firmwareBelowRelease(
            NativeFirmwareShortfall(
              version: "27.2", check: .recovery, detected: "26.2.119.0.0,0",
              required: "26.2.123.0.0,0")))
      }
      assertUpdate(
        "apple,j713",
        NativeInspectionHardware(
          chipID: 0x8132, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
          recoveryVersion: "25.7.83.0.0,0"))
      assertUpdate(
        "apple,j615",
        NativeInspectionHardware(
          chipID: 0x8122, bootVersion: "iBoot-11881.1.1", macOSVersion: "15.1",
          recoveryVersion: "24.1.0.0.0,0"))
    }

    func testAPinnedDefaultBoardInspectsAsItsPreservedFlowsRevalidate() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]],
            ]
          ]
        ]))
      let j615On1483 = NativeInspectionHardware(
        chipID: 0x8122, bootVersion: "iBoot-10151.140.19", macOSVersion: "14.8.3",
        recoveryVersion: "23.10.220.0.0,0")
      let j615On272 = NativeInspectionHardware(
        chipID: 0x8122, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      for hardware in [j615On1483, j615On2662, j615On272] {
        let mac = hardware.macOSVersion ?? ""
        // Reset and Update Boot Loader revalidate with the preserved choice;
        // inspection must size the same stub or the inventory digest differs.
        let preserved = try NativeFirmwareSelection.chooseForPreservedInstall(
          deviceIdentifier: "apple,j615",
          facts: .init(deviceIdentifier: "apple,j615", hardware: hardware),
          metadata: metadata, policy: sealed)
        XCTAssertEqual(
          try sealed.stubBytes("apple,j615", hardware: hardware, metadata: metadata),
          preserved.stubBytes, mac)
      }
      XCTAssertEqual(
        try sealed.stubBytes("apple,j615", hardware: j615On1483, metadata: metadata),
        2_499_805_184)
      XCTAssertEqual(
        try sealed.stubBytes("apple,j615", hardware: j615On272, metadata: metadata),
        5_999_951_872)
    }

    func testJ514sTakesThePinned26B123StubOnMacOS272AndHonorsOlderReleases() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j514s = NativeInspectionHardware(
          chipID: 0x6030, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j514s", hardware: j514s), macOS)
        let selection = try choose("apple,j514s", j514s, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw", macOS)
        // A release that restricts supported_fw to 14.8.3 keeps 14.8.3.
        XCTAssertEqual(
          try choose("apple,j514s", j514s, policy: sealed, supported: ["14.8.3"]).version, "14.8.3",
          macOS)
      }
      // Older release metadata still restricts the offered firmware.
      for (boot, macOS, recovery) in [
        ("iBoot-10151.140.19", "14.8.3", "23.10.220.0.0,0"),
        ("iBoot-11881.1.1", "15.1", "24.1.0.0.0,0"),
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x6030, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j514s", older, policy: sealed)) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
        let selection = try choose("apple,j514s", older, policy: sealed, supported: ["14.8.3"])
        XCTAssertEqual(selection.version, "14.8.3", macOS)
        XCTAssertNil(selection.pin, macOS)
        XCTAssertEqual(selection.stubBytes, 2_499_805_184, macOS)
      }
    }

    func testJ773gTakesThePinned26B123StubAndAsksOlderMacOSToUpdate() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j773g = NativeInspectionHardware(
          chipID: 0x8132, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j773g", hardware: j773g), macOS)
        let selection = try choose("apple,j773g", j773g, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw", macOS)
      }
      // A fresh install below macOS 27.2 is asked to update macOS first.
      for (boot, macOS, recovery) in [
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
        ("mBoot-20457.1.29", "27.0", "26.1.428.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x8132, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j773g", older, policy: sealed), macOS) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
      }
      // An existing J773g install on macOS 26.6.2 keeps its 26.6.2 stub for Reset and Update Boot
      // Loader.
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]],
            ]
          ]
        ]))
      let installed = NativeInspectionHardware(
        chipID: 0x8132, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
        recoveryVersion: "25.7.83.0.0,0")
      let preserved = try NativeFirmwareSelection.chooseForPreservedInstall(
        deviceIdentifier: "apple,j773g",
        facts: .init(deviceIdentifier: "apple,j773g", hardware: installed),
        metadata: metadata, policy: sealed)
      XCTAssertEqual(preserved.version, "26.6.2")
      XCTAssertEqual(
        try sealed.stubBytes("apple,j773g", hardware: installed, metadata: metadata),
        preserved.stubBytes)
      let m4272 = NativeInspectionHardware(
        chipID: 0x8132, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      for device in ["apple,j604", "apple,j623", "apple,j624", "apple,j715"] {
        XCTAssertEqual(try choose(device, m4272, policy: sealed).pin?.build, Self.build, device)
      }
    }

    func testJ616sTakesThePinned26B123StubAndAsksOlderMacOSToUpdate() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j616s = NativeInspectionHardware(
          chipID: 0x6040, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j616s", hardware: j616s), macOS)
        let selection = try choose("apple,j616s", j616s, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw", macOS)
      }
      // A fresh install below macOS 27.2 is asked to update macOS first.
      for (boot, macOS, recovery) in [
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
        ("mBoot-20457.1.29", "27.0", "26.1.428.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x6040, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j616s", older, policy: sealed), macOS) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
      }
      // An existing J616s install on macOS 26.6.2 keeps its 26.6.2 stub for Reset and Update Boot
      // Loader.
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]],
            ]
          ]
        ]))
      let installed = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
        recoveryVersion: "25.7.83.0.0,0")
      let preserved = try NativeFirmwareSelection.chooseForPreservedInstall(
        deviceIdentifier: "apple,j616s",
        facts: .init(deviceIdentifier: "apple,j616s", hardware: installed),
        metadata: metadata, policy: sealed)
      XCTAssertEqual(preserved.version, "26.6.2")
      XCTAssertEqual(
        try sealed.stubBytes("apple,j616s", hardware: installed, metadata: metadata),
        preserved.stubBytes)
      let m4Pro272 = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      for device in ["apple,j614s", "apple,j773s"] {
        XCTAssertEqual(try choose(device, m4Pro272, policy: sealed).pin?.build, Self.build, device)
      }
    }

    func testT8112BoardsTakeThePinned26B123StubAndAskOlderMacOSToUpdate() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for board in ["j413", "j415", "j473", "j493"] {
        let device = "apple," + board
        for macOS in ["27.2", "27.2.1"] {
          let m2 = NativeInspectionHardware(
            chipID: 0x8112, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
            recoveryVersion: "26.2.123.0.0,0")
          XCTAssertTrue(sealed.supports(device, hardware: m2), "\(board) \(macOS)")
          let selection = try choose(device, m2, policy: sealed)
          XCTAssertEqual(selection.version, "27.2", "\(board) \(macOS)")
          XCTAssertEqual(selection.pin?.build, Self.build, "\(board) \(macOS)")
          XCTAssertEqual(selection.stubBytes, 5_999_951_872, "\(board) \(macOS)")
          XCTAssertEqual(
            selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw",
            "\(board) \(macOS)")
        }
        for (boot, macOS, recovery) in [
          ("iBoot-8422.141.2", "13.5", "22.7.74.0.0,0"),
          ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
          ("mBoot-20457.1.29", "27.0", "26.1.428.0.0,0"),
          ("mBoot-20457.41.3", "27.1", "26.2.123.0.0,0"),
        ] {
          let older = NativeInspectionHardware(
            chipID: 0x8112, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
          XCTAssertThrowsError(try choose(device, older, policy: sealed), "\(board) \(macOS)") {
            error in
            XCTAssertEqual(
              error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"),
              "\(board) \(macOS)")
          }
        }
      }
      for (board, chip) in [
        ("j414s", 0x6020 as UInt64), ("j416s", 0x6020), ("j474s", 0x6020),
        ("j414c", 0x6021), ("j475c", 0x6021), ("j475d", 0x6022), ("j180d", 0x6022),
      ] {
        let t602x = NativeInspectionHardware(
          chipID: chip, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertEqual(
          try choose("apple," + board, t602x, policy: sealed).pin?.build, Self.build, board)
      }
    }

    func testPreservedInstallKeepsExisting135AdmissionBelowMacOS272() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]],
            ]
          ]
        ]))
      for board in ["j413", "j473"] {
        let device = "apple," + board
        for (boot, macOS, recovery) in [
          ("iBoot-8422.141.2", "13.5", "22.7.74.0.0,0"),
          ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
          ("mBoot-20457.41.3", "27.1", "26.2.123.0.0,0"),
        ] {
          let older = NativeInspectionHardware(
            chipID: 0x8112, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
          let preserved = try NativeFirmwareSelection.chooseForPreservedInstall(
            deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: older),
            metadata: metadata, policy: sealed)
          XCTAssertEqual(preserved.version, "13.5", "\(board) \(macOS)")
          XCTAssertEqual(preserved.stubBytes, 2_499_805_184, "\(board) \(macOS)")
          XCTAssertEqual(
            try sealed.stubBytes(device, hardware: older, metadata: metadata),
            preserved.stubBytes, "\(board) \(macOS)")
        }
        let current = NativeInspectionHardware(
          chipID: 0x8112, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
          recoveryVersion: "26.2.123.0.0,0")
        let preserved272 = try NativeFirmwareSelection.chooseForPreservedInstall(
          deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: current),
          metadata: metadata, policy: sealed)
        XCTAssertEqual(preserved272.version, "27.2", board)
        XCTAssertEqual(preserved272.stubBytes, 5_999_951_872, board)
        XCTAssertEqual(
          try sealed.stubBytes(device, hardware: current, metadata: metadata),
          preserved272.stubBytes, board)
        let tooOld = NativeInspectionHardware(
          chipID: 0x8112, bootVersion: "iBoot-7459.101.2", macOSVersion: "12.0",
          recoveryVersion: "21.1.0.0.0,0")
        XCTAssertThrowsError(
          try NativeFirmwareSelection.chooseForPreservedInstall(
            deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: tooOld),
            metadata: metadata, policy: sealed),
          board
        ) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "13.5"), board)
        }
        // A signed Reset payload whose supported_fw lists only 13.5 still
        // admits preserved Reset at 13.5 on both 27.2 and pre-27.2 hosts.
        let legacyOnlyMetadata = try NativeInstallationMetadata(
          data: JSONSerialization.data(withJSONObject: [
            "os_list": [
              [
                "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
                "partitions": [["size": "1GiB"]], "supported_fw": ["13.5"],
              ]
            ]
          ]))
        for hardware in [
          current,
          NativeInspectionHardware(
            chipID: 0x8112, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
            recoveryVersion: "25.7.83.0.0,0"),
        ] {
          let preservedLegacy = try NativeFirmwareSelection.chooseForPreservedInstall(
            deviceIdentifier: device,
            facts: .init(deviceIdentifier: device, hardware: hardware),
            metadata: legacyOnlyMetadata, policy: sealed)
          XCTAssertEqual(preservedLegacy.version, "13.5", board)
          XCTAssertEqual(preservedLegacy.stubBytes, 2_499_805_184, board)
          XCTAssertEqual(
            try sealed.stubBytes(device, hardware: hardware, metadata: legacyOnlyMetadata),
            preservedLegacy.stubBytes, board)
        }
        let unsupportedMetadata = try NativeInstallationMetadata(
          data: JSONSerialization.data(withJSONObject: [
            "os_list": [
              [
                "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
                "partitions": [["size": "1GiB"]], "supported_fw": ["12.0"],
              ]
            ]
          ]))
        XCTAssertThrowsError(
          try NativeFirmwareSelection.chooseForPreservedInstall(
            deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: current),
            metadata: unsupportedMetadata, policy: sealed),
          board
        ) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .noCompatibleFirmware, board)
        }
      }
    }

    func testBootFirmwareComparesByNumberWhateverTheLoaderIsCalled() throws {
      typealias V = NativeInspectionPolicy.Version
      XCTAssertTrue(try V.bootAtLeast("iBoot-20457.41.3", "mBoot-20457.41.3"))
      XCTAssertTrue(try V.bootAtLeast("mBoot-20457.41.3", "iBoot-13822.120.5"))
      XCTAssertFalse(try V.bootAtLeast("mBoot-18000.161.10", "iBoot-20457.1.29"))
      XCTAssertTrue(try V.bootAtLeast("20457.41.3", "mBoot-20457.41.3"))
      XCTAssertFalse(try V.bootAtLeast("iBoot-20457.41.2", "mBoot-20457.41.3"))
      for bad in ["", "mBoot-", "iBoot-20457.x", "mBoot-20457..3", "Boot-1-2"] {
        XCTAssertThrowsError(try V.bootAtLeast(bad, "mBoot-1"), bad)
      }
    }

    /// A 14-inch M5 Pro on macOS 27.2 / 27.2.1 (system firmware 20457.41.3) takes
    /// the 26B123 pin whichever loader name /chosen reports, and asks older macOS
    /// to update.
    func testAnM5ProOn272TakesThe272PinWhicheverLoaderName() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for (boot, macOS, recovery) in [
        ("mBoot-20457.41.3", "27.2", "26.2.123.0.0,0"),
        ("iBoot-20457.41.3", "27.2", "26.2.123.0.0,0"),
        ("mBoot-20457.41.3", "27.2.1", "26.2.131.0.0,0"),
      ] {
        let m5Pro = NativeInspectionHardware(
          chipID: 0x6050, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        let selection = try choose("apple,j714s", m5Pro, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", "\(boot) \(macOS)")
        XCTAssertEqual(selection.pin?.build, Self.build, "\(boot) \(macOS)")
      }
      for (boot, macOS, recovery) in [
        ("mBoot-20457.1.29", "27.0.1", "26.1.434.0.0,0"),
        ("mBoot-20457.41.3", "27.1", "26.2.123.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x6050, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j714s", older, policy: sealed)) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"),
            "\(boot) \(macOS)")
        }
      }
    }

    /// Apple writes a 27.2 device build's Recovery as build, then variant:
    /// 26B8125 is 26.2.125.8.0,0, as its restore image's RestoreVersion.plist
    /// says, and a Mac's own SFR copy uses the same form (26B8119 here). The
    /// OLED entry's minimum is in that form, so a Mac on exactly 26B8125 passes.
    func testTheOLEDEntryAdmitsItsOwnDeviceBuildRecovery() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let exact = NativeInspectionHardware(
        chipID: 0x6050, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.125.8.0,0")
      XCTAssertTrue(
        try choose("apple,k114s", exact, policy: sealed).sourceURL.lastPathComponent
          .hasSuffix("_26B8125_Restore.ipsw"))
      let entry = try XCTUnwrap(
        sealed.firmware.first { $0.sourceURL.hasSuffix("_26B8125_Restore.ipsw") })
      XCTAssertEqual(entry.minimumRecovery, "26.2.125.8.0,0")
    }

    /// A K board that reports macOS 27.2.1 and Recovery 26.2.132.8.0,0 (the
    /// form of its own 27.2.1 device build, 26B8132; selection reads only the
    /// versions, not the build) is admitted and gets the 26B8125 stub, not a
    /// 27.2.1 or generic 27.2 image.
    func testAnOLEDMacOn2721TakesThe26B8125Stub() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let updated = NativeInspectionHardware(
        chipID: 0x6050, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
        recoveryVersion: "26.2.132.8.0,0")
      for board in ["k114c", "k114s", "k116c", "k116s"] {
        XCTAssertTrue(sealed.supports("apple," + board, hardware: updated), board)
        let selection = try choose("apple," + board, updated, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", board)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B8125_Restore.ipsw", board)
      }
    }

    /// A Mac already on macOS 27.2 whose Recovery is older than its entry is
    /// told which check is short, never to update to the macOS it runs.
    func testAMacOn272WithAnOlderRecoveryIsToldWhatIsShort() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let oled = NativeInspectionHardware(
        chipID: 0x6050, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.119.8.0,0")
      XCTAssertThrowsError(try choose("apple,k114s", oled, policy: sealed)) { error in
        XCTAssertEqual(
          error as? NativeFirmwareSelectionError,
          .firmwareBelowRelease(
            NativeFirmwareShortfall(
              version: "27.2", check: .recovery, detected: "26.2.119.8.0,0",
              required: "26.2.125.8.0,0")))
      }
    }

    func testTheM5AirsTakeTheSealedPinAndAreAskedToUpdateBelow272() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for device in ["apple,j813", "apple,j815"] {
        let air = NativeInspectionHardware(
          chipID: 0x8142, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports(device, hardware: air), device)
        let selection = try choose(device, air, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", device)
        XCTAssertEqual(selection.pin?.build, Self.build, device)
        let point = NativeInspectionHardware(
          chipID: 0x8142, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertEqual(try choose(device, point, policy: sealed).pin?.build, Self.build, device)
        // The macOS floor holds by itself: 27.1 is refused even on 27.2-level
        // system firmware and Recovery.
        let newFirmware = NativeInspectionHardware(
          chipID: 0x8142, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.1",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertThrowsError(try choose(device, newFirmware, policy: sealed), device) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), device)
        }
        // On 26.6.2 through 27.1 neither gets the 26.6.2 stub: the M5 support
        // (the 27.2 ANE, AVE, GPU and display firmware) is 27.2's.
        for macOS in ["26.6.2", "27.0", "27.1"] {
          let older = NativeInspectionHardware(
            chipID: 0x8142, bootVersion: "mBoot-18000.161.10", macOSVersion: macOS,
            recoveryVersion: "25.7.83.0.0,0")
          XCTAssertThrowsError(try choose(device, older, policy: sealed), device + " " + macOS) {
            error in
            XCTAssertEqual(
              error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"),
              device + " " + macOS)
          }
        }
      }
    }

    func testJ516sTakesTheSealedPinAndIsAskedToUpdateBelow272() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j516s = NativeInspectionHardware(
          chipID: 0x6030, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j516s", hardware: j516s), macOS)
        let selection = try choose("apple,j516s", j516s, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
      }
      // Below macOS 27.2 it no longer gets the 14.8.3 stub, and the macOS floor
      // holds by itself: 27.1 is refused even on 27.2-level system firmware and
      // Recovery.
      for (boot, macOS, recovery) in [
        ("iBoot-11881.1.1", "15.1", "24.1.0.0.0,0"),
        ("mBoot-18000.120.36", "26.5.1", "25.6.80.0.0,0"),
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
        ("mBoot-20457.41.3", "27.1", "26.2.123.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x6030, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j516s", older, policy: sealed), macOS) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
      }
    }

    func testOlderConformanceHostsRequireAnUpdateBeforeFreshInstall() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      // The matrix replays these disks after a simulated host update. Also
      // check the original host versions so a silent downgrade fails here.
      let hosts: [(String, UInt64, String, String, String)] = [
        ("apple,j316s", 0x6000, "iBoot-13822.61.10", "26.2", "25.2.0.0.0,0"),
        ("apple,j575d", 0x6032, "mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
        ("apple,j700", 0x8140, "mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
      ]
      for (device, chip, boot, macOS, recovery) in hosts {
        let original = NativeInspectionHardware(
          chipID: chip, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose(device, original, policy: sealed), device) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), device)
        }
        let updated = NativeInspectionHardware(
          chipID: chip, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertEqual(try choose(device, updated, policy: sealed).pin?.build, Self.build, device)
      }
    }

    func testT6031PreservedResetKeepsTheHostCompatibleStub() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]],
            ]
          ]
        ]))
      for device in ["apple,j514c", "apple,j516c"] {
        let older = NativeInspectionHardware(
          chipID: 0x6031, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
          recoveryVersion: "25.7.83.0.0,0")
        XCTAssertThrowsError(try choose(device, older, policy: sealed), device) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), device)
        }
        let reset = try NativeFirmwareSelection.chooseForPreservedInstall(
          deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: older),
          metadata: metadata, policy: sealed)
        XCTAssertEqual(reset.version, "14.8.3", device)
        XCTAssertEqual(reset.stubBytes, 2_499_805_184, device)
        XCTAssertEqual(
          try sealed.stubBytes(device, hardware: older, metadata: metadata),
          reset.stubBytes, device)
        let current = NativeInspectionHardware(
          chipID: 0x6031, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
          recoveryVersion: "26.2.123.0.0,0")
        let reset272 = try NativeFirmwareSelection.chooseForPreservedInstall(
          deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: current),
          metadata: metadata, policy: sealed)
        XCTAssertEqual(reset272, try choose(device, current, policy: sealed), device)
        XCTAssertEqual(reset272.pin?.build, Self.build, device)
        XCTAssertEqual(reset272.stubBytes, 5_999_951_872, device)
        XCTAssertEqual(
          try sealed.stubBytes(device, hardware: current, metadata: metadata),
          reset272.stubBytes, device)
      }
    }

    func testT6031RequiresThePinned272Stub() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for device in ["apple,j514c", "apple,j516c"] {
        let hardware = NativeInspectionHardware(
          chipID: 0x6031, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports(device, hardware: hardware), device)
        let selection = try choose(device, hardware, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", device)
        XCTAssertEqual(selection.pin?.build, Self.build, device)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, device)
        let older = NativeInspectionHardware(
          chipID: 0x6031, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.1",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertThrowsError(try choose(device, older, policy: sealed), device) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), device)
        }
      }
    }

    func testJ616cTakesTheSealedPinAndIsAskedToUpdateBelow272() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j616c = NativeInspectionHardware(
          chipID: 0x6041, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j616c", hardware: j616c), macOS)
        let selection = try choose("apple,j616c", j616c, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
      }
      // Below macOS 27.2 it no longer gets the 26.6.2 stub, and the macOS floor
      // holds by itself: 27.1 is refused even on 27.2-level system firmware and
      // Recovery.
      for (boot, macOS, recovery) in [
        ("mBoot-18000.161.10", "26.6.2", "25.7.83.0.0,0"),
        ("mBoot-20457.1.29", "27.0", "26.1.428.0.0,0"),
        ("mBoot-20457.41.3", "27.1", "26.2.123.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x6041, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j616c", older, policy: sealed), macOS) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
      }
      let m4Max272 = NativeInspectionHardware(
        chipID: 0x6041, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      for device in ["apple,j614c", "apple,j575c"] {
        XCTAssertEqual(try choose(device, m4Max272, policy: sealed).pin?.build, Self.build, device)
      }
    }

    func testJ873gTakesTheSealedPinAndIsAskedToUpdateBelow272() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      for macOS in ["27.2", "27.2.1"] {
        let j873g = NativeInspectionHardware(
          chipID: 0x8152, bootVersion: "mBoot-20457.41.3", macOSVersion: macOS,
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(sealed.supports("apple,j873g", hardware: j873g), macOS)
        let selection = try choose("apple,j873g", j873g, policy: sealed)
        XCTAssertEqual(selection.version, "27.2", macOS)
        XCTAssertEqual(selection.pin?.build, Self.build, macOS)
        XCTAssertEqual(selection.stubBytes, 5_999_951_872, macOS)
      }
      // Below macOS 27.2 it no longer gets the 27.0 stub, and the macOS floor
      // holds by itself: 27.1 is refused even on 27.2-level system firmware and
      // Recovery.
      for (boot, macOS, recovery) in [
        ("mBoot-20457.1.29", "27.0", "26.1.428.0.0,0"),
        ("mBoot-20457.41.3", "27.1", "26.2.123.0.0,0"),
      ] {
        let older = NativeInspectionHardware(
          chipID: 0x8152, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery)
        XCTAssertThrowsError(try choose("apple,j873g", older, policy: sealed), macOS) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
      }
    }

    func testJ704TakesTheSealedPinAndIsAskedToUpdateBelow272() throws {
      let sealed = try NativeInspectionPolicy.sealed()
      let j704 = NativeInspectionHardware(
        chipID: 0x8142, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      XCTAssertTrue(sealed.supports("apple,j704", hardware: j704))
      let selection = try choose("apple,j704", j704, policy: sealed)
      XCTAssertEqual(selection.version, "27.2")
      XCTAssertEqual(selection.pin?.build, Self.build)
      let point = NativeInspectionHardware(
        chipID: 0x8142, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
        recoveryVersion: "26.2.123.0.0,0")
      XCTAssertEqual(try choose("apple,j704", point, policy: sealed).pin?.build, Self.build)
      // The macOS floor holds by itself: 27.1 is refused even on 27.2-level
      // system firmware and Recovery.
      let newFirmware = NativeInspectionHardware(
        chipID: 0x8142, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.1",
        recoveryVersion: "26.2.123.0.0,0")
      XCTAssertThrowsError(try choose("apple,j704", newFirmware, policy: sealed)) { error in
        XCTAssertEqual(
          error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"))
      }
      // On 26.6.2 through 27.1 it no longer gets the 26.6.2 stub: the J704 has
      // been installed only on the 27.2 stub.
      for macOS in ["26.6.2", "27.0", "27.1"] {
        let older = NativeInspectionHardware(
          chipID: 0x8142, bootVersion: "mBoot-18000.161.10", macOSVersion: macOS,
          recoveryVersion: "25.7.83.0.0,0")
        XCTAssertThrowsError(try choose("apple,j704", older, policy: sealed), macOS) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), macOS)
        }
      }
    }

    func testAQualifiedBoardOnMacOS272TakesThePinnedImage() throws {
      let qualified = try policy(models: ["j414s"])
      let m2Pro272 = NativeInspectionHardware(
        chipID: 0x6020, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      let selection = try choose("apple,j414s", m2Pro272, policy: qualified)
      XCTAssertEqual(selection.version, "27.2")
      XCTAssertEqual(selection.pin?.build, Self.build)
      XCTAssertEqual(selection.stubBytes, 5_999_951_872)
      XCTAssertEqual(
        selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw")
      // A release that lists only older firmware keeps it.
      XCTAssertEqual(
        try choose("apple,j414s", m2Pro272, policy: qualified, supported: ["13.5"]).version, "13.5")
      // The default requires an update, while a 13.5-only release retains its own choice.
      let m2Pro270 = NativeInspectionHardware(
        chipID: 0x6020, bootVersion: "mBoot-20457.1.29", macOSVersion: "27.0",
        recoveryVersion: "26.1.428.0.0,0")
      XCTAssertThrowsError(try choose("apple,j414s", m2Pro270, policy: qualified)) { error in
        XCTAssertEqual(
          error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"))
      }
      XCTAssertEqual(
        try choose("apple,j414s", m2Pro270, policy: qualified, supported: ["13.5"]).version,
        "13.5")
      // Other boards never take it.
      let pro = NativeInspectionHardware(
        chipID: 0x6000, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      XCTAssertEqual(try choose("apple,j316s", pro, policy: qualified).version, "13.5")
    }

    func testAPinMayNotAdmitEveryBoardOrAnotherFile() throws {
      // A null model list would admit every Mac; the qualification test
      // refuses it in the source, and a mismatched file name is refused here.
      var object =
        try JSONSerialization.jsonObject(with: Data(NativeInspectionPolicySource.json.utf8))
        as! [String: Any]
      var entries = object["firmware"] as! [[String: Any]]
      let index = try XCTUnwrap(
        entries.firstIndex { ($0["pin"] as? [String: Any])?["build"] as? String == Self.build })
      entries[index]["models"] = ["j413"]
      entries[index]["sourceURL"] =
        "https://updates.cdn-apple.com/2026FallFCS/c202a724-db7e-4d56-917b-110aa0226507/"
        + "UniversalMac_27.2.1_26B131_Restore.ipsw"
      object["firmware"] = entries
      let renamed = try JSONDecoder().decode(
        NativeInspectionPolicy.self, from: JSONSerialization.data(withJSONObject: object))
      XCTAssertThrowsError(try choose("apple,j413", air272, policy: renamed)) {
        XCTAssertEqual($0 as? NativeFirmwareSelectionError, .invalidSource)
      }
    }

    func testThe27_2_1ImageIsRefusedBySizeManifestAndBuild() throws {
      let pin = NativeFirmwarePin(
        build: Self.build, sourceBytes: 25_595_669_503,
        manifestSHA256: SHA256Digest(hashing: Self.manifest).rawValue)
      let selection = NativeFirmwareSelection(
        version: "27.2",
        sourceURL: URL(
          string: "https://updates.cdn-apple.com/x/UniversalMac_27.2_26B123_Restore.ipsw")!,
        stubBytes: 5_999_951_872, pin: pin)
      XCTAssertNoThrow(try selection.requirePinnedSource(bytes: 25_595_669_503))
      // 26B131's image is 25,595,954,706 bytes.
      XCTAssertThrowsError(try selection.requirePinnedSource(bytes: 25_595_954_706)) {
        XCTAssertEqual($0 as? NativeFirmwareSelectionError, .pinnedSourceMismatch(build: "26B123"))
      }
      XCTAssertNoThrow(try selection.requirePinnedManifest(Self.manifest, buildNumber: "26B123"))
      XCTAssertThrowsError(
        try selection.requirePinnedManifest(Data("other".utf8), buildNumber: "26B123"))
      XCTAssertThrowsError(
        try selection.requirePinnedManifest(Self.manifest, buildNumber: "26B131"))
      // An unpinned selection checks nothing more than before.
      let open = NativeFirmwareSelection(
        version: "13.5", sourceURL: selection.sourceURL, stubBytes: 2_499_805_184)
      XCTAssertNoThrow(try open.requirePinnedSource(bytes: 1))
      XCTAssertNoThrow(try open.requirePinnedManifest(Data(), buildNumber: "22G74"))
    }

    func testAPinMismatchIsReportedAsAFirmwareFailureThatChangedNothing() {
      let (reason, summary) = NativeInstallerExecutor.preflightFailure(
        stage: .stubFiles, error: NativeFirmwareSelectionError.pinnedSourceMismatch(build: "26B123")
      )
      XCTAssertEqual(reason, .firmwarePreparation)
      XCTAssertTrue(summary.contains("26B123"))
      XCTAssertTrue(summary.contains("Nothing on the disk changed"))
    }

    // MARK: Slots

    private let target = NativeFirmwareSelection(
      version: "27.2",
      sourceURL: URL(
        string: "https://updates.cdn-apple.com/2026FallFCS/c9671975-52db-4fb5-9af2-00217169ba8d/"
          + "UniversalMac_27.2_26B123_Restore.ipsw")!,
      stubBytes: 5_999_951_872,
      pin: NativeFirmwarePin(
        build: "26B123", sourceBytes: 25_595_669_503,
        manifestSHA256: "sha256:" + String(repeating: "0", count: 64)))

    private func installation(build: String? = "22G74", version: String? = "13.5")
      -> NativeStartupFirmwareSlot.Installation
    {
      .init(
        title: "Aurora Fedora Remix", espUUID: "A1B2C3D4-0000-4000-8000-000000000001",
        stubBytes: 2_499_805_184, endOffset: 300 << 30, build: build, version: version)
    }

    private let gib: UInt64 = 1 << 30

    func testAnM2On13_5GetsASlotRightAfterItsPartitions() throws {
      let space = NativeStartupFirmwareSlot.Space(
        free: [.init(offset: 40 * gib, size: 7 * gib), .init(offset: 300 * gib, size: 20 * gib)],
        macOSShrinkableBytes: 100 * gib)
      let decision = try NativeStartupFirmwareSlot.decide(
        installation: installation(), slots: [], target: target, space: space)
      guard case .create(let plan) = decision else { return XCTFail("\(decision)") }
      XCTAssertEqual(plan.build, "26B123")
      XCTAssertEqual(plan.title, "Aurora Fedora Remix 27.2")
      // The 6 GB stub size is already a whole number of MiB.
      XCTAssertEqual(plan.bytes, 5_999_951_872)
      // The extent after the installation wins over a smaller one elsewhere.
      XCTAssertEqual(plan.placement, .free(.init(offset: 300 * gib, size: 20 * gib)))
      XCTAssertEqual(plan.firmwareDirectory, "aurora/firmware/26B123")
      XCTAssertEqual(
        plan.steps,
        [
          .createContainer(bytes: plan.bytes, title: plan.title),
          .restoreStub(build: "26B123", version: "27.2"),
          .stageRecovery(espUUID: "A1B2C3D4-0000-4000-8000-000000000001"),
          .writeSlotFirmware(directory: "aurora/firmware/26B123"),
          .enrollInRecovery(title: plan.title),
        ])
      XCTAssertEqual(plan.steps.filter(\.byOwner).count, 1)
      XCTAssertEqual(plan.steps.last?.byOwner, true)
    }

    func testWithoutFreeSpaceMacOSShrinksOrTheMoveIsRefused() throws {
      let small = NativeStartupFirmwareSlot.Space(
        free: [.init(offset: 40 * gib, size: 2 * gib)], macOSShrinkableBytes: 50 * gib)
      guard
        case .create(let plan) = try NativeStartupFirmwareSlot.decide(
          installation: installation(), slots: [], target: target, space: small)
      else { return XCTFail() }
      XCTAssertEqual(plan.placement, .shrinkMacOS(bytes: plan.bytes))
      XCTAssertEqual(plan.steps.first, .shrinkMacOS(bytes: plan.bytes))

      let none = NativeStartupFirmwareSlot.Space(
        free: [.init(offset: 40 * gib, size: 2 * gib)], macOSShrinkableBytes: 3 * gib)
      XCTAssertThrowsError(
        try NativeStartupFirmwareSlot.decide(
          installation: installation(), slots: [], target: target, space: none)
      ) {
        guard
          case .notEnoughSpace(let required, let available) =
            $0 as? NativeStartupFirmwareSlot.Refusal
        else { return XCTFail("\($0)") }
        XCTAssertGreaterThanOrEqual(required, 5_999_951_872)
        XCTAssertEqual(available, 3 * gib)
      }
    }

    func testAnUnalignedExtentIsUsedFromItsAlignedStart() throws {
      let bytes = try NativeInspectionMath.alignUp(target.stubBytes)
      // Exactly the slot plus less than one alignment unit of slack in front.
      let offset: UInt64 = 10 * gib + 4096
      let extent = NativeStartupFirmwareSlot.Extent(offset: offset, size: bytes + 4096)
      XCTAssertThrowsError(
        try NativeStartupFirmwareSlot.place(
          bytes: bytes, after: 0, space: .init(free: [extent], macOSShrinkableBytes: 0)))
      let roomy = NativeStartupFirmwareSlot.Extent(offset: offset, size: bytes + (1 << 20))
      XCTAssertEqual(
        try NativeStartupFirmwareSlot.place(
          bytes: bytes, after: 0, space: .init(free: [roomy], macOSShrinkableBytes: 0)),
        .free(.init(offset: 10 * gib + (1 << 20), size: bytes)))
    }

    func testCurrentExistingAndConflictingSlots() throws {
      let space = NativeStartupFirmwareSlot.Space(free: [], macOSShrinkableBytes: 100 * gib)
      XCTAssertEqual(
        try NativeStartupFirmwareSlot.decide(
          installation: installation(build: "26B123", version: "27.2"), slots: [],
          target: target, space: space),
        .current)
      let slot = NativeStartupFirmwareSlot.Slot(
        title: "Aurora Fedora Remix 27.2", build: "26B123", storeIdentifier: "disk0s6")
      XCTAssertEqual(
        try NativeStartupFirmwareSlot.decide(
          installation: installation(), slots: [slot], target: target, space: space),
        .slotExists(slot))
      let other = NativeStartupFirmwareSlot.Slot(
        title: "Aurora Fedora Remix 27.2", build: "26B131", storeIdentifier: "disk0s6")
      XCTAssertThrowsError(
        try NativeStartupFirmwareSlot.decide(
          installation: installation(), slots: [other], target: target, space: space)
      ) { XCTAssertEqual($0 as? NativeStartupFirmwareSlot.Refusal, .otherSlot(other)) }
    }

    func testOnlyAPinnedNewerBuildForAKnownInstallation() throws {
      let space = NativeStartupFirmwareSlot.Space(free: [], macOSShrinkableBytes: 100 * gib)
      let unpinned = NativeFirmwareSelection(
        version: "27.2", sourceURL: target.sourceURL, stubBytes: target.stubBytes)
      XCTAssertThrowsError(
        try NativeStartupFirmwareSlot.decide(
          installation: installation(), slots: [], target: unpinned, space: space)
      ) { XCTAssertEqual($0 as? NativeStartupFirmwareSlot.Refusal, .notPinned) }
      XCTAssertThrowsError(
        try NativeStartupFirmwareSlot.decide(
          installation: installation(build: nil), slots: [], target: target, space: space)
      ) { XCTAssertEqual($0 as? NativeStartupFirmwareSlot.Refusal, .unknownCurrentFirmware) }
      // A J873g's 27.0 stub never moves down, and a newer one is left alone.
      XCTAssertThrowsError(
        try NativeStartupFirmwareSlot.decide(
          installation: installation(build: "27A100", version: "28.0"), slots: [],
          target: target, space: space)
      ) {
        XCTAssertEqual(
          $0 as? NativeStartupFirmwareSlot.Refusal,
          .olderFirmware(current: "28.0", selected: "27.2"))
      }
    }

    func testStubInfoIsReadFromTheInstallersOwnFile() throws {
      let data = try JSONSerialization.data(withJSONObject: [
        "system_version": ["ProductVersion": "13.5", "ProductBuildVersion": "22G74"],
        "manifest_info": ["build_number": "22G74", "variant": "macOS Customer"],
      ])
      let info = NativeStartupFirmwareSlot.Installation.stubInfo(data)
      XCTAssertEqual(info.build, "22G74")
      XCTAssertEqual(info.version, "13.5")
      XCTAssertNil(NativeStartupFirmwareSlot.Installation.stubInfo(nil).build)
      XCTAssertNil(NativeStartupFirmwareSlot.Installation.stubInfo(Data("[]".utf8)).build)
      let hostile = try JSONSerialization.data(withJSONObject: [
        "manifest_info": ["build_number": "../../x"]
      ])
      XCTAssertNil(NativeStartupFirmwareSlot.Installation.stubInfo(hostile).build)
    }

    func testTheSlotIndexMapsTheDeviceTreeVersionToTheBuild() throws {
      let first = try NativeStartupFirmwareSlot.slotIndex(
        existing: nil, version: "27.2", build: "26B123")
      XCTAssertEqual(
        String(decoding: first, as: UTF8.self), #"{"schema":1,"slots":{"27.2.0":"26B123"}}"#)
      let second = try NativeStartupFirmwareSlot.slotIndex(
        existing: first, version: "13.5", build: "22G74")
      XCTAssertEqual(
        String(decoding: second, as: UTF8.self),
        #"{"schema":1,"slots":{"13.5.0":"22G74","27.2.0":"26B123"}}"#)
      XCTAssertEqual(NativeStartupFirmwareSlot.deviceTreeVersion("14.8.3"), "14.8.3")
      XCTAssertNil(NativeStartupFirmwareSlot.deviceTreeVersion("27.2 beta"))
      XCTAssertThrowsError(
        try NativeStartupFirmwareSlot.slotIndex(
          existing: Data("{}".utf8), version: "27.2", build: "26B123"))
    }

    // MARK: Live

    /// Reads Apple's 26B123 image: its size, its manifest's digest and each
    /// lab board's build identity must be the pinned ones. Writes nothing.
    func testOptInLivePinnedImagePlansEveryLabBoard() async throws {
      guard ProcessInfo.processInfo.environment["AURORA_LIVE_FIRMWARE_PIN"] == "1" else {
        throw XCTSkip("Explicit live firmware-pin probe only")
      }
      let policy = try NativeInspectionPolicy.sealed()
      let entry = try XCTUnwrap(policy.firmware.first { $0.pin?.build == Self.build })
      let pin = try XCTUnwrap(entry.pin)
      let url = try XCTUnwrap(URL(string: entry.sourceURL))
      let source = try await IPSWHTTPRangeReader.discover(url: url)
      XCTAssertEqual(UInt64(source.sizeBytes), pin.sourceBytes)
      let archive = try await IPSWArchive.open(NativeWindowedRangeReader(source))
      let selection = NativeFirmwareSelection(
        version: entry.version, sourceURL: url, stubBytes: 5_999_951_872, pin: pin)
      // M1 Pro, M2 Air, M2 mini, M3 Pro, M3 Max, M4 Pro, M4 Max and the MacBook Neo.
      for (device, board, chip) in [
        ("j316s", 0x0A, 0x6000), ("j413", 0x28, 0x8112), ("j473", 0x24, 0x8112),
        ("j516s", 0x06, 0x6030), ("j514c", 0x44, 0x6031), ("j516c", 0x46, 0x6031),
        ("j616s", 0x06, 0x6040), ("j616c", 0x06, 0x6041), ("j700", 0x64, 0x8140),
      ] as [(String, UInt64, UInt64)] {
        let plan = try await NativeStubFilePlan(
          archive: archive, source: selection, deviceClass: device + "ap", boardID: board,
          chipID: chip, admitRecords: false)
        let info = try XCTUnwrap(
          JSONSerialization.jsonObject(with: plan.stubInfo) as? [String: Any])
        let manifest = try XCTUnwrap(info["manifest_info"] as? [String: Any])
        XCTAssertEqual(manifest["build_number"] as? String, Self.build, device)
      }
      let entry25G83 = try XCTUnwrap(policy.firmware.first { $0.pin?.build == "25G83" })
      let pin25G83 = try XCTUnwrap(entry25G83.pin)
      let url25G83 = try XCTUnwrap(URL(string: entry25G83.sourceURL))
      let source25G83 = try await IPSWHTTPRangeReader.discover(url: url25G83)
      XCTAssertEqual(UInt64(source25G83.sizeBytes), pin25G83.sourceBytes)
      let archive25G83 = try await IPSWArchive.open(NativeWindowedRangeReader(source25G83))
      let selection25G83 = NativeFirmwareSelection(
        version: entry25G83.version, sourceURL: url25G83, stubBytes: 5_999_951_872, pin: pin25G83)
      let planJ613 = try await NativeStubFilePlan(
        archive: archive25G83, source: selection25G83, deviceClass: "j613ap", boardID: 0x30,
        chipID: 0x8122, admitRecords: false)
      let infoJ613 = try XCTUnwrap(
        JSONSerialization.jsonObject(with: planJ613.stubInfo) as? [String: Any])
      let manifestJ613 = try XCTUnwrap(infoJ613["manifest_info"] as? [String: Any])
      XCTAssertEqual(manifestJ613["build_number"] as? String, "25G83")
    }
  }
#endif
