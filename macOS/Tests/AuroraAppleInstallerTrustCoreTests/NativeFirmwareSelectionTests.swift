#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  private struct BootFixtureSource: FirmwareRangeReading {
    let bytes: Data
    var sizeBytes: Int { bytes.count }
    func read(offset: Int, count: Int) async throws -> Data {
      guard offset >= 0, count > 0, offset <= bytes.count - count else {
        throw NativeBootChainError.invalidStage1
      }
      return bytes.subdata(in: offset..<(offset + count))
    }
  }

  final class NativeFirmwareSelectionTests: XCTestCase, @unchecked Sendable {
    private struct Fixture: Decodable, Sendable {
      struct Firmware: Decodable, Sendable {
        struct Expected: Decodable, Sendable {
          let version: String
          let sourceURL: URL
          let stubBytes: UInt64
        }
        let name: String
        let device: String
        let hardware: NativeInspectionHardware
        let metadata: String
        let expected: Expected?
      }
      struct Boot: Decodable, Sendable {
        struct Expected: Decodable, Sendable {
          let member: String?
          let window: UInt32
          let layout: [String: String]
        }
        let name: String
        let device: String
        let firmware: String
        let metadata: String
        let archive: String
        let expected: Expected?
      }
      struct Filled: Decodable, Sendable {
        let window: UInt32
        let sha256: String
      }
      let firmware: [Firmware]
      let boot: [Boot]
      let archives: [String: Data]
      let stage1: Data
      let filled: [Filled]
      let completeArchive: Data
      let completeMetadata: String
    }

    private func fixture() throws -> Fixture {
      let url = try XCTUnwrap(
        Bundle.module.url(
          forResource: "native-firmware-selection-vectors", withExtension: "json",
          subdirectory: "Fixtures"))
      return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    func testFirmwareVersionURLAndStubMatchTheAuthenticatedChooser() throws {
      let fixture = try fixture()
      let policy = try NativeInspectionPolicy.sealed()
      XCTAssertEqual(fixture.firmware.count, 144)
      for vector in fixture.firmware {
        let metadata = try NativeInstallationMetadata(data: Data(vector.metadata.utf8))
        let facts = NativeFirmwareSelection.Facts(
          deviceIdentifier: vector.device, hardware: vector.hardware)
        if let expected = vector.expected {
          let selected = try NativeFirmwareSelection.choose(
            deviceIdentifier: vector.device, facts: facts, metadata: metadata, policy: policy)
          XCTAssertEqual(selected.version, expected.version, vector.name)
          XCTAssertEqual(selected.sourceURL, expected.sourceURL, vector.name)
          XCTAssertEqual(selected.stubBytes, expected.stubBytes, vector.name)
        } else {
          XCTAssertThrowsError(
            try NativeFirmwareSelection.choose(
              deviceIdentifier: vector.device, facts: facts, metadata: metadata, policy: policy),
            vector.name)
        }
      }
    }

    func testFollowingTheNamedMacOSUpdateMakesTheFirmwareSelectable() throws {
      let fixture = try fixture()
      let policy = try NativeInspectionPolicy.sealed()
      var named = 0
      for vector in fixture.firmware where vector.expected == nil {
        let metadata = try NativeInstallationMetadata(data: Data(vector.metadata.utf8))
        func choose(_ hardware: NativeInspectionHardware) throws -> NativeFirmwareSelection {
          try NativeFirmwareSelection.choose(
            deviceIdentifier: vector.device,
            facts: .init(deviceIdentifier: vector.device, hardware: hardware),
            metadata: metadata, policy: policy)
        }
        do {
          _ = try choose(vector.hardware)
          XCTFail("\(vector.name): firmware admitted")
        } catch NativeFirmwareSelectionError.macOSUpdateRequired(let version) {
          // A Mac updated to the named macOS has at least that release's
          // boot firmware, macOS and recovery versions.
          named += 1
          let model = String(vector.device.dropFirst(6))
          let entry = try XCTUnwrap(
            policy.firmware.first {
              $0.version == version && ($0.models?.contains(model) ?? true)
            }, vector.name)
          let updated = NativeInspectionHardware(
            chipID: vector.hardware.chipID, bootVersion: entry.minimumBoot,
            macOSVersion: version, recoveryVersion: entry.minimumRecovery)
          XCTAssertNoThrow(try choose(updated), vector.name)
        } catch NativeFirmwareSelectionError.firmwareBelowRelease(let shortfall) {
          // macOS already meets the entry: only the named boot firmware or
          // Recovery is short, and meeting it makes the entry selectable.
          named += 1
          XCTAssertNotEqual(shortfall.check, .macOS, vector.name)
          let entry = try XCTUnwrap(
            policy.firmware.last {
              $0.version == shortfall.version
                && ($0.minimumBoot == shortfall.required
                  || $0.minimumRecovery == shortfall.required)
            }, vector.name)
          XCTAssertEqual(
            shortfall.detected,
            shortfall.check == .boot
              ? vector.hardware.bootVersion : vector.hardware.recoveryVersion, vector.name)
          let updated = NativeInspectionHardware(
            chipID: vector.hardware.chipID,
            bootVersion: shortfall.check == .boot ? entry.minimumBoot : vector.hardware.bootVersion,
            macOSVersion: vector.hardware.macOSVersion,
            recoveryVersion: shortfall.check == .recovery
              ? entry.minimumRecovery : vector.hardware.recoveryVersion)
          XCTAssertNoThrow(try choose(updated), vector.name)
        } catch NativeFirmwareSelectionError.noCompatibleFirmware {
          // No macOS update helps when the release offers this Mac nothing.
          let newest = NativeInspectionHardware(
            chipID: vector.hardware.chipID, bootVersion: "mBoot-99999", macOSVersion: "99.0",
            recoveryVersion: "99.0.0.0.0,0")
          XCTAssertThrowsError(try choose(newest), vector.name) {
            XCTAssertEqual(
              $0 as? NativeFirmwareSelectionError, .noCompatibleFirmware, vector.name)
          }
        } catch {}
      }
      // The three older J314s hosts now also require a named update.
      XCTAssertEqual(named, 27)
    }

    func testAMacOnOlderFirmwareIsToldWhichMacOSToInstall() throws {
      let policy = try NativeInspectionPolicy.sealed()
      func choose(
        _ device: String, _ hardware: NativeInspectionHardware, supported: [String]?,
        policy changed: NativeInspectionPolicy? = nil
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
          policy: changed ?? policy)
      }
      func assertUpdate(
        _ expected: NativeFirmwareSelectionError, _ selection: @autoclosure () throws -> Any,
        line: UInt = #line
      ) {
        XCTAssertThrowsError(try selection(), line: line) {
          XCTAssertEqual($0 as? NativeFirmwareSelectionError, expected, line: line)
        }
      }
      // A MacBook Neo on macOS 26.6 (25G72) has mBoot-18000.161.9; the 26.6.2
      // firmware needs mBoot-18000.161.10, so the Neo must update to 26.6.2.
      let neo = NativeInspectionHardware(
        chipID: 0x8140, bootVersion: "mBoot-18000.161.9", macOSVersion: "26.6",
        recoveryVersion: "25.7.72.0.0,0")
      assertUpdate(
        .macOSUpdateRequired(version: "26.6.2"),
        try choose("apple,j700", neo, supported: ["26.6.2"]))
      assertUpdate(
        .macOSUpdateRequired(version: "27.2"), try choose("apple,j700", neo, supported: nil))
      let updatedNeo = NativeInspectionHardware(
        chipID: 0x8140, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
        recoveryVersion: "25.7.83.0.0,0")
      XCTAssertEqual(try choose("apple,j700", updatedNeo, supported: ["26.6.2"]).version, "26.6.2")
      assertUpdate(.noCompatibleFirmware, try choose("apple,j700", neo, supported: ["13.5"]))

      // The lowest firmware this Mac may use names the update, not the newest.
      let air = NativeInspectionHardware(
        chipID: 0x8122, bootVersion: "iBoot-10151.121.1", macOSVersion: "14.6",
        recoveryVersion: "23.6.74.0.0,0")
      assertUpdate(
        .macOSUpdateRequired(version: "14.8.3"),
        try choose("apple,j613", air, supported: ["14.8.3", "26.6.2"]))
      assertUpdate(
        .macOSUpdateRequired(version: "26.6.2"),
        try choose("apple,j613", air, supported: ["26.6.2"]))

      // Expert-only firmware is never a reason to update macOS.
      var object =
        try JSONSerialization.jsonObject(with: Data(NativeInspectionPolicySource.json.utf8))
        as! [String: Any]
      var entries = object["firmware"] as! [[String: Any]]
      for index in entries.indices where entries[index]["version"] as? String == "26.6.2" {
        entries[index]["expert"] = true
      }
      object["firmware"] = entries
      let expert = try JSONDecoder().decode(
        NativeInspectionPolicy.self, from: JSONSerialization.data(withJSONObject: object))
      assertUpdate(
        .noCompatibleFirmware,
        try choose("apple,j700", neo, supported: ["26.6.2"], policy: expert))
    }

    func testTheNewM5AndM6BoardsTakeTheFirmwareTheirBoardsShippedWith() throws {
      let policy = try NativeInspectionPolicy.sealed()
      func choose(_ device: String, _ hardware: NativeInspectionHardware) throws
        -> NativeFirmwareSelection
      {
        try NativeFirmwareSelection.choose(
          deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: hardware),
          metadata: NativeInstallationMetadata(
            data: JSONSerialization.data(withJSONObject: [
              "os_list": [
                [
                  "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
                  "partitions": [["size": "1GiB"]],
                ]
              ]
            ])),
          policy: policy)
      }
      // The M6 MacBook Pro (J804) and iMac (J833ct) are only in 27.2 (26B7124).
      let m6 = NativeInspectionHardware(
        chipID: 0x8152, bootVersion: "mBoot-20457.1.29", macOSVersion: "27.2",
        recoveryVersion: "26.2.124.7.0,0")
      let m6on2721 = NativeInspectionHardware(
        chipID: 0x8152, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
        recoveryVersion: "26.2.131.7.0,0")
      for device in ["apple,j804", "apple,j833ct"] {
        for hardware in [m6, m6on2721] {
          XCTAssertTrue(policy.supports(device, hardware: hardware), device)
          let selection = try choose(device, hardware)
          XCTAssertEqual(selection.version, "27.2", device)
          XCTAssertEqual(
            selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B7124_Restore.ipsw", device)
        }
      }
      // The 26B7124 entry is theirs alone: the M6 Mac mini takes the pinned universal
      // 27.2 (26B123) stub, and is asked to update below macOS 27.2.
      let m6on272 = NativeInspectionHardware(
        chipID: 0x8152, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2",
        recoveryVersion: "26.2.123.0.0,0")
      let j873gSelection = try choose("apple,j873g", m6on272)
      XCTAssertEqual(j873gSelection.version, "27.2")
      XCTAssertEqual(
        j873gSelection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw")
      let m6on270 = NativeInspectionHardware(
        chipID: 0x8152, bootVersion: "mBoot-20457.1.29", macOSVersion: "27.0",
        recoveryVersion: "26.1.428.0.0,0")
      XCTAssertThrowsError(try choose("apple,j873g", m6on270)) { error in
        XCTAssertEqual(
          error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"))
      }
      // The 14-inch M5 MacBook Pro (J704) and both M5 MacBook Airs (J813, J815)
      // run only on the pinned macOS 27.2 stub: on 26.6.2 they are asked to
      // update macOS first.
      let m5 = NativeInspectionHardware(
        chipID: 0x8142, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
        recoveryVersion: "25.7.83.0.0,0")
      for device in ["apple,j704", "apple,j813", "apple,j815"] {
        XCTAssertThrowsError(try choose(device, m5), device) { error in
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError, .macOSUpdateRequired(version: "27.2"), device)
        }
      }
      let m5on272 = NativeInspectionHardware(
        chipID: 0x8142, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
        recoveryVersion: "26.2.123.0.0,0")
      for device in ["apple,j704", "apple,j813", "apple,j815"] {
        XCTAssertTrue(policy.supports(device, hardware: m5on272), device)
        let selection = try choose(device, m5on272)
        XCTAssertEqual(selection.version, "27.2", device)
        XCTAssertEqual(
          selection.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw", device)
      }
    }

    func testOLEDMacBookProsUseTheirOwnMacOS272Firmware() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]],
            ]
          ]
        ]))
      func choose(_ device: String, chip: UInt64, boot: String) throws -> NativeFirmwareSelection {
        let hardware = NativeInspectionHardware(
          chipID: chip, bootVersion: boot, macOSVersion: "27.2",
          recoveryVersion: "26.2.125.8.0,0")
        return try NativeFirmwareSelection.choose(
          deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: hardware),
          metadata: metadata, policy: policy)
      }
      // These Macs shipped with 27.2, so either boot firmware name passes.
      for board in ["k114c", "k114s", "k116c", "k116s"] {
        for boot in ["iBoot-99999.1.1", "mBoot-99999.1.1"] {
          let selected = try choose("apple," + board, chip: 0x6050, boot: boot)
          XCTAssertEqual(selected.version, "27.2", board)
          XCTAssertTrue(selected.sourceURL.lastPathComponent.hasSuffix("_26B8125_Restore.ipsw"))
        }
      }
      // Other models must not receive the OLED-only restore image.
      XCTAssertEqual(
        try choose("apple,j614s", chip: 0x6040, boot: "mBoot-99999.1.1").pin?.build, "26B123")
      XCTAssertThrowsError(try choose("apple,j999", chip: 0x6050, boot: "mBoot-99999.1.1"))
    }

    func testDTBackedT6050MacsUseThePinnedUniversalFirmware() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]], "supported_fw": ["27.2"],
            ]
          ]
        ]))
      func choose(_ device: String, boot: String) throws -> NativeFirmwareSelection {
        let hardware = NativeInspectionHardware(
          chipID: 0x6050, bootVersion: boot, macOSVersion: "27.2",
          recoveryVersion: "26.2.123.0.0,0")
        XCTAssertTrue(policy.supports(device, hardware: hardware), device)
        return try NativeFirmwareSelection.choose(
          deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: hardware),
          metadata: metadata, policy: policy)
      }
      for board in ["j714c", "j714s", "j716c", "j716s", "j775c", "j775d", "j873s"] {
        let device = "apple," + board
        let selected = try choose(device, boot: "mBoot-20457.41.3")
        XCTAssertEqual(selected.version, "27.2", board)
        XCTAssertEqual(
          selected.sourceURL.lastPathComponent, "UniversalMac_27.2_26B123_Restore.ipsw")
        XCTAssertEqual(selected.pin?.build, "26B123", board)
        XCTAssertEqual(selected.pin?.sourceBytes, 25_595_669_503, board)
        // Admission does not lower the existing system-firmware floor: boot
        // firmware below it is refused by number, whatever the loader name.
        // This Mac already runs 27.2, so it is told its boot firmware is
        // short rather than to install the macOS it runs.
        for boot in ["mBoot-20457.41.2", "iBoot-13822.120.5", "iBoot-20457.41.2"] {
          XCTAssertThrowsError(try choose(device, boot: boot)) { error in
            XCTAssertEqual(
              error as? NativeFirmwareSelectionError,
              .firmwareBelowRelease(
                NativeFirmwareShortfall(
                  version: "27.2", check: .boot, detected: boot, required: "mBoot-20457.41.3")),
              board)
          }
        }
        XCTAssertEqual(try choose(device, boot: "iBoot-20457.41.3").pin?.build, "26B123", board)
      }
    }

    func testBoardBootObjectsAndESPLayoutMatchTheLockedBackend() async throws {
      let fixture = try fixture()
      XCTAssertEqual(fixture.boot.count, 56)
      // The vectors predate the boot object every Mac now enrolls: each archive
      // with a common Stage 1 gets its object, and a selection that fell back to
      // a board's raw Stage 1 or to none is refused instead.
      var admitted = 0
      for vector in fixture.boot {
        let bytes = try XCTUnwrap(fixture.archives[vector.archive])
        let archive = try await IPSWArchive.open(
          BootFixtureSource(bytes: try NativeESPFileTests.withStage1MachO(bytes, optional: true)))
        let common = vector.expected?.member == NativeBootChain.commonStage1
        do {
          let selected = try await NativeBootChain.admit(
            metadata: Data(vector.metadata.utf8), archive: archive,
            deviceIdentifier: vector.device, firmware: vector.firmware)
          let expected = try XCTUnwrap(vector.expected, vector.name)
          XCTAssertTrue(
            common, "\(vector.name) admitted \(String(describing: selected.stage1Member))")
          XCTAssertEqual(selected.stage1Member, expected.member, vector.name)
          XCTAssertEqual(selected.stage1MachOMember, NativeBootChain.commonStage1MachO, vector.name)
          XCTAssertEqual(selected.windowMilliseconds, expected.window, vector.name)
          var layout = expected.layout
          layout[NativeBootChain.commonStage1MachO] = "aurora/stage1.macho"
          XCTAssertEqual(selected.espLayout, layout, vector.name)
          admitted += 1
        } catch {
          if common { XCTFail("\(vector.name): \(error)") }
          if vector.expected != nil {
            XCTAssertEqual(error as? NativeBootChainError, .missingMachOStage1, vector.name)
          }
        }
      }
      XCTAssertGreaterThan(admitted, 0)
    }

    func testFilledBootObjectsMatchTheReferenceBytesAndKeepTheirLength() throws {
      let fixture = try fixture()
      for vector in fixture.filled {
        let filled = try NativeBootChain.fillStage1(
          fixture.stage1, uuid: "12345678-1234-1234-1234-123456789abc",
          path: "m1n1/boot.bin", windowMilliseconds: vector.window)
        XCTAssertEqual(filled.count, fixture.stage1.count)
        XCTAssertEqual(SHA256Digest(hashing: filled).rawValue, "sha256:" + vector.sha256)
      }
      let magic = Data("AURORA-S1-CFG01\0".utf8)
      for image in [
        Data(), Data(fixture.stage1.dropLast()), fixture.stage1 + magic,
        fixture.stage1 + fixture.stage1,
      ] {
        XCTAssertThrowsError(
          try NativeBootChain.fillStage1(
            image, uuid: "12345678-1234-1234-1234-123456789abc", path: "m1n1/boot.bin",
            windowMilliseconds: 0))
      }
      for path in [
        "../boot.bin", "/boot.bin", "m1n1//boot.bin", "m1n1/./boot.bin",
        "m1n1/boot;bin", "m1n1/é.bin", String(repeating: "a", count: 191),
      ] {
        XCTAssertThrowsError(
          try NativeBootChain.fillStage1(
            fixture.stage1, uuid: "12345678-1234-1234-1234-123456789abc", path: path,
            windowMilliseconds: 0))
      }
      XCTAssertThrowsError(
        try NativeBootChain.fillStage1(
          fixture.stage1, uuid: "12345678-1234-1234-1234-123456789ABC", path: "m1n1/boot.bin",
          windowMilliseconds: 0))
      XCTAssertThrowsError(
        try NativeBootChain.fillStage1(
          fixture.stage1, uuid: "12345678-1234-1234-1234-123456789abc", path: "m1n1/boot.bin",
          windowMilliseconds: 100000))
      var version = fixture.stage1
      let offset = try XCTUnwrap(version.range(of: magic)).upperBound
      version[offset] = 2
      XCTAssertThrowsError(
        try NativeBootChain.fillStage1(
          version, uuid: "12345678-1234-1234-1234-123456789abc", path: "m1n1/boot.bin",
          windowMilliseconds: 0))
    }

    func testChangedDeviceAndUntrustedRestoreURLsFailClosed() throws {
      let vector = try XCTUnwrap(fixture().firmware.first { $0.name == "j700-2-current" })
      let metadata = try NativeInstallationMetadata(data: Data(vector.metadata.utf8))
      let facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: "apple,j700", hardware: vector.hardware)
      let policy = try NativeInspectionPolicy.sealed()
      XCTAssertThrowsError(
        try NativeFirmwareSelection.choose(
          deviceIdentifier: "apple,j613", facts: facts, metadata: metadata, policy: policy))
      for source in [
        "http://updates.cdn-apple.com/image.ipsw", "https://example.org/image.ipsw",
        "https://updates.cdn-apple.com/image.ipsw?token=x",
        "https://user@updates.cdn-apple.com/image.ipsw",
      ] {
        var object =
          try JSONSerialization.jsonObject(with: Data(NativeInspectionPolicySource.json.utf8))
          as! [String: Any]
        var entries = object["firmware"] as! [[String: Any]]
        entries[0]["sourceURL"] = source
        object["firmware"] = entries
        let changed = try JSONDecoder().decode(
          NativeInspectionPolicy.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertThrowsError(
          try NativeFirmwareSelection.choose(
            deviceIdentifier: "apple,j700", facts: facts, metadata: metadata, policy: changed))
      }
    }

    func testProductionPreflightChecksFirmwareAndBootObjectsInTheImportedPackage() async throws {
      let fixture = try fixture()
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: directory) }
      let metadata = directory.appendingPathComponent("metadata.json")
      let payload = directory.appendingPathComponent("payload.zip")
      try Data(fixture.completeMetadata.utf8).write(to: metadata)
      // This chip enrolls the padded Mach-O Stage 1, so the payload must carry it.
      try fixture.completeArchive.write(to: payload)
      let (_, machOArchive, _) = try await NativeMachOStage1Tests.payload {
        NativeMachOStage1Tests.object(wrapping: $0)
      }
      let package = ImportedEngineHandoffPackage(
        packageURL: directory, manifestURL: directory.appendingPathComponent("manifest.json"),
        requestURL: directory.appendingPathComponent("request.json"),
        identityURL: directory.appendingPathComponent("identity.json"),
        metadataURL: metadata,
        payloadURL: payload,
        bindingDigest: "sha256:" + String(repeating: "a", count: 64),
        planDigest: "sha256:" + String(repeating: "b", count: 64),
        deviceIdentifier: "apple,j700", storeIdentifier: "disk0")
      let hardware = NativeInspectionHardware(
        chipID: 0x8140, bootVersion: "mBoot-18000.161.10",
        macOSVersion: "26.6.2", recoveryVersion: "25.7.83.0.0,0")
      do {
        try await NativePayloadPreflight.check(
          package, owner: geteuid(),
          firmwareFacts: {
            NativeFirmwareSelection.Facts(deviceIdentifier: "apple,j700", hardware: hardware)
          })
        XCTFail("A Mach-O chip was admitted without the Mach-O Stage 1")
      } catch NativeBootChainError.missingMachOStage1 {}
      try machOArchive.write(to: payload)
      try await NativePayloadPreflight.check(
        package, owner: geteuid(),
        firmwareFacts: {
          NativeFirmwareSelection.Facts(deviceIdentifier: "apple,j700", hardware: hardware)
        })
      do {
        try await NativePayloadPreflight.check(
          package, owner: geteuid(),
          firmwareFacts: {
            NativeFirmwareSelection.Facts(deviceIdentifier: "apple,j613", hardware: hardware)
          })
        XCTFail("Changed host admitted by production preflight")
      } catch NativeFirmwareSelectionError.deviceChanged {}
      var changed =
        try JSONSerialization.jsonObject(with: Data(fixture.completeMetadata.utf8))
        as! [String: Any]
      var templates = changed["os_list"] as! [[String: Any]]
      templates[0]["allowed_device_classes"] = ["j613ap"]
      changed["os_list"] = templates
      try JSONSerialization.data(withJSONObject: changed).write(to: metadata)
      do {
        try await NativePayloadPreflight.check(
          package, owner: geteuid(),
          firmwareFacts: {
            NativeFirmwareSelection.Facts(deviceIdentifier: "apple,j700", hardware: hardware)
          })
        XCTFail("Excluded host admitted by production preflight")
      } catch NativeBootChainError.unsupportedBoard {}
      XCTAssertEqual(try Data(contentsOf: payload), machOArchive)
    }

    func testProductionPreflightAppliesTheAirFloorOnlyToFreshInstall() async throws {
      try await checkPreservedPreflight("apple,j615", chipID: 0x8122)
    }

    func testProductionPreflightAppliesTheT6031FloorOnlyToFreshInstall() async throws {
      for identifier in ["apple,j514c", "apple,j516c"] {
        try await checkPreservedPreflight(identifier, chipID: 0x6031)
      }
    }

    private func checkPreservedPreflight(_ identifier: String, chipID: UInt64) async throws {
      let fixture = try fixture()
      let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: directory) }
      let metadata = directory.appendingPathComponent("metadata.json")
      let payload = directory.appendingPathComponent("payload.zip")
      var document =
        try JSONSerialization.jsonObject(with: Data(fixture.completeMetadata.utf8))
        as! [String: Any]
      var templates = document["os_list"] as! [[String: Any]]
      templates[0]["supported_fw"] = ["14.8.3", "27.2"]
      document["os_list"] = templates
      try JSONSerialization.data(withJSONObject: document).write(to: metadata)
      try fixture.completeArchive.write(to: payload)

      let facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: identifier,
        hardware: .init(
          chipID: chipID, bootVersion: "mBoot-18000.161.10", macOSVersion: "26.6.2",
          recoveryVersion: "25.7.83.0.0,0"))
      func package(_ intent: ImportedInstallationIntent) -> ImportedEngineHandoffPackage {
        .init(
          packageURL: directory, manifestURL: directory.appendingPathComponent("manifest.json"),
          requestURL: directory.appendingPathComponent("request.json"),
          identityURL: directory.appendingPathComponent("identity.json"),
          metadataURL: metadata, payloadURL: payload,
          bindingDigest: "sha256:" + String(repeating: "a", count: 64),
          planDigest: "sha256:" + String(repeating: "b", count: 64),
          deviceIdentifier: facts.deviceIdentifier, storeIdentifier: "disk0",
          installationIntent: intent)
      }

      do {
        try await NativePayloadPreflight.check(package(.fresh), owner: geteuid()) { facts }
        XCTFail("Fresh install admitted before the macOS update")
      } catch NativeFirmwareSelectionError.macOSUpdateRequired(let version) {
        XCTAssertEqual(version, "27.2")
      }
      do {
        try await NativePayloadPreflight.check(package(.reinstall), owner: geteuid()) { facts }
        XCTFail("Preserved install was admitted without the required boot object")
      } catch NativeBootChainError.missingMachOStage1 {
        // The preserved path passed firmware selection and still checked the payload.
      }
    }

    func testNewer273FirmwarePassesDirectlyAndWhenBootedIntoOlderMacOS() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let metadata = try NativeInstallationMetadata(
        data: JSONSerialization.data(withJSONObject: [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
              "partitions": [["size": "1GiB"]],
            ]
          ]
        ]))
      func choose(_ device: String, _ hardware: NativeInspectionHardware) throws
        -> NativeFirmwareSelection
      {
        try NativeFirmwareSelection.choose(
          deviceIdentifier: device, facts: .init(deviceIdentifier: device, hardware: hardware),
          metadata: metadata, policy: policy)
      }

      // Direct macOS 27.3 (26C60) and 27.3 beta hosts satisfy every 27.2 floor.
      let hosts273: [(String, UInt64, String, String, String, String)] = [
        ("apple,j413", 0x8112, "mBoot-20457.61.4", "27.3", "26.3.60.0.0,0", "26B123"),
        ("apple,j616s", 0x6040, "mBoot-20457.61.4", "27.3", "26.3.60.0.0,0", "26B123"),
        ("apple,j813", 0x8142, "mBoot-20457.60.65.0.1", "27.3 beta 1", "26.3.50.0.0,0", "26B123"),
        ("apple,j813", 0x8142, "mBoot-20457.60.65.0.1", "27.3 beta", "26.3.50.0.0,0", "26B123"),
        ("apple,j804", 0x8152, "mBoot-20457.61.4", "27.3", "26.3.60.0.0,0", "26B7124"),
        ("apple,k114s", 0x6050, "mBoot-20457.61.4", "27.3", "26.3.60.0.0,0", "26B8125"),
      ]
      for (device, chip, boot, macOS, recovery, expectedBuild) in hosts273 {
        let hardware = NativeInspectionHardware(
          chipID: chip, bootVersion: boot, macOSVersion: macOS, recoveryVersion: recovery,
          mainFirmwareVersion: macOS)
        let selected = try choose(device, hardware)
        XCTAssertEqual(selected.version, "27.2", "\(device) \(macOS)")
        XCTAssertTrue(
          selected.sourceURL.lastPathComponent.hasSuffix("_\(expectedBuild)_Restore.ipsw"),
          "\(device) \(macOS)")
      }

      // Dual-boot Mac booted into macOS 15.x (OS restore version 24.x) whose
      // Main firmware version (SFR/current/SystemVersion.plist) and system
      // firmware are already 27.3 (26C60): newer firmware must never be refused
      // with "Update macOS to install Aurora".
      let dualBoot273 = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-20457.61.4", macOSVersion: "15.7",
        recoveryVersion: "26.3.60.0.0,0", mainFirmwareVersion: "27.3")
      let dualSelected = try choose("apple,j616s", dualBoot273)
      XCTAssertEqual(dualSelected.version, "27.2")
      XCTAssertEqual(dualSelected.pin?.build, "26B123")
      XCTAssertEqual(
        try policy.stubBytes("apple,j616s", hardware: dualBoot273, metadata: metadata),
        5_999_951_872)

      // When Main firmware is already 27.3 but SFR Recovery is genuinely short
      // (for example stuck at 24.x), report firmwareBelowRelease naming
      // Recovery, never macOSUpdateRequired.
      let logBuffer = InstallerLogBuffer(capacity: 32)
      let shortRecovery = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-20457.61.4", macOSVersion: "15.7",
        recoveryVersion: "24.5.0.0.0,0", mainFirmwareVersion: "27.3")
      InstallerLog.$taskBuffer.withValue(logBuffer) {
        do {
          _ = try choose("apple,j616s", shortRecovery)
          XCTFail("Short Recovery was admitted")
        } catch {
          XCTAssertEqual(
            error as? NativeFirmwareSelectionError,
            .firmwareBelowRelease(
              NativeFirmwareShortfall(
                version: "27.2", check: .recovery, detected: "24.5.0.0.0,0",
                required: "26.2.123.0.0,0")))
        }
      }
      let verdictLog = logBuffer.entries(after: 0, ring: nil, maximumBytes: 65_536).entries
        .map(\.message)
        .first { $0.contains("No boot firmware fits this Mac.") }
      XCTAssertTrue(verdictLog?.contains("macOS 27.3 (running macOS 15.7)") == true)

      // An unreadable or older mainFirmwareVersion safely falls back to macOSVersion.
      let unreadableMain = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-20457.61.4", macOSVersion: "27.3",
        recoveryVersion: "26.3.60.0.0,0", mainFirmwareVersion: "unreadable")
      XCTAssertEqual(try choose("apple,j616s", unreadableMain).pin?.build, "26B123")

      let olderMain = NativeInspectionHardware(
        chipID: 0x6040, bootVersion: "mBoot-20457.61.4", macOSVersion: "27.3",
        recoveryVersion: "24.5.0.0.0,0", mainFirmwareVersion: "15.7")
      XCTAssertThrowsError(try choose("apple,j616s", olderMain)) { error in
        XCTAssertEqual(
          error as? NativeFirmwareSelectionError,
          .firmwareBelowRelease(
            NativeFirmwareShortfall(
              version: "27.2", check: .recovery, detected: "24.5.0.0.0,0",
              required: "26.2.123.0.0,0")))
      }

      // Existing JSON hardware records without mainFirmwareVersion decode with nil.
      let decoded = try JSONDecoder().decode(
        NativeInspectionHardware.self,
        from: Data(
          #"{"chipID":24640,"bootVersion":"mBoot-20457.41.3","macOSVersion":"27.2","recoveryVersion":"26.2.123.0.0,0"}"#
            .utf8))
      XCTAssertNil(decoded.mainFirmwareVersion)
      XCTAssertEqual(decoded.effectiveFirmwareMacOSVersion(), "27.2")
    }

    func testEverySupportedMacSelectsOnlyIts272BuildForANewStubUnlessDevOverride() throws {
      let policy = try NativeInspectionPolicy.sealed()
      let chipByBoard: [String: UInt64] = [
        "j314s": 0x6000, "j316s": 0x6000,
        "j314c": 0x6001, "j316c": 0x6001, "j375c": 0x6001,
        "j375d": 0x6002,
        "j414s": 0x6020, "j416s": 0x6020, "j474s": 0x6020,
        "j414c": 0x6021, "j416c": 0x6021, "j475c": 0x6021,
        "j180d": 0x6022, "j475d": 0x6022,
        "j514s": 0x6030, "j516s": 0x6030,
        "j514c": 0x6031, "j516c": 0x6031,
        "j575d": 0x6032,
        "j514m": 0x6034, "j516m": 0x6034,
        "j614s": 0x6040, "j616s": 0x6040, "j773s": 0x6040,
        "j575c": 0x6041, "j614c": 0x6041, "j616c": 0x6041,
        "j714c": 0x6050, "j714s": 0x6050, "j716c": 0x6050, "j716s": 0x6050,
        "j775c": 0x6050, "j775d": 0x6050, "j873s": 0x6050,
        "k114c": 0x6050, "k114s": 0x6050, "k116c": 0x6050, "k116s": 0x6050,
        "j274": 0x8103, "j293": 0x8103, "j313": 0x8103, "j456": 0x8103, "j457": 0x8103,
        "j413": 0x8112, "j415": 0x8112, "j473": 0x8112, "j493": 0x8112,
        "j433": 0x8122, "j434": 0x8122, "j504": 0x8122, "j613": 0x8122, "j615": 0x8122,
        "j604": 0x8132, "j623": 0x8132, "j624": 0x8132, "j713": 0x8132, "j715": 0x8132,
        "j773g": 0x8132,
        "j700": 0x8140,
        "j704": 0x8142, "j813": 0x8142, "j815": 0x8142,
        "j804": 0x8152, "j833ct": 0x8152, "j873g": 0x8152,
      ]
      XCTAssertEqual(Set(chipByBoard.keys), Set(policy.devices.keys))

      func expectedBuild(for board: String) -> String {
        switch board {
        case "j804", "j833ct": return "26B7124"
        case "k114c", "k114s", "k116c", "k116s": return "26B8125"
        default: return "26B123"
        }
      }

      let supportedSets: [[String]?] = [nil, ["13.5", "14.8.3", "26.6.2", "27.2", "27.2.1"]]
      let metadatas = try supportedSets.map { supported -> NativeInstallationMetadata in
        var template: [String: Any] = [
          "omarchy_target": "apple-silicon-full-os", "default_os_name": "Fixture",
          "partitions": [["size": "1GiB"]],
        ]
        if let supported { template["supported_fw"] = supported }
        return try NativeInstallationMetadata(
          data: JSONSerialization.data(withJSONObject: ["os_list": [template]]))
      }

      // Even if a future policy appends a 27.2.1 (26B131) entry after 27.2,
      // default fresh selection must stay strictly on each board's 27.2 build.
      var mutatedObject =
        try JSONSerialization.jsonObject(with: Data(NativeInspectionPolicySource.json.utf8))
        as! [String: Any]
      var mutatedEntries = mutatedObject["firmware"] as! [[String: Any]]
      mutatedEntries.append([
        "expert": false,
        "minimumBoot": "mBoot-20457.41.3",
        "minimumMacOS": "27.2.1",
        "minimumRecovery": "26.2.131.0.0,0",
        "models": NSNull(),
        "sourceURL":
          "https://updates.cdn-apple.com/2026FallFCS/c202a724-db7e-4d56-917b-110aa0226507/"
          + "UniversalMac_27.2.1_26B131_Restore.ipsw",
        "version": "27.2.1",
      ])
      mutatedObject["firmware"] = mutatedEntries
      let policyWith2721 = try JSONDecoder().decode(
        NativeInspectionPolicy.self, from: JSONSerialization.data(withJSONObject: mutatedObject))

      for board in policy.devices.keys.sorted() {
        let device = "apple," + board
        let chip = try XCTUnwrap(chipByBoard[board])
        let hardware = NativeInspectionHardware(
          chipID: chip, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
          recoveryVersion: "26.2.131.0.0,0")
        let facts = NativeFirmwareSelection.Facts(deviceIdentifier: device, hardware: hardware)
        let build = expectedBuild(for: board)
        for activePolicy in [policy, policyWith2721] {
          for metadata in metadatas {
            let selection = try NativeFirmwareSelection.choose(
              deviceIdentifier: device, facts: facts, metadata: metadata, policy: activePolicy)
            XCTAssertEqual(selection.version, "27.2", board)
            XCTAssertTrue(
              selection.sourceURL.lastPathComponent.hasSuffix("_27.2_\(build)_Restore.ipsw"),
              "\(board): got \(selection.version) \(selection.sourceURL.lastPathComponent)")
          }
        }
      }

      // Explicit developer override still selects 27.2.1 (26B131) when requested,
      // clearly marked with an unqualified caution.
      let customURL =
        "https://swcdn.apple.com/content/downloads/00/00/000-00000/abc/InstallAssistant.pkg"
      let overrideChoice = StubOverrideChoice(
        version: "27.2.1", build: "26B131", sourceURL: customURL)
      let j413Facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: "apple,j413",
        hardware: NativeInspectionHardware(
          chipID: 0x8112, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.2.1",
          recoveryVersion: "26.2.131.0.0,0"))
      let overridden = try NativeFirmwareSelection.choose(
        deviceIdentifier: "apple,j413", facts: j413Facts, metadata: metadatas[0], policy: policy,
        stubOverride: overrideChoice)
      XCTAssertEqual(overridden.version, "27.2.1")
      XCTAssertEqual(overridden.expectedBuild, "26B131")
      XCTAssertFalse(overridden.cautions.isEmpty)
    }
  }
#endif
