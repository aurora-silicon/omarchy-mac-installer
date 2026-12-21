#if os(macOS)
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeInstallerDryRunTests: XCTestCase {
    private let gib: UInt64 = 1 << 30

    private func machine(
      device: String, chip: UInt64, macOS: String, boot: String,
      recovery: String = "25.7.83.0.0,0", freeGiB: UInt64 = 100
    ) throws -> Data {
      let isc = "00000000-0000-4000-8000-000000000001"
      let store = "00000000-0000-4000-8000-000000000002"
      let container = "00000000-0000-4000-8000-000000000003"
      let group = "00000000-0000-4000-8000-000000000004"
      let macOSEnd: UInt64 = 524_312_576 + 200 * gib
      let document: [String: Any] = [
        "deviceIdentifier": device,
        "hardware": [
          "chipID": chip, "bootVersion": boot, "macOSVersion": macOS,
          "recoveryVersion": recovery,
        ],
        "snapshot": [
          "disk": "disk0", "devicePath": "/dev/disk0", "diskSize": 500 * gib,
          "macOSStoreUUID": store, "macOSContainerUUID": container,
          "partitions": [
            [
              "identifier": "disk0s1", "uuid": isc, "type": "Apple_APFS_ISC", "offset": 24576,
              "size": 524_288_000, "name": "",
            ],
            [
              "identifier": "disk0s2", "uuid": store, "type": "Apple_APFS",
              "offset": 524_312_576, "size": macOSEnd - 524_312_576, "name": "",
            ],
          ],
          "containers": [
            [
              "uuid": container, "storeUUID": store,
              "volumes": [
                [
                  "uuid": "00000000-0000-4000-8000-000000000005", "name": "Macintosh HD",
                  "roles": ["System"], "group": group, "identifier": "disk3s1",
                ],
                [
                  "uuid": "00000000-0000-4000-8000-000000000006", "name": "Data",
                  "roles": ["Data"], "group": group, "identifier": "disk3s2",
                ],
              ],
            ]
          ],
        ],
        "containers": [
          [
            "storeUUID": store, "capacity": macOSEnd - 524_312_576, "free": freeGiB * gib,
            "preferredMinimum": 100 * gib,
            "systems": [
              ["group": group, "label": "Macintosh HD", "stub": false, "version": macOS]
            ],
          ]
        ],
      ]
      return try JSONSerialization.data(withJSONObject: document)
    }

    private func metadata() throws -> Data {
      let template: [String: Any] = [
        "omarchy_target": "apple-silicon-full-os", "name": "Fixture", "default_os_name": "Fixture",
        "boot_object": "aura.bin", "next_object": "m1n1/boot.bin", "package": "fixture.zip",
        "icon": "aurora-volume.icns",
        "partitions": [
          [
            "name": "EFI", "type": "EFI", "size": "524288000B", "format": "fat",
            "copy_firmware": true, "copy_installer_data": true, "source": "esp",
          ],
          ["name": "Boot", "type": "Linux", "size": "1073741824B", "image": "boot.img"],
          [
            "name": "Root", "type": "Linux", "size": "10737418240B", "image": "root.img",
            "expand": true,
          ],
        ],
      ]
      return try JSONSerialization.data(withJSONObject: ["os_list": [template]])
    }

    private func run(_ machine: Data) async throws -> [String: Any] {
      let data = try await NativeInstallerDryRun.run(
        machine: machine, metadata: metadata(),
        payloadDigest: SHA256Digest(hashing: Data("payload".utf8)).rawValue, archive: nil)
      return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    func testExhaustedResizeReportsSpaceRefusalAlongsideValidFreePlan() async throws {
      let result = try await run(
        machine(
          device: "apple,j414s", chip: 0x6020, macOS: "27.2", boot: "mBoot-20457.41.3",
          recovery: "26.2.123.0.0,0", freeGiB: 10))
      let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
      let resize = try XCTUnwrap(candidates.first { $0["kind"] as? String == "resize" })
      XCTAssertEqual(resize["insufficient_space"] as? Bool, true)
      XCTAssertNil(resize["plan"])
      let free = try XCTUnwrap(candidates.first { $0["kind"] as? String == "free" })
      XCTAssertNotNil(free["plan"])
      XCTAssertNil(free["insufficient_space"])
    }

    func testM2ProPlansFreeSpaceAfterMacOSWithThePinnedStub() async throws {
      let result = try await run(
        machine(
          device: "apple,j414s", chip: 0x6020, macOS: "27.2", boot: "mBoot-20457.41.3",
          recovery: "26.2.123.0.0,0"))
      XCTAssertEqual(result["supported"] as? Bool, true)
      let firmware = try XCTUnwrap(result["firmware"] as? [String: Any])
      XCTAssertEqual(firmware["version"] as? String, "27.2")
      let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
      let free = try XCTUnwrap(candidates.first { $0["kind"] as? String == "free" })
      let plan = try XCTUnwrap(free["plan"] as? [String: Any])
      XCTAssertEqual(
        plan["offset_bytes"] as? UInt64, try XCTUnwrap(free["offset_bytes"] as? UInt64))
      XCTAssertEqual(
        plan["length_bytes"] as? UInt64, try XCTUnwrap(free["length_bytes"] as? UInt64))
      XCTAssertEqual(
        plan["required_human_steps"] as? [String],
        ["enterOneTrueRecovery", "authenticateMachineOwner"])
      XCTAssertEqual(result["one_true_recovery_boot_policy"] as? [String], ["-nc"])
    }

    func testT8112PlansThePinnedMacOS272StubAndAsksOlderMacOSToUpdate() async throws {
      for device in ["apple,j413", "apple,j473"] {
        let result = try await run(
          machine(
            device: device, chip: 0x8112, macOS: "27.2", boot: "mBoot-20457.41.3",
            recovery: "26.2.123.0.0,0"))
        XCTAssertEqual(result["supported"] as? Bool, true, device)
        let firmware = try XCTUnwrap(result["firmware"] as? [String: Any], device)
        XCTAssertEqual(firmware["version"] as? String, "27.2", device)
        XCTAssertEqual(
          (firmware["source_url"] as? String)?.hasSuffix("UniversalMac_27.2_26B123_Restore.ipsw"),
          true, device)
        XCTAssertEqual(firmware["stub_bytes"] as? UInt64, 5_999_951_872, device)
        XCTAssertEqual(result["inspection_stub_bytes"] as? UInt64, 5_999_951_872, device)
        XCTAssertEqual(result["uses_execute_window"] as? Bool, false, device)
        let older = try await run(
          machine(device: device, chip: 0x8112, macOS: "26.6.2", boot: "mBoot-18000.161.10"))
        XCTAssertEqual(older["supported"] as? Bool, true, device)
        XCTAssertNil(older["firmware"], device)
        XCTAssertNotNil(older["firmware_error"], device)
      }
    }

    func testM2MiniResizeUsesTheAppAllocationOnMacOS27Point2() async throws {
      let result = try await run(
        machine(
          device: "apple,j473", chip: 0x8112, macOS: "27.2", boot: "mBoot-20457.41.3",
          recovery: "26.2.123.0.0,0"))
      let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
      let resize = try XCTUnwrap(candidates.first { $0["kind"] as? String == "resize" })
      let plan = try XCTUnwrap(resize["plan"] as? [String: Any])
      let offset = try XCTUnwrap(resize["offset_bytes"] as? UInt64)
      let length = try XCTUnwrap(resize["length_bytes"] as? UInt64)
      let minimum = try XCTUnwrap(resize["minimum_container_bytes"] as? UInt64)
      let room = length - minimum
      let available = room - room / 20
      let unit = NativePlanRequest.allocationUnitBytes
      let install = available - available % unit
      XCTAssertEqual(plan["length_bytes"] as? UInt64, install)
      XCTAssertEqual(plan["offset_bytes"] as? UInt64, offset + length - install)
    }

    func testT6031PlansTheSamePinnedStubSizeAsInspection() async throws {
      for device in ["apple,j514c", "apple,j516c"] {
        let result = try await run(
          machine(
            device: device, chip: 0x6031, macOS: "27.2", boot: "mBoot-20457.41.3",
            recovery: "26.2.123.0.0,0"))
        let firmware = try XCTUnwrap(result["firmware"] as? [String: Any])
        XCTAssertEqual(firmware["version"] as? String, "27.2", device)
        XCTAssertEqual(result["inspection_stub_bytes"] as? UInt64, 5_999_951_872, device)
        let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
        let free = try XCTUnwrap(candidates.first { $0["kind"] as? String == "free" })
        let plan = try XCTUnwrap(free["plan"] as? [String: Any])
        XCTAssertEqual(plan["stub_bytes"] as? UInt64, 5_999_951_872, device)
      }
    }

    func testJ516sPlansThePinnedMacOS272StubAndAsksOlderMacOSToUpdate() async throws {
      let result = try await run(
        machine(
          device: "apple,j516s", chip: 0x6030, macOS: "27.2", boot: "mBoot-20457.41.3",
          recovery: "26.2.123.0.0,0"))
      XCTAssertEqual(result["supported"] as? Bool, true)
      let firmware = try XCTUnwrap(result["firmware"] as? [String: Any])
      XCTAssertEqual(firmware["version"] as? String, "27.2")
      XCTAssertEqual(
        (firmware["source_url"] as? String)?.hasSuffix("UniversalMac_27.2_26B123_Restore.ipsw"),
        true)
      XCTAssertEqual(firmware["stub_bytes"] as? UInt64, 5_999_951_872)
      XCTAssertEqual(result["inspection_stub_bytes"] as? UInt64, 5_999_951_872)
      // The M3 Pro keeps the unpadded Stage 1: its CPUs have no execute window.
      XCTAssertEqual(result["uses_execute_window"] as? Bool, false)
      let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
      let free = try XCTUnwrap(candidates.first { $0["kind"] as? String == "free" })
      let plan = try XCTUnwrap(free["plan"] as? [String: Any])
      XCTAssertEqual(plan["stub_bytes"] as? UInt64, 5_999_951_872)
      XCTAssertEqual(
        plan["required_human_steps"] as? [String],
        ["enterOneTrueRecovery", "authenticateMachineOwner"])
      XCTAssertEqual(result["one_true_recovery_boot_policy"] as? [String], ["-nc"])
      // On macOS 26.5.1 it is asked to update macOS first, not given the 14.8.3 stub.
      let older = try await run(
        machine(
          device: "apple,j516s", chip: 0x6030, macOS: "26.5.1", boot: "mBoot-18000.120.36",
          recovery: "25.6.80.0.0,0"))
      XCTAssertEqual(older["supported"] as? Bool, true)
      XCTAssertNil(older["firmware"])
      XCTAssertNotNil(older["firmware_error"])
    }

    func testJ616cPlansThePinnedMacOS272StubAndAsksOlderMacOSToUpdate() async throws {
      let result = try await run(
        machine(
          device: "apple,j616c", chip: 0x6041, macOS: "27.2", boot: "mBoot-20457.41.3",
          recovery: "26.2.123.0.0,0"))
      XCTAssertEqual(result["supported"] as? Bool, true)
      let firmware = try XCTUnwrap(result["firmware"] as? [String: Any])
      XCTAssertEqual(firmware["version"] as? String, "27.2")
      XCTAssertEqual(
        (firmware["source_url"] as? String)?.hasSuffix("UniversalMac_27.2_26B123_Restore.ipsw"),
        true)
      XCTAssertEqual(firmware["stub_bytes"] as? UInt64, 5_999_951_872)
      XCTAssertEqual(result["inspection_stub_bytes"] as? UInt64, 5_999_951_872)
      // M4 Max CPUs run Stage 1 inside the execute window.
      XCTAssertEqual(result["uses_execute_window"] as? Bool, true)
      let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
      let free = try XCTUnwrap(candidates.first { $0["kind"] as? String == "free" })
      let plan = try XCTUnwrap(free["plan"] as? [String: Any])
      XCTAssertEqual(plan["stub_bytes"] as? UInt64, 5_999_951_872)
      XCTAssertEqual(
        plan["required_human_steps"] as? [String],
        ["enterOneTrueRecovery", "authenticateMachineOwner"])
      XCTAssertEqual(result["one_true_recovery_boot_policy"] as? [String], ["-nc"])
      // On macOS 26.6.2 it is asked to update macOS first, not given the 26.6.2 stub.
      let older = try await run(
        machine(
          device: "apple,j616c", chip: 0x6041, macOS: "26.6.2", boot: "mBoot-18000.161.10",
          recovery: "25.7.83.0.0,0"))
      XCTAssertEqual(older["supported"] as? Bool, true)
      XCTAssertNil(older["firmware"])
      XCTAssertNotNil(older["firmware_error"])
    }

    func testJ873gPlansThePinnedMacOS272StubAndAsksOlderMacOSToUpdate() async throws {
      let result = try await run(
        machine(
          device: "apple,j873g", chip: 0x8152, macOS: "27.2", boot: "mBoot-20457.41.3",
          recovery: "26.2.123.0.0,0"))
      XCTAssertEqual(result["supported"] as? Bool, true)
      let firmware = try XCTUnwrap(result["firmware"] as? [String: Any])
      XCTAssertEqual(firmware["version"] as? String, "27.2")
      XCTAssertEqual(
        (firmware["source_url"] as? String)?.hasSuffix("UniversalMac_27.2_26B123_Restore.ipsw"),
        true)
      XCTAssertEqual(firmware["stub_bytes"] as? UInt64, 5_999_951_872)
      XCTAssertEqual(result["inspection_stub_bytes"] as? UInt64, 5_999_951_872)
      // M6 CPUs run Stage 1 inside the execute window.
      XCTAssertEqual(result["uses_execute_window"] as? Bool, true)
      let candidates = try XCTUnwrap(result["candidates"] as? [[String: Any]])
      let free = try XCTUnwrap(candidates.first { $0["kind"] as? String == "free" })
      let plan = try XCTUnwrap(free["plan"] as? [String: Any])
      XCTAssertEqual(plan["stub_bytes"] as? UInt64, 5_999_951_872)
      XCTAssertEqual(
        plan["required_human_steps"] as? [String],
        ["enterOneTrueRecovery", "authenticateMachineOwner"])
      XCTAssertEqual(result["one_true_recovery_boot_policy"] as? [String], ["-nc"])
      // On macOS 27.0 it is asked to update macOS first, not given the 27.0 stub.
      let older = try await run(
        machine(
          device: "apple,j873g", chip: 0x8152, macOS: "27.0", boot: "mBoot-20457.1.29",
          recovery: "26.1.428.0.0,0"))
      XCTAssertEqual(older["supported"] as? Bool, true)
      XCTAssertNil(older["firmware"])
      XCTAssertNotNil(older["firmware_error"])
    }

    func testNeoUsesTheLargeStubAndCustomBootArguments() async throws {
      let result = try await run(
        machine(
          device: "apple,j700", chip: 0x8140, macOS: "27.2", boot: "mBoot-20457.41.3",
          recovery: "26.2.123.0.0,0"))
      let firmware = try XCTUnwrap(result["firmware"] as? [String: Any])
      XCTAssertEqual(firmware["version"] as? String, "27.2")
      XCTAssertEqual(
        (firmware["source_url"] as? String)?.hasSuffix("UniversalMac_27.2_26B123_Restore.ipsw"),
        true)
      XCTAssertEqual(result["supported"] as? Bool, true)
      XCTAssertEqual(result["inspection_stub_bytes"] as? UInt64, 5_999_951_872)
      XCTAssertEqual(result["one_true_recovery_boot_policy"] as? [String], ["-nca"])
    }

    func testTheJ614sIsNoLongerRefused() async throws {
      let result = try await run(
        machine(device: "apple,j614s", chip: 0x6040, macOS: "26.6.2", boot: "mBoot-20457.1.29"))
      XCTAssertNil(result["unsupported_reason"])
    }

    func testUnknownModelsStopBeforePlanning() async throws {
      let result = try await run(
        machine(device: "apple,j999", chip: 0x6040, macOS: "26.6.2", boot: "mBoot-20457.1.29"))
      XCTAssertEqual(result["supported"] as? Bool, false)
      XCTAssertEqual(result["unsupported_reason"] as? String, "model not in the inspection policy")
      XCTAssertNil(result["candidates"])
    }
  }
#endif
