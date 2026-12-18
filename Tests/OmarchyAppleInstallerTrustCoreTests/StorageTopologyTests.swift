#if os(macOS)
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class StorageTopologyTests: XCTestCase {
    func testProbeReplaysRealM1ProAfterMakeSpaceFixtureWithSingleLimitsCall() throws {
      let fixture = try fixtureDirectory("m1-pro-2026-09-28/after-make-space")
      let runner = RecordingFixtureRunner(directory: fixture)
      let topology = try StorageTopologyProbe(commands: runner).probe()

      XCTAssertEqual(topology.diskIdentifier, "disk0")
      XCTAssertEqual(topology.diskSizeBytes, 1_000_555_581_440)
      XCTAssertTrue(topology.isInternal)
      XCTAssertTrue(topology.isPhysical)
      XCTAssertTrue(topology.isGPT)
      XCTAssertEqual(topology.macOSPhysicalStoreIdentifier, "disk0s2")
      XCTAssertEqual(topology.macOSResizeLimits.minimumPreferredSizeBytes, 221_653_866_905)
      XCTAssertEqual(topology.macOSResizeLimits.minimumNoGuardSizeBytes, 210_916_448_665)
      XCTAssertEqual(topology.macOSResizeLimits.maximumSizeBytes, 994_662_584_320)
      XCTAssertEqual(topology.trappedContainerBytes, 0)
      XCTAssertEqual(topology.recognizeForInstall(), .clean)

      // Free space gap between disk0s2 and disk0s7 is synthesized cleanly.
      let freeSegments = topology.diskSegments.filter(\.isFreeSpace)
      XCTAssertEqual(freeSegments.count, 1)
      if case .freeSpace(let after, _, let size) = freeSegments[0] {
        XCTAssertEqual(after, "disk0s2")
        XCTAssertGreaterThan(size, 40_000_000_000)
      }

      // Single resize limits probe on single-container Mac.
      let limitsCalls = runner.recordedCommands.filter {
        if case .apfsResizeLimits = $0 { return true }
        return false
      }
      XCTAssertEqual(limitsCalls.count, 1)

      // Lossless bridge into removal recognition preserves distinct removal policy.
      let removalSnapshot = try XCTUnwrap(topology.removalSnapshot())
      let removalLayout = try RemovalLayout.recognize(removalSnapshot)
      guard case .freeSpace(let macOS, _, let trappedCeiling) = removalLayout else {
        return XCTFail("Expected removal .freeSpace, got \(removalLayout)")
      }
      XCTAssertEqual(macOS.identifier, "disk0s2")
      XCTAssertNil(trappedCeiling)
    }

    func testProbeReplaysRealConvergedExistingInstallAndUpdateVolumeFixtures() throws {
      for relative in [
        "m1-pro-2026-09-28/converged-before",
        "m1-pro-2026-11-20/update-volume",
      ] {
        let fixture = try fixtureDirectory(relative)
        let runner = RecordingFixtureRunner(directory: fixture)
        let topology = try StorageTopologyProbe(commands: runner).probe()

        XCTAssertEqual(topology.trappedContainerBytes, 0, relative)
        guard case .completeInstalls(let installs) = topology.recognizeForInstall() else {
          return XCTFail("Expected .completeInstalls for \(relative)")
        }
        XCTAssertEqual(installs.count, 1, relative)
        XCTAssertEqual(installs[0].stubPartition.identifier, "disk0s3", relative)
        XCTAssertEqual(installs[0].espPartition.identifier, "disk0s4", relative)
        XCTAssertEqual(installs[0].espPartition.volumeName, "EFI - OMARC", relative)
        XCTAssertEqual(installs[0].bootPartition.identifier, "disk0s5", relative)
        XCTAssertEqual(installs[0].rootPartition.identifier, "disk0s6", relative)
        XCTAssertEqual(installs[0].label, "Omarchy", relative)

        // Stub container is never probed with `resizeContainer limits`.
        let limitsCalls = runner.recordedCommands.filter {
          if case .apfsResizeLimits = $0 { return true }
          return false
        }
        XCTAssertEqual(limitsCalls.count, 1, relative)

        // Removal bridge also recognizes the installation cleanly.
        let removalSnapshot = try XCTUnwrap(topology.removalSnapshot())
        let removalLayout = try RemovalLayout.recognize(removalSnapshot)
        guard case .installation(let installation, _, _, _) = removalLayout else {
          return XCTFail("Expected removal .installation for \(relative), got \(removalLayout)")
        }
        XCTAssertEqual(installation.name, "Omarchy", relative)
        XCTAssertEqual(installation.stub.identifier, "disk0s3", relative)
      }
    }

    func testProbeReplaysRealTrappedContainerFixture() throws {
      let fixture = try fixtureDirectory("trapped-space-apfs-shrink/after-stall")
      let runner = RecordingFixtureRunner(directory: fixture)
      let topology = try StorageTopologyProbe(commands: runner).probe()

      XCTAssertEqual(topology.macOSContainerCeilingBytes, 842_663_104_512)
      XCTAssertEqual(topology.macOSPhysicalStoreSizeBytes, 994_662_584_320)
      XCTAssertEqual(topology.trappedContainerBytes, 151_999_479_808)
      XCTAssertEqual(topology.macOSResizeLimits.minimumPreferredSizeBytes, 500_000_000_000)
      XCTAssertEqual(topology.macOSResizeLimits.minimumNoGuardSizeBytes, 400_000_000_000)
      XCTAssertEqual(topology.trappedTopology, .directToRecovery(trailingFreeBytes: 0))
      XCTAssertEqual(
        topology.recognizeForInstall(),
        .trappedContainer(
          trappedBytes: 151_999_479_808,
          topology: .directToRecovery(trailingFreeBytes: 0)
        )
      )

      let removalSnapshot = try XCTUnwrap(topology.removalSnapshot())
      let removalLayout = try RemovalLayout.recognize(removalSnapshot)
      guard case .trappedSpace(_, let ceiling, _, _) = removalLayout else {
        return XCTFail("Expected removal .trappedSpace, got \(removalLayout)")
      }
      XCTAssertEqual(ceiling, 842_663_104_512)
    }

    func testBareStubAndPartialInstallDistinguishInstallVsRemovalPolicies() throws {
      let bareTopology = Self.makeTopologyWithMiddlePartitions(
        middle: [
          StoragePartition(
            identifier: "disk0s3",
            uuid: "33333333-3333-3333-3333-333333333333",
            contentType: "Apple_APFS",
            offsetBytes: 700_000_000_000,
            sizeBytes: FirmwareCatalog.defaultStubSizeBytes
          )
        ],
        extraContainers: [
          StorageAPFSContainer(
            containerReference: "disk4",
            containerUUID: "44444444-4444-4444-4444-444444444444",
            physicalStoreIdentifier: "disk0s3",
            physicalStoreUUID: "33333333-3333-3333-3333-333333333333",
            capacityCeilingBytes: FirmwareCatalog.defaultStubSizeBytes,
            capacityFreeBytes: FirmwareCatalog.defaultStubSizeBytes - 10_000_000,
            volumes: [
              StorageAPFSVolume(
                identifier: "disk4s1",
                uuid: "55555555-5555-5555-5555-555555555555",
                name: "Omarchy",
                roles: []
              )
            ]
          )
        ]
      )
      XCTAssertTrue(bareTopology.completeExistingInstalls().isEmpty)
      guard case .bareStub(let stubPart, let volumeName) = bareTopology.recognizeForInstall() else {
        return XCTFail("Expected .bareStub")
      }
      XCTAssertEqual(stubPart.identifier, "disk0s3")
      XCTAssertEqual(volumeName, "Omarchy")
      let bareRemoval = try RemovalLayout.recognize(try XCTUnwrap(bareTopology.removalSnapshot()))
      guard case .bareStub(let removalBare, _, _, _) = bareRemoval else {
        return XCTFail("Expected removal .bareStub, got \(bareRemoval)")
      }
      XCTAssertEqual(removalBare.name, "Omarchy")

      // Partial install (stub + ESP + boot, missing root) is not a replace candidate
      // for install planning, while removal recognizes the 3-partition installation
      // (stub + ESP + 1 Linux partition) under its separate proof policy.
      let partialTopology = Self.makeTopologyWithMiddlePartitions(
        middle: [
          StoragePartition(
            identifier: "disk0s3",
            uuid: "33333333-3333-3333-3333-333333333333",
            contentType: "Apple_APFS",
            offsetBytes: 700_000_000_000,
            sizeBytes: FirmwareCatalog.defaultStubSizeBytes
          ),
          StoragePartition(
            identifier: "disk0s4",
            uuid: "44444444-4444-4444-4444-444444444444",
            contentType: "EFI",
            offsetBytes: 700_000_000_000 + FirmwareCatalog.defaultStubSizeBytes,
            sizeBytes: 524_288_000,
            volumeName: "EFI - OMARC"
          ),
          StoragePartition(
            identifier: "disk0s5",
            uuid: "55555555-5555-5555-5555-555555555555",
            contentType: "Linux Filesystem",
            offsetBytes: 700_000_000_000 + FirmwareCatalog.defaultStubSizeBytes + 524_288_000,
            sizeBytes: 2_147_483_648
          ),
        ],
        extraContainers: [
          StorageAPFSContainer(
            containerReference: "disk4",
            containerUUID: "66666666-6666-6666-6666-666666666666",
            physicalStoreIdentifier: "disk0s3",
            physicalStoreUUID: "33333333-3333-3333-3333-333333333333",
            capacityCeilingBytes: FirmwareCatalog.defaultStubSizeBytes,
            capacityFreeBytes: 1_400_000_000,
            volumes: [
              StorageAPFSVolume(
                identifier: "disk4s1",
                uuid: "77777777-7777-7777-7777-777777777777",
                name: "Omarchy",
                roles: ["System"],
                volumeGroupUUID: "88888888-8888-8888-8888-888888888888"
              ),
              StorageAPFSVolume(
                identifier: "disk4s2",
                uuid: "88888888-8888-8888-8888-888888888888",
                name: "Omarchy - Data",
                roles: ["Data"],
                volumeGroupUUID: "88888888-8888-8888-8888-888888888888"
              ),
              StorageAPFSVolume(
                identifier: "disk4s3",
                uuid: "99999999-9999-9999-9999-999999999999",
                name: "Preboot",
                roles: ["Preboot"]
              ),
              StorageAPFSVolume(
                identifier: "disk4s4",
                uuid: "AAAAAAAA-AAAA-AAAA-AAAA-AAAAAAAAAAAA",
                name: "Recovery",
                roles: ["Recovery"]
              ),
            ],
            volumeGroups: [
              StorageAPFSVolumeGroup(
                uuid: "88888888-8888-8888-8888-888888888888",
                systemVolumeIdentifier: "disk4s1",
                dataVolumeIdentifier: "disk4s2"
              )
            ],
            osInstallations: [
              StorageAPFSOSInstallation(
                volumeGroupUUID: "88888888-8888-8888-8888-888888888888",
                label: "Omarchy",
                isStub: true,
                version: "13.5",
                systemVolumeIdentifier: "disk4s1",
                dataVolumeIdentifier: "disk4s2"
              )
            ]
          )
        ]
      )
      XCTAssertTrue(partialTopology.completeExistingInstalls().isEmpty)
      guard case .partialInstall(let parts) = partialTopology.recognizeForInstall() else {
        return XCTFail("Expected .partialInstall")
      }
      XCTAssertEqual(parts.count, 3)
      // Removal policy intentionally allows removing 2-3 partition interrupted installs
      // (after corroborating files/journals), unlike install planning's 4-partition replace rule.
      let partialRemoval = try RemovalLayout.recognize(
        try XCTUnwrap(partialTopology.removalSnapshot())
      )
      guard case .installation(let partialInstall, _, _, _) = partialRemoval else {
        return XCTFail("Expected removal .installation for 3-part partial")
      }
      XCTAssertEqual(partialInstall.linux.count, 1)
    }

    func testSnapshotInspectorReusesTopologyVolumesWithoutCallingAPFSList() throws {
      let topology = Self.makeTopologyWithMiddlePartitions(middle: [], extraContainers: [])
      let runner = RecordingMacCommandRunner { command in
        switch command {
        case .apfsSnapshots(let vol) where vol.rawValue == "disk3s5":
          return try PropertyListSerialization.data(
            fromPropertyList: [
              "Snapshots": [
                [
                  "SnapshotName": "com.apple.TimeMachine.2026-12-19-080000.local",
                  "LimitingContainerShrink": true,
                ]
              ]
            ],
            format: .xml,
            options: 0
          )
        case .apfsSnapshots:
          return try PropertyListSerialization.data(
            fromPropertyList: ["Snapshots": []],
            format: .xml,
            options: 0
          )
        default:
          XCTFail("Unexpected command when topology already has volumes: \(command)")
          return Data()
        }
      }

      let constraint = APFSSnapshotInspector(commands: runner).constraint(in: topology)
      XCTAssertEqual(constraint, .timeMachine)
      XCTAssertFalse(
        runner.recorded.contains {
          if case .apfsVolumes = $0 { return true }
          return false
        }
      )
    }

    func testNativeHostInspectionGateProbesOnceAndZeroEngineUnpacks() async throws {
      let topology = Self.makeTopologyWithMiddlePartitions(middle: [], extraContainers: [])
      let firmware = HostFirmwareProfile(
        deviceClass: "j314sap",
        chipID: 0x6000,
        systemFirmwareVersion: "iBoot-10151.140.19",
        macOSVersion: "15.6",
        sfrRestoreVersion: "23.10.220.0.0,0"
      )
      let probeCount = Counter()
      let captured = Box<StorageTopology>()
      let gate = HostInspectionGate.native(
        observeHelperWork: { .idle },
        detectActiveResize: { .none },
        probeTopology: {
          probeCount.increment()
          return topology
        },
        inspectHost: { probed in
          AppleSiliconHostInspection(
            identity: AppleMacIdentity(
              model: "MacBookPro18,3",
              chip: "Apple M1 Pro",
              deviceIdentifier: "apple,j314s"
            ),
            eligibility: .requiresSignedCatalog,
            macOSVersion: "Version 15.6",
            powerSource: .ac,
            fileVaultEnabled: probed.fileVaultEnabled,
            storage: probed.apfsStorageInspection
          )
        },
        readFirmware: { firmware },
        onTopologyCaptured: { captured.set($0) }
      )

      let outcome = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )
      guard case .inspected(let host, let engine, let transcript, let failure) = outcome else {
        return XCTFail("Expected .inspected, got \(outcome)")
      }
      XCTAssertEqual(probeCount.value, 1)
      XCTAssertEqual(captured.get(), topology)
      XCTAssertEqual(host.identity.deviceIdentifier, "apple,j314s")
      XCTAssertEqual(engine?.support, .supported)
      // `makeTopologyWithMiddlePartitions(middle: [])` has both macOS resize
      // (disk0s2) and a 294 GB unallocated free extent between disk0s2 and disk0s7.
      XCTAssertEqual(engine?.inventory?.candidates.count, 2)
      XCTAssertNotNil(transcript)
      XCTAssertNil(failure)
    }

    func testNativeHostInspectionGateShortCircuitsTrappedContainerWithoutExtraDiskutilCalls()
      async throws
    {
      let fixture = try fixtureDirectory("trapped-space-apfs-shrink/after-stall")
      let runner = RecordingFixtureRunner(directory: fixture)
      let topology = try StorageTopologyProbe(commands: runner).probe()
      let firmwareReadCount = Counter()
      let gate = HostInspectionGate.native(
        observeHelperWork: { .idle },
        detectActiveResize: { .none },
        probeTopology: { topology },
        inspectHost: { probed in
          AppleSiliconHostInspection(
            identity: AppleMacIdentity(
              model: "MacBookPro18,3",
              chip: "Apple M1 Pro",
              deviceIdentifier: "apple,j314s"
            ),
            eligibility: .requiresSignedCatalog,
            macOSVersion: "Version 15.6",
            powerSource: .ac,
            fileVaultEnabled: probed.fileVaultEnabled,
            storage: probed.apfsStorageInspection
          )
        },
        readFirmware: {
          firmwareReadCount.increment()
          return HostFirmwareProfile(
            deviceClass: "j314sap",
            chipID: 0x6000,
            systemFirmwareVersion: "iBoot-10151.140.19",
            macOSVersion: "15.6",
            sfrRestoreVersion: "23.10.220.0.0,0"
          )
        }
      )

      let outcome = try await gate.run(
        engineUnavailableMessage: "unavailable",
        engineIdentityMismatchMessage: "mismatch"
      )
      guard case .trappedContainer(_, let trappedTopology, let notch, let recoverable) = outcome
      else {
        return XCTFail("Expected .trappedContainer, got \(outcome)")
      }
      XCTAssertEqual(trappedTopology, .directToRecovery(trailingFreeBytes: 0))
      XCTAssertNotNil(notch)
      XCTAssertTrue(recoverable)
      XCTAssertEqual(firmwareReadCount.value, 0)
    }

    func testLiveReadOnlyTopologyAndFirmwareProbeMatchHostInspector() throws {
      let host = try AppleSiliconHostInspector().inspect()
      let topology = try StorageTopologyProbe().probe()
      let hostFromTopology = try AppleSiliconHostInspector().inspect(using: topology)
      let firmware = try IOKitHostFirmwareReader().read()

      XCTAssertEqual(hostFromTopology.identity, host.identity)
      XCTAssertEqual(try firmware.normalizedDeviceIdentifier(), host.identity.deviceIdentifier)
      XCTAssertEqual(topology.macOSPhysicalStoreIdentifier, host.storage.physicalStoreIdentifier)
      XCTAssertEqual(topology.macOSContainerIdentifier, host.storage.containerIdentifier)
      XCTAssertGreaterThan(topology.diskSizeBytes, 0)
      XCTAssertGreaterThan(topology.macOSResizeLimits.minimumPreferredSizeBytes, 0)
    }

    // MARK: - Helpers

    private func fixtureDirectory(_ relative: String) throws -> URL {
      let url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .appendingPathComponent("Fixtures", isDirectory: true)
        .appendingPathComponent(relative, isDirectory: true)
      guard FileManager.default.fileExists(atPath: url.path) else {
        throw NSError(domain: "StorageTopologyTests", code: 1)
      }
      return url
    }

    static func makeTopologyWithMiddlePartitions(
      middle: [StoragePartition],
      extraContainers: [StorageAPFSContainer]
    ) -> StorageTopology {
      let diskSize: UInt64 = 1_000_000_000_000
      let isc = StoragePartition(
        identifier: "disk0s1",
        uuid: "11111111-1111-1111-1111-111111111111",
        contentType: "Apple_APFS_ISC",
        offsetBytes: 24_576,
        sizeBytes: 524_288_000
      )
      let macOSSize: UInt64 = 699_000_000_000
      let macOS = StoragePartition(
        identifier: "disk0s2",
        uuid: "22222222-2222-2222-2222-222222222222",
        contentType: "Apple_APFS",
        offsetBytes: 524_312_576,
        sizeBytes: macOSSize
      )
      let recovery = StoragePartition(
        identifier: "disk0s7",
        uuid: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
        contentType: "Apple_APFS_Recovery",
        offsetBytes: 994_000_000_000,
        sizeBytes: 5_368_664_064
      )
      let macOSContainer = StorageAPFSContainer(
        containerReference: "disk3",
        containerUUID: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
        physicalStoreIdentifier: "disk0s2",
        physicalStoreUUID: macOS.uuid,
        capacityCeilingBytes: macOSSize,
        capacityFreeBytes: 400_000_000_000,
        volumes: [
          StorageAPFSVolume(
            identifier: "disk3s1",
            uuid: "D1111111-1111-1111-1111-111111111111",
            name: "Macintosh HD",
            roles: ["System"],
            capacityInUseBytes: 15_000_000_000,
            volumeGroupUUID: "E1111111-1111-1111-1111-111111111111"
          ),
          StorageAPFSVolume(
            identifier: "disk3s5",
            uuid: "D2222222-2222-2222-2222-222222222222",
            name: "Data",
            roles: ["Data"],
            capacityInUseBytes: 280_000_000_000,
            volumeGroupUUID: "E1111111-1111-1111-1111-111111111111"
          ),
          StorageAPFSVolume(
            identifier: "disk3s2",
            uuid: "D3333333-3333-3333-3333-333333333333",
            name: "Preboot",
            roles: ["Preboot"]
          ),
          StorageAPFSVolume(
            identifier: "disk3s3",
            uuid: "D4444444-4444-4444-4444-444444444444",
            name: "Recovery",
            roles: ["Recovery"]
          ),
        ],
        volumeGroups: [
          StorageAPFSVolumeGroup(
            uuid: "E1111111-1111-1111-1111-111111111111",
            systemVolumeIdentifier: "disk3s1",
            dataVolumeIdentifier: "disk3s5"
          )
        ],
        osInstallations: [
          StorageAPFSOSInstallation(
            volumeGroupUUID: "E1111111-1111-1111-1111-111111111111",
            label: "Macintosh HD",
            isStub: false,
            version: "15.6",
            systemVolumeIdentifier: "disk3s1",
            dataVolumeIdentifier: "disk3s5"
          )
        ],
        resizeLimits: APFSResizeLimits(
          minimumPreferredSizeBytes: 310_000_000_000,
          minimumNoGuardSizeBytes: 300_000_000_000,
          currentSizeBytes: macOSSize,
          maximumSizeBytes: macOSSize
        )
      )
      return StorageTopology(
        diskIdentifier: "disk0",
        deviceTreePath: "IODeviceTree:/arm-io/ans",
        diskSizeBytes: diskSize,
        contentScheme: "GUID_partition_scheme",
        isInternal: true,
        isPhysical: true,
        fileVaultEnabled: true,
        macOSContainerIdentifier: "disk3",
        macOSContainerUUID: macOSContainer.containerUUID,
        macOSPhysicalStoreIdentifier: "disk0s2",
        macOSPhysicalStoreUUID: macOS.uuid,
        macOSContainerSizeBytes: macOSSize,
        macOSContainerCeilingBytes: macOSSize,
        macOSContainerFreeBytes: 400_000_000_000,
        macOSPhysicalStoreSizeBytes: macOSSize,
        macOSResizeLimits: macOSContainer.resizeLimits!,
        partitions: [isc, macOS] + middle + [recovery],
        containers: [macOSContainer] + extraContainers
      )
    }
  }

  private final class RecordingFixtureRunner: StorageTopologyCommandRunning, @unchecked Sendable {
    private let directory: URL
    private let lock = NSLock()
    private var commands = [StorageTopologyCommand]()

    init(directory: URL) {
      self.directory = directory
    }

    var recordedCommands: [StorageTopologyCommand] {
      lock.withLock { commands }
    }

    func run(_ command: StorageTopologyCommand) throws -> Data {
      lock.withLock { commands.append(command) }
      let file: URL
      switch command {
      case .rootDiskInfo:
        file = directory.appendingPathComponent("info-root.plist")
      case .internalPhysicalDisks:
        file = directory.appendingPathComponent("list.plist")
      case .diskInfo(let disk):
        file = directory.appendingPathComponent("info/\(disk.rawValue).plist")
      case .partitionInfo(let part):
        file = directory.appendingPathComponent("info/\(part.rawValue).plist")
      case .apfsListAll:
        file = directory.appendingPathComponent("apfs-list.plist")
      case .apfsListVolumeGroupsAll:
        file = directory.appendingPathComponent("apfs-volumegroups.plist")
      case .apfsResizeLimits:
        let candidate = directory.appendingPathComponent("macos-limits.plist")
        if FileManager.default.fileExists(atPath: candidate.path) {
          file = candidate
        } else {
          return try PropertyListSerialization.data(
            fromPropertyList: [
              "MinimumSizePreferred": 200_000_000_000,
              "MinimumSizeNoGuard": 190_000_000_000,
            ],
            format: .xml,
            options: 0
          )
        }
      case .apfsListSnapshots:
        return try PropertyListSerialization.data(
          fromPropertyList: ["Snapshots": []],
          format: .xml,
          options: 0
        )
      }
      return try Data(contentsOf: file)
    }
  }

  private final class RecordingMacCommandRunner: ReadOnlyMacCommandRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var commands = [ReadOnlyMacCommand]()
    private let handler: @Sendable (ReadOnlyMacCommand) throws -> Data

    init(handler: @escaping @Sendable (ReadOnlyMacCommand) throws -> Data) {
      self.handler = handler
    }

    var recorded: [ReadOnlyMacCommand] {
      lock.withLock { commands }
    }

    func run(_ command: ReadOnlyMacCommand) throws -> Data {
      lock.withLock { commands.append(command) }
      return try handler(command)
    }
  }

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    func increment() { lock.withLock { count += 1 } }
    var value: Int { lock.withLock { count } }
  }

  private final class Box<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?
    func set(_ value: T) { lock.withLock { stored = value } }
    func get() -> T? { lock.withLock { stored } }
  }
#endif
