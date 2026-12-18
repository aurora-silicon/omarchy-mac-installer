#if os(macOS)
  import CoreFoundation
  import Darwin
  import Foundation
  import OpenDirectory

  public enum OwnerIdentityError: Error, Equatable, Sendable {
    case invalidUsername
    case credentialsRejected
    case notLocalAdministrator
    case invalidUUID(String)
    case sourceGroupIdentityChanged
    case sourcePrebootIdentityChanged
    case prebootAdminMetadataUnavailable
    case absentFromPrebootAdminMetadata
    case notAPFSVolumeOwner
    case noEligibleVolumeOwner
    case ambiguousVolumeOwner
    case ownerChanged
    case invalidBootstrapRecord
    case ownershipProbeFailed(String)
  }

  /// High-level classification of the operation being authorized, preserving
  /// Apple's separation between OpenDirectory authentication, local `admin`
  /// group membership, and APFS `VolumeOwner` + Preboot recovery metadata.
  public enum OwnerAuthorizationScope: String, Equatable, Sendable {
    case helperInstallation
    case removal
    case installConfWrite
    case installExecution
    case recoveryBootstrap
  }

  /// Live source-macOS identity inputs required to validate APFS `VolumeOwner`
  /// and Preboot `AdminUserRecoveryInfo.plist` ownership, matching
  /// `Engine/overlay/src/omarchy_recovery.py:source_bootstrap`.
  public struct SourceOwnerBootstrapContext: Equatable, Sendable {
    public let sourceSystemUUID: String
    public let sourceGroupUUID: String
    public let expectedSourceGroupUUID: String
    public let targetGroupUUID: String?
    public let sourcePrebootUUID: String
    public let expectedSourcePrebootUUID: String
    public let sourcePrebootMountPath: String

    public init(
      sourceSystemUUID: String,
      sourceGroupUUID: String,
      expectedSourceGroupUUID: String,
      targetGroupUUID: String? = nil,
      sourcePrebootUUID: String,
      expectedSourcePrebootUUID: String,
      sourcePrebootMountPath: String = "/System/Volumes/Preboot"
    ) {
      self.sourceSystemUUID = sourceSystemUUID
      self.sourceGroupUUID = sourceGroupUUID
      self.expectedSourceGroupUUID = expectedSourceGroupUUID
      self.targetGroupUUID = targetGroupUUID
      self.sourcePrebootUUID = sourcePrebootUUID
      self.expectedSourcePrebootUUID = expectedSourcePrebootUUID
      self.sourcePrebootMountPath = sourcePrebootMountPath
    }
  }

  /// Operation-specific authorization policy request.
  public enum OwnerIdentityOperation: Equatable, Sendable {
    /// Installing or updating the privileged helper (`SMJobBless` / ad-hoc).
    /// Requires OpenDirectory auth + local `admin` group membership.
    case helperInstallation
    /// Removing Omarchy or reclaiming space.
    /// Requires OpenDirectory auth + local `admin` group membership.
    case removal
    /// Writing `omarchy/install.conf` to the ESP.
    /// Requires OpenDirectory auth only.
    case installConfWrite
    /// Executing an Omarchy installation bound to the source macOS volume.
    /// Requires OpenDirectory auth + APFS `VolumeOwner` + Preboot admin
    /// metadata (distinct from local `admin` group membership).
    case installExecution(SourceOwnerBootstrapContext)
    /// Authorizing RecoveryOS bootstrap enrollment.
    /// Requires OpenDirectory auth + APFS `VolumeOwner` + Preboot admin
    /// metadata and produces a validated `SourceBootstrapOwnerRecord`.
    case recoveryBootstrap(SourceOwnerBootstrapContext)

    public var scope: OwnerAuthorizationScope {
      switch self {
      case .helperInstallation:
        .helperInstallation
      case .removal:
        .removal
      case .installConfWrite:
        .installConfWrite
      case .installExecution:
        .installExecution
      case .recoveryBootstrap:
        .recoveryBootstrap
      }
    }
  }

  /// One resolved APFS volume owner bound to a Preboot account name and UUID.
  public struct ResolvedOwnerIdentity: Equatable, Sendable {
    public let username: String
    public let generatedUID: UUID
    public let isAPFSVolumeOwner: Bool
    /// Explicitly optional and distinct from `isAPFSVolumeOwner`: being a local
    /// macOS administrator does not imply APFS volume ownership, and vice versa.
    public let isLocalAdministrator: Bool?

    public init(
      username: String,
      generatedUID: UUID,
      isAPFSVolumeOwner: Bool,
      isLocalAdministrator: Bool? = nil
    ) {
      self.username = username
      self.generatedUID = generatedUID
      self.isAPFSVolumeOwner = isAPFSVolumeOwner
      self.isLocalAdministrator = isLocalAdministrator
    }
  }

  /// Exact Swift schema matching `omarchy_recovery.py:242-243` and
  /// `Recovery/Sources/RecoveryOwner.swift:BootstrapAuthorization`.
  public struct SourceBootstrapOwnerRecord: Codable, Equatable, Sendable {
    public static let expectedMode = "source-volume-owner"
    public static let zeroUUID = "00000000-0000-0000-0000-000000000000"

    public let mode: String
    public let sourceSystemUUID: String
    public let sourceGroupUUID: String
    public let ownerUUIDs: [String]

    public init(
      mode: String = Self.expectedMode,
      sourceSystemUUID: String,
      sourceGroupUUID: String,
      ownerUUIDs: [String]
    ) {
      self.mode = mode
      self.sourceSystemUUID = sourceSystemUUID
      self.sourceGroupUUID = sourceGroupUUID
      self.ownerUUIDs = ownerUUIDs
    }

    public func validate() throws {
      guard mode == Self.expectedMode,
        !ownerUUIDs.isEmpty,
        ownerUUIDs.count <= 32,
        Set(ownerUUIDs).count == ownerUUIDs.count
      else {
        throw OwnerIdentityError.invalidBootstrapRecord
      }
      for raw in [sourceSystemUUID, sourceGroupUUID] + ownerUUIDs {
        guard let parsed = UUID(uuidString: raw),
          parsed.uuidString == raw,
          raw != Self.zeroUUID
        else {
          throw OwnerIdentityError.invalidBootstrapRecord
        }
      }
    }
  }

  /// Proof returned after fresh operation-specific authorization succeeds.
  public struct OwnerAuthorizationReceipt: Equatable, Sendable {
    public let username: String
    public let scope: OwnerAuthorizationScope
    public let verifiedLocalAdministrator: Bool
    public let verifiedAPFSVolumeOwner: Bool
    public let bootstrapRecord: SourceBootstrapOwnerRecord?

    public init(
      username: String,
      scope: OwnerAuthorizationScope,
      verifiedLocalAdministrator: Bool,
      verifiedAPFSVolumeOwner: Bool,
      bootstrapRecord: SourceBootstrapOwnerRecord? = nil
    ) {
      self.username = username
      self.scope = scope
      self.verifiedLocalAdministrator = verifiedLocalAdministrator
      self.verifiedAPFSVolumeOwner = verifiedAPFSVolumeOwner
      self.bootstrapRecord = bootstrapRecord
    }
  }

  /// Pure, deterministic APFS `VolumeOwner` and Preboot
  /// `AdminUserRecoveryInfo.plist` resolution matching both
  /// `Engine/overlay/src/omarchy_recovery.py:215-243` and
  /// `Recovery/Sources/RecoveryOwner.swift`.
  public enum APFSVolumeOwnershipResolver {
    public static func isValidUsername(_ username: String) -> Bool {
      guard (1...255).contains(username.utf8.count) else {
        return false
      }
      return username.utf8.allSatisfy { byte in
        (byte >= 48 && byte <= 57)
          || (byte >= 65 && byte <= 90)
          || (byte >= 97 && byte <= 122)
          || byte == 45
          || byte == 46
          || byte == 95
      }
    }

    public static func canonicalUUID(_ raw: String?, role: String) throws -> UUID {
      guard let raw,
        let parsed = UUID(uuidString: raw),
        parsed.uuidString != SourceBootstrapOwnerRecord.zeroUUID
      else {
        throw OwnerIdentityError.invalidUUID(role)
      }
      return parsed
    }

    /// Extracts every non-zero `APFSCryptoUserUUID` where `VolumeOwner` is
    /// strictly a boolean `true` from `diskutil apfs listUsers <vol> -plist`.
    public static func parseVolumeOwnerUUIDs(listUsersPlist data: Data) throws -> Set<UUID> {
      guard
        let plist = try? PropertyListSerialization.propertyList(
          from: data, options: [], format: nil
        ) as? [String: Any]
      else {
        throw OwnerIdentityError.ownershipProbeFailed("invalid-listUsers-plist")
      }
      let users = (plist["Users"] as? [[String: Any]]) ?? []
      var owners = Set<UUID>()
      for user in users {
        guard let flag = user["VolumeOwner"] as? NSNumber,
          CFGetTypeID(flag) == CFBooleanGetTypeID(),
          flag.boolValue,
          let rawUUID = user["APFSCryptoUserUUID"] as? String,
          let uuid = UUID(uuidString: rawUUID),
          uuid.uuidString != SourceBootstrapOwnerRecord.zeroUUID
        else {
          continue
        }
        owners.insert(uuid)
      }
      return owners
    }

    /// Parses `<preboot>/<groupUUID>/var/db/AdminUserRecoveryInfo.plist` into a
    /// map of safe account names to canonical non-zero `GeneratedUID`s.
    public static func parsePrebootAdmins(
      adminUserRecoveryInfoPlist data: Data
    ) throws -> [String: UUID] {
      guard
        let plist = try? PropertyListSerialization.propertyList(
          from: data, options: [], format: nil
        ) as? [String: Any]
      else {
        throw OwnerIdentityError.prebootAdminMetadataUnavailable
      }
      var result = [String: UUID]()
      for (name, value) in plist {
        guard !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
          !name.contains("\0"), !name.contains("\n"), !name.contains("\r"),
          let entry = value as? [String: Any],
          let rawUID = entry["GeneratedUID"] as? String,
          let uid = UUID(uuidString: rawUID),
          uid.uuidString != SourceBootstrapOwnerRecord.zeroUUID
        else {
          continue
        }
        result[name] = uid
      }
      return result
    }

    /// Resolves the single eligible APFS volume owner from Preboot metadata and
    /// APFS crypto users (exact parity with `RecoveryOwnerResolver.resolve`).
    /// Never falls back to host login, root, or local `admin` membership.
    public static func resolveUniqueVolumeOwner(
      prebootAdmins: [String: UUID],
      apfsVolumeOwners: Set<UUID>
    ) throws -> ResolvedOwnerIdentity {
      let candidates = prebootAdmins.compactMap { name, uid -> ResolvedOwnerIdentity? in
        guard apfsVolumeOwners.contains(uid) else { return nil }
        return ResolvedOwnerIdentity(
          username: name,
          generatedUID: uid,
          isAPFSVolumeOwner: true
        )
      }
      guard !candidates.isEmpty else {
        throw OwnerIdentityError.noEligibleVolumeOwner
      }
      guard candidates.count == 1 else {
        throw OwnerIdentityError.ambiguousVolumeOwner
      }
      return candidates[0]
    }

    /// Validates an explicitly authorized account against live APFS
    /// `VolumeOwner` status and Preboot `AdminUserRecoveryInfo.plist`,
    /// matching `Engine/overlay/src/omarchy_recovery.py:215-243` verbatim.
    public static func resolveAuthorizedBootstrapOwner(
      username: String,
      context: SourceOwnerBootstrapContext,
      prebootAdminPlist: Data,
      listUsersPlist: Data
    ) throws -> SourceBootstrapOwnerRecord {
      let sourceSystem = try canonicalUUID(context.sourceSystemUUID, role: "sourceSystemUUID")
      let sourceGroup = try canonicalUUID(context.sourceGroupUUID, role: "sourceGroupUUID")
      let expectedGroup = try canonicalUUID(
        context.expectedSourceGroupUUID,
        role: "expectedSourceGroupUUID"
      )
      let targetGroup: UUID?
      if let rawTarget = context.targetGroupUUID {
        targetGroup = try canonicalUUID(rawTarget, role: "targetGroupUUID")
      } else {
        targetGroup = nil
      }
      guard sourceGroup == expectedGroup, sourceGroup != targetGroup else {
        throw OwnerIdentityError.sourceGroupIdentityChanged
      }

      guard isValidUsername(username) else {
        throw OwnerIdentityError.invalidUsername
      }

      let sourcePreboot = try canonicalUUID(context.sourcePrebootUUID, role: "sourcePrebootUUID")
      let expectedPreboot = try canonicalUUID(
        context.expectedSourcePrebootUUID,
        role: "expectedSourcePrebootUUID"
      )
      guard sourcePreboot == expectedPreboot else {
        throw OwnerIdentityError.sourcePrebootIdentityChanged
      }

      let admins = try parsePrebootAdmins(adminUserRecoveryInfoPlist: prebootAdminPlist)
      guard let selectedUID = admins[username] else {
        throw OwnerIdentityError.absentFromPrebootAdminMetadata
      }

      let owners = try parseVolumeOwnerUUIDs(listUsersPlist: listUsersPlist)
      guard owners.contains(selectedUID) else {
        throw OwnerIdentityError.notAPFSVolumeOwner
      }

      let record = SourceBootstrapOwnerRecord(
        mode: SourceBootstrapOwnerRecord.expectedMode,
        sourceSystemUUID: sourceSystem.uuidString,
        sourceGroupUUID: sourceGroup.uuidString,
        ownerUUIDs: [selectedUID.uuidString]
      )
      try record.validate()
      return record
    }

    /// Resolves a target volume owner with optional bootstrap fallback bound to
    /// the original source OS (matching `RecoveryOwnerResolver.resolve` with
    /// `pendingAccount` and `bootstrap` semantics).
    public static func resolveTargetOrBootstrapOwner(
      prebootAdmins: [String: UUID],
      targetVolumeOwners: Set<UUID>,
      bootstrap: SourceBootstrapOwnerRecord?,
      pendingOwner: ResolvedOwnerIdentity? = nil,
      sourceSystemUUID: String? = nil,
      sourceGroupUUID: String? = nil,
      sourceSnapshotUUIDs: Set<String> = [],
      sourceVolumeOwners: Set<UUID>? = nil
    ) throws -> ResolvedOwnerIdentity {
      if let pendingOwner, targetVolumeOwners.contains(pendingOwner.generatedUID) {
        return ResolvedOwnerIdentity(
          username: pendingOwner.username,
          generatedUID: pendingOwner.generatedUID,
          isAPFSVolumeOwner: true,
          isLocalAdministrator: pendingOwner.isLocalAdministrator
        )
      }
      if pendingOwner == nil {
        do {
          return try resolveUniqueVolumeOwner(
            prebootAdmins: prebootAdmins,
            apfsVolumeOwners: targetVolumeOwners
          )
        } catch OwnerIdentityError.noEligibleVolumeOwner {
          // Fall through to explicitly bound bootstrap owner below.
        }
      }
      guard let bootstrap else {
        throw OwnerIdentityError.noEligibleVolumeOwner
      }
      try bootstrap.validate()
      guard let rawSourceSystem = sourceSystemUUID?.uppercased(),
        UUID(uuidString: rawSourceSystem) != nil,
        rawSourceSystem == bootstrap.sourceSystemUUID
          || sourceSnapshotUUIDs.contains(bootstrap.sourceSystemUUID),
        let rawSourceGroup = sourceGroupUUID?.uppercased(),
        rawSourceGroup == bootstrap.sourceGroupUUID,
        let sourceVolumeOwners
      else {
        throw OwnerIdentityError.noEligibleVolumeOwner
      }
      let allowed = Set(bootstrap.ownerUUIDs.compactMap(UUID.init(uuidString:)))
      let intersection = sourceVolumeOwners.intersection(allowed)
      return try resolveUniqueVolumeOwner(
        prebootAdmins: prebootAdmins,
        apfsVolumeOwners: intersection
      )
    }

    public static func verifyOwnerUnchanged(
      expected: ResolvedOwnerIdentity,
      current: ResolvedOwnerIdentity
    ) throws {
      guard expected.username == current.username,
        expected.generatedUID == current.generatedUID
      else {
        throw OwnerIdentityError.ownerChanged
      }
    }
  }

  /// Injectable read-only source of APFS `listUsers` and Preboot
  /// `AdminUserRecoveryInfo.plist` bytes for `OwnerIdentityAuthorizer`.
  public protocol SourceOwnerBootstrapReading: Sendable {
    func readListUsersPlist(volumeUUID: UUID) throws -> Data
    func readPrebootAdminRecoveryInfoPlist(
      prebootMountPath: String,
      sourceGroupUUID: UUID
    ) throws -> Data
  }

  /// Live macOS read-only reader using `diskutil apfs listUsers <uuid> -plist`
  /// and symlink-free bounded file reads of `AdminUserRecoveryInfo.plist`.
  public struct LiveSourceOwnerBootstrapReader: SourceOwnerBootstrapReading {
    public static let maximumAdminPlistBytes = 4 * 1024 * 1024
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 30) {
      self.timeout = timeout
    }

    public func readListUsersPlist(volumeUUID: UUID) throws -> Data {
      do {
        return try BoundedProcessRunner.run(
          executable: "/usr/sbin/diskutil",
          arguments: ["apfs", "listUsers", volumeUUID.uuidString, "-plist"],
          timeout: timeout
        )
      } catch {
        throw OwnerIdentityError.ownershipProbeFailed("diskutil-apfs-listUsers")
      }
    }

    public func readPrebootAdminRecoveryInfoPlist(
      prebootMountPath: String,
      sourceGroupUUID: UUID
    ) throws -> Data {
      var currentFD = Darwin.open(
        prebootMountPath,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard currentFD >= 0 else {
        throw OwnerIdentityError.prebootAdminMetadataUnavailable
      }
      for component in [sourceGroupUUID.uuidString, "var", "db"] {
        let nextFD = Darwin.openat(
          currentFD,
          component,
          O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
        )
        Darwin.close(currentFD)
        guard nextFD >= 0 else {
          throw OwnerIdentityError.prebootAdminMetadataUnavailable
        }
        currentFD = nextFD
      }
      let fd = Darwin.openat(
        currentFD,
        "AdminUserRecoveryInfo.plist",
        O_RDONLY | O_NOFOLLOW | O_CLOEXEC
      )
      Darwin.close(currentFD)
      guard fd >= 0 else {
        throw OwnerIdentityError.prebootAdminMetadataUnavailable
      }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_mode & 0o022 == 0,
        status.st_size > 0,
        status.st_size <= Self.maximumAdminPlistBytes
      else {
        throw OwnerIdentityError.prebootAdminMetadataUnavailable
      }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      guard let data = try? handle.read(upToCount: Self.maximumAdminPlistBytes + 1),
        data.count == Int(status.st_size)
      else {
        throw OwnerIdentityError.prebootAdminMetadataUnavailable
      }
      return data
    }
  }

  /// Centralized operation-specific machine-owner authorization policy engine.
  ///
  /// Always performs fresh credential and authority checks without caching
  /// passwords or collapsing local `admin` membership into APFS `VolumeOwner`.
  public struct OwnerIdentityAuthorizer: Sendable {
    private let credentialValidator: any MachineOwnerCredentialValidating
    private let administratorChecker: any HelperAdministratorChecking
    private let bootstrapReader: any SourceOwnerBootstrapReading

    public init(
      credentialValidator: any MachineOwnerCredentialValidating =
        OpenDirectoryMachineOwnerCredentialValidator(),
      administratorChecker: any HelperAdministratorChecking =
        OpenDirectoryAdministratorMembership(),
      bootstrapReader: any SourceOwnerBootstrapReading = LiveSourceOwnerBootstrapReader()
    ) {
      self.credentialValidator = credentialValidator
      self.administratorChecker = administratorChecker
      self.bootstrapReader = bootstrapReader
    }

    /// Authorizes `authorization` for `operation`, verifying OpenDirectory
    /// credentials first and then applying operation-specific authority rules.
    public func authorize(
      _ authorization: MachineOwnerAuthorization,
      for operation: OwnerIdentityOperation
    ) throws -> OwnerAuthorizationReceipt {
      do {
        try credentialValidator.validate(authorization)
      } catch {
        throw OwnerIdentityError.credentialsRejected
      }

      switch operation {
      case .helperInstallation, .removal:
        guard administratorChecker.isAdministrator(authorization.username) else {
          throw OwnerIdentityError.notLocalAdministrator
        }
        return OwnerAuthorizationReceipt(
          username: authorization.username,
          scope: operation.scope,
          verifiedLocalAdministrator: true,
          verifiedAPFSVolumeOwner: false,
          bootstrapRecord: nil
        )

      case .installConfWrite:
        return OwnerAuthorizationReceipt(
          username: authorization.username,
          scope: .installConfWrite,
          verifiedLocalAdministrator: false,
          verifiedAPFSVolumeOwner: false,
          bootstrapRecord: nil
        )

      case .installExecution(let context), .recoveryBootstrap(let context):
        let record = try verifySourceVolumeOwner(
          username: authorization.username,
          context: context
        )
        return OwnerAuthorizationReceipt(
          username: authorization.username,
          scope: operation.scope,
          verifiedLocalAdministrator: false,
          verifiedAPFSVolumeOwner: true,
          bootstrapRecord: record
        )
      }
    }

    /// Read-only precheck verifying whether `username` is a live APFS
    /// `VolumeOwner` present in source Preboot `AdminUserRecoveryInfo.plist`,
    /// without prompting for or handling any password.
    public func verifySourceVolumeOwner(
      username: String,
      context: SourceOwnerBootstrapContext
    ) throws -> SourceBootstrapOwnerRecord {
      let sourceSystemUUID = try APFSVolumeOwnershipResolver.canonicalUUID(
        context.sourceSystemUUID,
        role: "sourceSystemUUID"
      )
      let sourceGroupUUID = try APFSVolumeOwnershipResolver.canonicalUUID(
        context.sourceGroupUUID,
        role: "sourceGroupUUID"
      )
      let prebootPlist = try bootstrapReader.readPrebootAdminRecoveryInfoPlist(
        prebootMountPath: context.sourcePrebootMountPath,
        sourceGroupUUID: sourceGroupUUID
      )
      let listUsersPlist = try bootstrapReader.readListUsersPlist(
        volumeUUID: sourceSystemUUID
      )
      return try APFSVolumeOwnershipResolver.resolveAuthorizedBootstrapOwner(
        username: username,
        context: context,
        prebootAdminPlist: prebootPlist,
        listUsersPlist: listUsersPlist
      )
    }

    /// Resolves the local OpenDirectory user's `GeneratedUID` if present on
    /// this Mac, distinct from both `admin` membership and APFS ownership.
    public static func localOpenDirectoryGeneratedUID(for username: String) -> UUID? {
      guard APFSVolumeOwnershipResolver.isValidUsername(username) else {
        return nil
      }
      do {
        let node = try ODNode(
          session: ODSession.default(),
          type: ODNodeType(kODNodeTypeLocalNodes)
        )
        let record = try node.record(
          withRecordType: kODRecordTypeUsers,
          name: username,
          attributes: [kODAttributeTypeGUID]
        )
        guard let values = try record.values(forAttribute: kODAttributeTypeGUID) as? [String],
          let raw = values.first,
          let uuid = UUID(uuidString: raw),
          uuid.uuidString != SourceBootstrapOwnerRecord.zeroUUID
        else {
          return nil
        }
        return uuid
      } catch {
        return nil
      }
    }
  }
#endif
