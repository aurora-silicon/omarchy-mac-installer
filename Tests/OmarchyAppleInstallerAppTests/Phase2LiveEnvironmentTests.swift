#if os(macOS)
  import Foundation
  import OmarchyAppleInstallerTrustCore
  import OmarchyInstallerUXCore
  import XCTest

  @testable import OmarchyAppleInstallerApp

  final class Phase2LiveEnvironmentTests: XCTestCase {
    private static let gib: UInt64 = 1_073_741_824

    // MARK: - B3: Complete Existing Install Below macOS 26 Replacement Floor & Remnant Policies

    func testCompleteExistingInstallSmallerThanMacOS26FloorStillTriggersExistingInstallRefusal()
      throws
    {
      // Under macOS 26 (6 GB stub), the replacement floor is:
      //   5,999,951,872 + 524,288,000 + 2,147,483,648 + 34,359,738,368 = 43,031,461,888 bytes.
      // A complete 4-partition Omarchy install from an earlier 2.5 GB stub release whose total
      // extent is 40 GB (< 43,031,461,888) is omitted from `replace` candidates, yet MUST still
      // be reported in `existingInstalls(in:recognition:)` so installation refuses cleanly!
      let stubStart: UInt64 = 400 * Self.gib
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
        sizeBytes: stubStart - isc.endBytes
      )
      let stub = StoragePartition(
        identifier: "disk0s3",
        uuid: "33333333-3333-3333-3333-333333333333",
        contentType: "Apple_APFS",
        offsetBytes: stubStart,
        sizeBytes: FirmwareCatalog.defaultStubSizeBytes
      )
      let esp = StoragePartition(
        identifier: "disk0s4",
        uuid: "44444444-4444-4444-4444-444444444444",
        contentType: "EFI",
        offsetBytes: stub.endBytes,
        sizeBytes: 524_288_000,
        volumeName: "EFI - OMARC"
      )
      let boot = StoragePartition(
        identifier: "disk0s5",
        uuid: "55555555-5555-5555-5555-555555555555",
        contentType: "Linux Filesystem",
        offsetBytes: esp.endBytes,
        sizeBytes: 2 * Self.gib
      )
      // Total 4-partition span ≈ 40.0 GB < 43,031,461,888 bytes!
      let root = StoragePartition(
        identifier: "disk0s6",
        uuid: "66666666-6666-6666-6666-666666666666",
        contentType: "Linux Filesystem",
        offsetBytes: boot.endBytes,
        sizeBytes: 34_800_000_000
      )
      let recovery = StoragePartition(
        identifier: "disk0s7",
        uuid: "77777777-7777-7777-7777-777777777777",
        contentType: "Apple_APFS_Recovery",
        offsetBytes: root.endBytes,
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
            version: "26.6.2",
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
            volumeGroupUUID: "C1111111-1111-1111-1111-111111111111",
            label: "Omarchy",
            isStub: true,
            version: "13.5",
            systemVolumeIdentifier: "disk4s1",
            dataVolumeIdentifier: "disk4s2"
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

      let m4Firmware = HostFirmwareProfile(
        deviceClass: "j616sap",
        chipID: 0x6040,
        systemFirmwareVersion: "mBoot-18000.161.10",
        macOSVersion: "26.6.2",
        sfrRestoreVersion: "25.7.83.0.0,0"
      )
      let macOS26Meta = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions
      )

      let inspected = try NativeInstallPlanner().inspect(
        topology: topology,
        firmware: m4Firmware,
        metadata: macOS26Meta,
        requireFirmwareEligibility: true
      )
      // Verify the 40 GB install really was filtered out of `replace` candidates by the 43 GB floor:
      XCTAssertFalse(
        try XCTUnwrap(inspected.validated.inventory).candidates.contains { $0.kind == "replace" }
      )
      // Yet `LiveInstallerEnvironment.existingInstalls(in:recognition:)` STILL reports it!
      let existing = LiveInstallerEnvironment.existingInstalls(
        in: inspected.validated,
        recognition: inspected.recognition
      )
      XCTAssertEqual(existing.count, 1)
      XCTAssertEqual(existing[0].sourceIdentifier, "disk0s3")
    }

    func testBareStubAndPartialInstallProduceActionableRemovalRefusalOnWelcomeAndPreparePlan() {
      let stub = StoragePartition(
        identifier: "disk0s3",
        uuid: "33333333-3333-3333-3333-333333333333",
        contentType: "Apple_APFS",
        offsetBytes: 700_000_000_000,
        sizeBytes: FirmwareCatalog.defaultStubSizeBytes
      )
      let bareRecognition = StorageInstallRecognition.bareStub(
        partition: stub,
        volumeName: "Omarchy"
      )
      // Welcome keeps complete-install refusal separate from bare stub's dedicated blocking card,
      // while `preparePlan` (`includeIncompleteRemnants: true`) routes straight to Screen A2
      // (`existingInstallChoice`) with actionable Remove Omarchy guidance (never `.unclassified`).
      XCTAssertTrue(
        LiveInstallerEnvironment.existingInstalls(in: nil, recognition: bareRecognition).isEmpty
      )
      let barePrepareRefusal = LiveInstallerEnvironment.existingInstalls(
        in: nil,
        recognition: bareRecognition,
        includeIncompleteRemnants: true
      )
      XCTAssertEqual(barePrepareRefusal.count, 1)
      XCTAssertEqual(barePrepareRefusal[0].sourceIdentifier, "disk0s3")
      let bareReason = LiveInstallerEnvironment.incompleteInstallBlockingReason(
        for: bareRecognition)
      XCTAssertTrue(bareReason?.contains("Remove Omarchy") == true)
      XCTAssertTrue(bareReason?.contains("disk0s3") == true)

      let partialRecognition = StorageInstallRecognition.partialInstall(partitions: [stub])
      XCTAssertTrue(
        LiveInstallerEnvironment.existingInstalls(in: nil, recognition: partialRecognition).isEmpty
      )
      let partialPrepareRefusal = LiveInstallerEnvironment.existingInstalls(
        in: nil,
        recognition: partialRecognition,
        includeIncompleteRemnants: true
      )
      XCTAssertEqual(partialPrepareRefusal.count, 1)
      XCTAssertEqual(partialPrepareRefusal[0].sourceIdentifier, "disk0s3")
      let partialReason = LiveInstallerEnvironment.incompleteInstallBlockingReason(
        for: partialRecognition
      )
      XCTAssertTrue(partialReason?.contains("Remove Omarchy") == true)
    }

    func testPythonFallbackRefusesWhenStagedStubSizeDriftsFromBundledMetadata() throws {
      // M3 Air (`j613ap`): bundled `["13.5", "14.8.3"]` selects 2.5 GB stub while staged
      // `["26.6.2"]` selects 6 GB stub -> fallback MUST refuse instead of risking layout drift!
      let m3Air = HostFirmwareProfile(
        deviceClass: "j613ap",
        chipID: 0x8122,
        systemFirmwareVersion: "mBoot-18000.161.10",
        macOSVersion: "26.6.2",
        sfrRestoreVersion: "25.7.83.0.0,0"
      )
      let macOS26OnlyMeta = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions
      )
      XCTAssertThrowsError(
        try LiveInstallerEnvironment.validatePythonFallbackStubSizeParity(
          firmware: m3Air,
          stagedMetadata: macOS26OnlyMeta
        )
      ) { error in
        XCTAssertEqual(
          error as? NativePlanningError,
          .stubSizeDriftOnFallback(
            stagedStubSizeBytes: FirmwareCatalog.macOS26StubSizeBytes,
            bundledStubSizeBytes: FirmwareCatalog.defaultStubSizeBytes
          )
        )
      }

      // M1 Pro (`j314sap`): both bundled and staged edge select 2.5 GB stub -> allowed!
      let m1Pro = HostFirmwareProfile(
        deviceClass: "j314sap",
        chipID: 0x6000,
        systemFirmwareVersion: "mBoot-18000.161.10",
        macOSVersion: "26.6.2",
        sfrRestoreVersion: "25.7.83.0.0,0"
      )
      let edgeMeta = InstallerPayloadMetadata(
        defaultOSName: "Omarchy",
        supportedFirmware: ["13.5", "14.8.3", "26.6.2"],
        partitions: InstallerPayloadMetadata.bundledDefault.partitions
      )
      XCTAssertNoThrow(
        try LiveInstallerEnvironment.validatePythonFallbackStubSizeParity(
          firmware: m1Pro,
          stagedMetadata: edgeMeta
        )
      )
    }

    // MARK: - B4: Native Firmware & Resize Diagnostics Map to Existing PlainLanguage Cards

    func testNativeFirmwareAndResizeErrorsRenderDedicatedPlainLanguageCards() throws {
      let fwNotice = try XCTUnwrap(
        NativeInstallPlanner.engineFailureNotice(
          for: FirmwareEligibilityError.systemFirmwareOlderThanMacOS("26.6.2")
        )
      )
      XCTAssertEqual(fwNotice.reason, .macOSUpdateRequired)
      let fwDisplay = PlainLanguage.failure(for: EngineXPCSubmissionError.engineFailed(fwNotice))
      XCTAssertEqual(fwDisplay.headline, "Update macOS to install Omarchy")
      XCTAssertTrue(fwDisplay.plainDetail.contains("macOS 26.6.2"))
      XCTAssertTrue(fwDisplay.remedy?.contains("26.6.2") == true)

      for error in [
        NativePlanningError.inconsistentResizeMetrics("mismatch") as any Error,
        AppleSiliconHostInspectionError.inconsistentResizeMetrics("malformed") as any Error,
      ] {
        let resizeNotice = try XCTUnwrap(NativeInstallPlanner.engineFailureNotice(for: error))
        XCTAssertEqual(resizeNotice.reason, .inconsistentMacOSResizeMetrics)
        let resizeDisplay = PlainLanguage.failure(
          for: EngineXPCSubmissionError.engineFailed(resizeNotice)
        )
        XCTAssertEqual(resizeDisplay.headline, "macOS storage resize metrics couldn’t be verified")
        XCTAssertTrue(resizeDisplay.remedy?.contains("Remove Omarchy") == true)
      }

      let driftNotice = try XCTUnwrap(
        NativeInstallPlanner.engineFailureNotice(
          for: NativePlanningError.stubSizeDriftOnFallback(
            stagedStubSizeBytes: FirmwareCatalog.macOS26StubSizeBytes,
            bundledStubSizeBytes: FirmwareCatalog.defaultStubSizeBytes
          )
        )
      )
      XCTAssertTrue(driftNotice.diskUnchanged)
      XCTAssertTrue(driftNotice.summary.contains("stub size"))
    }

    // MARK: - B5: LiveInstallerEnvironment Execution Authorization Wiring

    func testAuthorizeMachineOwnerAcceptsVolumeOwnerAndRejectsNonVolumeOwnerAdmin() throws {
      let sourceSystemUUID = "11111111-1111-1111-1111-111111111111"
      let sourceGroupUUID = "22222222-2222-2222-2222-222222222222"
      let sourcePrebootUUID = "33333333-3333-3333-3333-333333333333"
      let ownerUID = "55555555-5555-5555-5555-555555555555"
      let adminOnlyUID = "66666666-6666-6666-6666-666666666666"

      let context = SourceOwnerBootstrapContext(
        sourceSystemUUID: sourceSystemUUID,
        sourceGroupUUID: sourceGroupUUID,
        expectedSourceGroupUUID: sourceGroupUUID,
        sourcePrebootUUID: sourcePrebootUUID,
        expectedSourcePrebootUUID: sourcePrebootUUID
      )
      let prebootPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          "owner-user": ["GeneratedUID": ownerUID],
          "admin-only": ["GeneratedUID": adminOnlyUID],
        ],
        format: .xml,
        options: 0
      )
      let listUsersPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          "Users": [
            ["APFSCryptoUserUUID": ownerUID, "VolumeOwner": true],
            ["APFSCryptoUserUUID": adminOnlyUID, "VolumeOwner": false],
          ]
        ],
        format: .xml,
        options: 0
      )

      let authorizer = OwnerIdentityAuthorizer(
        credentialValidator: AppStubCredentialValidator(accepted: ["owner-user", "admin-only"]),
        administratorChecker: AppStubAdminChecker(admins: ["admin-only"]),
        bootstrapReader: AppStubBootstrapReader(
          liveContext: context,
          listUsers: listUsersPlist,
          prebootAdmins: prebootPlist
        )
      )

      let ownerAuth = try MachineOwnerAuthorization(
        username: "owner-user",
        password: Data("secret-pass".utf8)
      )
      let adminOnlyAuth = try MachineOwnerAuthorization(
        username: "admin-only",
        password: Data("secret-pass".utf8)
      )

      // Verified APFS VolumeOwner succeeds for both `.install` and `.retryRecoveryAuthorization`.
      XCTAssertNoThrow(
        try LiveInstallerEnvironment.authorizeMachineOwner(
          ownerAuth,
          operation: .install,
          authorizer: authorizer
        )
      )
      XCTAssertNoThrow(
        try LiveInstallerEnvironment.authorizeMachineOwner(
          ownerAuth,
          operation: .retryRecoveryAuthorization,
          authorizer: authorizer
        )
      )

      // Authenticated local admin who is NOT a VolumeOwner maps to `machineOwnerCredentialsRejected`
      // so the credential sheet reopens cleanly without losing the approved plan.
      XCTAssertThrowsError(
        try LiveInstallerEnvironment.authorizeMachineOwner(
          adminOnlyAuth,
          operation: .install,
          authorizer: authorizer
        )
      ) { error in
        XCTAssertEqual(
          error as? EngineXPCSubmissionError,
          .machineOwnerCredentialsRejected
        )
      }

      // Live source-identity drift maps to `InstallerPreSubmissionFailure` (zero disk changes).
      let brokenAuthorizer = OwnerIdentityAuthorizer(
        credentialValidator: AppStubCredentialValidator(accepted: ["owner-user"]),
        administratorChecker: AppStubAdminChecker(admins: []),
        bootstrapReader: FailingBootstrapReader()
      )
      XCTAssertThrowsError(
        try LiveInstallerEnvironment.authorizeMachineOwner(
          ownerAuth,
          operation: .install,
          authorizer: brokenAuthorizer
        )
      ) { error in
        XCTAssertTrue(error is InstallerPreSubmissionFailure)
      }
    }
  }

  private struct AppStubCredentialValidator: MachineOwnerCredentialValidating {
    let accepted: Set<String>
    func validate(_ authorization: MachineOwnerAuthorization) throws {
      guard accepted.contains(authorization.username) else {
        throw MachineOwnerCredentialValidationError.rejected
      }
    }
  }

  private struct AppStubAdminChecker: HelperAdministratorChecking {
    let admins: Set<String>
    func isAdministrator(_ username: String) -> Bool {
      admins.contains(username)
    }
  }

  private struct AppStubBootstrapReader: SourceOwnerBootstrapReading {
    let liveContext: SourceOwnerBootstrapContext
    let listUsers: Data
    let prebootAdmins: Data
    func resolveLiveSourceContext(
      expectedSourceGroupUUID: String?,
      targetGroupUUID: String?
    ) throws -> SourceOwnerBootstrapContext { liveContext }
    func readListUsersPlist(volumeUUID: UUID) throws -> Data { listUsers }
    func readPrebootAdminRecoveryInfoPlist(
      prebootMountPath: String,
      sourceGroupUUID: UUID
    ) throws -> Data { prebootAdmins }
  }

  private struct FailingBootstrapReader: SourceOwnerBootstrapReading {
    func resolveLiveSourceContext(
      expectedSourceGroupUUID: String?,
      targetGroupUUID: String?
    ) throws -> SourceOwnerBootstrapContext {
      throw OwnerIdentityError.sourceSystemVolumeUnavailable
    }
    func readListUsersPlist(volumeUUID: UUID) throws -> Data { Data() }
    func readPrebootAdminRecoveryInfoPlist(
      prebootMountPath: String,
      sourceGroupUUID: UUID
    ) throws -> Data { Data() }
  }
#endif
