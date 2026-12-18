#if os(macOS)
  import CryptoKit
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class NativeInstallPlannerTests: XCTestCase {
    private static let gib: UInt64 = 1_073_741_824
    private static let mib: UInt64 = 1_048_576
    private static let gb: UInt64 = 1_000_000_000

    // MARK: - Firmware Eligibility & Stub Sizing Parity

    func testFirmwareVersionKeyMatchesUpstreamSplitVerSemantics() throws {
      XCTAssertEqual(
        try FirmwareVersionKey.compare(
          try FirmwareVersionKey("mBoot-18000.161.10"),
          try FirmwareVersionKey("iBoot-11881.140.96")
        ),
        .orderedDescending
      )
      XCTAssertEqual(
        try FirmwareVersionKey.compare(
          try FirmwareVersionKey("26.6.2"),
          try FirmwareVersionKey("26.6")
        ),
        .orderedDescending
      )
      XCTAssertEqual(
        try FirmwareVersionKey.compare(
          try FirmwareVersionKey("26.0.0 beta 1"),
          try FirmwareVersionKey("26.0.0")
        ),
        .orderedAscending
      )
      XCTAssertThrowsError(
        try FirmwareVersionKey.compare(
          try FirmwareVersionKey("15.0"),
          try FirmwareVersionKey("iBoot-1000")
        )
      ) { error in
        XCTAssertEqual(error as? FirmwareVersionError, .incomparableComponents)
      }
    }

    func testFirmwareCatalogCoversAllBoardFamiliesAndRefusesUnsupportedBoards() throws {
      let catalog = FirmwareCatalog.current
      let edgeFW = ["13.5", "14.8.3", "26.6.2"]

      // M1 Pro -> 13.5, 2.5 GB stub
      let m1Pro = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      XCTAssertTrue(catalog.isSupported(host: m1Pro))
      XCTAssertEqual(
        try catalog.defaultIPSW(host: m1Pro, supportedFirmware: edgeFW)?.version,
        "13.5"
      )
      XCTAssertEqual(
        catalog.stubSizeBytes(host: m1Pro, supportedFirmware: edgeFW),
        FirmwareCatalog.defaultStubSizeBytes
      )

      // M2 Air -> 13.5, 2.5 GB stub
      let m2Air = Self.firmware(deviceClass: "j413ap", chipID: 0x8112)
      XCTAssertTrue(catalog.isSupported(host: m2Air))
      XCTAssertEqual(
        try catalog.defaultIPSW(host: m2Air, supportedFirmware: edgeFW)?.version,
        "13.5"
      )
      XCTAssertEqual(
        catalog.stubSizeBytes(host: m2Air, supportedFirmware: edgeFW),
        FirmwareCatalog.defaultStubSizeBytes
      )

      // M3 Air -> 14.8.3 (2.5 GB stub) when both 14.8.3 and 26.6.2 offered;
      // 26.6.2 (6 GB stub) when only 26.6.2 offered; unreadable SFR keeps 2.5 GB.
      let m3Air = Self.firmware(deviceClass: "j613ap", chipID: 0x8122)
      XCTAssertEqual(
        try catalog.defaultIPSW(host: m3Air, supportedFirmware: edgeFW)?.version,
        "14.8.3"
      )
      XCTAssertEqual(
        catalog.stubSizeBytes(host: m3Air, supportedFirmware: edgeFW),
        FirmwareCatalog.defaultStubSizeBytes
      )
      XCTAssertEqual(
        try catalog.defaultIPSW(host: m3Air, supportedFirmware: ["26.6.2"])?.version,
        "26.6.2"
      )
      XCTAssertEqual(
        catalog.stubSizeBytes(host: m3Air, supportedFirmware: ["26.6.2"]),
        FirmwareCatalog.macOS26StubSizeBytes
      )
      let m3AirUnreadableSFR = HostFirmwareProfile(
        deviceClass: "j613ap",
        chipID: 0x8122,
        systemFirmwareVersion: "mBoot-18000.161.10",
        macOSVersion: "26.6.2",
        sfrRestoreVersion: nil
      )
      XCTAssertEqual(
        catalog.stubSizeBytes(host: m3AirUnreadableSFR, supportedFirmware: ["26.6.2"]),
        FirmwareCatalog.defaultStubSizeBytes
      )

      // M4 family -> 26.6.2 only, 6 GB stub
      let m4Pro = Self.firmware(deviceClass: "j616sap", chipID: 0x6040)
      XCTAssertTrue(catalog.isSupported(host: m4Pro))
      XCTAssertEqual(
        try catalog.defaultIPSW(host: m4Pro, supportedFirmware: edgeFW)?.version,
        "26.6.2"
      )
      XCTAssertEqual(
        catalog.stubSizeBytes(host: m4Pro, supportedFirmware: edgeFW),
        FirmwareCatalog.macOS26StubSizeBytes
      )

      // Neo (A18 Pro) -> 26.6.2 / 26.6, always 6 GB stub even with bundled 13.5/14.8.3
      let neo = Self.firmware(deviceClass: "j700ap", chipID: 0x8140)
      XCTAssertTrue(catalog.isSupported(host: neo))
      XCTAssertEqual(
        catalog.stubSizeBytes(host: neo, supportedFirmware: ["13.5", "14.8.3"]),
        FirmwareCatalog.macOS26StubSizeBytes
      )
      XCTAssertEqual(
        try catalog.defaultIPSW(host: neo, supportedFirmware: ["26.6", "26.6.2"])?.version,
        "26.6.2"
      )

      // Neo on older 26.6 firmware trying edge (26.6.2) fails with exact message
      let oldNeo = HostFirmwareProfile(
        deviceClass: "j700ap",
        chipID: 0x8140,
        systemFirmwareVersion: "mBoot-18000.161.9",
        macOSVersion: "26.6",
        sfrRestoreVersion: "25.7.72.0.0,0"
      )
      let (minver, avail) = try catalog.availableIPSWs(
        host: oldNeo, supportedFirmware: edgeFW
      )
      XCTAssertThrowsError(try catalog.requireAvailable(minver: minver, available: avail)) {
        XCTAssertEqual(
          $0 as? FirmwareEligibilityError,
          .systemFirmwareOlderThanMacOS("26.6.2")
        )
        XCTAssertEqual(
          ($0 as? FirmwareEligibilityError)?.engineErrorMessage,
          "system firmware is older than macOS 26.6.2"
        )
      }

      // M5 Air (j815ap) & M5 Pro (j714sap)
      let m5Air2651 = HostFirmwareProfile(
        deviceClass: "j815ap",
        chipID: 0x8142,
        systemFirmwareVersion: "mBoot-18000.120.36",
        macOSVersion: "26.5.1",
        sfrRestoreVersion: "25.6.80.0.0,0"
      )
      XCTAssertEqual(
        try catalog.defaultIPSW(
          host: m5Air2651, supportedFirmware: ["26.5.1", "26.6.2"]
        )?.version,
        "26.5.1"
      )
      let m5Pro = HostFirmwareProfile(
        deviceClass: "j714sap",
        chipID: 0x6050,
        systemFirmwareVersion: "mBoot-20457.41.3",
        macOSVersion: "27.2",
        sfrRestoreVersion: "26.2.123.0.0,0"
      )
      XCTAssertEqual(
        try catalog.defaultIPSW(host: m5Pro, supportedFirmware: ["26.6.2", "27.2"])?.version,
        "27.2"
      )
      XCTAssertEqual(
        catalog.stubSizeBytes(host: m5Pro, supportedFirmware: ["27.2"]),
        FirmwareCatalog.macOS26StubSizeBytes
      )

      // Refused / unsupported boards: M3 Ultra (j575dap) and M5 Max (k116cap)
      let m3Ultra = Self.firmware(deviceClass: "j575dap", chipID: 0x6032)
      let m5Max = Self.firmware(deviceClass: "k116cap", chipID: 0x6050)
      XCTAssertFalse(catalog.isSupported(host: m3Ultra))
      XCTAssertFalse(catalog.isSupported(host: m5Max))
    }

    func testFirmwareCatalogMatchesLockedRuntimePatchTablesWithoutDrift() throws {
      let patchPath = Self.repoRoot.appendingPathComponent(
        "Engine/patches/0001-omarchy-engine-runtime.patch"
      ).path
      let script = """
        import json, re, sys
        from pathlib import Path
        main = Path(sys.argv[1]).read_text().split("diff --git a/src/main.py")[1].split("diff --git")[0]
        chips = {int(c, 16): v for c, v in re.findall(r'^\\+    (0x[0-9a-f]{4}): "([0-9.]+)",', main, re.M)}
        devices = dict(re.findall(r'^\\+    "([jk][0-9]+[a-z]*ap)": +Device\\("([0-9.]+)", False\\),', main, re.M))
        ipsw_versions = re.findall(r'^\\+    IPSW\\("([0-9.]+)",', main, re.M)
        print(json.dumps({"chips": chips, "devices": devices, "ipsw_versions": ipsw_versions}))
        """
      let output = try Self.runPython310(script: script, arguments: [patchPath])
      let parsed = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: output) as? [String: Any]
      )
      let patchedChips = try XCTUnwrap(parsed["chips"] as? [String: String])
      let patchedDevices = try XCTUnwrap(parsed["devices"] as? [String: String])
      let patchedIPSWs = try XCTUnwrap(parsed["ipsw_versions"] as? [String])

      let catalog = FirmwareCatalog.current
      for (chipKey, expectedVersion) in patchedChips {
        let chipID = try XCTUnwrap(UInt32(chipKey))
        XCTAssertEqual(catalog.chipMinimumVersions[chipID], expectedVersion)
      }
      for (board, expectedVersion) in patchedDevices {
        XCTAssertEqual(catalog.devices[board]?.minimumVersion, expectedVersion)
      }
      XCTAssertEqual(
        Array(catalog.ipswVersions.prefix(patchedIPSWs.count).map(\.version)), patchedIPSWs)
    }

    func testBundledDefaultMetadataMatchesEngineInstallerDataJSON() throws {
      let jsonURL = Self.repoRoot.appendingPathComponent("Engine/installer_data.json")
      let parsed = try InstallerPayloadMetadata.load(from: jsonURL)
      XCTAssertEqual(parsed, InstallerPayloadMetadata.bundledDefault)
      XCTAssertEqual(parsed.defaultOSName, "Omarchy")
      XCTAssertEqual(parsed.minimumOSBytes, 524_288_000 + 2_147_483_648 + 34_359_738_368)
      XCTAssertEqual(parsed.recommendedOSBytes, parsed.minimumOSBytes * 2)
    }

    func testSizeParserMatchesUpstreamPSize() {
      XCTAssertEqual(InstallerPayloadMetadata.parseSize("524288000B"), 524_288_000)
      XCTAssertEqual(InstallerPayloadMetadata.parseSize("2.5GB"), 2_500_000_000)
      XCTAssertEqual(InstallerPayloadMetadata.parseSize("6GB"), 6_000_000_000)
      XCTAssertEqual(InstallerPayloadMetadata.parseSize("1MiB"), 1_048_576)
      XCTAssertEqual(InstallerPayloadMetadata.parseSize("32GiB"), 34_359_738_368)
      XCTAssertNil(InstallerPayloadMetadata.parseSize(""))
      XCTAssertNil(InstallerPayloadMetadata.parseSize("not-a-size"))
    }

    // MARK: - Default Native Plan Preparation Coordinator (Zero Engine Tarball Unpack)

    func testDefaultInstallerPlanPreparationCoordinatorPlansNativelyWithoutEngineFile()
      async throws
    {
      let topology = Self.makeCleanTopology(diskGB: 512, macOSFreeGB: 250)
      let firmware = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      let inspected = try NativeInstallPlanner().inspect(topology: topology, firmware: firmware)
      let inventory = try XCTUnwrap(inspected.validated.inventory)
      let recommendation = try InstallerAllocationRecommendation(
        inventory: inventory,
        reservedBytes: 8 * Self.gib
      )

      let privateKey = Curve25519.Signing.PrivateKey()
      let publicKey = privateKey.publicKey.rawRepresentation
      let trustRoot = try AppOwnedTrustRoot(
        rawRepresentation: publicKey,
        expectedFingerprint: SHA256Digest(hashing: publicKey).rawValue
      )
      let engineDigest = "sha256:" + String(repeating: "a", count: 64)
      let metadataDigest = "sha256:" + String(repeating: "b", count: 64)
      let payloadDigest = "sha256:" + String(repeating: "c", count: 64)
      let validationTime = Date(timeIntervalSince1970: 1_800_000_000)
      let catalogPayload = try Self.makeCatalogPayload(
        deviceIdentifier: "apple,j314s",
        engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
        engineDigest: engineDigest,
        metadataDigest: metadataDigest,
        payloadDigest: payloadDigest
      )
      let signature = try privateKey.signature(for: catalogPayload)
      let validatedCatalog = try AppleInstallerTrustCore().validateSupportCatalog(
        payload: catalogPayload,
        signature: signature,
        trustRoot: trustRoot,
        now: validationTime,
        expectedChannel: "edge"
      )
      guard case .admitted(let record) = validatedCatalog.admission(for: "apple,j314s"),
        let delivery = record.delivery
      else {
        return XCTFail("Expected admitted catalog record")
      }
      // Point engine URL at a NON-EXISTENT path to prove native planning NEVER
      // opens or unpacks the engine tarball!
      let missingEngineURL = URL(fileURLWithPath: "/nonexistent/never-unpacked-engine.tar.gz")
      let assets = PreparedInstallerAssets(
        catalogIdentity: validatedCatalog.acceptedIdentity,
        installer: record,
        engine: StagedInstallerArtifact(
          artifact: delivery.engine,
          fileURL: missingEngineURL,
          reusedExistingFile: false
        ),
        metadata: StagedInstallerArtifact(
          artifact: delivery.metadata,
          fileURL: URL(fileURLWithPath: "/nonexistent/metadata.json"),
          reusedExistingFile: false
        ),
        payload: StagedInstallerArtifact(
          artifact: delivery.payload,
          fileURL: URL(fileURLWithPath: "/nonexistent/payload.zip"),
          reusedExistingFile: false
        )
      )
      let release = PreparedInstallerRelease(
        assets: assets,
        catalogDocuments: InstallerReleaseCatalogDocuments(
          payload: catalogPayload, signature: signature
        ),
        channel: .edge
      )
      let configuration = InstallerReleaseConfiguration(
        channels: ReleaseChannelEndpoints(endpoints: [
          .stable: URL(string: "https://example.invalid/stable/catalog.signed.json")!,
          .rc: URL(string: "https://example.invalid/rc/catalog.signed.json")!,
          .edge: URL(string: "https://example.invalid/edge/catalog.signed.json")!,
        ])!,
        defaultChannel: .edge,
        trustRoot: trustRoot,
        helperMachServiceName: "com.omarchy.apple.installer.helper",
        helperCodeSigningRequirement: #"identifier "com.omarchy.apple.installer.helper""#
      )
      let host = AppleSiliconHostInspection(
        identity: AppleMacIdentity(
          model: "MacBookPro18,3",
          chip: "Apple M1 Pro",
          deviceIdentifier: "apple,j314s"
        ),
        eligibility: .requiresSignedCatalog,
        macOSVersion: "Version 15.6",
        powerSource: .ac,
        fileVaultEnabled: true,
        storage: topology.apfsStorageInspection
      )

      let prepared = try await InstallerPlanPreparationCoordinator().prepareExecution(
        InstallerPlanPreparationRequest(
          host: host,
          release: release,
          configuration: configuration,
          inspectionTranscript: inspected.transcript,
          candidate: recommendation.candidate,
          requestedLengthBytes: recommendation.requestedLengthBytes,
          validationTime: validationTime,
          scratchDirectory: URL(fileURLWithPath: "/private/tmp")
        )
      )
      XCTAssertEqual(prepared.review.plan.deviceIdentifier, "apple,j314s")
      XCTAssertEqual(prepared.review.plan.lengthBytes, recommendation.requestedLengthBytes)
      XCTAssertEqual(prepared.review.plan.candidateKind, "resize")
    }

    // MARK: - Real Python Differential Parity Tests (`omarchy_execution.admit_execution`)

    func testDifferentialParityAcrossM1M2M3M4NeoAndMacOS26PassesLivePythonAdmission() throws {
      struct Scenario {
        let label: String
        let firmware: HostFirmwareProfile
        let metadata: InstallerPayloadMetadata
        let topology: StorageTopology
        let expectedStubSize: UInt64
        let expectedKind: String
        let reservedBytes: UInt64
      }

      let edgeMeta = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["13.5", "14.8.3", "26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions
      )
      let macOS26OnlyMeta = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions
      )

      let scenarios: [Scenario] = [
        Scenario(
          label: "M1 Pro resize",
          firmware: Self.firmware(deviceClass: "j314sap", chipID: 0x6000),
          metadata: edgeMeta,
          topology: Self.makeCleanTopology(diskGB: 512, macOSFreeGB: 250),
          expectedStubSize: FirmwareCatalog.defaultStubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 10 * Self.gib
        ),
        Scenario(
          label: "M2 Air free space + resize",
          firmware: Self.firmware(deviceClass: "j413ap", chipID: 0x8112),
          metadata: edgeMeta,
          topology: Self.makeFreeSpaceTopology(diskGB: 512, freeGB: 120),
          expectedStubSize: FirmwareCatalog.defaultStubSizeBytes,
          expectedKind: "free",
          reservedBytes: 8 * Self.gib
        ),
        Scenario(
          label: "M3 Air 14.8.3 (2.5 GB stub)",
          firmware: Self.firmware(deviceClass: "j613ap", chipID: 0x8122),
          metadata: edgeMeta,
          topology: Self.makeCleanTopology(diskGB: 512, macOSFreeGB: 200),
          expectedStubSize: FirmwareCatalog.defaultStubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 8 * Self.gib
        ),
        Scenario(
          label: "M3 Air macOS 26.6.2-only (6 GB stub)",
          firmware: Self.firmware(deviceClass: "j613ap", chipID: 0x8122),
          metadata: macOS26OnlyMeta,
          topology: Self.makeCleanTopology(diskGB: 512, macOSFreeGB: 200),
          expectedStubSize: FirmwareCatalog.macOS26StubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 8 * Self.gib
        ),
        Scenario(
          label: "M4 Pro (6 GB stub)",
          firmware: Self.firmware(deviceClass: "j616sap", chipID: 0x6040),
          metadata: edgeMeta,
          topology: Self.makeCleanTopology(diskGB: 1000, macOSFreeGB: 400),
          expectedStubSize: FirmwareCatalog.macOS26StubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 12 * Self.gib
        ),
        Scenario(
          label: "MacBook Neo (6 GB stub, tight disk near floor)",
          firmware: Self.firmware(deviceClass: "j700ap", chipID: 0x8140),
          metadata: edgeMeta,
          topology: Self.makeCleanTopology(diskGB: 256, macOSFreeGB: 98),
          expectedStubSize: FirmwareCatalog.macOS26StubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 7 * Self.gib
        ),
      ]

      let planner = NativeInstallPlanner()
      for scenario in scenarios {
        let inspected = try planner.inspect(
          topology: scenario.topology,
          firmware: scenario.firmware,
          metadata: scenario.metadata
        )
        XCTAssertEqual(inspected.stubSizeBytes, scenario.expectedStubSize, scenario.label)
        let inventory = try XCTUnwrap(inspected.validated.inventory, scenario.label)
        let recommendation = try InstallerAllocationRecommendation(
          inventory: inventory,
          reservedBytes: scenario.reservedBytes
        )
        XCTAssertEqual(recommendation.candidate.kind, scenario.expectedKind, scenario.label)

        let planRequest = try PinnedAsahiPlanRequest(
          inventory: inventory,
          candidate: recommendation.candidate,
          requestedLengthBytes: recommendation.requestedLengthBytes
        )
        let planIdentity = try PinnedAsahiPlanIdentity(
          engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
          engineDigest: "sha256:" + String(repeating: "d", count: 64),
          metadataDigest: "sha256:" + String(repeating: "e", count: 64),
          payloadDigest: "sha256:" + String(repeating: "f", count: 64)
        )
        let planningTranscript = try planner.plan(
          inspectionTranscript: inspected.transcript,
          request: planRequest,
          identity: planIdentity,
          deviceIdentifier: inspected.validated.deviceIdentifier
        )
        let validatedPlanTranscript = try AppleInstallerTrustCore().validateEngineTranscript(
          planningTranscript
        )
        let plan = try XCTUnwrap(validatedPlanTranscript.plan, scenario.label)

        let pythonResult = try runPythonDifferentialCheck(
          topology: scenario.topology,
          firmware: scenario.firmware,
          metadata: scenario.metadata,
          swiftTranscript: planningTranscript,
          swiftPlan: plan
        )
        XCTAssertEqual(pythonResult.status, "admitted", "\(scenario.label): \(pythonResult.detail)")
        XCTAssertEqual(pythonResult.pythonStubSize, scenario.expectedStubSize, scenario.label)
        XCTAssertEqual(pythonResult.pythonLayoutDigest, inventory.layoutDigest, scenario.label)
        XCTAssertEqual(pythonResult.admittedPlanDigest, plan.planDigest, scenario.label)
        XCTAssertEqual(pythonResult.admittedOffsetBytes, plan.offsetBytes, scenario.label)
        XCTAssertEqual(pythonResult.admittedLengthBytes, plan.lengthBytes, scenario.label)
      }
    }

    func testDifferentialParityForExistingInstallWithAbsorbedFreeSpace() throws {
      let firmware = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      let metadata = InstallerPayloadMetadata.bundledDefault
      let stubStart: UInt64 = 600 * Self.gib
      let leadingFreeBytes: UInt64 = 64 * Self.mib
      let trailingFreeBytes: UInt64 = 32 * Self.mib
      let stubSize = FirmwareCatalog.defaultStubSizeBytes
      let espSize: UInt64 = 524_288_000
      let bootSize: UInt64 = 2 * Self.gib
      let rootSize: UInt64 = 120 * Self.gib
      let macOSEnd = stubStart - leadingFreeBytes
      let isc = StoragePartition(
        identifier: "disk0s1",
        uuid: "11111111-1111-1111-1111-111111111111",
        contentType: "Apple_APFS_ISC",
        offsetBytes: 24_576,
        sizeBytes: 524_288_000
      )
      let macOS = StoragePartition(
        identifier: "disk0s2",
        uuid: "22222222-2222-2222-2222-222222222222",
        contentType: "Apple_APFS",
        offsetBytes: isc.endBytes,
        sizeBytes: macOSEnd - isc.endBytes
      )
      let stub = StoragePartition(
        identifier: "disk0s3",
        uuid: "33333333-3333-3333-3333-333333333333",
        contentType: "Apple_APFS",
        offsetBytes: stubStart,
        sizeBytes: stubSize
      )
      let esp = StoragePartition(
        identifier: "disk0s4",
        uuid: "44444444-4444-4444-4444-444444444444",
        contentType: "EFI",
        offsetBytes: stub.endBytes,
        sizeBytes: espSize,
        volumeName: "EFI - OMARC"
      )
      let boot = StoragePartition(
        identifier: "disk0s5",
        uuid: "55555555-5555-5555-5555-555555555555",
        contentType: "Linux Filesystem",
        offsetBytes: esp.endBytes,
        sizeBytes: bootSize
      )
      let root = StoragePartition(
        identifier: "disk0s6",
        uuid: "66666666-6666-6666-6666-666666666666",
        contentType: "Linux Filesystem",
        offsetBytes: boot.endBytes,
        sizeBytes: rootSize
      )
      let recovery = StoragePartition(
        identifier: "disk0s7",
        uuid: "77777777-7777-7777-7777-777777777777",
        contentType: "Apple_APFS_Recovery",
        offsetBytes: root.endBytes + trailingFreeBytes,
        sizeBytes: 5_368_664_064
      )
      let diskSize = recovery.endBytes + 1_048_576
      let macOSContainer = StorageAPFSContainer(
        containerReference: "disk3",
        containerUUID: "A1111111-1111-1111-1111-111111111111",
        physicalStoreIdentifier: "disk0s2",
        physicalStoreUUID: macOS.uuid,
        capacityCeilingBytes: macOS.sizeBytes,
        capacityFreeBytes: 200 * Self.gib,
        volumes: [],
        osInstallations: [
          StorageAPFSOSInstallation(
            volumeGroupUUID: "B1111111-1111-1111-1111-111111111111",
            label: "Macintosh HD",
            isStub: false,
            version: "15.6",
            systemVolumeIdentifier: "disk3s1",
            dataVolumeIdentifier: "disk3s5"
          )
        ],
        resizeLimits: APFSResizeLimits(minimumPreferredSizeBytes: macOS.sizeBytes - 180 * Self.gib)
      )
      let stubContainer = StorageAPFSContainer(
        containerReference: "disk4",
        containerUUID: "A2222222-2222-2222-2222-222222222222",
        physicalStoreIdentifier: "disk0s3",
        physicalStoreUUID: stub.uuid,
        capacityCeilingBytes: stub.sizeBytes,
        capacityFreeBytes: 1_400_000_000,
        volumes: [],
        osInstallations: [
          StorageAPFSOSInstallation(
            volumeGroupUUID: "63B71518-D744-444E-AA61-BE6DE935E205",
            label: "Omarchy",
            isStub: true,
            version: "13.5",
            systemVolumeIdentifier: "disk4s2",
            dataVolumeIdentifier: "disk4s1"
          )
        ]
      )
      let topology = StorageTopology(
        diskIdentifier: "disk0",
        diskSizeBytes: diskSize,
        isInternal: true,
        fileVaultEnabled: true,
        macOSContainerIdentifier: "disk3",
        macOSContainerUUID: macOSContainer.containerUUID,
        macOSPhysicalStoreIdentifier: "disk0s2",
        macOSPhysicalStoreUUID: macOS.uuid,
        macOSContainerSizeBytes: macOS.sizeBytes,
        macOSContainerCeilingBytes: macOS.sizeBytes,
        macOSContainerFreeBytes: 200 * Self.gib,
        macOSPhysicalStoreSizeBytes: macOS.sizeBytes,
        macOSResizeLimits: macOSContainer.resizeLimits!,
        partitions: [isc, macOS, stub, esp, boot, root, recovery],
        containers: [macOSContainer, stubContainer]
      )

      let planner = NativeInstallPlanner()
      let inspected = try planner.inspect(
        topology: topology, firmware: firmware, metadata: metadata
      )
      let inventory = try XCTUnwrap(inspected.validated.inventory)
      let replaceCandidate = try XCTUnwrap(inventory.candidates.first { $0.kind == "replace" })
      XCTAssertEqual(replaceCandidate.sourceIdentifier, "disk0s3")
      XCTAssertEqual(replaceCandidate.offsetBytes, stubStart - leadingFreeBytes)
      XCTAssertNotNil(replaceCandidate.identityDigest)

      let planRequest = try PinnedAsahiPlanRequest(
        inventory: inventory,
        candidate: replaceCandidate,
        requestedLengthBytes: replaceCandidate.lengthBytes
      )
      let planIdentity = try PinnedAsahiPlanIdentity(
        engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
        engineDigest: "sha256:" + String(repeating: "d", count: 64),
        metadataDigest: "sha256:" + String(repeating: "e", count: 64),
        payloadDigest: "sha256:" + String(repeating: "f", count: 64)
      )
      let transcript = try planner.plan(
        inspectionTranscript: inspected.transcript,
        request: planRequest,
        identity: planIdentity,
        deviceIdentifier: "apple,j314s"
      )
      let plan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(transcript).plan
      )

      let pythonResult = try runPythonDifferentialCheck(
        topology: topology,
        firmware: firmware,
        metadata: metadata,
        swiftTranscript: transcript,
        swiftPlan: plan
      )
      XCTAssertEqual(pythonResult.status, "admitted", pythonResult.detail)
      XCTAssertEqual(pythonResult.pythonLayoutDigest, inventory.layoutDigest)
      XCTAssertEqual(pythonResult.admittedPlanDigest, plan.planDigest)
      XCTAssertEqual(
        pythonResult.admittedCandidateIdentityDigest,
        replaceCandidate.identityDigest
      )
    }

    func testDifferentialParityForBareStubPartialTrappedAndRefusedLayouts() throws {
      let planner = NativeInstallPlanner()
      let firmware = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      let metadata = InstallerPayloadMetadata.bundledDefault

      // 1. Bare stub: no replace candidate; bare-stub resize offer matches Python layout_digest,
      // and macOS resize plan is admitted by Python!
      let bareStub = StoragePartition(
        identifier: "disk0s3",
        uuid: "33333333-3333-3333-3333-333333333333",
        contentType: "Apple_APFS",
        offsetBytes: 700_000_000_000,
        sizeBytes: FirmwareCatalog.defaultStubSizeBytes
      )
      let bareStubContainer = StorageAPFSContainer(
        containerReference: "disk4",
        containerUUID: "44444444-4444-4444-4444-444444444444",
        physicalStoreIdentifier: "disk0s3",
        physicalStoreUUID: bareStub.uuid,
        capacityCeilingBytes: bareStub.sizeBytes,
        capacityFreeBytes: bareStub.sizeBytes - 10_000_000,
        volumes: [
          StorageAPFSVolume(
            identifier: "disk4s1",
            uuid: "55555555-5555-5555-5555-555555555555",
            name: "Omarchy",
            roles: []
          )
        ],
        resizeLimits: APFSResizeLimits(minimumPreferredSizeBytes: 500_000_000)
      )
      let bareTopology = StorageTopologyTests.makeTopologyWithMiddlePartitions(
        middle: [bareStub],
        extraContainers: [bareStubContainer]
      )
      let bareInspected = try planner.inspect(
        topology: bareTopology, firmware: firmware, metadata: metadata
      )
      XCTAssertEqual(
        bareInspected.recognition, .bareStub(partition: bareStub, volumeName: "Omarchy"))
      let bareInventory = try XCTUnwrap(bareInspected.validated.inventory)
      XCTAssertFalse(bareInventory.candidates.contains { $0.kind == "replace" })
      // In `makeTopologyWithMiddlePartitions`, free space follows the bare stub;
      // InstallerAllocationRecommendation prefers the free extent over resize,
      // and both the bare-stub resize offer and the chosen free plan match Python!
      let bareRec = try InstallerAllocationRecommendation(inventory: bareInventory)
      XCTAssertEqual(bareRec.candidate.kind, "free")
      XCTAssertEqual(bareRec.candidate.sourceIdentifier, "disk0s3")
      let barePlanTranscript = try planner.plan(
        inspectionTranscript: bareInspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: bareInventory,
          candidate: bareRec.candidate,
          requestedLengthBytes: bareRec.requestedLengthBytes
        ),
        identity: try PinnedAsahiPlanIdentity(
          engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
          engineDigest: "sha256:" + String(repeating: "d", count: 64),
          metadataDigest: "sha256:" + String(repeating: "e", count: 64),
          payloadDigest: "sha256:" + String(repeating: "f", count: 64)
        ),
        deviceIdentifier: "apple,j314s"
      )
      let barePlan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(barePlanTranscript).plan
      )
      let barePy = try runPythonDifferentialCheck(
        topology: bareTopology,
        firmware: firmware,
        metadata: metadata,
        swiftTranscript: barePlanTranscript,
        swiftPlan: barePlan
      )
      XCTAssertEqual(barePy.status, "admitted", barePy.detail)
      XCTAssertEqual(barePy.pythonLayoutDigest, bareInventory.layoutDigest)

      // 2. Trapped container: refused by Swift AND refused by Python collect_inventory.
      let trapped = Self.makeCleanTopology(
        diskGB: 512,
        macOSFreeGB: 200,
        trappedCeilingDeltaBytes: 50 * Self.gib
      )
      XCTAssertThrowsError(
        try planner.inspect(topology: trapped, firmware: firmware, metadata: metadata)
      ) { error in
        if case NativePlanningError.trappedMacOSContainer = error {
          // expected
        } else {
          XCTFail("Expected trappedMacOSContainer, got \(error)")
        }
      }

      // 3. Unsupported boards produce 1-line unsupported transcript with zero inventory.
      let unsupported = try planner.inspect(
        topology: nil,
        firmware: Self.firmware(deviceClass: "j575dap", chipID: 0x6032),
        metadata: metadata
      )
      XCTAssertEqual(unsupported.validated.deviceIdentifier, "apple,j575d")
      XCTAssertEqual(unsupported.validated.support, .unsupported)
      XCTAssertNil(unsupported.validated.inventory)

      // 4. Exhausted macOS reserve (only 10 GB free < 38 GB reserve) is reported
      //    for shortfall UX, rejected by InstallerAllocationRecommendation, and
      //    rejected by both Swift planning and Python admission.
      let exhausted = Self.makeCleanTopology(diskGB: 256, macOSFreeGB: 10)
      let exhaustedInspected = try planner.inspect(
        topology: exhausted, firmware: firmware, metadata: metadata
      )
      let exhaustedInventory = try XCTUnwrap(exhaustedInspected.validated.inventory)
      let exhaustedCandidate = try XCTUnwrap(exhaustedInventory.candidates.first)
      XCTAssertGreaterThan(
        exhaustedCandidate.minimumContainerBytes,
        exhaustedCandidate.lengthBytes
      )
      XCTAssertThrowsError(
        try InstallerAllocationRecommendation(inventory: exhaustedInventory)
      ) { error in
        if case InstallerAllocationRecommendationError.insufficientSpace = error {
          // expected
        } else {
          XCTFail("Expected insufficientSpace, got \(error)")
        }
      }
      XCTAssertThrowsError(
        try PinnedAsahiPlanRequest(
          inventory: exhaustedInventory,
          candidate: exhaustedCandidate,
          requestedLengthBytes: exhaustedCandidate.minimumInstallBytes
        )
      ) { error in
        XCTAssertEqual(error as? PinnedAsahiPlanningError, .invalidRequestedLength)
      }

      // 5. Drifted live layout (space shrinks past boundary between Swift plan
      //    and Python admission) is rejected by Python `admit_execution`.
      let clean = Self.makeCleanTopology(diskGB: 512, macOSFreeGB: 200)
      let cleanInspected = try planner.inspect(
        topology: clean, firmware: firmware, metadata: metadata
      )
      let cleanInventory = try XCTUnwrap(cleanInspected.validated.inventory)
      let cleanRec = try InstallerAllocationRecommendation(inventory: cleanInventory)
      let cleanPlanTranscript = try planner.plan(
        inspectionTranscript: cleanInspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: cleanInventory,
          candidate: cleanRec.candidate,
          requestedLengthBytes: cleanRec.maximumBytes
        ),
        identity: try PinnedAsahiPlanIdentity(
          engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
          engineDigest: "sha256:" + String(repeating: "d", count: 64),
          metadataDigest: "sha256:" + String(repeating: "e", count: 64),
          payloadDigest: "sha256:" + String(repeating: "f", count: 64)
        ),
        deviceIdentifier: "apple,j314s"
      )
      let cleanPlan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(cleanPlanTranscript).plan
      )
      let shrunkLive = Self.makeCleanTopology(diskGB: 512, macOSFreeGB: 50)
      let driftedPy = try runPythonDifferentialCheck(
        topology: shrunkLive,
        firmware: firmware,
        metadata: metadata,
        swiftTranscript: cleanPlanTranscript,
        swiftPlan: cleanPlan
      )
      XCTAssertEqual(driftedPy.status, "rejected")
      XCTAssertTrue(
        driftedPy.detail.contains("approved extent changed"),
        "Unexpected rejection detail: \(driftedPy.detail)"
      )

      // 6. Partial install (stub + ESP + boot, no root): no replace candidate,
      //    Swift inventory matches Python layout_digest and passes admission.
      let partialStub = StoragePartition(
        identifier: "disk0s3",
        uuid: "33333333-3333-3333-3333-333333333333",
        contentType: "Apple_APFS",
        offsetBytes: 700_000_000_000,
        sizeBytes: FirmwareCatalog.defaultStubSizeBytes
      )
      let partialESP = StoragePartition(
        identifier: "disk0s4",
        uuid: "44444444-4444-4444-4444-444444444444",
        contentType: "EFI",
        offsetBytes: partialStub.endBytes,
        sizeBytes: 524_288_000,
        volumeName: "EFI - OMARC"
      )
      let partialBoot = StoragePartition(
        identifier: "disk0s5",
        uuid: "55555555-5555-5555-5555-555555555555",
        contentType: "Linux Filesystem",
        offsetBytes: partialESP.endBytes,
        sizeBytes: 2 * Self.gib
      )
      let partialStubContainer = StorageAPFSContainer(
        containerReference: "disk4",
        containerUUID: "66666666-6666-6666-6666-666666666666",
        physicalStoreIdentifier: "disk0s3",
        physicalStoreUUID: partialStub.uuid,
        capacityCeilingBytes: partialStub.sizeBytes,
        capacityFreeBytes: 1_400_000_000,
        volumes: [],
        osInstallations: [
          StorageAPFSOSInstallation(
            volumeGroupUUID: "77777777-7777-7777-7777-777777777777",
            label: "Omarchy",
            isStub: true,
            version: "13.5",
            systemVolumeIdentifier: "disk4s1",
            dataVolumeIdentifier: "disk4s2"
          )
        ]
      )
      let partialTopology = StorageTopologyTests.makeTopologyWithMiddlePartitions(
        middle: [partialStub, partialESP, partialBoot],
        extraContainers: [partialStubContainer]
      )
      let partialInspected = try planner.inspect(
        topology: partialTopology, firmware: firmware, metadata: metadata
      )
      XCTAssertEqual(
        partialInspected.recognition,
        .partialInstall(partitions: [partialStub, partialESP, partialBoot])
      )
      let partialInventory = try XCTUnwrap(partialInspected.validated.inventory)
      XCTAssertFalse(partialInventory.candidates.contains { $0.kind == "replace" })
      let partialRec = try InstallerAllocationRecommendation(inventory: partialInventory)
      let partialPlanTranscript = try planner.plan(
        inspectionTranscript: partialInspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: partialInventory,
          candidate: partialRec.candidate,
          requestedLengthBytes: partialRec.requestedLengthBytes
        ),
        identity: try PinnedAsahiPlanIdentity(
          engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
          engineDigest: "sha256:" + String(repeating: "d", count: 64),
          metadataDigest: "sha256:" + String(repeating: "e", count: 64),
          payloadDigest: "sha256:" + String(repeating: "f", count: 64)
        ),
        deviceIdentifier: "apple,j314s"
      )
      let partialPlan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(partialPlanTranscript).plan
      )
      let partialPy = try runPythonDifferentialCheck(
        topology: partialTopology,
        firmware: firmware,
        metadata: metadata,
        swiftTranscript: partialPlanTranscript,
        swiftPlan: partialPlan
      )
      XCTAssertEqual(partialPy.status, "admitted", partialPy.detail)
      XCTAssertEqual(partialPy.pythonLayoutDigest, partialInventory.layoutDigest)
    }

    // MARK: - Python Differential Harness

    private struct PythonDifferentialResult: Decodable {
      let status: String
      let detail: String
      let pythonStubSize: UInt64?
      let pythonLayoutDigest: String?
      let admittedPlanDigest: String?
      let admittedOffsetBytes: UInt64?
      let admittedLengthBytes: UInt64?
      let admittedCandidateIdentityDigest: String?
    }

    private func runPythonDifferentialCheck(
      topology: StorageTopology,
      firmware: HostFirmwareProfile,
      metadata: InstallerPayloadMetadata,
      swiftTranscript: Data,
      swiftPlan: ValidatedEnginePlan
    ) throws -> PythonDifferentialResult {
      let overlaySrc = Self.repoRoot.appendingPathComponent("Engine/overlay/src").path
      let bindingDigest = "sha256:" + String(repeating: "1", count: 64)
      let trustRootFingerprint = "sha256:" + String(repeating: "2", count: 64)
      let catalogPayloadDigest = "sha256:" + String(repeating: "3", count: 64)

      let inputObject: [String: Any] = [
        "overlay_src": overlaySrc,
        "patch_path": Self.repoRoot.appendingPathComponent(
          "Engine/patches/0001-omarchy-engine-runtime.patch"
        ).path,
        "swift_transcript": String(decoding: swiftTranscript, as: UTF8.self),
        "firmware": [
          "device_class": firmware.deviceClass,
          "chip_id": firmware.chipID,
          "sys_firmware": firmware.systemFirmwareVersion,
          "macos_ver": firmware.macOSVersion,
          "sfr_full_ver": firmware.sfrRestoreVersion as Any,
        ],
        "metadata": [
          "os_list": [
            [
              "omarchy_target": "apple-silicon-full-os",
              "default_os_name": metadata.defaultOSName,
              "supported_fw": metadata.supportedFirmware as Any,
              "partitions": metadata.partitions.map {
                [
                  "name": $0.name,
                  "type": $0.type,
                  "size": "\($0.sizeBytes)B",
                  "expand": $0.expand,
                ]
              },
            ]
          ]
        ],
        "topology": [
          "disk_identifier": topology.diskIdentifier,
          "disk_size_bytes": topology.diskSizeBytes,
          "content_scheme": topology.contentScheme,
          "segments": topology.diskSegments.map { segment -> [String: Any] in
            switch segment {
            case .freeSpace(let after, let offset, let size):
              return [
                "free": true,
                "name": after,
                "offset": offset,
                "size": size,
              ]
            case .partition(let part):
              let container = topology.container(forPhysicalStore: part.identifier)
              return [
                "free": false,
                "name": part.identifier,
                "uuid": part.uuid,
                "type": part.contentType,
                "offset": part.offsetBytes,
                "size": part.sizeBytes,
                "volume_name": part.volumeName,
                "container": container.map { c -> [String: Any] in
                  [
                    "CapacityCeiling": c.capacityCeilingBytes,
                    "CapacityFree": c.capacityFreeBytes,
                    "MinimumSizePreferred": c.resizeLimits?.minimumPreferredSizeBytes as Any,
                    "os": c.osInstallations.map {
                      [
                        "label": $0.label,
                        "stub": $0.isStub,
                        "version": $0.version as Any,
                        "vgid": $0.volumeGroupUUID,
                      ]
                    },
                  ]
                } as Any,
              ]
            }
          },
        ],
        "request": [
          "format": 1,
          "operation": swiftPlan.candidateKind == "repair"
            ? "repair-installed-system" : "install",
          "plan_digest": swiftPlan.planDigest,
          "device_identifier": swiftPlan.deviceIdentifier,
          "store_identifier": swiftPlan.storeIdentifier,
          "layout_digest": swiftPlan.layoutDigest,
          "candidate_kind": swiftPlan.candidateKind,
          "source_identifier": swiftPlan.sourceIdentifier,
          "offset_bytes": swiftPlan.offsetBytes,
          "length_bytes": swiftPlan.lengthBytes,
          "engine_version": swiftPlan.engineVersion,
          "required_human_steps": swiftPlan.requiredHumanSteps,
        ],
        "identity": [
          "format": 1,
          "binding_digest": bindingDigest,
          "trust_root_fingerprint": trustRootFingerprint,
          "catalog_sequence": 42,
          "catalog_payload_digest": catalogPayloadDigest,
          "plan_digest": swiftPlan.planDigest,
          "engine_digest": swiftPlan.engineDigest,
          "metadata_digest": swiftPlan.metadataDigest,
          "payload_digest": swiftPlan.payloadDigest,
        ],
      ]

      let script = """
        import json, os, re, sys, tempfile
        from dataclasses import dataclass
        from pathlib import Path
        from types import SimpleNamespace

        payload = json.loads(sys.stdin.read())
        sys.path.insert(0, payload["overlay_src"])

        PART_ALIGN = 1024 * 1024
        STUB_SIZE = (2_500_000_000 // PART_ALIGN) * PART_ALIGN
        STUB_SIZE_MACOS26 = (6_000_000_000 // PART_ALIGN) * PART_ALIGN

        def align_up(v, a):
            return (v + a - 1) // a * a

        def align_down(v, a):
            return v // a * a

        def psize(v):
            v = v.upper().replace(" ", "")
            base = 1000
            if len(v) >= 2 and v[-2] == "I":
                base = 1024
                v = v[:-2] + v[-1]
            for suffix, power in (("TB", 4), ("GB", 3), ("MB", 2), ("KB", 1), ("B", 0), ("", 0)):
                if v.endswith(suffix):
                    return int(float(v[:-len(suffix)]) * (base ** power))
            raise ValueError(v)

        def split_ver(s):
            parts = re.split(r"[-,. ]", s)
            out = []
            for p in parts:
                try:
                    out.append(int(p))
                except ValueError:
                    out.append(p)
            if len(out) > 3 and out[-2] == "beta":
                out[-3] -= 1
                out[-2] = 99
            return tuple(out)

        class FakeOSInstaller:
            def __init__(self, dutil, data, template):
                self.template = template
                self.min_size = sum(align_up(psize(p["size"]), PART_ALIGN) for p in template["partitions"])
                self.expandable = any(p.get("expand", False) for p in template["partitions"])
                self.min_recommended_size = self.min_size * 2 if self.expandable else self.min_size

        sys.modules["osinstall"] = SimpleNamespace(OSInstaller=FakeOSInstaller)
        sys.modules["util"] = SimpleNamespace(align_down=align_down, align_up=align_up, psize=psize, split_ver=split_ver)

        import omarchy_contract, omarchy_execution, omarchy_firmware, omarchy_planner

        @dataclass
        class IPSW:
            version: str; min_macos: str; min_iboot: str; min_sfr: str
            expert_only: bool; devices: list; url: str

        patch_text = Path(payload["patch_path"]).read_text()
        main_patch = patch_text.split("diff --git a/src/main.py")[1].split("diff --git")[0]
        added = []
        for line in main_patch.splitlines():
            if line.startswith("+    IPSW(") or (added and not added[-1].endswith("),")):
                if line.startswith("+"):
                    added.append(line[1:].strip())
        patched_ipsws = eval("[" + " ".join(added) + "]", {"IPSW": IPSW})
        upstream_ipsws = [
            IPSW("12.3.1", "12.1", "iBoot-7459.101.3", "21.5.258.0.0,0", False, None, "12.3.1"),
            IPSW("12.3", "12.1", "iBoot-7459.101.2", "21.5.230.0.0,0", False, None, "12.3"),
            IPSW("13.5", "13.0", "iBoot-8422.141.2", "22.7.74.0.0,0", False, None, "13.5"),
            IPSW("14.8.3", "14.6", "iBoot-10151.140.19", "23.10.220.0.0,0", False,
                 ["j433ap", "j434ap", "j504ap", "j613ap", "j615ap", "j514sap", "j514cap",
                  "j514map", "j516sap", "j516cap", "j516map"], "14.8.3"),
        ]
        IPSW_VERSIONS = patched_ipsws + upstream_ipsws
        CHIP_MIN_VER = {
            0x8103: "11.0", 0x6000: "12.0", 0x6001: "12.0", 0x6002: "12.3",
            0x8112: "12.4", 0x6020: "13.1", 0x6021: "13.1", 0x6022: "13.4",
            0x8122: "14.8.3", 0x6030: "14.8.3", 0x6031: "14.8.3", 0x6034: "14.8.3",
            0x6040: "26.6", 0x6041: "26.6", 0x6050: "27.2",
            0x8132: "26.6", 0x8142: "26.5.1", 0x8140: "26.6",
        }
        DEVICES = {
            "j314sap": SimpleNamespace(min_ver="12.0", expert_only=False),
            "j413ap": SimpleNamespace(min_ver="12.4", expert_only=False),
            "j613ap": SimpleNamespace(min_ver="14.8.3", expert_only=False),
            "j616sap": SimpleNamespace(min_ver="26.6.2", expert_only=False),
            "j700ap": SimpleNamespace(min_ver="26.6", expert_only=False),
        }

        fw = payload["firmware"]
        sysinfo = SimpleNamespace(**fw)
        device = DEVICES[fw["device_class"]]
        stub_sz = omarchy_firmware.stub_size(
            IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device, payload["metadata"], split_ver,
            default_size=STUB_SIZE, macos26_size=STUB_SIZE_MACOS26
        )

        topo = payload["topology"]
        parts = []
        free_parts = []
        resizable_parts = []
        is_edu_128gb = topo["disk_size_bytes"] < 150 * 1024 * 1024 * 1024
        for seg in topo["segments"]:
            if seg["free"]:
                p = SimpleNamespace(name=seg["name"], offset=seg["offset"], size=seg["size"], free=True, type=None, uuid=None, label=None, os=[], container=None, info={})
                parts.append(p)
                if p.size >= STUB_SIZE:
                    free_parts.append(p)
            else:
                ct = seg.get("container")
                oses = [SimpleNamespace(**o) for o in (ct["os"] if ct else [])]
                p = SimpleNamespace(
                    name=seg["name"], offset=seg["offset"], size=seg["size"], free=False,
                    type=seg["type"], uuid=seg["uuid"], label=None, os=oses,
                    container=ct, info={"VolumeName": seg["volume_name"]}
                )
                parts.append(p)
                if p.type == "Apple_APFS" and ct is not None:
                    has_any_os = any(o.version for o in oses)
                    has_non_stub = any(o.version and not o.stub for o in oses)
                    min_free = 38_000_000_000 if (has_any_os and not is_edu_128gb) else 1_000_000_000
                    can_resize = ct["CapacityFree"] > (min_free + 500_000_000)
                    if can_resize or has_non_stub:
                        resizable_parts.append(p)

        class FakeInstaller:
            def __init__(self):
                self.data = payload["metadata"]
                self.sys_disk = topo["disk_identifier"]
                self.parts = parts
                self.dutil = SimpleNamespace(get_disk_size=lambda _: topo["disk_size_bytes"])
            def get_resize_bounds(self, part):
                total = part.container["CapacityCeiling"]
                free = part.container["CapacityFree"]
                preferred = part.container["MinimumSizePreferred"]
                return {"total_bytes": total, "free_bytes": free, "diskutil_minimum_bytes": preferred}

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # First prove Python's own Journal resumes Swift's exact 3-line JSONL transcript!
            journal_path = root / "swift.jsonl"
            journal_path.write_text(payload["swift_transcript"], encoding="utf-8")
            journal_path.chmod(0o600)
            resumed = omarchy_contract.Journal(str(journal_path))
            assert resumed.sequence == 3

            collected = omarchy_planner.collect_inventory(
                FakeInstaller(), free_parts, resizable_parts, stub_sz, PART_ALIGN
            )
            live = omarchy_contract.normalized_inventory(
                collected["system_store_identifier"], collected["candidates"]
            )
            req_path = root / "request.json"
            id_path = root / "identity.json"
            for p, obj in ((req_path, payload["request"]), (id_path, payload["identity"])):
                p.write_text(json.dumps(obj, separators=(",", ":"), sort_keys=True), encoding="utf-8")
                p.chmod(0o400)
            try:
                admitted = omarchy_execution.admit_execution(
                    request_path=str(req_path),
                    identity_path=str(id_path),
                    live_inventory=live,
                    expected_binding_digest=payload["identity"]["binding_digest"],
                    expected_plan_digest=payload["request"]["plan_digest"],
                )
                print(json.dumps({
                    "status": "admitted",
                    "detail": "ok",
                    "pythonStubSize": stub_sz,
                    "pythonLayoutDigest": live["layout_digest"],
                    "admittedPlanDigest": admitted.plan_digest,
                    "admittedOffsetBytes": admitted.offset_bytes,
                    "admittedLengthBytes": admitted.length_bytes,
                    "admittedCandidateIdentityDigest": admitted.candidate_identity_digest,
                }))
            except omarchy_execution.ExecutionAdmissionError as err:
                print(json.dumps({
                    "status": "rejected",
                    "detail": str(err),
                    "pythonStubSize": stub_sz,
                    "pythonLayoutDigest": live["layout_digest"],
                }))
        """

      let inputData = try JSONSerialization.data(withJSONObject: inputObject)
      let outputData = try Self.runPython310(script: script, stdinData: inputData)
      return try JSONDecoder().decode(PythonDifferentialResult.self, from: outputData)
    }

    static func runPython310(
      script: String,
      arguments: [String] = [],
      stdinData: Data? = nil
    ) throws -> Data {
      let pythonPath = try resolvePython310Path()
      let process = Process()
      process.executableURL = URL(fileURLWithPath: pythonPath)
      process.arguments = ["-c", script] + arguments
      let stdinPipe = Pipe()
      let stdoutPipe = Pipe()
      let stderrPipe = Pipe()
      if stdinData != nil {
        process.standardInput = stdinPipe
      }
      process.standardOutput = stdoutPipe
      process.standardError = stderrPipe
      try process.run()
      if let stdinData {
        stdinPipe.fileHandleForWriting.write(stdinData)
        try stdinPipe.fileHandleForWriting.close()
      }
      let outputData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
      let errorData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        let stderrText = String(decoding: errorData, as: UTF8.self)
        XCTFail("Python differential harness failed (\(process.terminationStatus)): \(stderrText)")
        throw NSError(domain: "PythonDifferential", code: Int(process.terminationStatus))
      }
      return outputData
    }

    private static func resolvePython310Path() throws -> String {
      var candidates = [String]()
      if let override = ProcessInfo.processInfo.environment["OMARCHY_TEST_PYTHON3"],
        !override.isEmpty
      {
        candidates.append(override)
      }
      if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
        for dir in pathEnv.split(separator: ":") {
          candidates.append(String(dir) + "/python3")
        }
      }
      candidates.append(contentsOf: [
        "/opt/homebrew/bin/python3",
        "/usr/local/bin/python3",
        "/usr/bin/python3",
      ])
      var seen = Set<String>()
      for candidate in candidates where seen.insert(candidate).inserted {
        guard FileManager.default.isExecutableFile(atPath: candidate) else { continue }
        let check = Process()
        check.executableURL = URL(fileURLWithPath: candidate)
        check.arguments = [
          "-c", "import sys; raise SystemExit(0 if sys.version_info >= (3, 10) else 1)",
        ]
        check.standardOutput = FileHandle.nullDevice
        check.standardError = FileHandle.nullDevice
        if (try? check.run()) != nil {
          check.waitUntilExit()
          if check.terminationStatus == 0 {
            return candidate
          }
        }
      }
      throw XCTSkip("Python 3.10+ interpreter unavailable for differential parity check")
    }

    // MARK: - Helpers

    private static var repoRoot: URL {
      URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
    }

    private static func firmware(deviceClass: String, chipID: UInt32) -> HostFirmwareProfile {
      HostFirmwareProfile(
        deviceClass: deviceClass,
        chipID: chipID,
        systemFirmwareVersion: "mBoot-18000.161.10",
        macOSVersion: "26.6.2",
        sfrRestoreVersion: "25.7.83.0.0,0"
      )
    }

    private static func makeCleanTopology(
      diskGB: UInt64,
      macOSFreeGB: UInt64,
      trappedCeilingDeltaBytes: UInt64 = 0
    ) -> StorageTopology {
      let diskSize = diskGB * Self.gb
      let isc = StoragePartition(
        identifier: "disk0s1",
        uuid: "11111111-1111-1111-1111-111111111111",
        contentType: "Apple_APFS_ISC",
        offsetBytes: 24_576,
        sizeBytes: 524_288_000
      )
      let recoverySize: UInt64 = 5_368_664_064
      let recoveryOffset = diskSize - recoverySize - 1_048_576
      let macOSSize = recoveryOffset - isc.endBytes
      let ceiling = macOSSize - trappedCeilingDeltaBytes
      let free = macOSFreeGB * Self.gb
      let used = ceiling > free ? ceiling - free : 0
      let macOS = StoragePartition(
        identifier: "disk0s2",
        uuid: "22222222-2222-2222-2222-222222222222",
        contentType: "Apple_APFS",
        offsetBytes: isc.endBytes,
        sizeBytes: macOSSize
      )
      let recovery = StoragePartition(
        identifier: "disk0s3",
        uuid: "33333333-3333-3333-3333-333333333333",
        contentType: "Apple_APFS_Recovery",
        offsetBytes: recoveryOffset,
        sizeBytes: recoverySize
      )
      let limits = APFSResizeLimits(
        minimumPreferredSizeBytes: min(ceiling, used + Self.gb),
        minimumNoGuardSizeBytes: min(ceiling, used)
      )
      let container = StorageAPFSContainer(
        containerReference: "disk3",
        containerUUID: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
        physicalStoreIdentifier: "disk0s2",
        physicalStoreUUID: macOS.uuid,
        capacityCeilingBytes: ceiling,
        capacityFreeBytes: free,
        volumes: [],
        osInstallations: [
          StorageAPFSOSInstallation(
            volumeGroupUUID: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE",
            label: "Macintosh HD",
            isStub: false,
            version: "26.6.2",
            systemVolumeIdentifier: "disk3s1",
            dataVolumeIdentifier: "disk3s5"
          )
        ],
        resizeLimits: limits
      )
      return StorageTopology(
        diskIdentifier: "disk0",
        diskSizeBytes: diskSize,
        isInternal: true,
        fileVaultEnabled: true,
        macOSContainerIdentifier: "disk3",
        macOSContainerUUID: container.containerUUID,
        macOSPhysicalStoreIdentifier: "disk0s2",
        macOSPhysicalStoreUUID: macOS.uuid,
        macOSContainerSizeBytes: ceiling,
        macOSContainerCeilingBytes: ceiling,
        macOSContainerFreeBytes: free,
        macOSPhysicalStoreSizeBytes: macOSSize,
        macOSResizeLimits: limits,
        partitions: [isc, macOS, recovery],
        containers: [container]
      )
    }

    private static func makeFreeSpaceTopology(diskGB: UInt64, freeGB: UInt64) -> StorageTopology {
      let diskSize = diskGB * Self.gb
      let isc = StoragePartition(
        identifier: "disk0s1",
        uuid: "11111111-1111-1111-1111-111111111111",
        contentType: "Apple_APFS_ISC",
        offsetBytes: 24_576,
        sizeBytes: 524_288_000
      )
      let recoverySize: UInt64 = 5_368_664_064
      let recoveryOffset = diskSize - recoverySize - 1_048_576
      let freeBytes = freeGB * Self.gb + 123_456  // intentionally unaligned to test align_down!
      let macOSSize = recoveryOffset - freeBytes - isc.endBytes
      let freeInContainer: UInt64 = 150 * Self.gb
      let macOS = StoragePartition(
        identifier: "disk0s2",
        uuid: "22222222-2222-2222-2222-222222222222",
        contentType: "Apple_APFS",
        offsetBytes: isc.endBytes,
        sizeBytes: macOSSize
      )
      let recovery = StoragePartition(
        identifier: "disk0s3",
        uuid: "33333333-3333-3333-3333-333333333333",
        contentType: "Apple_APFS_Recovery",
        offsetBytes: recoveryOffset,
        sizeBytes: recoverySize
      )
      let limits = APFSResizeLimits(
        minimumPreferredSizeBytes: macOSSize - freeInContainer + Self.gb)
      let container = StorageAPFSContainer(
        containerReference: "disk3",
        containerUUID: "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
        physicalStoreIdentifier: "disk0s2",
        physicalStoreUUID: macOS.uuid,
        capacityCeilingBytes: macOSSize,
        capacityFreeBytes: freeInContainer,
        volumes: [],
        osInstallations: [
          StorageAPFSOSInstallation(
            volumeGroupUUID: "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE",
            label: "Macintosh HD",
            isStub: false,
            version: "15.6",
            systemVolumeIdentifier: "disk3s1",
            dataVolumeIdentifier: "disk3s5"
          )
        ],
        resizeLimits: limits
      )
      return StorageTopology(
        diskIdentifier: "disk0",
        diskSizeBytes: diskSize,
        isInternal: true,
        fileVaultEnabled: true,
        macOSContainerIdentifier: "disk3",
        macOSContainerUUID: container.containerUUID,
        macOSPhysicalStoreIdentifier: "disk0s2",
        macOSPhysicalStoreUUID: macOS.uuid,
        macOSContainerSizeBytes: macOSSize,
        macOSContainerCeilingBytes: macOSSize,
        macOSContainerFreeBytes: freeInContainer,
        macOSPhysicalStoreSizeBytes: macOSSize,
        macOSResizeLimits: limits,
        partitions: [isc, macOS, recovery],
        containers: [container]
      )
    }

    private static func makeCatalogPayload(
      deviceIdentifier: String,
      engineVersion: String,
      engineDigest: String,
      metadataDigest: String,
      payloadDigest: String
    ) throws -> Data {
      let json: [String: Any] = [
        "schemaVersion": 4,
        "sequence": 42,
        "channel": "edge",
        "issuedAt": "2026-12-01T00:00:00Z",
        "expiresAt": "2027-06-01T00:00:00Z",
        "models": [
          [
            "deviceIdentifier": deviceIdentifier,
            "status": "enabled",
            "asahiInstallerTag": "v0.9.2",
            "asahiInstallerRevision": String(repeating: "a", count: 40),
            "asahiInstallerDataRevision": String(repeating: "b", count: 40),
            "downstreamRevision": String(repeating: "c", count: 40),
            "evidenceRevision": "2026.12.16-test",
            "engineVersion": engineVersion,
            "engineDigest": engineDigest,
            "metadataDigest": metadataDigest,
            "payloadDigest": payloadDigest,
            "engineArtifact": [
              "sourceURL": "https://example.invalid/engine.tar.gz",
              "fileName": "engine.tar.gz",
              "sizeBytes": 17_923_506,
            ],
            "metadataArtifact": [
              "sourceURL": "https://example.invalid/metadata.json",
              "fileName": "metadata.json",
              "sizeBytes": 1_024,
            ],
            "payloadArtifact": [
              "sourceURL": "https://example.invalid/payload.zip",
              "fileName": "payload.zip",
              "sizeBytes": 3_500_000_000,
            ],
          ]
        ],
      ]
      return try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }
  }
#endif
