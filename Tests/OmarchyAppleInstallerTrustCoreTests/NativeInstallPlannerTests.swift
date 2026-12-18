#if os(macOS)
  import CryptoKit
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class NativeInstallPlannerTests: XCTestCase {
    private static let gib: UInt64 = 1_073_741_824
    private static let mib: UInt64 = 1_048_576
    private static let gb: UInt64 = 1_000_000_000

    // MARK: - Firmware Eligibility, IOKit Parsing & Metadata Hardening (B4, Medium 3)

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

    func testIOKitFirmwareParsersEnforceExact4ByteChipIDAlignmentSafetyAndStrictASCII() {
      // Exact 4-byte little-endian chip-id succeeds even from an unaligned Data slice.
      let padded = Data([0xFF, 0x00, 0x60, 0x00, 0x00, 0xAA])
      let unalignedSlice = padded[1..<5]
      XCTAssertEqual(IOKitHostFirmwareReader.parseChipID(unalignedSlice), 0x6000)

      // Short or oversized chip-id data is rejected (strict 4-byte check).
      XCTAssertNil(IOKitHostFirmwareReader.parseChipID(Data([0x00, 0x60])))
      XCTAssertNil(
        IOKitHostFirmwareReader.parseChipID(Data([0x00, 0x60, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00]))
      )

      // Printable ASCII up to first NUL succeeds; control chars and non-ASCII bytes fail closed.
      XCTAssertEqual(
        IOKitHostFirmwareReader.parsePrintableASCII(Data("j314sap\0apple,arm-platform\0".utf8)),
        "j314sap"
      )
      XCTAssertNil(IOKitHostFirmwareReader.parsePrintableASCII(Data([0x00])))
      XCTAssertNil(IOKitHostFirmwareReader.parsePrintableASCII(Data([0x6A, 0x80, 0x33, 0x00])))
      XCTAssertNil(IOKitHostFirmwareReader.parsePrintableASCII(Data("j314\nsap\0".utf8)))
    }

    func testFirmwareCatalogCoversAllBoardFamiliesAndRefusesUnsupportedBoards() throws {
      let catalog = FirmwareCatalog.current
      let edgeFW = ["13.5", "14.8.3", "26.6.2"]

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

      let m2Air = Self.firmware(deviceClass: "j413ap", chipID: 0x8112)
      XCTAssertTrue(catalog.isSupported(host: m2Air))
      XCTAssertEqual(
        try catalog.defaultIPSW(host: m2Air, supportedFirmware: edgeFW)?.version,
        "13.5"
      )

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

      let neo = Self.firmware(deviceClass: "j700ap", chipID: 0x8140)
      XCTAssertTrue(catalog.isSupported(host: neo))
      XCTAssertEqual(
        catalog.stubSizeBytes(host: neo, supportedFirmware: ["13.5", "14.8.3"]),
        FirmwareCatalog.macOS26StubSizeBytes
      )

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
      }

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

      XCTAssertFalse(
        catalog.isSupported(host: Self.firmware(deviceClass: "j575dap", chipID: 0x6032)))
      XCTAssertFalse(
        catalog.isSupported(host: Self.firmware(deviceClass: "k116cap", chipID: 0x6050)))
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

    func testMetadataLoaderEnforcesPythonParityLimitsPermissionsExactKeysAndDeviceFilters() throws {
      let jsonURL = Self.repoRoot.appendingPathComponent("Engine/installer_data.json")
      let parsed = try InstallerPayloadMetadata.load(from: jsonURL)
      XCTAssertEqual(parsed, InstallerPayloadMetadata.bundledDefault)

      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("meta-hardening-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      // 1. Reject extra top-level keys (must be exact `{"os_list"}`).
      let extraKeyJSON = """
        {"os_list":[{"omarchy_target":"apple-silicon-full-os","default_os_name":"Omarchy","partitions":[{"name":"Root","type":"Linux","size":"32GiB","expand":true}]}],"extra":1}
        """
      XCTAssertThrowsError(try InstallerPayloadMetadata.parse(Data(extraKeyJSON.utf8))) {
        guard case NativePlanningError.invalidMetadata = $0 else {
          return XCTFail("Expected invalidMetadata, got \($0)")
        }
      }

      // 2. Reject oversized file (> 65,536 bytes).
      let oversizedURL = tempDir.appendingPathComponent("oversized.json")
      try Data(repeating: 0x20, count: 65_537).write(to: oversizedURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o644], ofItemAtPath: oversizedURL.path)
      XCTAssertThrowsError(try InstallerPayloadMetadata.load(from: oversizedURL)) {
        guard case NativePlanningError.invalidMetadata = $0 else {
          return XCTFail("Expected invalidMetadata, got \($0)")
        }
      }

      // 3. Reject group-writable metadata file (`0o664`).
      let writableURL = tempDir.appendingPathComponent("writable.json")
      try Data(contentsOf: jsonURL).write(to: writableURL)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o664], ofItemAtPath: writableURL.path)
      XCTAssertThrowsError(try InstallerPayloadMetadata.load(from: writableURL)) {
        guard case NativePlanningError.invalidMetadata = $0 else {
          return XCTFail("Expected invalidMetadata, got \($0)")
        }
      }

      // 4. Parse & enforce `allowed_device_classes` and `excluded_device_classes`.
      let filteredJSON = """
        {
          "os_list": [{
            "omarchy_target": "apple-silicon-full-os",
            "default_os_name": "Omarchy",
            "supported_fw": ["13.5", "26.6.2"],
            "allowed_device_classes": ["j314sap", "j616sap"],
            "excluded_device_classes": ["j616sap"],
            "partitions": [
              {"name": "EFI", "type": "EFI", "size": "524288000B"},
              {"name": "Boot", "type": "Linux", "size": "2GiB"},
              {"name": "Root", "type": "Linux", "size": "32GiB", "expand": true}
            ]
          }]
        }
        """
      let filtered = try InstallerPayloadMetadata.parse(Data(filteredJSON.utf8))
      XCTAssertNoThrow(try filtered.validateDeviceQualification(deviceClass: "j314sap"))
      XCTAssertThrowsError(try filtered.validateDeviceQualification(deviceClass: "j616sap")) {
        XCTAssertEqual($0 as? NativePlanningError, .imageNotQualifiedForDevice("j616sap"))
      }
      XCTAssertThrowsError(try filtered.validateDeviceQualification(deviceClass: "j700ap")) {
        XCTAssertEqual($0 as? NativePlanningError, .imageNotQualifiedForDevice("j700ap"))
      }
    }

    func testResizeMetricsRejectMismatchedCurrentSizeContainerCurrentSizeAndNoGuard() throws {
      let firmware = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      let planner = NativeInstallPlanner()
      let baseBundle = try RawDiskutilBundle.cleanDisk(
        diskGB: 512, macOSFreeGB: 200, macOSVersion: firmware.macOSVersion
      )
      let baseTopology = try baseBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      let macOSContainer = try XCTUnwrap(baseTopology.macOSContainer)

      let badCases: [APFSResizeLimits] = [
        APFSResizeLimits(
          minimumPreferredSizeBytes: macOSContainer.resizeLimits!.minimumPreferredSizeBytes,
          minimumNoGuardSizeBytes: macOSContainer.resizeLimits!.minimumPreferredSizeBytes + 1,
          currentSizeBytes: macOSContainer.capacityCeilingBytes,
          containerCurrentSizeBytes: macOSContainer.capacityCeilingBytes
        ),
        APFSResizeLimits(
          minimumPreferredSizeBytes: macOSContainer.resizeLimits!.minimumPreferredSizeBytes,
          minimumNoGuardSizeBytes: macOSContainer.resizeLimits!.minimumNoGuardSizeBytes,
          currentSizeBytes: macOSContainer.capacityCeilingBytes - 4_096,
          containerCurrentSizeBytes: macOSContainer.capacityCeilingBytes
        ),
        APFSResizeLimits(
          minimumPreferredSizeBytes: macOSContainer.resizeLimits!.minimumPreferredSizeBytes,
          minimumNoGuardSizeBytes: macOSContainer.resizeLimits!.minimumNoGuardSizeBytes,
          currentSizeBytes: macOSContainer.capacityCeilingBytes,
          containerCurrentSizeBytes: macOSContainer.capacityCeilingBytes - 4_096
        ),
      ]
      for limits in badCases {
        let modifiedContainer = StorageAPFSContainer(
          containerReference: macOSContainer.containerReference,
          containerUUID: macOSContainer.containerUUID,
          physicalStoreIdentifier: macOSContainer.physicalStoreIdentifier,
          physicalStoreUUID: macOSContainer.physicalStoreUUID,
          capacityCeilingBytes: macOSContainer.capacityCeilingBytes,
          capacityFreeBytes: macOSContainer.capacityFreeBytes,
          volumes: macOSContainer.volumes,
          volumeGroups: macOSContainer.volumeGroups,
          osInstallations: macOSContainer.osInstallations,
          resizeLimits: limits
        )
        let badTopology = StorageTopology(
          diskIdentifier: baseTopology.diskIdentifier,
          diskSizeBytes: baseTopology.diskSizeBytes,
          isInternal: true,
          fileVaultEnabled: true,
          macOSContainerIdentifier: baseTopology.macOSContainerIdentifier,
          macOSContainerUUID: baseTopology.macOSContainerUUID,
          macOSPhysicalStoreIdentifier: baseTopology.macOSPhysicalStoreIdentifier,
          macOSPhysicalStoreUUID: baseTopology.macOSPhysicalStoreUUID,
          macOSContainerSizeBytes: baseTopology.macOSContainerSizeBytes,
          macOSContainerCeilingBytes: baseTopology.macOSContainerCeilingBytes,
          macOSContainerFreeBytes: baseTopology.macOSContainerFreeBytes,
          macOSPhysicalStoreSizeBytes: baseTopology.macOSPhysicalStoreSizeBytes,
          macOSResizeLimits: limits,
          partitions: baseTopology.partitions,
          containers: [modifiedContainer]
        )
        XCTAssertThrowsError(try planner.inspect(topology: badTopology, firmware: firmware)) {
          guard case NativePlanningError.inconsistentResizeMetrics = $0 else {
            return XCTFail("Expected inconsistentResizeMetrics, got \($0)")
          }
          let notice = NativeInstallPlanner.engineFailureNotice(for: $0)
          XCTAssertEqual(notice?.reason, .inconsistentMacOSResizeMetrics)
        }
      }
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
      let firmware = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      let bundle = try RawDiskutilBundle.cleanDisk(
        diskGB: 512, macOSFreeGB: 250, macOSVersion: firmware.macOSVersion
      )
      let topology = try bundle.probeTopology(macOSVersion: firmware.macOSVersion)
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
        macOSVersion: "Version 26.6.2",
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

    // MARK: - Independent Raw-Plist Differential Parity Tests (B1, B4, B7)

    func testIndependentRawPlistDifferentialParityAcrossM1M2M3M4NeoAndRealHardwareFixture() throws {
      struct Scenario {
        let label: String
        let firmware: HostFirmwareProfile
        let metadata: InstallerPayloadMetadata
        let bundle: RawDiskutilBundle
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

      let realAfterMakeSpace = try RawDiskutilBundle.fromFixtureDirectory(
        Self.repoRoot.appendingPathComponent(
          "Tests/OmarchyAppleInstallerTrustCoreTests/Fixtures/m1-pro-2026-09-28/after-make-space"
        )
      )

      let scenarios: [Scenario] = [
        Scenario(
          label: "Real M1 Pro after-make-space hardware fixture",
          firmware: Self.firmware(deviceClass: "j314sap", chipID: 0x6000),
          metadata: edgeMeta,
          bundle: realAfterMakeSpace,
          expectedStubSize: FirmwareCatalog.defaultStubSizeBytes,
          expectedKind: "free",
          reservedBytes: 8 * Self.gib
        ),
        Scenario(
          label: "M1 Pro clean resize",
          firmware: Self.firmware(deviceClass: "j314sap", chipID: 0x6000),
          metadata: edgeMeta,
          bundle: try RawDiskutilBundle.cleanDisk(
            diskGB: 512, macOSFreeGB: 250, macOSVersion: "26.6.2"
          ),
          expectedStubSize: FirmwareCatalog.defaultStubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 10 * Self.gib
        ),
        Scenario(
          label: "M2 Air unaligned free space + resize",
          firmware: Self.firmware(deviceClass: "j413ap", chipID: 0x8112),
          metadata: edgeMeta,
          bundle: try RawDiskutilBundle.freeSpaceDisk(
            diskGB: 512, freeGB: 120, macOSVersion: "26.6.2"
          ),
          expectedStubSize: FirmwareCatalog.defaultStubSizeBytes,
          expectedKind: "free",
          reservedBytes: 8 * Self.gib
        ),
        Scenario(
          label: "M3 Air 14.8.3 (2.5 GB stub)",
          firmware: Self.firmware(deviceClass: "j613ap", chipID: 0x8122),
          metadata: edgeMeta,
          bundle: try RawDiskutilBundle.cleanDisk(
            diskGB: 512, macOSFreeGB: 200, macOSVersion: "26.6.2"
          ),
          expectedStubSize: FirmwareCatalog.defaultStubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 8 * Self.gib
        ),
        Scenario(
          label: "M3 Air macOS 26.6.2-only (6 GB stub)",
          firmware: Self.firmware(deviceClass: "j613ap", chipID: 0x8122),
          metadata: macOS26OnlyMeta,
          bundle: try RawDiskutilBundle.cleanDisk(
            diskGB: 512, macOSFreeGB: 200, macOSVersion: "26.6.2"
          ),
          expectedStubSize: FirmwareCatalog.macOS26StubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 8 * Self.gib
        ),
        Scenario(
          label: "M4 Pro (6 GB stub)",
          firmware: Self.firmware(deviceClass: "j616sap", chipID: 0x6040),
          metadata: edgeMeta,
          bundle: try RawDiskutilBundle.cleanDisk(
            diskGB: 1000, macOSFreeGB: 400, macOSVersion: "26.6.2"
          ),
          expectedStubSize: FirmwareCatalog.macOS26StubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 12 * Self.gib
        ),
        Scenario(
          label: "MacBook Neo (6 GB stub, tight disk near floor)",
          firmware: Self.firmware(deviceClass: "j700ap", chipID: 0x8140),
          metadata: edgeMeta,
          bundle: try RawDiskutilBundle.cleanDisk(
            diskGB: 256, macOSFreeGB: 98, macOSVersion: "26.6.2"
          ),
          expectedStubSize: FirmwareCatalog.macOS26StubSizeBytes,
          expectedKind: "resize",
          reservedBytes: 7 * Self.gib
        ),
      ]

      let planner = NativeInstallPlanner()
      for scenario in scenarios {
        let topology = try scenario.bundle.probeTopology(
          macOSVersion: scenario.firmware.macOSVersion
        )
        let inspected = try planner.inspect(
          topology: topology,
          firmware: scenario.firmware,
          metadata: scenario.metadata,
          requireFirmwareEligibility: true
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
        let planIdentity = try Self.makePlanIdentity()
        let planningTranscript = try planner.plan(
          inspectionTranscript: inspected.transcript,
          request: planRequest,
          identity: planIdentity,
          deviceIdentifier: inspected.validated.deviceIdentifier
        )
        let plan = try XCTUnwrap(
          try AppleInstallerTrustCore().validateEngineTranscript(planningTranscript).plan,
          scenario.label
        )

        let pythonResult = try runIndependentRawPlistPythonCheck(
          bundle: scenario.bundle,
          firmware: scenario.firmware,
          metadata: scenario.metadata,
          requireFirmwareEligibility: true,
          swiftTranscript: planningTranscript,
          swiftPlan: plan
        )
        XCTAssertEqual(pythonResult.status, "admitted", "\(scenario.label): \(pythonResult.detail)")
        XCTAssertEqual(pythonResult.pythonStubSize, scenario.expectedStubSize, scenario.label)
        XCTAssertEqual(pythonResult.pythonLayoutDigest, inventory.layoutDigest, scenario.label)
        XCTAssertEqual(
          pythonResult.pythonCandidateCount, inventory.candidates.count, scenario.label)
        XCTAssertEqual(pythonResult.admittedPlanDigest, plan.planDigest, scenario.label)
        XCTAssertEqual(pythonResult.admittedOffsetBytes, plan.offsetBytes, scenario.label)
        XCTAssertEqual(pythonResult.admittedLengthBytes, plan.lengthBytes, scenario.label)
      }
    }

    /// Exact B1 counterexample: 512 GB disk with an interrupted 6 GB stub (3 GB free,
    /// missing `SystemVersion.plist`, no `/Library`).
    /// - When mounted, BOTH Swift and Python independently parse the raw plists and emit
    ///   2 resize candidates (`disk0s2` and `disk0s3`) with identical `layout_digest`!
    /// - When unmounted, Swift refuses to guess and fails closed with
    ///   `NativePlanningError.unverifiedUnmountedOSContainer("disk0s3")`.
    func testInterrupted6GBStubCounterexampleMatchesPythonWhenMountedAndFailsClosedWhenUnmounted()
      throws
    {
      let firmware = Self.firmware(deviceClass: "j616sap", chipID: 0x6040)
      let metadata = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions
      )
      let planner = NativeInstallPlanner()

      // 1. Mounted interrupted 6 GB stub (3 GB free, missing SystemVersion.plist, no /Library)
      let mountedBundle = try RawDiskutilBundle.interrupted6GBStubDisk(
        mounted: true,
        hasLibrary: false,
        productVersion: nil,
        macOSVersion: firmware.macOSVersion
      )
      let mountedTopology = try mountedBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      let inspected = try planner.inspect(
        topology: mountedTopology,
        firmware: firmware,
        metadata: metadata,
        requireFirmwareEligibility: true
      )
      let inventory = try XCTUnwrap(inspected.validated.inventory)
      let resizeSources = inventory.candidates.filter { $0.kind == "resize" }.map(
        \.sourceIdentifier)
      XCTAssertEqual(resizeSources, ["disk0s2", "disk0s3"])

      let macOSCandidate = try XCTUnwrap(
        inventory.candidates.first { $0.kind == "resize" && $0.sourceIdentifier == "disk0s2" }
      )
      let rec = try InstallerAllocationRecommendation(inventory: inventory)
      XCTAssertEqual(rec.candidate.sourceIdentifier, macOSCandidate.sourceIdentifier)

      let transcript = try planner.plan(
        inspectionTranscript: inspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: inventory,
          candidate: rec.candidate,
          requestedLengthBytes: rec.requestedLengthBytes
        ),
        identity: try Self.makePlanIdentity(),
        deviceIdentifier: "apple,j616s"
      )
      let plan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(transcript).plan
      )

      let pythonResult = try runIndependentRawPlistPythonCheck(
        bundle: mountedBundle,
        firmware: firmware,
        metadata: metadata,
        requireFirmwareEligibility: true,
        swiftTranscript: transcript,
        swiftPlan: plan
      )
      XCTAssertEqual(pythonResult.status, "admitted", pythonResult.detail)
      XCTAssertEqual(pythonResult.pythonLayoutDigest, inventory.layoutDigest)
      XCTAssertEqual(pythonResult.pythonCandidateCount, 2)
      XCTAssertEqual(pythonResult.admittedPlanDigest, plan.planDigest)

      // 2. Same interrupted 6 GB stub when UNMOUNTED -> Swift refuses to guess and fails closed!
      let unmountedBundle = try RawDiskutilBundle.interrupted6GBStubDisk(
        mounted: false,
        hasLibrary: false,
        productVersion: nil,
        macOSVersion: firmware.macOSVersion
      )
      let unmountedTopology = try unmountedBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      XCTAssertThrowsError(
        try planner.inspect(
          topology: unmountedTopology,
          firmware: firmware,
          metadata: metadata,
          requireFirmwareEligibility: true
        )
      ) { error in
        XCTAssertEqual(
          error as? NativePlanningError,
          .unverifiedUnmountedOSContainer(partitionIdentifier: "disk0s3")
        )
      }
    }

    func testIndependentRawPlistDifferentialParityForExistingInstallBareStubAndPartialInstall()
      throws
    {
      let firmware = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      let metadata = InstallerPayloadMetadata.bundledDefault
      let planner = NativeInstallPlanner()

      // 1. Existing 4-partition Omarchy install with absorbed leading + trailing free space
      let existingBundle = try RawDiskutilBundle.existingInstallWithAbsorbedFreeSpace(
        macOSVersion: firmware.macOSVersion
      )
      let existingTopology = try existingBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      let existingInspected = try planner.inspect(
        topology: existingTopology, firmware: firmware, metadata: metadata
      )
      let existingInventory = try XCTUnwrap(existingInspected.validated.inventory)
      let replaceCandidate = try XCTUnwrap(
        existingInventory.candidates.first { $0.kind == "replace" }
      )
      let existingTranscript = try planner.plan(
        inspectionTranscript: existingInspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: existingInventory,
          candidate: replaceCandidate,
          requestedLengthBytes: replaceCandidate.lengthBytes
        ),
        identity: try Self.makePlanIdentity(),
        deviceIdentifier: "apple,j314s"
      )
      let existingPlan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(existingTranscript).plan
      )
      let existingPy = try runIndependentRawPlistPythonCheck(
        bundle: existingBundle,
        firmware: firmware,
        metadata: metadata,
        requireFirmwareEligibility: false,
        swiftTranscript: existingTranscript,
        swiftPlan: existingPlan
      )
      XCTAssertEqual(existingPy.status, "admitted", existingPy.detail)
      XCTAssertEqual(existingPy.pythonLayoutDigest, existingInventory.layoutDigest)
      XCTAssertEqual(existingPy.admittedPlanDigest, existingPlan.planDigest)
      XCTAssertEqual(
        existingPy.admittedCandidateIdentityDigest,
        replaceCandidate.identityDigest
      )

      // 2. Bare stub (no VG, single unnamed-role volume "Omarchy")
      let bareBundle = try RawDiskutilBundle.bareStubDisk(macOSVersion: firmware.macOSVersion)
      let bareTopology = try bareBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      let bareInspected = try planner.inspect(
        topology: bareTopology, firmware: firmware, metadata: metadata
      )
      guard case .bareStub(let stubPart, let volName) = bareInspected.recognition else {
        return XCTFail("Expected .bareStub recognition")
      }
      XCTAssertEqual(stubPart.identifier, "disk0s3")
      XCTAssertEqual(volName, "Omarchy")
      let bareInventory = try XCTUnwrap(bareInspected.validated.inventory)
      XCTAssertFalse(bareInventory.candidates.contains { $0.kind == "replace" })
      let bareRec = try InstallerAllocationRecommendation(inventory: bareInventory)
      let bareTranscript = try planner.plan(
        inspectionTranscript: bareInspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: bareInventory,
          candidate: bareRec.candidate,
          requestedLengthBytes: bareRec.requestedLengthBytes
        ),
        identity: try Self.makePlanIdentity(),
        deviceIdentifier: "apple,j314s"
      )
      let barePlan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(bareTranscript).plan
      )
      let barePy = try runIndependentRawPlistPythonCheck(
        bundle: bareBundle,
        firmware: firmware,
        metadata: metadata,
        requireFirmwareEligibility: false,
        swiftTranscript: bareTranscript,
        swiftPlan: barePlan
      )
      XCTAssertEqual(barePy.status, "admitted", barePy.detail)
      XCTAssertEqual(barePy.pythonLayoutDigest, bareInventory.layoutDigest)

      // 3. Partial install (mounted stub + EFI - OMARC + boot, missing root)
      let partialBundle = try RawDiskutilBundle.partialInstallDisk(
        macOSVersion: firmware.macOSVersion
      )
      let partialTopology = try partialBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      let partialInspected = try planner.inspect(
        topology: partialTopology, firmware: firmware, metadata: metadata
      )
      guard case .partialInstall(let partialParts) = partialInspected.recognition else {
        return XCTFail("Expected .partialInstall recognition")
      }
      XCTAssertEqual(partialParts.map(\.identifier), ["disk0s3", "disk0s4", "disk0s5"])
      let partialInventory = try XCTUnwrap(partialInspected.validated.inventory)
      let partialRec = try InstallerAllocationRecommendation(inventory: partialInventory)
      let partialTranscript = try planner.plan(
        inspectionTranscript: partialInspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: partialInventory,
          candidate: partialRec.candidate,
          requestedLengthBytes: partialRec.requestedLengthBytes
        ),
        identity: try Self.makePlanIdentity(),
        deviceIdentifier: "apple,j314s"
      )
      let partialPlan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(partialTranscript).plan
      )
      let partialPy = try runIndependentRawPlistPythonCheck(
        bundle: partialBundle,
        firmware: firmware,
        metadata: metadata,
        requireFirmwareEligibility: false,
        swiftTranscript: partialTranscript,
        swiftPlan: partialPlan
      )
      XCTAssertEqual(partialPy.status, "admitted", partialPy.detail)
      XCTAssertEqual(partialPy.pythonLayoutDigest, partialInventory.layoutDigest)
    }

    func testIndependentRawPlistPythonRefusalParityForTrappedUnsupportedExhaustedFirmwareAndDrift()
      throws
    {
      let planner = NativeInstallPlanner()
      let firmware = Self.firmware(deviceClass: "j314sap", chipID: 0x6000)
      let edgeMeta = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["13.5", "14.8.3", "26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions
      )

      // 1. Trapped container (real captured hardware fixture!) -> refused by BOTH Swift & Python!
      let realTrapped = try RawDiskutilBundle.fromFixtureDirectory(
        Self.repoRoot.appendingPathComponent(
          "Tests/OmarchyAppleInstallerTrustCoreTests/Fixtures/trapped-space-apfs-shrink/after-stall"
        )
      )
      let trappedTopology = try realTrapped.probeTopology(macOSVersion: firmware.macOSVersion)
      XCTAssertThrowsError(
        try planner.inspect(topology: trappedTopology, firmware: firmware, metadata: edgeMeta)
      ) { error in
        guard case NativePlanningError.trappedMacOSContainer = error else {
          return XCTFail("Expected trappedMacOSContainer, got \(error)")
        }
      }
      let trappedPy = try runIndependentRawPlistPythonCheck(
        bundle: realTrapped,
        firmware: firmware,
        metadata: edgeMeta,
        requireFirmwareEligibility: true,
        swiftTranscript: nil,
        swiftPlan: nil
      )
      XCTAssertEqual(trappedPy.status, "planning_rejected", trappedPy.detail)
      XCTAssertTrue(
        trappedPy.detail.contains("inconsistent macOS resize metrics"),
        "Unexpected trapped Python refusal: \(trappedPy.detail)"
      )

      // 2. Unsupported board (`j575dap`) -> refused by BOTH Swift & Python!
      let unsupportedFW = Self.firmware(deviceClass: "j575dap", chipID: 0x6032)
      let unsupportedSwift = try planner.inspect(
        topology: nil, firmware: unsupportedFW, metadata: edgeMeta
      )
      XCTAssertEqual(unsupportedSwift.validated.support, .unsupported)
      XCTAssertNil(unsupportedSwift.validated.inventory)
      let unsupportedPy = try runIndependentRawPlistPythonCheck(
        bundle: try RawDiskutilBundle.cleanDisk(
          diskGB: 512, macOSFreeGB: 200, macOSVersion: unsupportedFW.macOSVersion
        ),
        firmware: unsupportedFW,
        metadata: edgeMeta,
        requireFirmwareEligibility: true,
        swiftTranscript: nil,
        swiftPlan: nil
      )
      XCTAssertEqual(unsupportedPy.status, "unsupported", unsupportedPy.detail)

      // 3. Exhausted container (10 GB free < 38 GB reserve):
      //    BOTH Swift and Python produce identical `layout_digest` with
      //    `minimum_container_bytes > length_bytes`, AND BOTH refuse planning/admission!
      let exhaustedBundle = try RawDiskutilBundle.cleanDisk(
        diskGB: 256, macOSFreeGB: 10, macOSVersion: firmware.macOSVersion
      )
      let exhaustedTopology = try exhaustedBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      let exhaustedInspected = try planner.inspect(
        topology: exhaustedTopology, firmware: firmware, metadata: edgeMeta
      )
      let exhaustedInventory = try XCTUnwrap(exhaustedInspected.validated.inventory)
      let exhaustedCandidate = try XCTUnwrap(exhaustedInventory.candidates.first)
      XCTAssertGreaterThan(exhaustedCandidate.minimumContainerBytes, exhaustedCandidate.lengthBytes)
      XCTAssertThrowsError(
        try InstallerAllocationRecommendation(inventory: exhaustedInventory)
      )
      let fakeExhaustedPlan = ValidatedEnginePlan(
        planDigest: "sha256:" + String(repeating: "9", count: 64),
        deviceIdentifier: "apple,j314s",
        storeIdentifier: exhaustedInventory.systemStoreIdentifier,
        layoutDigest: exhaustedInventory.layoutDigest,
        candidateKind: exhaustedCandidate.kind,
        sourceIdentifier: exhaustedCandidate.sourceIdentifier,
        offsetBytes: exhaustedCandidate.offsetBytes + exhaustedCandidate.lengthBytes
          - exhaustedCandidate.minimumInstallBytes,
        lengthBytes: exhaustedCandidate.minimumInstallBytes,
        engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
        engineDigest: "sha256:" + String(repeating: "d", count: 64),
        metadataDigest: "sha256:" + String(repeating: "e", count: 64),
        payloadDigest: "sha256:" + String(repeating: "f", count: 64),
        repairManifestDigest: nil,
        requiredHumanSteps: NativeInstallPlanner.requiredHumanSteps
      )
      let exhaustedPy = try runIndependentRawPlistPythonCheck(
        bundle: exhaustedBundle,
        firmware: firmware,
        metadata: edgeMeta,
        requireFirmwareEligibility: true,
        swiftTranscript: nil,
        swiftPlan: fakeExhaustedPlan
      )
      XCTAssertEqual(exhaustedPy.status, "admission_rejected", exhaustedPy.detail)
      XCTAssertEqual(exhaustedPy.pythonLayoutDigest, exhaustedInventory.layoutDigest)

      // 4. Stale system firmware (Neo on 26.6 trying edge 26.6.2) -> refused by BOTH Swift & Python!
      let oldNeo = HostFirmwareProfile(
        deviceClass: "j700ap",
        chipID: 0x8140,
        systemFirmwareVersion: "mBoot-18000.161.9",
        macOSVersion: "26.6",
        sfrRestoreVersion: "25.7.72.0.0,0"
      )
      let neoBundle = try RawDiskutilBundle.cleanDisk(
        diskGB: 256, macOSFreeGB: 120, macOSVersion: "26.6"
      )
      let neoTopology = try neoBundle.probeTopology(macOSVersion: "26.6")
      // Welcome (`requireFirmwareEligibility: false`) succeeds; `preparePlan` (`true`) refuses!
      XCTAssertNoThrow(
        try planner.inspect(
          topology: neoTopology,
          firmware: oldNeo,
          metadata: edgeMeta,
          requireFirmwareEligibility: false
        )
      )
      XCTAssertThrowsError(
        try planner.inspect(
          topology: neoTopology,
          firmware: oldNeo,
          metadata: edgeMeta,
          requireFirmwareEligibility: true
        )
      ) { error in
        XCTAssertEqual(
          error as? FirmwareEligibilityError,
          .systemFirmwareOlderThanMacOS("26.6.2")
        )
      }
      let oldNeoPy = try runIndependentRawPlistPythonCheck(
        bundle: neoBundle,
        firmware: oldNeo,
        metadata: edgeMeta,
        requireFirmwareEligibility: true,
        swiftTranscript: nil,
        swiftPlan: nil
      )
      XCTAssertEqual(oldNeoPy.status, "firmware_rejected", oldNeoPy.detail)
      XCTAssertTrue(
        oldNeoPy.detail.contains("system firmware is older than macOS 26.6.2"),
        "Unexpected firmware refusal: \(oldNeoPy.detail)"
      )

      // 5. Image device-class disqualification (`excluded_device_classes`) -> refused by BOTH!
      let disqualifiedMeta = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["13.5", "14.8.3", "26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions,
        allowedDeviceClasses: nil,
        excludedDeviceClasses: ["j314sap"]
      )
      let cleanBundle = try RawDiskutilBundle.cleanDisk(
        diskGB: 512, macOSFreeGB: 200, macOSVersion: firmware.macOSVersion
      )
      let cleanTopology = try cleanBundle.probeTopology(macOSVersion: firmware.macOSVersion)
      XCTAssertThrowsError(
        try planner.inspect(
          topology: cleanTopology,
          firmware: firmware,
          metadata: disqualifiedMeta,
          requireFirmwareEligibility: true
        )
      ) { error in
        XCTAssertEqual(
          error as? NativePlanningError,
          .imageNotQualifiedForDevice("j314sap")
        )
      }
      let disqualifiedPy = try runIndependentRawPlistPythonCheck(
        bundle: cleanBundle,
        firmware: firmware,
        metadata: disqualifiedMeta,
        requireFirmwareEligibility: true,
        swiftTranscript: nil,
        swiftPlan: nil
      )
      XCTAssertEqual(disqualifiedPy.status, "image_disqualified", disqualifiedPy.detail)
      XCTAssertTrue(
        disqualifiedPy.detail.contains("this image is not qualified for this Mac"),
        "Unexpected disqualification detail: \(disqualifiedPy.detail)"
      )

      // 6. Live space drift between Swift planning and Python admission -> rejected by Python!
      let cleanInspected = try planner.inspect(
        topology: cleanTopology, firmware: firmware, metadata: edgeMeta
      )
      let cleanInventory = try XCTUnwrap(cleanInspected.validated.inventory)
      let cleanRec = try InstallerAllocationRecommendation(inventory: cleanInventory)
      let cleanTranscript = try planner.plan(
        inspectionTranscript: cleanInspected.transcript,
        request: try PinnedAsahiPlanRequest(
          inventory: cleanInventory,
          candidate: cleanRec.candidate,
          requestedLengthBytes: cleanRec.maximumBytes
        ),
        identity: try Self.makePlanIdentity(),
        deviceIdentifier: "apple,j314s"
      )
      let cleanPlan = try XCTUnwrap(
        try AppleInstallerTrustCore().validateEngineTranscript(cleanTranscript).plan
      )
      let shrunkBundle = try RawDiskutilBundle.cleanDisk(
        diskGB: 512, macOSFreeGB: 50, macOSVersion: firmware.macOSVersion
      )
      let driftedPy = try runIndependentRawPlistPythonCheck(
        bundle: shrunkBundle,
        firmware: firmware,
        metadata: edgeMeta,
        requireFirmwareEligibility: true,
        swiftTranscript: cleanTranscript,
        swiftPlan: cleanPlan
      )
      XCTAssertEqual(driftedPy.status, "admission_rejected", driftedPy.detail)
      XCTAssertTrue(
        driftedPy.detail.contains("approved extent changed"),
        "Unexpected drift rejection: \(driftedPy.detail)"
      )
    }

    // MARK: - Independent Raw-Plist Python Differential Harness

    private struct PythonDifferentialResult: Decodable {
      let status: String
      let detail: String
      let pythonStubSize: UInt64?
      let pythonLayoutDigest: String?
      let pythonCandidateCount: Int?
      let admittedPlanDigest: String?
      let admittedOffsetBytes: UInt64?
      let admittedLengthBytes: UInt64?
      let admittedCandidateIdentityDigest: String?
    }

    /// Passes ONLY raw base64-encoded `diskutil` plists, mounted-volume filesystem
    /// facts, firmware profile, and metadata JSON to Python so Python parses the
    /// raw plists independently via upstream `DiskUtil`/`OSEnum`/`InstallerMain`
    /// logic before running `omarchy_firmware`, `omarchy_planner`, and
    /// `omarchy_execution.admit_execution`.
    private func runIndependentRawPlistPythonCheck(
      bundle: RawDiskutilBundle,
      firmware: HostFirmwareProfile,
      metadata: InstallerPayloadMetadata,
      requireFirmwareEligibility: Bool,
      swiftTranscript: Data?,
      swiftPlan: ValidatedEnginePlan?
    ) throws -> PythonDifferentialResult {
      let overlaySrc = Self.repoRoot.appendingPathComponent("Engine/overlay/src").path
      let bindingDigest = "sha256:" + String(repeating: "1", count: 64)
      let trustRootFingerprint = "sha256:" + String(repeating: "2", count: 64)
      let catalogPayloadDigest = "sha256:" + String(repeating: "3", count: 64)

      var templateObject: [String: Any] = [
        "omarchy_target": "apple-silicon-full-os",
        "default_os_name": metadata.defaultOSName,
        "partitions": metadata.partitions.map {
          [
            "name": $0.name,
            "type": $0.type,
            "size": "\($0.sizeBytes)B",
            "expand": $0.expand,
          ]
        },
      ]
      if let fw = metadata.supportedFirmware {
        templateObject["supported_fw"] = fw
      }
      if let allowed = metadata.allowedDeviceClasses {
        templateObject["allowed_device_classes"] = allowed
      }
      if !metadata.excludedDeviceClasses.isEmpty {
        templateObject["excluded_device_classes"] = metadata.excludedDeviceClasses
      }

      var inputObject: [String: Any] = [
        "overlay_src": overlaySrc,
        "patch_path": Self.repoRoot.appendingPathComponent(
          "Engine/patches/0001-omarchy-engine-runtime.patch"
        ).path,
        "require_firmware_eligibility": requireFirmwareEligibility,
        "firmware": [
          "device_class": firmware.deviceClass,
          "chip_id": firmware.chipID,
          "sys_firmware": firmware.systemFirmwareVersion,
          "macos_ver": firmware.macOSVersion,
          "sfr_full_ver": firmware.sfrRestoreVersion as Any,
        ],
        "metadata": ["os_list": [templateObject]],
        "raw_plists": bundle.jsonPayload(),
      ]
      if let swiftTranscript {
        inputObject["swift_transcript"] = String(decoding: swiftTranscript, as: UTF8.self)
      }
      if let swiftPlan {
        inputObject["request"] = [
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
        ]
        inputObject["identity"] = [
          "format": 1,
          "binding_digest": bindingDigest,
          "trust_root_fingerprint": trustRootFingerprint,
          "catalog_sequence": 42,
          "catalog_payload_digest": catalogPayloadDigest,
          "plan_digest": swiftPlan.planDigest,
          "engine_digest": swiftPlan.engineDigest,
          "metadata_digest": swiftPlan.metadataDigest,
          "payload_digest": swiftPlan.payloadDigest,
        ]
      }

      let script = """
        import base64, json, os, plistlib, re, sys, tempfile
        from dataclasses import dataclass
        from pathlib import Path
        from types import SimpleNamespace

        payload = json.loads(sys.stdin.read())
        sys.path.insert(0, payload["overlay_src"])

        PART_ALIGN = 1024 * 1024
        STUB_SIZE = (2_500_000_000 // PART_ALIGN) * PART_ALIGN
        STUB_SIZE_MACOS26 = (6_000_000_000 // PART_ALIGN) * PART_ALIGN
        FREE_THRESHOLD = 16 * 1024 * 1024
        MIN_FREE_OS = 38_000_000_000
        MIN_FREE = 1_000_000_000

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
        chip_min = CHIP_MIN_VER.get(sysinfo.chip_id)
        device = DEVICES.get(sysinfo.device_class)
        if not chip_min or not device or device.expert_only:
            print(json.dumps({"status": "unsupported", "detail": "unsupported device"}))
            raise SystemExit(0)

        template = payload["metadata"]["os_list"][0]
        if payload["require_firmware_eligibility"]:
            board = sysinfo.device_class
            allowed = template.get("allowed_device_classes")
            excluded = template.get("excluded_device_classes", [])
            if (allowed is not None and board not in allowed) or board in excluded:
                print(json.dumps({"status": "image_disqualified", "detail": "this image is not qualified for this Mac"}))
                raise SystemExit(0)
            try:
                minver, avail = omarchy_firmware.available_ipsws(
                    IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device,
                    template.get("supported_fw"), False, split_ver
                )
                omarchy_firmware.require_available(minver, avail, split_ver)
            except omarchy_firmware.FirmwareRequirementError as err:
                print(json.dumps({"status": "firmware_rejected", "detail": str(err)}))
                raise SystemExit(0)

        stub_sz = omarchy_firmware.stub_size(
            IPSW_VERSIONS, CHIP_MIN_VER, sysinfo, device, payload["metadata"], split_ver,
            default_size=STUB_SIZE, macos26_size=STUB_SIZE_MACOS26
        )

        # Independently parse raw diskutil XML plists exactly like upstream DiskUtil + OSEnum!
        raw = payload["raw_plists"]
        def load_b64_plist(s):
            return plistlib.loads(base64.b64decode(s))

        root_info = load_b64_plist(raw["root_info"])
        list_plist = load_b64_plist(raw["internal_physical_list"])
        apfs_list = load_b64_plist(raw["apfs_list"])
        vg_plist = load_b64_plist(raw["apfs_volumegroups"])
        part_infos = {k: load_b64_plist(v) for k, v in raw["partition_info"].items()}
        limits_by_key = {k: load_b64_plist(v) for k, v in raw["resize_limits"].items()}
        mounted_volumes = raw["mounted_volumes"]

        root_store = root_info["APFSPhysicalStores"][0]["APFSPhysicalStore"]
        sys_disk = part_infos[root_store]["ParentWholeDisk"]
        disk_entry = next(d for d in list_plist["AllDisksAndPartitions"] if d["DeviceIdentifier"] == sys_disk)
        disk_size = disk_entry["Size"]
        is_gpt = disk_entry["Content"] == "GUID_partition_scheme"

        vg_by_ct = {}
        for c in vg_plist.get("Containers", []):
            vg_by_ct[c.get("ContainerReference")] = c.get("VolumeGroups", [])
            vg_by_ct[c.get("APFSContainerUUID")] = c.get("VolumeGroups", [])

        ctnr_by_store = {}
        for ct in apfs_list.get("Containers", []):
            ct = dict(ct)
            ct["VolumeGroups"] = vg_by_ct.get(ct.get("ContainerReference")) or vg_by_ct.get(ct.get("APFSContainerUUID")) or []
            for st in ct.get("PhysicalStores", []):
                ctnr_by_store[st["DeviceIdentifier"]] = ct

        # Upstream DiskUtil.get_disk_usable_range + get_partitions
        start = 40 * 512
        end = align_down(disk_size - 34 * 512, 4096)
        raw_parts = []
        for dp in disk_entry.get("Partitions", []):
            name = dp["DeviceIdentifier"]
            info = part_infos[name]
            ct = ctnr_by_store.get(name)
            raw_parts.append(SimpleNamespace(
                name=name, free=False, type=info["Content"], uuid=info.get("DiskUUID", ""),
                offset=info["PartitionMapPartitionOffset"], size=info["Size"],
                label=None, os=[], container=ct, info=info,
            ))
        raw_parts.sort(key=lambda p: p.offset)
        parts = []
        cursor = start
        prev_name = sys_disk
        for part in raw_parts:
            if (part.offset - cursor) > FREE_THRESHOLD:
                parts.append(SimpleNamespace(
                    name=prev_name, free=True, type=None, uuid=None,
                    offset=cursor, size=(part.offset - cursor),
                    label=None, os=[], container=None, info={}
                ))
            parts.append(part)
            prev_name = part.name
            cursor = part.offset + part.size
        if (end - cursor) > FREE_THRESHOLD:
            parts.append(SimpleNamespace(
                name=prev_name, free=True, type=None, uuid=None,
                offset=cursor, size=(end - cursor),
                label=None, os=[], container=None, info={}
            ))

        # Upstream OSEnum.collect_part + collect_os
        boot_vgid = root_info.get("APFSVolumeGroupID")
        for part in parts:
            if part.free or part.container is None:
                continue
            ct = part.container
            by_role = {}
            by_device = {}
            for v in ct.get("Volumes", []):
                by_role.setdefault(tuple(v.get("Roles", [])), []).append(v)
                by_device[v["DeviceIdentifier"]] = v
            if len(by_role.get(("Preboot",), [])) != 1 or len(by_role.get(("Recovery",), [])) != 1:
                continue
            for vg in ct.get("VolumeGroups", []):
                datas = [i for i in vg.get("Volumes", []) if i.get("Role") == "Data"]
                syss = [i for i in vg.get("Volumes", []) if i.get("Role") == "System"]
                if len(datas) != 1 or len(syss) != 1:
                    continue
                sys_vol = by_device[syss[0]["DeviceIdentifier"]]
                vgid = vg["APFSVolumeGroupUUID"]
                if part.name == root_store and (boot_vgid is None or vgid.upper() == boot_vgid.upper()):
                    stub = False
                    version = sysinfo.macos_ver
                else:
                    mp = sys_vol.get("MountPoint")
                    fs = mounted_volumes.get(mp) if mp else None
                    if fs is None:
                        raise RuntimeError(f"Unmounted non-booted OS volume {sys_vol['DeviceIdentifier']} has no mock fs")
                    stub = not fs["hasLibrary"]
                    version = fs.get("productVersion")
                part.os.append(SimpleNamespace(
                    vgid=vgid, label=sys_vol.get("Name", ""), stub=stub, version=version
                ))

        # Upstream InstallerMain.get_min_free_space + can_resize + omarchy_runtime resizable_parts
        is_edu_128gb = disk_size < 150 * 1024 * 1024 * 1024
        free_parts = [p for p in parts if p.free and p.size >= STUB_SIZE]
        resizable_parts = []
        for p in parts:
            if p.free or p.type != "Apple_APFS" or p.container is None:
                continue
            has_any_os = bool(p.os and any(o.version for o in p.os))
            has_non_stub = bool(p.os and any(o.version and not o.stub for o in p.os))
            min_free = MIN_FREE_OS if (has_any_os and not is_edu_128gb) else MIN_FREE
            can_resize = p.container["CapacityFree"] > (min_free + 500_000_000)
            if can_resize or has_non_stub:
                resizable_parts.append(p)

        class FakeInstaller:
            def __init__(self):
                self.data = payload["metadata"]
                self.sys_disk = sys_disk
                self.parts = parts
                self.dutil = SimpleNamespace(get_disk_size=lambda _: disk_size)
            def get_resize_bounds(self, part):
                ct = part.container
                lim = limits_by_key.get(ct["ContainerReference"]) or limits_by_key.get(part.name)
                return {
                    "total_bytes": ct["CapacityCeiling"],
                    "free_bytes": ct["CapacityFree"],
                    "diskutil_minimum_bytes": lim["MinimumSizePreferred"],
                }

        try:
            collected = omarchy_planner.collect_inventory(
                FakeInstaller(),
                free_parts if is_gpt else [],
                resizable_parts if is_gpt else [],
                stub_sz,
                PART_ALIGN,
            )
        except omarchy_planner.PlanningError as err:
            print(json.dumps({"status": "planning_rejected", "detail": str(err), "pythonStubSize": stub_sz}))
            raise SystemExit(0)

        live = omarchy_contract.normalized_inventory(
            collected["system_store_identifier"], collected["candidates"]
        )

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            if payload.get("swift_transcript"):
                journal_path = root / "swift.jsonl"
                journal_path.write_text(payload["swift_transcript"], encoding="utf-8")
                journal_path.chmod(0o600)
                resumed = omarchy_contract.Journal(str(journal_path))
                assert resumed.sequence == 3

            if not payload.get("request"):
                print(json.dumps({
                    "status": "inspected",
                    "detail": "ok",
                    "pythonStubSize": stub_sz,
                    "pythonLayoutDigest": live["layout_digest"],
                    "pythonCandidateCount": len(live["candidates"]),
                }))
                raise SystemExit(0)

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
                    "pythonCandidateCount": len(live["candidates"]),
                    "admittedPlanDigest": admitted.plan_digest,
                    "admittedOffsetBytes": admitted.offset_bytes,
                    "admittedLengthBytes": admitted.length_bytes,
                    "admittedCandidateIdentityDigest": admitted.candidate_identity_digest,
                }))
            except omarchy_execution.ExecutionAdmissionError as err:
                print(json.dumps({
                    "status": "admission_rejected",
                    "detail": str(err),
                    "pythonStubSize": stub_sz,
                    "pythonLayoutDigest": live["layout_digest"],
                    "pythonCandidateCount": len(live["candidates"]),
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

    private static func makePlanIdentity() throws -> PinnedAsahiPlanIdentity {
      try PinnedAsahiPlanIdentity(
        engineVersion: "v0.9.2-omarchy.20261216.12a0cadddbbd",
        engineDigest: "sha256:" + String(repeating: "d", count: 64),
        metadataDigest: "sha256:" + String(repeating: "e", count: 64),
        payloadDigest: "sha256:" + String(repeating: "f", count: 64)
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

  // MARK: - Raw `diskutil` Plist Bundle Shared by Swift `StorageTopologyProbe` & Python

  private struct RawDiskutilBundle: StorageTopologyCommandRunning, MountedSystemVolumeInspecting {
    struct MountedVolumeState: Sendable {
      let hasLibrary: Bool
      let productVersion: String?
    }

    let rootInfo: Data
    let internalPhysicalList: Data
    let diskInfo: [String: Data]
    let partitionInfo: [String: Data]
    let apfsList: Data
    let apfsVolumeGroups: Data
    let resizeLimits: [String: Data]
    let mountedVolumes: [String: MountedVolumeState]

    func probeTopology(macOSVersion: String) throws -> StorageTopology {
      try StorageTopologyProbe(
        commands: self,
        mountedVolumes: self,
        operatingSystemVersion: { macOSVersion }
      ).probe()
    }

    func run(_ command: StorageTopologyCommand) throws -> Data {
      switch command {
      case .rootDiskInfo:
        return rootInfo
      case .internalPhysicalDisks:
        return internalPhysicalList
      case .diskInfo(let disk):
        guard let data = diskInfo[disk.rawValue] else {
          throw AppleSiliconHostInspectionError.invalidCommandResponse(
            "missing-disk-\(disk.rawValue)")
        }
        return data
      case .partitionInfo(let part):
        guard let data = partitionInfo[part.rawValue] else {
          throw AppleSiliconHostInspectionError.invalidCommandResponse(
            "missing-part-\(part.rawValue)")
        }
        return data
      case .apfsListAll:
        return apfsList
      case .apfsListVolumeGroupsAll:
        return apfsVolumeGroups
      case .apfsResizeLimits(let container):
        guard let data = resizeLimits[container.rawValue] else {
          throw AppleSiliconHostInspectionError.invalidCommandResponse(
            "missing-limits-\(container.rawValue)"
          )
        }
        return data
      case .apfsListSnapshots:
        return try Self.xmlPlist(["Snapshots": []])
      }
    }

    func hasLibraryDirectory(atMountPoint mountPoint: String) -> Bool {
      mountedVolumes[mountPoint]?.hasLibrary ?? false
    }

    func productVersion(atMountPoint mountPoint: String) -> String? {
      mountedVolumes[mountPoint]?.productVersion
    }

    func jsonPayload() -> [String: Any] {
      var mountedJSON = [String: [String: Any]]()
      for (path, state) in mountedVolumes {
        var entry: [String: Any] = ["hasLibrary": state.hasLibrary]
        if let version = state.productVersion {
          entry["productVersion"] = version
        }
        mountedJSON[path] = entry
      }
      return [
        "root_info": rootInfo.base64EncodedString(),
        "internal_physical_list": internalPhysicalList.base64EncodedString(),
        "disk_info": diskInfo.mapValues { $0.base64EncodedString() },
        "partition_info": partitionInfo.mapValues { $0.base64EncodedString() },
        "apfs_list": apfsList.base64EncodedString(),
        "apfs_volumegroups": apfsVolumeGroups.base64EncodedString(),
        "resize_limits": resizeLimits.mapValues { $0.base64EncodedString() },
        "mounted_volumes": mountedJSON,
      ]
    }

    static func fromFixtureDirectory(_ directory: URL) throws -> RawDiskutilBundle {
      let rootInfo = try Data(contentsOf: directory.appendingPathComponent("info-root.plist"))
      let list = try Data(contentsOf: directory.appendingPathComponent("list.plist"))
      let apfsList = try Data(contentsOf: directory.appendingPathComponent("apfs-list.plist"))
      let vg = try Data(contentsOf: directory.appendingPathComponent("apfs-volumegroups.plist"))
      let limits = try Data(contentsOf: directory.appendingPathComponent("macos-limits.plist"))

      let rootPlist = try XCTUnwrap(
        PropertyListSerialization.propertyList(from: rootInfo, format: nil) as? [String: Any]
      )
      let rootContainer = try XCTUnwrap(rootPlist["APFSContainerReference"] as? String)
      let stores = try XCTUnwrap(rootPlist["APFSPhysicalStores"] as? [[String: Any]])
      let rootStore = try XCTUnwrap(stores.first?["APFSPhysicalStore"] as? String)

      var diskInfo = [String: Data]()
      var partitionInfo = [String: Data]()
      let infoDir = directory.appendingPathComponent("info", isDirectory: true)
      for file in try FileManager.default.contentsOfDirectory(
        at: infoDir, includingPropertiesForKeys: nil
      ) where file.pathExtension == "plist" {
        let name = file.deletingPathExtension().lastPathComponent
        let data = try Data(contentsOf: file)
        if APFSContainerIdentifier(name) != nil {
          diskInfo[name] = data
        } else {
          partitionInfo[name] = data
        }
      }
      return RawDiskutilBundle(
        rootInfo: rootInfo,
        internalPhysicalList: list,
        diskInfo: diskInfo,
        partitionInfo: partitionInfo,
        apfsList: apfsList,
        apfsVolumeGroups: vg,
        resizeLimits: [rootContainer: limits, rootStore: limits],
        mountedVolumes: [:]
      )
    }

    static func cleanDisk(
      diskGB: UInt64,
      macOSFreeGB: UInt64,
      macOSVersion: String
    ) throws -> RawDiskutilBundle {
      let gb: UInt64 = 1_000_000_000
      let diskSize = diskGB * gb
      let iscSize: UInt64 = 524_288_000
      let recoverySize: UInt64 = 5_368_664_064
      let recoveryOffset = diskSize - recoverySize - 1_048_576
      let macOSOffset: UInt64 = 24_576 + iscSize
      let macOSSize = recoveryOffset - macOSOffset
      let free = macOSFreeGB * gb
      let used = macOSSize > free ? macOSSize - free : 0
      return try buildBundle(
        diskSize: diskSize,
        macOSOffset: macOSOffset,
        macOSSize: macOSSize,
        macOSCeiling: macOSSize,
        macOSFree: free,
        macOSPreferredMin: min(macOSSize, used + gb),
        macOSNoGuardMin: min(macOSSize, used),
        recoveryIdentifier: "disk0s3",
        recoveryOffset: recoveryOffset,
        recoverySize: recoverySize,
        extraPartitions: [],
        extraContainers: [],
        extraVolumeGroups: [],
        extraLimits: [:],
        mountedVolumes: [:]
      )
    }

    static func freeSpaceDisk(
      diskGB: UInt64,
      freeGB: UInt64,
      macOSVersion: String
    ) throws -> RawDiskutilBundle {
      let gb: UInt64 = 1_000_000_000
      let diskSize = diskGB * gb
      let iscSize: UInt64 = 524_288_000
      let recoverySize: UInt64 = 5_368_664_064
      let recoveryOffset = diskSize - recoverySize - 1_048_576
      let freeBytes = freeGB * gb + 123_456  // intentionally unaligned to test align_down
      let macOSOffset: UInt64 = 24_576 + iscSize
      let macOSSize = recoveryOffset - freeBytes - macOSOffset
      let containerFree: UInt64 = 150 * gb
      return try buildBundle(
        diskSize: diskSize,
        macOSOffset: macOSOffset,
        macOSSize: macOSSize,
        macOSCeiling: macOSSize,
        macOSFree: containerFree,
        macOSPreferredMin: macOSSize - containerFree + gb,
        macOSNoGuardMin: macOSSize - containerFree,
        recoveryIdentifier: "disk0s3",
        recoveryOffset: recoveryOffset,
        recoverySize: recoverySize,
        extraPartitions: [],
        extraContainers: [],
        extraVolumeGroups: [],
        extraLimits: [:],
        mountedVolumes: [:]
      )
    }

    /// Exact B1 counterexample: 512 GB disk + 6 GB interrupted stub (`disk0s3`)
    /// with 3 GB free inside the stub container.
    static func interrupted6GBStubDisk(
      mounted: Bool,
      hasLibrary: Bool,
      productVersion: String?,
      macOSVersion: String
    ) throws -> RawDiskutilBundle {
      let gb: UInt64 = 1_000_000_000
      let diskSize: UInt64 = 512 * gb
      let iscSize: UInt64 = 524_288_000
      let stubSize = FirmwareCatalog.macOS26StubSizeBytes
      let recoverySize: UInt64 = 5_368_664_064
      let recoveryOffset = diskSize - recoverySize - 1_048_576
      let stubOffset = recoveryOffset - stubSize
      let macOSOffset: UInt64 = 24_576 + iscSize
      let macOSSize = stubOffset - macOSOffset
      let macOSFree: UInt64 = 220 * gb
      let stubFree: UInt64 = 3 * gb
      let stubMount = "/Volumes/InterruptedStub"

      let stubPartition: [String: Any] = [
        "DeviceIdentifier": "disk0s3",
        "ParentWholeDisk": "disk0",
        "Content": "Apple_APFS",
        "DiskUUID": "33333333-3333-3333-3333-333333333333",
        "PartitionMapPartitionOffset": stubOffset,
        "Size": stubSize,
        "VolumeName": "",
      ]
      var sysVol: [String: Any] = [
        "DeviceIdentifier": "disk4s1",
        "APFSVolumeUUID": "44444444-4444-4444-4444-444444444441",
        "Name": "Omarchy",
        "Roles": ["System"],
        "CapacityInUse": 400_000_000,
      ]
      if mounted {
        sysVol["MountPoint"] = stubMount
      }
      let stubContainer: [String: Any] = [
        "ContainerReference": "disk4",
        "APFSContainerUUID": "44444444-4444-4444-4444-444444444440",
        "CapacityCeiling": stubSize,
        "CapacityFree": stubFree,
        "PhysicalStores": [
          ["DeviceIdentifier": "disk0s3", "DiskUUID": "33333333-3333-3333-3333-333333333333"]
        ],
        "Volumes": [
          sysVol,
          [
            "DeviceIdentifier": "disk4s2",
            "APFSVolumeUUID": "44444444-4444-4444-4444-444444444442",
            "Name": "Omarchy - Data",
            "Roles": ["Data"],
          ],
          [
            "DeviceIdentifier": "disk4s3",
            "APFSVolumeUUID": "44444444-4444-4444-4444-444444444443",
            "Name": "Preboot",
            "Roles": ["Preboot"],
          ],
          [
            "DeviceIdentifier": "disk4s4",
            "APFSVolumeUUID": "44444444-4444-4444-4444-444444444444",
            "Name": "Recovery",
            "Roles": ["Recovery"],
          ],
        ],
      ]
      let stubVG: [String: Any] = [
        "ContainerReference": "disk4",
        "APFSContainerUUID": "44444444-4444-4444-4444-444444444440",
        "VolumeGroups": [
          [
            "APFSVolumeGroupUUID": "55555555-5555-5555-5555-555555555555",
            "Volumes": [
              [
                "DeviceIdentifier": "disk4s1",
                "DiskUUID": "44444444-4444-4444-4444-444444444441",
                "Role": "System",
              ],
              [
                "DeviceIdentifier": "disk4s2",
                "DiskUUID": "44444444-4444-4444-4444-444444444442",
                "Role": "Data",
              ],
            ],
          ]
        ],
      ]
      let stubLimits = try xmlPlist([
        "MinimumSizePreferred": 3_500_000_000,
        "MinimumSizeNoGuard": 3_000_000_000,
        "CurrentSize": stubSize,
        "ContainerCurrentSize": stubSize,
        "MaximumSize": stubSize,
      ])
      return try buildBundle(
        diskSize: diskSize,
        macOSOffset: macOSOffset,
        macOSSize: macOSSize,
        macOSCeiling: macOSSize,
        macOSFree: macOSFree,
        macOSPreferredMin: macOSSize - macOSFree + gb,
        macOSNoGuardMin: macOSSize - macOSFree,
        recoveryIdentifier: "disk0s4",
        recoveryOffset: recoveryOffset,
        recoverySize: recoverySize,
        extraPartitions: [stubPartition],
        extraContainers: [stubContainer],
        extraVolumeGroups: [stubVG],
        extraLimits: ["disk4": stubLimits, "disk0s3": stubLimits],
        mountedVolumes: mounted
          ? [stubMount: MountedVolumeState(hasLibrary: hasLibrary, productVersion: productVersion)]
          : [:]
      )
    }

    static func existingInstallWithAbsorbedFreeSpace(
      macOSVersion: String
    ) throws -> RawDiskutilBundle {
      let gib: UInt64 = 1_073_741_824
      let mib: UInt64 = 1_048_576
      let iscSize: UInt64 = 524_288_000
      let macOSOffset: UInt64 = 24_576 + iscSize
      let stubStart: UInt64 = 600 * gib
      let leadingFree: UInt64 = 64 * mib
      let trailingFree: UInt64 = 32 * mib
      let macOSSize = stubStart - leadingFree - macOSOffset
      let stubSize = FirmwareCatalog.defaultStubSizeBytes
      let espSize: UInt64 = 524_288_000
      let bootSize: UInt64 = 2 * gib
      let rootSize: UInt64 = 120 * gib
      let espOffset = stubStart + stubSize
      let bootOffset = espOffset + espSize
      let rootOffset = bootOffset + bootSize
      let recoveryOffset = rootOffset + rootSize + trailingFree
      let recoverySize: UInt64 = 5_368_664_064
      let diskSize = recoveryOffset + recoverySize + mib
      let stubMount = "/Volumes/OmarchyStub"

      let extraPartitions: [[String: Any]] = [
        [
          "DeviceIdentifier": "disk0s3",
          "ParentWholeDisk": "disk0",
          "Content": "Apple_APFS",
          "DiskUUID": "33333333-3333-3333-3333-333333333333",
          "PartitionMapPartitionOffset": stubStart,
          "Size": stubSize,
          "VolumeName": "",
        ],
        [
          "DeviceIdentifier": "disk0s4",
          "ParentWholeDisk": "disk0",
          "Content": "EFI",
          "DiskUUID": "44444444-4444-4444-4444-444444444444",
          "PartitionMapPartitionOffset": espOffset,
          "Size": espSize,
          "VolumeName": "EFI - OMARC",
        ],
        [
          "DeviceIdentifier": "disk0s5",
          "ParentWholeDisk": "disk0",
          "Content": "Linux Filesystem",
          "DiskUUID": "55555555-5555-5555-5555-555555555555",
          "PartitionMapPartitionOffset": bootOffset,
          "Size": bootSize,
          "VolumeName": "",
        ],
        [
          "DeviceIdentifier": "disk0s6",
          "ParentWholeDisk": "disk0",
          "Content": "Linux Filesystem",
          "DiskUUID": "66666666-6666-6666-6666-666666666666",
          "PartitionMapPartitionOffset": rootOffset,
          "Size": rootSize,
          "VolumeName": "",
        ],
      ]
      let stubContainer: [String: Any] = [
        "ContainerReference": "disk4",
        "APFSContainerUUID": "A2222222-2222-2222-2222-222222222222",
        "CapacityCeiling": stubSize,
        "CapacityFree": 1_400_000_000,
        "PhysicalStores": [
          ["DeviceIdentifier": "disk0s3", "DiskUUID": "33333333-3333-3333-3333-333333333333"]
        ],
        "Volumes": [
          [
            "DeviceIdentifier": "disk4s2",
            "APFSVolumeUUID": "63B71518-D744-444E-AA61-BE6DE935E201",
            "Name": "Omarchy",
            "Roles": ["System"],
            "MountPoint": stubMount,
          ],
          [
            "DeviceIdentifier": "disk4s1",
            "APFSVolumeUUID": "63B71518-D744-444E-AA61-BE6DE935E202",
            "Name": "Omarchy - Data",
            "Roles": ["Data"],
          ],
          [
            "DeviceIdentifier": "disk4s3",
            "APFSVolumeUUID": "63B71518-D744-444E-AA61-BE6DE935E203",
            "Name": "Preboot",
            "Roles": ["Preboot"],
          ],
          [
            "DeviceIdentifier": "disk4s4",
            "APFSVolumeUUID": "63B71518-D744-444E-AA61-BE6DE935E204",
            "Name": "Recovery",
            "Roles": ["Recovery"],
          ],
        ],
      ]
      let stubVG: [String: Any] = [
        "ContainerReference": "disk4",
        "APFSContainerUUID": "A2222222-2222-2222-2222-222222222222",
        "VolumeGroups": [
          [
            "APFSVolumeGroupUUID": "63B71518-D744-444E-AA61-BE6DE935E205",
            "Volumes": [
              [
                "DeviceIdentifier": "disk4s2",
                "DiskUUID": "63B71518-D744-444E-AA61-BE6DE935E201",
                "Role": "System",
              ],
              [
                "DeviceIdentifier": "disk4s1",
                "DiskUUID": "63B71518-D744-444E-AA61-BE6DE935E202",
                "Role": "Data",
              ],
            ],
          ]
        ],
      ]
      return try buildBundle(
        diskSize: diskSize,
        macOSOffset: macOSOffset,
        macOSSize: macOSSize,
        macOSCeiling: macOSSize,
        macOSFree: 200 * gib,
        macOSPreferredMin: macOSSize - 180 * gib,
        macOSNoGuardMin: macOSSize - 190 * gib,
        recoveryIdentifier: "disk0s7",
        recoveryOffset: recoveryOffset,
        recoverySize: recoverySize,
        extraPartitions: extraPartitions,
        extraContainers: [stubContainer],
        extraVolumeGroups: [stubVG],
        extraLimits: [:],
        mountedVolumes: [
          stubMount: MountedVolumeState(hasLibrary: false, productVersion: "13.5")
        ]
      )
    }

    static func bareStubDisk(macOSVersion: String) throws -> RawDiskutilBundle {
      let diskSize: UInt64 = 1_000_000_000_000
      let iscSize: UInt64 = 524_288_000
      let macOSOffset: UInt64 = 24_576 + iscSize
      let macOSSize: UInt64 = 699_000_000_000
      let stubOffset: UInt64 = 700_000_000_000
      let stubSize = FirmwareCatalog.defaultStubSizeBytes
      let recoveryOffset: UInt64 = 994_000_000_000
      let recoverySize: UInt64 = 5_368_664_064

      let stubPart: [String: Any] = [
        "DeviceIdentifier": "disk0s3",
        "ParentWholeDisk": "disk0",
        "Content": "Apple_APFS",
        "DiskUUID": "33333333-3333-3333-3333-333333333333",
        "PartitionMapPartitionOffset": stubOffset,
        "Size": stubSize,
        "VolumeName": "",
      ]
      let stubContainer: [String: Any] = [
        "ContainerReference": "disk4",
        "APFSContainerUUID": "44444444-4444-4444-4444-444444444444",
        "CapacityCeiling": stubSize,
        "CapacityFree": stubSize - 10_000_000,
        "PhysicalStores": [
          ["DeviceIdentifier": "disk0s3", "DiskUUID": "33333333-3333-3333-3333-333333333333"]
        ],
        "Volumes": [
          [
            "DeviceIdentifier": "disk4s1",
            "APFSVolumeUUID": "55555555-5555-5555-5555-555555555555",
            "Name": "Omarchy",
            "Roles": [],
          ]
        ],
      ]
      let stubLimits = try xmlPlist([
        "MinimumSizePreferred": 500_000_000,
        "MinimumSizeNoGuard": 400_000_000,
        "CurrentSize": stubSize,
        "ContainerCurrentSize": stubSize,
        "MaximumSize": stubSize,
      ])
      return try buildBundle(
        diskSize: diskSize,
        macOSOffset: macOSOffset,
        macOSSize: macOSSize,
        macOSCeiling: macOSSize,
        macOSFree: 400_000_000_000,
        macOSPreferredMin: 310_000_000_000,
        macOSNoGuardMin: 300_000_000_000,
        recoveryIdentifier: "disk0s7",
        recoveryOffset: recoveryOffset,
        recoverySize: recoverySize,
        extraPartitions: [stubPart],
        extraContainers: [stubContainer],
        extraVolumeGroups: [],
        extraLimits: ["disk4": stubLimits, "disk0s3": stubLimits],
        mountedVolumes: [:]
      )
    }

    static func partialInstallDisk(macOSVersion: String) throws -> RawDiskutilBundle {
      let gib: UInt64 = 1_073_741_824
      let diskSize: UInt64 = 1_000_000_000_000
      let iscSize: UInt64 = 524_288_000
      let macOSOffset: UInt64 = 24_576 + iscSize
      let macOSSize: UInt64 = 699_000_000_000
      let stubOffset: UInt64 = 700_000_000_000
      let stubSize = FirmwareCatalog.defaultStubSizeBytes
      let espOffset = stubOffset + stubSize
      let espSize: UInt64 = 524_288_000
      let bootOffset = espOffset + espSize
      let bootSize: UInt64 = 2 * gib
      let recoveryOffset: UInt64 = 994_000_000_000
      let recoverySize: UInt64 = 5_368_664_064
      let stubMount = "/Volumes/PartialStub"

      let extraPartitions: [[String: Any]] = [
        [
          "DeviceIdentifier": "disk0s3",
          "ParentWholeDisk": "disk0",
          "Content": "Apple_APFS",
          "DiskUUID": "33333333-3333-3333-3333-333333333333",
          "PartitionMapPartitionOffset": stubOffset,
          "Size": stubSize,
          "VolumeName": "",
        ],
        [
          "DeviceIdentifier": "disk0s4",
          "ParentWholeDisk": "disk0",
          "Content": "EFI",
          "DiskUUID": "44444444-4444-4444-4444-444444444444",
          "PartitionMapPartitionOffset": espOffset,
          "Size": espSize,
          "VolumeName": "EFI - OMARC",
        ],
        [
          "DeviceIdentifier": "disk0s5",
          "ParentWholeDisk": "disk0",
          "Content": "Linux Filesystem",
          "DiskUUID": "55555555-5555-5555-5555-555555555555",
          "PartitionMapPartitionOffset": bootOffset,
          "Size": bootSize,
          "VolumeName": "",
        ],
      ]
      let stubContainer: [String: Any] = [
        "ContainerReference": "disk4",
        "APFSContainerUUID": "66666666-6666-6666-6666-666666666666",
        "CapacityCeiling": stubSize,
        "CapacityFree": 1_400_000_000,
        "PhysicalStores": [
          ["DeviceIdentifier": "disk0s3", "DiskUUID": "33333333-3333-3333-3333-333333333333"]
        ],
        "Volumes": [
          [
            "DeviceIdentifier": "disk4s1",
            "APFSVolumeUUID": "77777777-7777-7777-7777-777777777771",
            "Name": "Omarchy",
            "Roles": ["System"],
            "MountPoint": stubMount,
          ],
          [
            "DeviceIdentifier": "disk4s2",
            "APFSVolumeUUID": "77777777-7777-7777-7777-777777777772",
            "Name": "Omarchy - Data",
            "Roles": ["Data"],
          ],
          [
            "DeviceIdentifier": "disk4s3",
            "APFSVolumeUUID": "77777777-7777-7777-7777-777777777773",
            "Name": "Preboot",
            "Roles": ["Preboot"],
          ],
          [
            "DeviceIdentifier": "disk4s4",
            "APFSVolumeUUID": "77777777-7777-7777-7777-777777777774",
            "Name": "Recovery",
            "Roles": ["Recovery"],
          ],
        ],
      ]
      let stubVG: [String: Any] = [
        "ContainerReference": "disk4",
        "APFSContainerUUID": "66666666-6666-6666-6666-666666666666",
        "VolumeGroups": [
          [
            "APFSVolumeGroupUUID": "77777777-7777-7777-7777-777777777777",
            "Volumes": [
              [
                "DeviceIdentifier": "disk4s1",
                "DiskUUID": "77777777-7777-7777-7777-777777777771",
                "Role": "System",
              ],
              [
                "DeviceIdentifier": "disk4s2",
                "DiskUUID": "77777777-7777-7777-7777-777777777772",
                "Role": "Data",
              ],
            ],
          ]
        ],
      ]
      return try buildBundle(
        diskSize: diskSize,
        macOSOffset: macOSOffset,
        macOSSize: macOSSize,
        macOSCeiling: macOSSize,
        macOSFree: 400_000_000_000,
        macOSPreferredMin: 310_000_000_000,
        macOSNoGuardMin: 300_000_000_000,
        recoveryIdentifier: "disk0s7",
        recoveryOffset: recoveryOffset,
        recoverySize: recoverySize,
        extraPartitions: extraPartitions,
        extraContainers: [stubContainer],
        extraVolumeGroups: [stubVG],
        extraLimits: [:],
        mountedVolumes: [
          stubMount: MountedVolumeState(hasLibrary: false, productVersion: "13.5")
        ]
      )
    }

    private static func buildBundle(
      diskSize: UInt64,
      macOSOffset: UInt64,
      macOSSize: UInt64,
      macOSCeiling: UInt64,
      macOSFree: UInt64,
      macOSPreferredMin: UInt64,
      macOSNoGuardMin: UInt64,
      recoveryIdentifier: String,
      recoveryOffset: UInt64,
      recoverySize: UInt64,
      extraPartitions: [[String: Any]],
      extraContainers: [[String: Any]],
      extraVolumeGroups: [[String: Any]],
      extraLimits: [String: Data],
      mountedVolumes: [String: MountedVolumeState]
    ) throws -> RawDiskutilBundle {
      let iscPart: [String: Any] = [
        "DeviceIdentifier": "disk0s1",
        "ParentWholeDisk": "disk0",
        "Content": "Apple_APFS_ISC",
        "DiskUUID": "11111111-1111-1111-1111-111111111111",
        "PartitionMapPartitionOffset": UInt64(24_576),
        "Size": UInt64(524_288_000),
        "VolumeName": "",
      ]
      let macOSPart: [String: Any] = [
        "DeviceIdentifier": "disk0s2",
        "ParentWholeDisk": "disk0",
        "Content": "Apple_APFS",
        "DiskUUID": "22222222-2222-2222-2222-222222222222",
        "PartitionMapPartitionOffset": macOSOffset,
        "Size": macOSSize,
        "VolumeName": "",
      ]
      let recoveryPart: [String: Any] = [
        "DeviceIdentifier": recoveryIdentifier,
        "ParentWholeDisk": "disk0",
        "Content": "Apple_APFS_Recovery",
        "DiskUUID": "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF",
        "PartitionMapPartitionOffset": recoveryOffset,
        "Size": recoverySize,
        "VolumeName": "",
      ]
      let allParts = [iscPart, macOSPart] + extraPartitions + [recoveryPart]
      var partInfoData = [String: Data]()
      var listPartitions = [[String: Any]]()
      for part in allParts {
        let id = part["DeviceIdentifier"] as! String
        partInfoData[id] = try xmlPlist(part)
        listPartitions.append([
          "DeviceIdentifier": id,
          "Content": part["Content"] as! String,
          "Size": part["Size"] as! UInt64,
        ])
      }

      let macOSVGID = "EEEEEEEE-EEEE-EEEE-EEEE-EEEEEEEEEEEE"
      let rootInfo = try xmlPlist([
        "DeviceIdentifier": "disk3s1s1",
        "APFSContainerReference": "disk3",
        "APFSPhysicalStores": [["APFSPhysicalStore": "disk0s2"]],
        "Internal": true,
        "FileVault": true,
        "APFSContainerSize": macOSCeiling,
        "APFSContainerFree": macOSFree,
        "APFSVolumeGroupID": macOSVGID,
      ])
      let internalPhysicalList = try xmlPlist([
        "AllDisksAndPartitions": [
          [
            "DeviceIdentifier": "disk0",
            "Content": "GUID_partition_scheme",
            "Size": diskSize,
            "Partitions": listPartitions,
          ]
        ]
      ])
      let disk0Info = try xmlPlist([
        "DeviceIdentifier": "disk0",
        "Internal": true,
        "WholeDisk": true,
        "VirtualOrPhysical": "Physical",
        "Content": "GUID_partition_scheme",
        "Size": diskSize,
        "DeviceTreePath": "IODeviceTree:/arm-io/ans",
      ])

      let macOSContainer: [String: Any] = [
        "ContainerReference": "disk3",
        "APFSContainerUUID": "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
        "CapacityCeiling": macOSCeiling,
        "CapacityFree": macOSFree,
        "PhysicalStores": [
          ["DeviceIdentifier": "disk0s2", "DiskUUID": "22222222-2222-2222-2222-222222222222"]
        ],
        "Volumes": [
          [
            "DeviceIdentifier": "disk3s1",
            "APFSVolumeUUID": "D1111111-1111-1111-1111-111111111111",
            "Name": "Macintosh HD",
            "Roles": ["System"],
          ],
          [
            "DeviceIdentifier": "disk3s5",
            "APFSVolumeUUID": "D2222222-2222-2222-2222-222222222222",
            "Name": "Macintosh HD - Data",
            "Roles": ["Data"],
          ],
          [
            "DeviceIdentifier": "disk3s2",
            "APFSVolumeUUID": "D3333333-3333-3333-3333-333333333333",
            "Name": "Preboot",
            "Roles": ["Preboot"],
          ],
          [
            "DeviceIdentifier": "disk3s3",
            "APFSVolumeUUID": "D4444444-4444-4444-4444-444444444444",
            "Name": "Recovery",
            "Roles": ["Recovery"],
          ],
        ],
      ]
      let macOSVG: [String: Any] = [
        "ContainerReference": "disk3",
        "APFSContainerUUID": "CCCCCCCC-CCCC-CCCC-CCCC-CCCCCCCCCCCC",
        "VolumeGroups": [
          [
            "APFSVolumeGroupUUID": macOSVGID,
            "Volumes": [
              [
                "DeviceIdentifier": "disk3s1",
                "DiskUUID": "D1111111-1111-1111-1111-111111111111",
                "Role": "System",
              ],
              [
                "DeviceIdentifier": "disk3s5",
                "DiskUUID": "D2222222-2222-2222-2222-222222222222",
                "Role": "Data",
              ],
            ],
          ]
        ],
      ]
      let macOSLimits = try xmlPlist([
        "MinimumSizePreferred": macOSPreferredMin,
        "MinimumSizeNoGuard": macOSNoGuardMin,
        "CurrentSize": macOSCeiling,
        "ContainerCurrentSize": macOSCeiling,
        "MaximumSize": macOSSize,
      ])
      var limitsMap = extraLimits
      limitsMap["disk3"] = macOSLimits
      limitsMap["disk0s2"] = macOSLimits

      return RawDiskutilBundle(
        rootInfo: rootInfo,
        internalPhysicalList: internalPhysicalList,
        diskInfo: ["disk0": disk0Info],
        partitionInfo: partInfoData,
        apfsList: try xmlPlist(["Containers": [macOSContainer] + extraContainers]),
        apfsVolumeGroups: try xmlPlist(["Containers": [macOSVG] + extraVolumeGroups]),
        resizeLimits: limitsMap,
        mountedVolumes: mountedVolumes
      )
    }

    private static func xmlPlist(_ object: Any) throws -> Data {
      try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    }
  }
#endif
