#if os(macOS)
  import Darwin
  import Foundation
  import RecoveryAccountCore
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class RecoveryBundleInventoryTests: XCTestCase {
    private let team = "ABCDE12345"
    private let espUUID = "180190F8-1111-4222-8333-444444444444"
    private let target = RecoveryAccountTarget(
      volumeName: "Omarchy",
      systemUUID: "11111111-1111-4111-8111-111111111111",
      dataUUID: "22222222-2222-4222-8222-222222222222",
      groupUUID: "33333333-3333-4333-8333-333333333333",
      prebootUUID: "44444444-4444-4444-8444-444444444444"
    )

    private var devIDEnvironment: [String: String] {
      [
        InstallerProductIdentity.clientRequirementEnvironmentVariable:
          "anchor apple generic and identifier \"\(InstallerProductIdentity.appIdentifier)\""
          + " and certificate leaf[subject.OU] = \"\(team)\""
      ]
    }

    func testHelperCodeSigningIdentitySharesTeamExtractionAndForwardingWrapper() {
      let client = devIDEnvironment[InstallerProductIdentity.clientRequirementEnvironmentVariable]!
      XCTAssertEqual(HelperCodeSigningIdentity.teamIdentifier(inClientRequirement: client), team)
      XCTAssertEqual(RestoreImageHelper.teamIdentifier(inClientRequirement: client), team)
      XCTAssertEqual(
        RecoveryTemplateIdentity.requirement(environment: devIDEnvironment),
        HelperCodeSigningIdentity.developerIDRequirement(
          identifier: RecoveryTemplateIdentity.identifier,
          team: team
        )
      )
    }

    func testExactInventoryDetectsOneByteDriftDespiteIdenticalVersion01AndRejectsUnsafeEntries()
      throws
    {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("inventory-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }

      let appA = root.appendingPathComponent("A.app", isDirectory: true)
      let appB = root.appendingPathComponent("B.app", isDirectory: true)
      try buildTemplateApp(at: appA, executablePayload: "binary-v1")
      try buildTemplateApp(at: appB, executablePayload: "binary-v2")

      // Both apps carry identical CFBundleShortVersionString = "0.1", yet exact
      // SHA-256 inventory MUST distinguish them.
      let invA = try RecoveryBundleInventory.compute(for: appA)
      let invB = try RecoveryBundleInventory.compute(for: appB)
      XCTAssertNotEqual(invA, invB)

      // Manifest JSON round-trip preserves exact equality.
      let decoded = try RecoveryBundleInventory.decodeManifest(try invA.encodedManifestData())
      XCTAssertEqual(decoded, invA)

      // Symlink inside bundle rejected fail-closed.
      let symlinkApp = root.appendingPathComponent("Link.app", isDirectory: true)
      try buildTemplateApp(at: symlinkApp, executablePayload: "binary-v1")
      try FileManager.default.createSymbolicLink(
        at: symlinkApp.appendingPathComponent("Contents/MacOS/link"),
        withDestinationURL: symlinkApp.appendingPathComponent("Contents/Info.plist")
      )
      XCTAssertThrowsError(try RecoveryBundleInventory.compute(for: symlinkApp))

      // Group/world-writable file rejected fail-closed.
      let writableApp = root.appendingPathComponent("Writable.app", isDirectory: true)
      try buildTemplateApp(at: writableApp, executablePayload: "binary-v1")
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o777],
        ofItemAtPath: writableApp.appendingPathComponent("Contents/MacOS/OmarchyRecovery").path
      )
      XCTAssertThrowsError(try RecoveryBundleInventory.compute(for: writableApp))

      // Embedded legacy install-config.json inside bundle rejected fail-closed.
      let legacyApp = root.appendingPathComponent("Legacy.app", isDirectory: true)
      try buildTemplateApp(at: legacyApp, executablePayload: "binary-v1")
      try FileManager.default.createDirectory(
        at: legacyApp.appendingPathComponent("Contents/Resources"),
        withIntermediateDirectories: true
      )
      try Data("{}".utf8).write(
        to: legacyApp.appendingPathComponent("Contents/Resources/install-config.json")
      )
      XCTAssertThrowsError(try RecoveryBundleInventory.compute(for: legacyApp))

      // Genuine AppleDouble sidecars ignored only when opted in; fake "._" files remain!
      let fatApp = root.appendingPathComponent("FAT.app", isDirectory: true)
      try buildTemplateApp(at: fatApp, executablePayload: "binary-v1")
      try Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02]).write(
        to: fatApp.appendingPathComponent("Contents/._Info.plist")
      )
      let fatInv = try RecoveryBundleInventory.compute(
        for: fatApp,
        options: .init(ignoreAppleDoubleSidecars: true)
      )
      XCTAssertEqual(fatInv, invA)
      try Data("not-appledouble".utf8).write(
        to: fatApp.appendingPathComponent("Contents/._Info.plist")
      )
      let taintedInv = try RecoveryBundleInventory.compute(
        for: fatApp,
        options: .init(ignoreAppleDoubleSidecars: true)
      )
      XCTAssertNotEqual(taintedInv, invA)
    }

    func testHandoffSkipsRedundantCopyOnExactInventoryMatchAndForcesUpdateOnDrift() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("handoff-skip-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }

      let clientBundle = root.appendingPathComponent("Client.app", isDirectory: true)
      let template = clientBundle.appendingPathComponent(
        "Contents/Resources/RecoveryTemplate/\(InstallerProductIdentity.recoveryAppBundleName)",
        isDirectory: true
      )
      let system = root.appendingPathComponent("StubVolume", isDirectory: true)
      let esp = root.appendingPathComponent("ESP", isDirectory: true)
      try buildTemplateApp(at: template, executablePayload: "approved-recovery-v2")
      try seedFreshInstall(system: system, esp: esp, template: template, deviceID: "apple,j314s")

      let verifier = PathFilteringBundleVerifier()
      let operations = makeTestOperations(
        system: system, deviceID: "apple,j314s", verifier: verifier)

      // 1. Fresh install with exact inventory + signature + target compatibility -> SKIP!
      let skipOutcome = try RecoveryAccountHandoff.updateRecoveryApp(
        for: target,
        clientBundle: clientBundle,
        expectedDeviceIdentifier: "apple,j314s",
        environment: devIDEnvironment,
        operations: operations
      )
      XCTAssertEqual(skipOutcome, .skippedExactMatch)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: system.appendingPathComponent("Aurora/Recovery/AppBackups").path
        )
      )
      XCTAssertTrue(
        FileManager.default.fileExists(atPath: system.appendingPathComponent("setup").path)
      )

      // 2. Modified file inside staged app (same CFBundleShortVersionString = "0.1"!) -> FORCED UPDATE!
      let stagedExec = system.appendingPathComponent(
        "\(InstallerProductIdentity.recoveryAppBundleName)/Contents/MacOS/OmarchyRecovery"
      )
      try Data("tampered-recovery-v1".utf8).write(to: stagedExec)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o755], ofItemAtPath: stagedExec.path)

      let modifiedOutcome = try RecoveryAccountHandoff.updateRecoveryApp(
        for: target,
        clientBundle: clientBundle,
        expectedDeviceIdentifier: "apple,j314s",
        environment: devIDEnvironment,
        operations: operations
      )
      XCTAssertEqual(modifiedOutcome, .replaced(reason: .inventoryMismatch))
      XCTAssertEqual(try Data(contentsOf: stagedExec), Data("approved-recovery-v2".utf8))

      // 3. Staged bundle fails codesign requirement -> FORCED UPDATE!
      let stagedAppPath = system.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName
      ).path
      verifier.rejectExactPath = stagedAppPath
      let sigOutcome = try RecoveryAccountHandoff.updateRecoveryApp(
        for: target,
        clientBundle: clientBundle,
        expectedDeviceIdentifier: "apple,j314s",
        environment: devIDEnvironment,
        operations: operations
      )
      XCTAssertEqual(sigOutcome, .replaced(reason: .signatureRejected))
      verifier.rejectExactPath = nil
    }

    func testHandoffEnforcesTargetCompatibilityAndFailsClosedOnDisallowedCustomBootArgs() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("handoff-target-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }

      let clientBundle = root.appendingPathComponent("Client.app", isDirectory: true)
      let template = clientBundle.appendingPathComponent(
        "Contents/Resources/RecoveryTemplate/\(InstallerProductIdentity.recoveryAppBundleName)",
        isDirectory: true
      )
      let system = root.appendingPathComponent("StubVolume", isDirectory: true)
      let esp = root.appendingPathComponent("ESP", isDirectory: true)
      try buildTemplateApp(at: template, executablePayload: "approved-recovery")
      try seedFreshInstall(system: system, esp: esp, template: template, deviceID: "apple,j314s")

      let verifier = PathFilteringBundleVerifier()

      // Case A: Non-escalating mismatch (legacy config has allowCustomBootArguments=false on J700
      // where compiled ceiling expects true) -> refuses skip, forces update!
      let j700Ops = makeTestOperations(system: system, deviceID: "apple,j700", verifier: verifier)
      let j700Outcome = try RecoveryAccountHandoff.updateRecoveryApp(
        for: target,
        clientBundle: clientBundle,
        expectedDeviceIdentifier: "apple,j700",
        environment: devIDEnvironment,
        operations: j700Ops
      )
      XCTAssertEqual(j700Outcome, .replaced(reason: .customBootArgumentsCeilingMismatch))

      // Case B: Privilege escalation (install-config.json claims allowCustomBootArguments=true on
      // M1 Pro apple,j314s) -> MUST FAIL CLOSED!
      let configURL = system.appendingPathComponent(
        "Aurora/Recovery/InstallData/install-config.json"
      )
      var configObj = try XCTUnwrap(
        JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any]
      )
      configObj["allowCustomBootArguments"] = true
      try JSONSerialization.data(withJSONObject: configObj).write(to: configURL)

      let m1Ops = makeTestOperations(system: system, deviceID: "apple,j314s", verifier: verifier)
      XCTAssertThrowsError(
        try RecoveryAccountHandoff.updateRecoveryApp(
          for: target,
          clientBundle: clientBundle,
          expectedDeviceIdentifier: "apple,j314s",
          environment: devIDEnvironment,
          operations: m1Ops
        )
      )
    }

    func testDeferredSetUpRecoveryPasswordRearmsLauncherAndHidesVersionEvenWhenBundleMatches()
      throws
    {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("handoff-deferred-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }

      let clientBundle = root.appendingPathComponent("Client.app", isDirectory: true)
      let template = clientBundle.appendingPathComponent(
        "Contents/Resources/RecoveryTemplate/\(InstallerProductIdentity.recoveryAppBundleName)",
        isDirectory: true
      )
      let system = root.appendingPathComponent("StubVolume", isDirectory: true)
      let esp = root.appendingPathComponent("ESP", isDirectory: true)
      try buildTemplateApp(at: template, executablePayload: "approved-recovery")
      try seedFreshInstall(system: system, esp: esp, template: template, deviceID: "apple,j314s")

      // Simulate Recovery finishing enrollment with "Skip recovery account":
      // .IAPhysicalMedia moved to IAPhysicalMedia-disabled.plist, SystemVersion.plist visible,
      // and installation.json has recoveryAccountDeferred = true.
      let fm = FileManager.default
      let coreServices = system.appendingPathComponent(
        "System/Library/CoreServices", isDirectory: true)
      let stateDir = system.appendingPathComponent("Aurora/Recovery/State", isDirectory: true)
      try fm.createDirectory(at: coreServices, withIntermediateDirectories: true)
      try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)

      let markerURL = system.appendingPathComponent(".IAPhysicalMedia")
      let disabledMarkerURL = system.appendingPathComponent("IAPhysicalMedia-disabled.plist")
      try fm.moveItem(at: markerURL, to: disabledMarkerURL)

      let versionPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          "ProductName": "macOS",
          "ProductVersion": "14.8.3",
          "ProductBuildVersion": "23J220",
        ],
        format: .xml,
        options: 0
      )
      let enabledVersionURL = coreServices.appendingPathComponent("SystemVersion.plist")
      let hiddenVersionURL = coreServices.appendingPathComponent("SystemVersion-disabled.plist")
      try versionPlist.write(to: enabledVersionURL)

      try JSONSerialization.data(
        withJSONObject: [
          "status": "installed",
          "recoveryAccountRequired": true,
          "recoveryAccountDeferred": true,
        ]
      ).write(to: stateDir.appendingPathComponent("installation.json"))

      let verifier = PathFilteringBundleVerifier()
      let operations = makeTestOperations(
        system: system, deviceID: "apple,j314s", verifier: verifier)

      // Even though the Recovery app matches exact inventory (skips copy),
      // deferred Set Up Recovery Password MUST re-arm .IAPhysicalMedia and hide SystemVersion.plist!
      let outcome = try RecoveryAccountHandoff.updateRecoveryApp(
        for: target,
        clientBundle: clientBundle,
        expectedDeviceIdentifier: "apple,j314s",
        environment: devIDEnvironment,
        operations: operations
      )
      XCTAssertEqual(outcome, .skippedExactMatch)
      XCTAssertTrue(fm.fileExists(atPath: markerURL.path))
      XCTAssertFalse(fm.fileExists(atPath: enabledVersionURL.path))
      XCTAssertEqual(try Data(contentsOf: hiddenVersionURL), versionPlist)
      XCTAssertTrue(fm.fileExists(atPath: system.appendingPathComponent("setup").path))
    }

    func testLegacyEmbeddedBundleMigratesInstallDataAndForcesAppReplacement() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("handoff-legacy-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }

      let clientBundle = root.appendingPathComponent("Client.app", isDirectory: true)
      let template = clientBundle.appendingPathComponent(
        "Contents/Resources/RecoveryTemplate/\(InstallerProductIdentity.recoveryAppBundleName)",
        isDirectory: true
      )
      try buildTemplateApp(at: template, executablePayload: "approved-new-recovery")

      let system = root.appendingPathComponent("StubVolume", isDirectory: true)
      let fm = FileManager.default
      try fm.createDirectory(
        at: system.appendingPathComponent("System/Library/CoreServices"),
        withIntermediateDirectories: true
      )
      try PropertyListSerialization.data(
        fromPropertyList: ["AppName": InstallerProductIdentity.recoveryAppBundleName],
        format: .xml,
        options: 0
      ).write(to: system.appendingPathComponent(".IAPhysicalMedia"))

      // Old bundle with embedded legacy Contents/Resources/install-config.json & AuraPayloads
      let legacyApp = system.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName,
        isDirectory: true
      )
      try buildTemplateApp(at: legacyApp, executablePayload: "old-embedded-recovery")
      let resources = legacyApp.appendingPathComponent("Contents/Resources", isDirectory: true)
      let payloads = resources.appendingPathComponent("AuraPayloads", isDirectory: true)
      try fm.createDirectory(at: payloads, withIntermediateDirectories: true)
      let legacyConfig = try JSONSerialization.data(
        withJSONObject: [
          "schema": 2,
          "volumeName": target.volumeName,
          "systemUUID": target.systemUUID,
          "groupUUID": target.groupUUID,
          "prebootUUID": target.prebootUUID,
          "espUUID": espUUID,
          "bootMode": "raw",
          "stage2Path": "m1n1/boot.bin",
          "allowCustomBootArguments": false,
        ]
      )
      try legacyConfig.write(to: resources.appendingPathComponent("install-config.json"))
      let names = [
        "raw/aura-raw.bin", "raw/boot.bin", "vendorfw/firmware.tar",
        "vendorfw/firmware.cpio", "vendorfw/manifest.txt",
      ]
      var entries = [String: [String: Any]]()
      for name in names {
        let url = payloads.appendingPathComponent(name)
        try fm.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let data = Data(name.utf8)
        try data.write(to: url)
        entries[name] = [
          "bytes": data.count,
          "sha256": SHA256Digest(hashing: data).hexadecimal,
        ]
      }
      try JSONSerialization.data(withJSONObject: ["schema": 2, "files": entries])
        .write(to: payloads.appendingPathComponent("manifest.json"))

      let operations = makeTestOperations(
        system: system,
        deviceID: "apple,j314s",
        verifier: PathFilteringBundleVerifier()
      )
      let outcome = try RecoveryAccountHandoff.updateRecoveryApp(
        for: target,
        clientBundle: clientBundle,
        expectedDeviceIdentifier: "apple,j314s",
        environment: devIDEnvironment,
        operations: operations
      )
      // Must migrate legacy InstallData externally AND replace the embedded bundle.
      XCTAssertEqual(outcome, .replaced(reason: .unsafeOrCorruptBundle))
      XCTAssertTrue(
        fm.fileExists(
          atPath: system.appendingPathComponent("Aurora/Recovery/InstallData/install-config.json")
            .path
        )
      )
      XCTAssertEqual(
        try Data(
          contentsOf: legacyApp.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
        ),
        Data("approved-new-recovery".utf8)
      )
    }

    func testPendingAppUpdateRollsBackUncommittedStateBeforeReevaluating() throws {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("handoff-resume-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: root) }

      let clientBundle = root.appendingPathComponent("Client.app", isDirectory: true)
      let template = clientBundle.appendingPathComponent(
        "Contents/Resources/RecoveryTemplate/\(InstallerProductIdentity.recoveryAppBundleName)",
        isDirectory: true
      )
      let system = root.appendingPathComponent("StubVolume", isDirectory: true)
      let esp = root.appendingPathComponent("ESP", isDirectory: true)
      try buildTemplateApp(at: template, executablePayload: "approved-recovery")
      try seedFreshInstall(system: system, esp: esp, template: template, deviceID: "apple,j314s")

      // Simulate an interrupted prior update: old approved app sits in AppBackups,
      // half-swapped app sits at destination, and app-update.pending.json has no committed status.
      let fm = FileManager.default
      let backupUUID = UUID().uuidString
      let snapshotUUID = UUID().uuidString
      let backupName = "\(backupUUID).app"
      let snapshotName = "app-update-\(snapshotUUID)"
      let backupsDir = system.appendingPathComponent(
        "Aurora/Recovery/AppBackups", isDirectory: true)
      let stateDir = system.appendingPathComponent("Aurora/Recovery/State", isDirectory: true)
      try fm.createDirectory(at: backupsDir, withIntermediateDirectories: true)
      try fm.createDirectory(at: stateDir, withIntermediateDirectories: true)

      let destination = system.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName)
      let backupURL = backupsDir.appendingPathComponent(backupName)
      try fm.moveItem(at: destination, to: backupURL)
      try buildTemplateApp(at: destination, executablePayload: "partial-broken-binary")

      let files = [
        system.appendingPathComponent("System/Library/CoreServices/SystemVersion.plist"),
        system.appendingPathComponent("System/Library/CoreServices/SystemVersion-disabled.plist"),
        system.appendingPathComponent(".IAPhysicalMedia"),
      ]
      let snapshotDir = stateDir.appendingPathComponent(snapshotName)
      _ = try RecoveryFileTransaction(directory: snapshotDir, files: files)

      let pending: [String: Any] = [
        "target": [
          "volumeName": target.volumeName,
          "systemUUID": target.systemUUID,
          "dataUUID": target.dataUUID,
          "groupUUID": target.groupUUID,
          "prebootUUID": target.prebootUUID,
        ],
        "backup": backupName,
        "snapshot": snapshotName,
        "originalFiles": files.map(\.path),
      ]
      let pendingURL = stateDir.appendingPathComponent("app-update.pending.json")
      try JSONSerialization.data(withJSONObject: pending).write(to: pendingURL)

      let operations = makeTestOperations(
        system: system,
        deviceID: "apple,j314s",
        verifier: PathFilteringBundleVerifier()
      )
      // resumeAppUpdate restores the valid approved backup first, clears pending,
      // and then exact-inventory evaluation sees the restored approved bundle -> skips!
      let outcome = try RecoveryAccountHandoff.updateRecoveryApp(
        for: target,
        clientBundle: clientBundle,
        expectedDeviceIdentifier: "apple,j314s",
        environment: devIDEnvironment,
        operations: operations
      )
      XCTAssertEqual(outcome, .skippedExactMatch)
      XCTAssertFalse(fm.fileExists(atPath: pendingURL.path))
      XCTAssertEqual(
        try Data(contentsOf: destination.appendingPathComponent("Contents/MacOS/OmarchyRecovery")),
        Data("approved-recovery".utf8)
      )
    }

    // MARK: - Helpers

    private func buildTemplateApp(at appURL: URL, executablePayload: String) throws {
      let fm = FileManager.default
      try fm.createDirectory(
        at: appURL.appendingPathComponent("Contents/MacOS"),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o755]
      )
      let info: [String: Any] = [
        "CFBundleExecutable": "OmarchyRecovery",
        "CFBundleIdentifier": RecoveryTemplateIdentity.identifier,
        "CFBundleShortVersionString": "0.1",
        "CFBundleDisplayName": InstallerProductIdentity.appName,
        "OmarchyRecoveryBuildMode": "recovery",
        "OmarchyRecoveryDataLayout": "external-install-data-v1",
      ]
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: appURL.appendingPathComponent("Contents/Info.plist"))
      let exec = appURL.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
      try Data(executablePayload.utf8).write(to: exec)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exec.path)
    }

    private func seedFreshInstall(
      system: URL,
      esp: URL,
      template: URL,
      deviceID: String
    ) throws {
      let fm = FileManager.default
      try fm.createDirectory(
        at: system.appendingPathComponent("System/Library/CoreServices"),
        withIntermediateDirectories: true
      )
      try fm.createDirectory(
        at: system.appendingPathComponent("Finish Installation.app/Contents/Resources"),
        withIntermediateDirectories: true
      )
      try Data("#!/bin/sh\necho legacy\n".utf8).write(
        to: system.appendingPathComponent("Finish Installation.app/Contents/Resources/step2.sh")
      )
      try PropertyListSerialization.data(
        fromPropertyList: ["AppName": "Finish Installation.app"],
        format: .xml,
        options: 0
      ).write(to: system.appendingPathComponent(".IAPhysicalMedia"))
      try Data("stage1-bytes".utf8).write(to: system.appendingPathComponent("boot.bin"))

      try fm.createDirectory(
        at: esp.appendingPathComponent("m1n1"), withIntermediateDirectories: true)
      try fm.createDirectory(
        at: esp.appendingPathComponent("vendorfw"), withIntermediateDirectories: true)
      try Data("stage2-bytes".utf8).write(to: esp.appendingPathComponent("m1n1/boot.bin"))
      try Data("tar-bytes".utf8).write(to: esp.appendingPathComponent("vendorfw/firmware.tar"))
      try Data("cpio-bytes".utf8).write(to: esp.appendingPathComponent("vendorfw/firmware.cpio"))
      try Data("LINK firmware\n".utf8).write(
        to: esp.appendingPathComponent("vendorfw/manifest.txt"))

      let stager = BootAndRecoveryStager(signatureVerifier: PathFilteringBundleVerifier())
      _ = try stager.stageFreshRecovery(
        FreshRecoveryStagingRequest(
          target: target,
          espUUID: espUUID,
          deviceIdentifier: deviceID,
          bootMode: .raw,
          systemVolumeURL: system,
          espMountURL: esp,
          bootObjectURL: system.appendingPathComponent("boot.bin"),
          templateAppURL: template,
          signingRequirement: "test-req"
        )
      )
    }

    private func makeTestOperations(
      system: URL,
      deviceID: String,
      verifier: PathFilteringBundleVerifier
    ) -> RecoveryAccountHandoff.RecoveryAppUpdateOperations {
      RecoveryAccountHandoff.RecoveryAppUpdateOperations(
        diskInfo: { uuid in
          [
            "VolumeUUID": uuid,
            "MountPoint": system.path,
          ]
        },
        remountWritable: { _ in },
        refreshMountedGroup: { _ in },
        signatureVerifier: verifier,
        protectedRead: { url, limit in
          let bytes = try Data(contentsOf: url)
          guard !bytes.isEmpty, bytes.count <= limit else {
            throw AccountSetupFailure("invalid fixture read")
          }
          return bytes
        },
        hideForInitialRecovery: { sys in
          let fm = FileManager.default
          let marker = sys.appendingPathComponent(".IAPhysicalMedia")
          guard fm.fileExists(atPath: marker.path) else { return }
          let enabled = sys.appendingPathComponent(
            "System/Library/CoreServices/SystemVersion.plist")
          let hidden = sys.appendingPathComponent(
            "System/Library/CoreServices/SystemVersion-disabled.plist"
          )
          if fm.fileExists(atPath: enabled.path) {
            let data = try Data(contentsOf: enabled)
            try RecoveryVersionMetadata.validate(data)
            if fm.fileExists(atPath: hidden.path) { try fm.removeItem(at: hidden) }
            try fm.moveItem(at: enabled, to: hidden)
          }
        },
        hostDeviceIdentifier: { deviceID },
        walkOptions: .init(
          requiredOwner: nil,
          rejectGroupOrWorldWritable: true,
          requireExecutableBit: true,
          ignoreAppleDoubleSidecars: false,
          requireLocalizedLaunchName: false
        ),
        requireVolumesMountPrefix: false
      )
    }
  }

  private final class PathFilteringBundleVerifier: BundleCodeSigningVerifying, @unchecked Sendable {
    var rejectExactPath: String?

    func verifyBundle(at url: URL, requirement: String) throws {
      _ = requirement
      if let rejectExactPath, url.path == rejectExactPath {
        throw RecoveryBundleInventoryError.signatureRejected
      }
    }
  }
#endif
