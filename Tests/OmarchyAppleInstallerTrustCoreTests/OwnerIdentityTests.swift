#if os(macOS)
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class OwnerIdentityTests: XCTestCase {
    private static let sourceSystemUUID = "11111111-1111-1111-1111-111111111111"
    private static let sourceGroupUUID = "22222222-2222-2222-2222-222222222222"
    private static let sourcePrebootUUID = "33333333-3333-3333-3333-333333333333"
    private static let targetGroupUUID = "44444444-4444-4444-4444-444444444444"
    private static let ownerUID = "55555555-5555-5555-5555-555555555555"
    private static let nonOwnerUID = "66666666-6666-6666-6666-666666666666"

    func testOperationPoliciesPreserveAdminVsAPFSVolumeOwnerDistinction() throws {
      let context = Self.makeContext()
      let ownerAuth = try MachineOwnerAuthorization(
        username: "owner-user",
        password: Data("secret-pass".utf8)
      )
      let adminOnlyAuth = try MachineOwnerAuthorization(
        username: "admin-only",
        password: Data("secret-pass".utf8)
      )
      let prebootPlist = try Self.makeAdminPlist([
        "owner-user": Self.ownerUID,
        "admin-only": Self.nonOwnerUID,
      ])
      let listUsersPlist = try Self.makeListUsersPlist([
        (Self.ownerUID, true),
        (Self.nonOwnerUID, false),
      ])

      let authorizer = OwnerIdentityAuthorizer(
        credentialValidator: StubCredentialValidator(accepted: ["owner-user", "admin-only"]),
        administratorChecker: StubAdminChecker(admins: ["admin-only"]),
        bootstrapReader: StubBootstrapReader(
          listUsers: listUsersPlist,
          prebootAdmins: prebootPlist
        )
      )

      // 1. Helper installation & removal require local `admin`, NOT APFS VolumeOwner.
      let helperReceipt = try authorizer.authorize(adminOnlyAuth, for: .helperInstallation)
      XCTAssertEqual(helperReceipt.scope, .helperInstallation)
      XCTAssertTrue(helperReceipt.verifiedLocalAdministrator)
      XCTAssertFalse(helperReceipt.verifiedAPFSVolumeOwner)

      let removalReceipt = try authorizer.authorize(adminOnlyAuth, for: .removal)
      XCTAssertEqual(removalReceipt.scope, .removal)
      XCTAssertTrue(removalReceipt.verifiedLocalAdministrator)

      XCTAssertThrowsError(try authorizer.authorize(ownerAuth, for: .helperInstallation)) {
        XCTAssertEqual($0 as? OwnerIdentityError, .notLocalAdministrator)
      }
      XCTAssertThrowsError(try authorizer.authorize(ownerAuth, for: .removal)) {
        XCTAssertEqual($0 as? OwnerIdentityError, .notLocalAdministrator)
      }

      // 2. Install execution & Recovery bootstrap require APFS VolumeOwner + Preboot,
      //    NOT local `admin` membership: `owner-user` succeeds even though not in `admin`,
      //    while `admin-only` is rejected even though in `admin` and in Preboot plist!
      let installReceipt = try authorizer.authorize(ownerAuth, for: .installExecution(context))
      XCTAssertEqual(installReceipt.scope, .installExecution)
      XCTAssertFalse(installReceipt.verifiedLocalAdministrator)
      XCTAssertTrue(installReceipt.verifiedAPFSVolumeOwner)
      XCTAssertEqual(
        installReceipt.bootstrapRecord,
        SourceBootstrapOwnerRecord(
          mode: "source-volume-owner",
          sourceSystemUUID: Self.sourceSystemUUID,
          sourceGroupUUID: Self.sourceGroupUUID,
          ownerUUIDs: [Self.ownerUID]
        )
      )

      let recoveryReceipt = try authorizer.authorize(ownerAuth, for: .recoveryBootstrap(context))
      XCTAssertEqual(recoveryReceipt.scope, .recoveryBootstrap)
      XCTAssertTrue(recoveryReceipt.verifiedAPFSVolumeOwner)

      XCTAssertThrowsError(
        try authorizer.authorize(adminOnlyAuth, for: .installExecution(context))
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .notAPFSVolumeOwner)
      }

      // 3. `install.conf` write requires OpenDirectory credentials only.
      let confReceipt = try authorizer.authorize(ownerAuth, for: .installConfWrite)
      XCTAssertEqual(confReceipt.scope, .installConfWrite)
      XCTAssertFalse(confReceipt.verifiedLocalAdministrator)
      XCTAssertFalse(confReceipt.verifiedAPFSVolumeOwner)

      // 4. Invalid OpenDirectory credentials always fail first.
      let badAuth = try MachineOwnerAuthorization(
        username: "stranger",
        password: Data("wrong".utf8)
      )
      XCTAssertThrowsError(try authorizer.authorize(badAuth, for: .installConfWrite)) {
        XCTAssertEqual($0 as? OwnerIdentityError, .credentialsRejected)
      }
    }

    func testBootstrapValidationRejectsIdentityDriftAndNonBooleanVolumeOwner() throws {
      let prebootPlist = try Self.makeAdminPlist(["owner-user": Self.ownerUID])
      let validListUsers = try Self.makeListUsersPlist([(Self.ownerUID, true)])

      // Source group mismatch or collision with target group fails closed.
      let wrongGroup = SourceOwnerBootstrapContext(
        sourceSystemUUID: Self.sourceSystemUUID,
        sourceGroupUUID: Self.sourceGroupUUID,
        expectedSourceGroupUUID: Self.targetGroupUUID,
        targetGroupUUID: Self.targetGroupUUID,
        sourcePrebootUUID: Self.sourcePrebootUUID,
        expectedSourcePrebootUUID: Self.sourcePrebootUUID
      )
      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.resolveAuthorizedBootstrapOwner(
          username: "owner-user",
          context: wrongGroup,
          prebootAdminPlist: prebootPlist,
          listUsersPlist: validListUsers
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .sourceGroupIdentityChanged)
      }

      let sameAsTarget = SourceOwnerBootstrapContext(
        sourceSystemUUID: Self.sourceSystemUUID,
        sourceGroupUUID: Self.sourceGroupUUID,
        expectedSourceGroupUUID: Self.sourceGroupUUID,
        targetGroupUUID: Self.sourceGroupUUID,
        sourcePrebootUUID: Self.sourcePrebootUUID,
        expectedSourcePrebootUUID: Self.sourcePrebootUUID
      )
      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.resolveAuthorizedBootstrapOwner(
          username: "owner-user",
          context: sameAsTarget,
          prebootAdminPlist: prebootPlist,
          listUsersPlist: validListUsers
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .sourceGroupIdentityChanged)
      }

      // Preboot UUID mismatch fails closed.
      let wrongPreboot = SourceOwnerBootstrapContext(
        sourceSystemUUID: Self.sourceSystemUUID,
        sourceGroupUUID: Self.sourceGroupUUID,
        expectedSourceGroupUUID: Self.sourceGroupUUID,
        targetGroupUUID: Self.targetGroupUUID,
        sourcePrebootUUID: Self.sourcePrebootUUID,
        expectedSourcePrebootUUID: "99999999-9999-9999-9999-999999999999"
      )
      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.resolveAuthorizedBootstrapOwner(
          username: "owner-user",
          context: wrongPreboot,
          prebootAdminPlist: prebootPlist,
          listUsersPlist: validListUsers
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .sourcePrebootIdentityChanged)
      }

      // Integer `1` (not real CFBoolean `true`) for VolumeOwner must be rejected.
      let intListUsers = try PropertyListSerialization.data(
        fromPropertyList: [
          "Users": [
            [
              "APFSCryptoUserUUID": Self.ownerUID,
              "VolumeOwner": 1,
            ]
          ]
        ],
        format: .xml,
        options: 0
      )
      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.resolveAuthorizedBootstrapOwner(
          username: "owner-user",
          context: Self.makeContext(),
          prebootAdminPlist: prebootPlist,
          listUsersPlist: intListUsers
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .notAPFSVolumeOwner)
      }

      // Absent from Preboot AdminUserRecoveryInfo.plist fails closed even if VolumeOwner.
      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.resolveAuthorizedBootstrapOwner(
          username: "ghost",
          context: Self.makeContext(),
          prebootAdminPlist: prebootPlist,
          listUsersPlist: validListUsers
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .absentFromPrebootAdminMetadata)
      }
    }

    func testResolveUniqueAndTargetOrBootstrapOwnerMatchesRecoveryOwnerSemantics() throws {
      let uid1 = try XCTUnwrap(UUID(uuidString: Self.ownerUID))
      let uid2 = try XCTUnwrap(UUID(uuidString: Self.nonOwnerUID))
      let admins = ["alice": uid1, "bob": uid2]

      let single = try APFSVolumeOwnershipResolver.resolveUniqueVolumeOwner(
        prebootAdmins: admins,
        apfsVolumeOwners: [uid1]
      )
      XCTAssertEqual(single.username, "alice")
      XCTAssertEqual(single.generatedUID, uid1)

      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.resolveUniqueVolumeOwner(
          prebootAdmins: admins,
          apfsVolumeOwners: []
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .noEligibleVolumeOwner)
      }

      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.resolveUniqueVolumeOwner(
          prebootAdmins: admins,
          apfsVolumeOwners: [uid1, uid2]
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .ambiguousVolumeOwner)
      }

      // Pending owner without target ownership must NOT silently adopt another
      // target owner — it falls back only to the explicitly bound source bootstrap.
      let pending = ResolvedOwnerIdentity(
        username: "bob", generatedUID: uid2, isAPFSVolumeOwner: false
      )
      let bootstrap = SourceBootstrapOwnerRecord(
        sourceSystemUUID: Self.sourceSystemUUID,
        sourceGroupUUID: Self.sourceGroupUUID,
        ownerUUIDs: [Self.ownerUID]
      )
      let resolved = try APFSVolumeOwnershipResolver.resolveTargetOrBootstrapOwner(
        prebootAdmins: admins,
        targetVolumeOwners: [uid1],
        bootstrap: bootstrap,
        pendingOwner: pending,
        sourceSystemUUID: Self.sourceSystemUUID,
        sourceGroupUUID: Self.sourceGroupUUID,
        sourceVolumeOwners: [uid1]
      )
      XCTAssertEqual(resolved.username, "alice")
      XCTAssertEqual(resolved.generatedUID, uid1)

      XCTAssertThrowsError(
        try APFSVolumeOwnershipResolver.verifyOwnerUnchanged(expected: resolved, current: pending)
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .ownerChanged)
      }
    }

    func testLivePrebootReaderRejectsSymlinkedAdminPlistAndParentDirectories() throws {
      let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("owner-identity-test-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempRoot) }

      let groupUUID = try XCTUnwrap(UUID(uuidString: Self.sourceGroupUUID))
      let realTarget = tempRoot.appendingPathComponent("real-admin.plist")
      try Self.makeAdminPlist(["owner-user": Self.ownerUID]).write(to: realTarget)

      let dbDir =
        tempRoot
        .appendingPathComponent(groupUUID.uuidString, isDirectory: true)
        .appendingPathComponent("var/db", isDirectory: true)
      try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
      let symlinkPlist = dbDir.appendingPathComponent("AdminUserRecoveryInfo.plist")
      try FileManager.default.createSymbolicLink(at: symlinkPlist, withDestinationURL: realTarget)

      let reader = LiveSourceOwnerBootstrapReader()
      XCTAssertThrowsError(
        try reader.readPrebootAdminRecoveryInfoPlist(
          prebootMountPath: tempRoot.path,
          sourceGroupUUID: groupUUID
        )
      ) {
        XCTAssertEqual($0 as? OwnerIdentityError, .prebootAdminMetadataUnavailable)
      }

      // Real regular file at the exact canonical path succeeds.
      try FileManager.default.removeItem(at: symlinkPlist)
      try FileManager.default.copyItem(at: realTarget, to: symlinkPlist)
      let loaded = try reader.readPrebootAdminRecoveryInfoPlist(
        prebootMountPath: tempRoot.path,
        sourceGroupUUID: groupUUID
      )
      let parsed = try APFSVolumeOwnershipResolver.parsePrebootAdmins(
        adminUserRecoveryInfoPlist: loaded
      )
      XCTAssertEqual(parsed["owner-user"]?.uuidString, Self.ownerUID)
    }

    func testDifferentialParityWithPythonOmarchyRecoverySourceBootstrap() throws {
      let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("owner-py-parity-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempRoot) }

      let prebootDir = tempRoot.appendingPathComponent("Preboot", isDirectory: true)
      let dbDir =
        prebootDir
        .appendingPathComponent(Self.sourceGroupUUID, isDirectory: true)
        .appendingPathComponent("var/db", isDirectory: true)
      try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
      let prebootPlist = try Self.makeAdminPlist(["owner-user": Self.ownerUID])
      try prebootPlist.write(to: dbDir.appendingPathComponent("AdminUserRecoveryInfo.plist"))
      let listUsersPlist = try Self.makeListUsersPlist([(Self.ownerUID, true)])

      let swiftRecord = try APFSVolumeOwnershipResolver.resolveAuthorizedBootstrapOwner(
        username: "owner-user",
        context: Self.makeContext(prebootMountPath: prebootDir.path),
        prebootAdminPlist: prebootPlist,
        listUsersPlist: listUsersPlist
      )

      let overlaySrc = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Engine/overlay/src").path
      let script = """
        import json, plistlib, sys
        from types import SimpleNamespace
        sys.path.insert(0, sys.argv[1])
        import omarchy_recovery

        preboot_mount, source_sys, source_grp, source_preboot, target_grp, owner_uid = sys.argv[2:8]
        class FakeDutil:
            def get(self, *args):
                if args == ("info", "-plist", "disk3s1"):
                    return {"VolumeUUID": source_sys, "APFSVolumeGroupID": source_grp}
                if args == ("apfs", "list", "-plist"):
                    return {"Containers": [{"Volumes": [{"APFSVolumeUUID": source_sys, "Roles": ["System"]}]}]}
                if args == ("info", "-plist", source_sys):
                    return {"VolumeUUID": source_sys, "APFSVolumeGroupID": source_grp}
                if args == ("apfs", "listUsers", source_sys, "-plist"):
                    return {"Users": [{"APFSCryptoUserUUID": owner_uid, "VolumeOwner": True}]}
                if args == ("info", "-plist", preboot_mount):
                    return {"VolumeUUID": source_preboot}
                raise AssertionError(args)

        source_os = SimpleNamespace(
            system="/", sys_volume="disk3s1", vgid=source_grp,
            preboot=preboot_mount, preboot_vgid=source_preboot
        )
        result = omarchy_recovery.source_bootstrap(
            FakeDutil(), source_os, authorized_owner="owner-user", target_group=target_grp
        )
        print(json.dumps(result, sort_keys=True))
        """
      let data = try NativeInstallPlannerTests.runPython310(
        script: script,
        arguments: [
          overlaySrc, prebootDir.path,
          Self.sourceSystemUUID, Self.sourceGroupUUID, Self.sourcePrebootUUID,
          Self.targetGroupUUID, Self.ownerUID,
        ]
      )
      let pythonRecord = try JSONDecoder().decode(SourceBootstrapOwnerRecord.self, from: data)
      XCTAssertEqual(swiftRecord, pythonRecord)
    }

    func testRecoveryAccountCoreStaysMacOS13CompatibleWithoutForbiddenImports() throws {
      let accountDir = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("Recovery/Sources/Account", isDirectory: true)
      let files = try FileManager.default.contentsOfDirectory(
        at: accountDir,
        includingPropertiesForKeys: nil
      ).filter { $0.pathExtension == "swift" }
      XCTAssertFalse(files.isEmpty)
      let forbidden = [
        "import SwiftUI", "import Combine", "import CryptoKit", "import CryptoTokenKit",
      ]
      for file in files {
        let source = try String(contentsOf: file, encoding: .utf8)
        for item in forbidden {
          XCTAssertFalse(
            source.contains(item),
            "\(file.lastPathComponent) must stay macOS 13+ compatible without \(item)"
          )
        }
      }
    }

    // MARK: - Helpers

    private static func makeContext(
      prebootMountPath: String = "/System/Volumes/Preboot"
    ) -> SourceOwnerBootstrapContext {
      SourceOwnerBootstrapContext(
        sourceSystemUUID: sourceSystemUUID,
        sourceGroupUUID: sourceGroupUUID,
        expectedSourceGroupUUID: sourceGroupUUID,
        targetGroupUUID: targetGroupUUID,
        sourcePrebootUUID: sourcePrebootUUID,
        expectedSourcePrebootUUID: sourcePrebootUUID,
        sourcePrebootMountPath: prebootMountPath
      )
    }

    private static func makeAdminPlist(_ users: [String: String]) throws -> Data {
      var dict = [String: Any]()
      for (name, uid) in users {
        dict[name] = ["GeneratedUID": uid]
      }
      return try PropertyListSerialization.data(fromPropertyList: dict, format: .xml, options: 0)
    }

    private static func makeListUsersPlist(_ users: [(String, Bool)]) throws -> Data {
      let items: [[String: Any]] = users.map { uid, isOwner in
        [
          "APFSCryptoUserUUID": uid,
          "VolumeOwner": isOwner,
        ]
      }
      return try PropertyListSerialization.data(
        fromPropertyList: ["Users": items], format: .xml, options: 0
      )
    }
  }

  private struct StubCredentialValidator: MachineOwnerCredentialValidating {
    let accepted: Set<String>
    func validate(_ authorization: MachineOwnerAuthorization) throws {
      guard accepted.contains(authorization.username) else {
        throw MachineOwnerCredentialValidationError.rejected
      }
    }
  }

  private struct StubAdminChecker: HelperAdministratorChecking {
    let admins: Set<String>
    func isAdministrator(_ username: String) -> Bool {
      admins.contains(username)
    }
  }

  private struct StubBootstrapReader: SourceOwnerBootstrapReading {
    let listUsers: Data
    let prebootAdmins: Data
    func readListUsersPlist(volumeUUID: UUID) throws -> Data { listUsers }
    func readPrebootAdminRecoveryInfoPlist(
      prebootMountPath: String,
      sourceGroupUUID: UUID
    ) throws -> Data { prebootAdmins }
  }
#endif
