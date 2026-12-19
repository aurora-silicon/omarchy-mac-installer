#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import RecoveryAccountCore

  /// Errors raised when computing or verifying an exact Recovery app bundle
  /// inventory and target compatibility.
  public enum RecoveryBundleInventoryError: Error, Equatable, Sendable {
    case missingOrUnsafeBundle
    case unsafeEntry(String)
    case invalidManifest
    case inventoryMismatch
    case invalidBundleMetadata(String)
    case invalidExecutable
    case signatureRejected
    case incompatibleTarget(String)
  }

  /// Exact byte-level identity of one regular file inside `Omarchy Installer.app`.
  public struct RecoveryBundleFileIdentity: Codable, Equatable, Sendable {
    public let sha256: String
    public let bytes: Int

    public init(sha256: String, bytes: Int) {
      self.sha256 = sha256
      self.bytes = bytes
    }
  }

  /// Exact approved file inventory of `Omarchy Installer.app` (schema 1),
  /// matching `omarchy_recovery.app_inventory` and `NativeRecoveryTemplate`.
  ///
  /// Fresh Recovery skip decisions ALWAYS compare exact file paths, byte
  /// lengths, SHA-256 digests, regular-file / non-symlink safety, signing
  /// identity, and target compatibility — NEVER `CFBundleShortVersionString`
  /// (which `Recovery/build-app.sh` hardcodes to `0.1`).
  public struct RecoveryBundleInventory: Codable, Equatable, Sendable {
    public static let expectedSchema = 1
    public static let expectedBuildMode = "recovery"
    public static let expectedDataLayout = "external-install-data-v1"
    public static let expectedExecutableName = "OmarchyRecovery"
    public static let executableRelativePath = "Contents/MacOS/OmarchyRecovery"
    public static let infoPlistRelativePath = "Contents/Info.plist"
    public static let localizedInfoPlistRelativePath =
      "Contents/Resources/en.lproj/InfoPlist.strings"
    public static let maxEntries = 10_000
    public static let maxFileBytes = 64 << 20
    public static let maxTotalBytes = 128 << 20
    public static let appleDoubleMagic: [UInt8] = [0x00, 0x05, 0x16, 0x07]

    public let schema: Int
    public let buildMode: String
    public let files: [String: RecoveryBundleFileIdentity]

    public init(
      schema: Int = RecoveryBundleInventory.expectedSchema,
      buildMode: String = RecoveryBundleInventory.expectedBuildMode,
      files: [String: RecoveryBundleFileIdentity]
    ) {
      self.schema = schema
      self.buildMode = buildMode
      self.files = files
    }

    public struct WalkOptions: Equatable, Sendable {
      public let requiredOwner: uid_t?
      public let rejectGroupOrWorldWritable: Bool
      public let requireExecutableBit: Bool
      public let ignoreAppleDoubleSidecars: Bool
      public let requireLocalizedLaunchName: Bool

      public init(
        requiredOwner: uid_t? = nil,
        rejectGroupOrWorldWritable: Bool = true,
        requireExecutableBit: Bool = true,
        ignoreAppleDoubleSidecars: Bool = false,
        requireLocalizedLaunchName: Bool = false
      ) {
        self.requiredOwner = requiredOwner
        self.rejectGroupOrWorldWritable = rejectGroupOrWorldWritable
        self.requireExecutableBit = requireExecutableBit
        self.ignoreAppleDoubleSidecars = ignoreAppleDoubleSidecars
        self.requireLocalizedLaunchName = requireLocalizedLaunchName
      }
    }

    /// Computes and validates the exact file inventory of `appURL` using
    /// descriptor-relative `openat` + `AT_SYMLINK_NOFOLLOW` traversal so
    /// symlinks, special files, and concurrent path swaps are always rejected.
    public static func compute(
      for appURL: URL,
      options: WalkOptions = WalkOptions()
    ) throws -> RecoveryBundleInventory {
      let rootFD = Darwin.open(
        appURL.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard rootFD >= 0 else {
        throw RecoveryBundleInventoryError.missingOrUnsafeBundle
      }
      var rootStat = stat()
      guard fstat(rootFD, &rootStat) == 0,
        (rootStat.st_mode & S_IFMT) == S_IFDIR,
        isAcceptablePermissions(rootStat, options: options)
      else {
        Darwin.close(rootFD)
        throw RecoveryBundleInventoryError.missingOrUnsafeBundle
      }

      var state = WalkState()
      try walkDirectory(
        descriptor: rootFD,
        relativePrefix: "",
        options: options,
        state: &state
      )

      // Reject any embedded legacy install data inside the signed app bundle.
      for path in state.files.keys {
        if path == "Contents/Resources/install-config.json"
          || path.hasPrefix("Contents/Resources/AuraPayloads/")
        {
          throw RecoveryBundleInventoryError.unsafeEntry(path)
        }
      }

      guard let infoBytes = state.infoPlistData,
        let info = try? PropertyListSerialization.propertyList(
          from: infoBytes,
          format: nil
        ) as? [String: Any]
      else {
        throw RecoveryBundleInventoryError.invalidBundleMetadata("missing or invalid Info.plist")
      }
      guard info["OmarchyRecoveryBuildMode"] as? String == expectedBuildMode,
        info["OmarchyRecoveryDataLayout"] as? String == expectedDataLayout,
        info["CFBundleExecutable"] as? String == expectedExecutableName,
        info["CFBundleDisplayName"] as? String == InstallerProductIdentity.appName
      else {
        throw RecoveryBundleInventoryError.invalidBundleMetadata(
          "Recovery bundle metadata does not match an enrollment build"
        )
      }

      if options.requireLocalizedLaunchName {
        guard let stringsBytes = state.localizedStringsData,
          let strings = String(data: stringsBytes, encoding: .utf8),
          strings.contains("\"CFBundleDisplayName\" = \"\(InstallerProductIdentity.appName)\";")
        else {
          throw RecoveryBundleInventoryError.invalidBundleMetadata(
            "Recovery bundle lacks localized launch display name"
          )
        }
      }

      guard state.files[executableRelativePath] != nil else {
        throw RecoveryBundleInventoryError.invalidExecutable
      }
      if options.requireExecutableBit {
        guard let mode = state.executableMode, (mode & 0o111) != 0 else {
          throw RecoveryBundleInventoryError.invalidExecutable
        }
      }

      return RecoveryBundleInventory(files: state.files)
    }

    /// Parses and validates a serialized `omarchy-recovery-app.json` manifest.
    public static func decodeManifest(_ data: Data) throws -> RecoveryBundleInventory {
      guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        Set(object.keys) == ["schema", "buildMode", "files"],
        let schemaNumber = object["schema"] as? NSNumber,
        CFGetTypeID(schemaNumber as CFTypeRef) != CFBooleanGetTypeID(),
        !CFNumberIsFloatType(schemaNumber),
        schemaNumber.intValue == expectedSchema,
        object["buildMode"] as? String == expectedBuildMode,
        let rawFiles = object["files"] as? [String: [String: Any]],
        !rawFiles.isEmpty,
        rawFiles.count <= maxEntries
      else {
        throw RecoveryBundleInventoryError.invalidManifest
      }

      var parsed = [String: RecoveryBundleFileIdentity]()
      for (path, entry) in rawFiles {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !path.isEmpty,
          path.utf8.count <= 1024,
          components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") }),
          Set(entry.keys) == ["sha256", "bytes"],
          let hex = entry["sha256"] as? String,
          SHA256Digest(hexadecimal: hex) != nil,
          let sizeNumber = entry["bytes"] as? NSNumber,
          CFGetTypeID(sizeNumber as CFTypeRef) != CFBooleanGetTypeID(),
          !CFNumberIsFloatType(sizeNumber),
          sizeNumber.int64Value >= 0,
          sizeNumber.int64Value <= Int64(maxFileBytes)
        else {
          throw RecoveryBundleInventoryError.invalidManifest
        }
        parsed[path] = RecoveryBundleFileIdentity(sha256: hex, bytes: sizeNumber.intValue)
      }
      return RecoveryBundleInventory(files: parsed)
    }

    /// Canonical deterministic JSON representation matching
    /// `NativeRecoveryTemplate` and `omarchy_recovery.app_inventory`.
    public func encodedManifestData() throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      return try encoder.encode(self)
    }

    /// Removes genuine macOS AppleDouble `._*` sidecars under `root` without
    /// following symlinks (exact port of `omarchy_recovery.remove_appledouble_sidecars`).
    public static func removeAppleDoubleSidecars(under root: URL) throws {
      let rootFD = Darwin.open(
        root.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard rootFD >= 0 else { return }
      try removeAppleDoubleInDirectory(descriptor: rootFD)
    }

    // MARK: - Descriptor-Relative Traversal

    private struct WalkState {
      var files = [String: RecoveryBundleFileIdentity]()
      var entryCount = 0
      var totalBytes = 0
      var infoPlistData: Data?
      var localizedStringsData: Data?
      var executableMode: mode_t?
    }

    private static func walkDirectory(
      descriptor: Int32,
      relativePrefix: String,
      options: WalkOptions,
      state: inout WalkState
    ) throws {
      guard let dir = fdopendir(descriptor) else {
        Darwin.close(descriptor)
        throw RecoveryBundleInventoryError.missingOrUnsafeBundle
      }
      defer { closedir(dir) }

      var names = [String]()
      while let entryPointer = readdir(dir) {
        let name = withUnsafePointer(to: entryPointer.pointee.d_name) { ptr in
          ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
            String(cString: $0)
          }
        }
        if name == "." || name == ".." { continue }
        names.append(name)
      }
      names.sort()

      for name in names {
        let relative = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\0")
        else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        state.entryCount += 1
        guard state.entryCount <= maxEntries else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }

        var entryStat = stat()
        guard fstatat(descriptor, name, &entryStat, AT_SYMLINK_NOFOLLOW) == 0 else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        let fileType = entryStat.st_mode & S_IFMT
        if fileType == S_IFDIR {
          guard isAcceptablePermissions(entryStat, options: options) else {
            throw RecoveryBundleInventoryError.unsafeEntry(relative)
          }
          let childFD = openat(
            descriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
          )
          guard childFD >= 0 else {
            throw RecoveryBundleInventoryError.unsafeEntry(relative)
          }
          var childStat = stat()
          guard fstat(childFD, &childStat) == 0,
            (childStat.st_mode & S_IFMT) == S_IFDIR,
            childStat.st_dev == entryStat.st_dev,
            childStat.st_ino == entryStat.st_ino,
            isAcceptablePermissions(childStat, options: options)
          else {
            Darwin.close(childFD)
            throw RecoveryBundleInventoryError.unsafeEntry(relative)
          }
          try walkDirectory(
            descriptor: childFD,
            relativePrefix: relative,
            options: options,
            state: &state
          )
          continue
        }

        guard fileType == S_IFREG else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        if options.ignoreAppleDoubleSidecars,
          isAppleDoubleSidecar(name: name, in: descriptor, fileStat: entryStat)
        {
          continue
        }
        guard isAcceptablePermissions(entryStat, options: options) else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        guard entryStat.st_size >= 0, entryStat.st_size <= Int64(maxFileBytes) else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }

        let fileFD = openat(descriptor, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fileFD >= 0 else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        defer { Darwin.close(fileFD) }
        var openedStat = stat()
        guard fstat(fileFD, &openedStat) == 0,
          (openedStat.st_mode & S_IFMT) == S_IFREG,
          openedStat.st_dev == entryStat.st_dev,
          openedStat.st_ino == entryStat.st_ino,
          openedStat.st_size == entryStat.st_size,
          isAcceptablePermissions(openedStat, options: options)
        else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }

        let expectedSize = Int(openedStat.st_size)
        let (nextTotal, overflow) = state.totalBytes.addingReportingOverflow(expectedSize)
        guard !overflow, nextTotal <= maxTotalBytes else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        state.totalBytes = nextTotal

        let data = try readExact(descriptor: fileFD, expectedSize: expectedSize, relative: relative)
        let digestHex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        state.files[relative] = RecoveryBundleFileIdentity(sha256: digestHex, bytes: data.count)

        if relative == infoPlistRelativePath {
          state.infoPlistData = data
        } else if relative == localizedInfoPlistRelativePath {
          state.localizedStringsData = data
        } else if relative == executableRelativePath {
          state.executableMode = openedStat.st_mode
        }
      }
    }

    private static func isAcceptablePermissions(_ status: stat, options: WalkOptions) -> Bool {
      if let owner = options.requiredOwner, status.st_uid != owner {
        return false
      }
      if options.rejectGroupOrWorldWritable, (status.st_mode & 0o022) != 0 {
        return false
      }
      return true
    }

    private static func isAppleDoubleSidecar(
      name: String,
      in directoryFD: Int32,
      fileStat: stat
    ) -> Bool {
      guard name.hasPrefix("._"), name.count > 2, name != "._..",
        (fileStat.st_mode & S_IFMT) == S_IFREG
      else {
        return false
      }
      let companion = name == "._." ? "." : String(name.dropFirst(2))
      var companionStat = stat()
      guard fstatat(directoryFD, companion, &companionStat, AT_SYMLINK_NOFOLLOW) == 0 else {
        return false
      }
      let fd = openat(directoryFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else { return false }
      defer { Darwin.close(fd) }
      var header = [UInt8](repeating: 0, count: appleDoubleMagic.count)
      let count = Darwin.read(fd, &header, header.count)
      return count == appleDoubleMagic.count && header == appleDoubleMagic
    }

    private static func removeAppleDoubleInDirectory(descriptor: Int32) throws {
      guard let dir = fdopendir(descriptor) else {
        Darwin.close(descriptor)
        return
      }
      defer { closedir(dir) }

      var names = [String]()
      while let entryPointer = readdir(dir) {
        let name = withUnsafePointer(to: entryPointer.pointee.d_name) { ptr in
          ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
            String(cString: $0)
          }
        }
        if name == "." || name == ".." { continue }
        names.append(name)
      }
      names.sort()

      for name in names {
        var entryStat = stat()
        guard fstatat(descriptor, name, &entryStat, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
        let fileType = entryStat.st_mode & S_IFMT
        if fileType == S_IFDIR {
          let childFD = openat(
            descriptor,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
          )
          if childFD >= 0 {
            try removeAppleDoubleInDirectory(descriptor: childFD)
          }
        } else if fileType == S_IFREG,
          isAppleDoubleSidecar(name: name, in: descriptor, fileStat: entryStat)
        {
          _ = unlinkat(descriptor, name, 0)
        }
      }
    }

    private static func readExact(
      descriptor: Int32,
      expectedSize: Int,
      relative: String
    ) throws -> Data {
      if expectedSize == 0 {
        var probe: UInt8 = 0
        let extra = Darwin.read(descriptor, &probe, 1)
        guard extra == 0 else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        return Data()
      }
      var result = Data(capacity: expectedSize)
      var buffer = [UInt8](repeating: 0, count: min(65_536, expectedSize + 1))
      while true {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
          guard let base = raw.baseAddress else { return 0 }
          return Darwin.read(descriptor, base, raw.count)
        }
        if count < 0 {
          if errno == EINTR { continue }
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
        if count == 0 { break }
        result.append(contentsOf: buffer.prefix(count))
        guard result.count <= expectedSize else {
          throw RecoveryBundleInventoryError.unsafeEntry(relative)
        }
      }
      guard result.count == expectedSize else {
        throw RecoveryBundleInventoryError.unsafeEntry(relative)
      }
      return result
    }
  }

  /// Reason why an already-staged Recovery app on the target stub cannot skip
  /// replacement during `RecoveryAccountHandoff.updateRecoveryApp`.
  public enum RecoveryStagedBundleMismatchReason: Equatable, Sendable {
    case appMissing
    case unsafeOrCorruptBundle
    case inventoryMismatch
    case signatureRejected
    case legacyInstallDataLayout
    case targetConfigMismatch
    case customBootArgumentsCeilingMismatch
  }

  /// Outcome of evaluating whether an already-staged Recovery app passes exact
  /// approved inventory, signing identity, and compiled target compatibility.
  public enum RecoveryStagedBundleEvaluation: Equatable, Sendable {
    case exactMatchSkipAllowed(RecoveryBundleInventory)
    case requiresUpdate(RecoveryStagedBundleMismatchReason)
  }

  /// Evaluates whether a staged `Omarchy Installer.app` on `systemURL` can
  /// safely skip a redundant second copy during `RecoveryAccountHandoff`.
  public enum RecoveryStagedBundleEvaluator {
    public static func evaluate(
      stagedAppURL: URL,
      approvedSourceInventory: RecoveryBundleInventory,
      systemURL: URL,
      target: RecoveryAccountTarget,
      signingRequirement: String,
      expectedDeviceIdentifier: String?,
      walkOptions: RecoveryBundleInventory.WalkOptions = .init(),
      signatureVerifier: any BundleCodeSigningVerifying = LiveCodesignBundleVerifier(),
      protectedRead: (URL, Int) throws -> Data = RecoveryAccountInstaller.protectedRead
    ) -> RecoveryStagedBundleEvaluation {
      // 1. External InstallData must already exist (never skip legacy embedded layout).
      guard let installDataDir = try? RecoveryInstallData.directory(system: systemURL) else {
        return .requiresUpdate(.legacyInstallDataLayout)
      }
      let configURL = installDataDir.appendingPathComponent("install-config.json")
      guard FileManager.default.fileExists(atPath: configURL.path) else {
        return .requiresUpdate(.legacyInstallDataLayout)
      }

      // 2. Validate target binding and compiled allowCustomBootArguments ceiling.
      guard let configBytes = try? protectedRead(configURL, 65_536) else {
        return .requiresUpdate(.targetConfigMismatch)
      }
      switch validateTargetConfig(
        configBytes,
        target: target,
        expectedDeviceIdentifier: expectedDeviceIdentifier
      ) {
      case .valid:
        break
      case .mismatch:
        return .requiresUpdate(.targetConfigMismatch)
      case .customBootArgumentsCeilingMismatch:
        return .requiresUpdate(.customBootArgumentsCeilingMismatch)
      }

      // 3. Staged bundle must exist as a non-symlink directory.
      var stagedStat = stat()
      guard lstat(stagedAppURL.path, &stagedStat) == 0 else {
        return .requiresUpdate(.appMissing)
      }
      guard (stagedStat.st_mode & S_IFMT) == S_IFDIR else {
        return .requiresUpdate(.unsafeOrCorruptBundle)
      }

      // 4. Exact inventory comparison (paths, byte lengths, SHA-256 digests,
      //    no symlinks, modes, metadata — NEVER version strings!).
      let observedInventory: RecoveryBundleInventory
      do {
        observedInventory = try RecoveryBundleInventory.compute(
          for: stagedAppURL,
          options: walkOptions
        )
      } catch {
        return .requiresUpdate(.unsafeOrCorruptBundle)
      }
      guard observedInventory == approvedSourceInventory else {
        return .requiresUpdate(.inventoryMismatch)
      }

      // 5. Helper-enforced code-signing identity verification.
      do {
        try signatureVerifier.verifyBundle(at: stagedAppURL, requirement: signingRequirement)
      } catch {
        return .requiresUpdate(.signatureRejected)
      }

      return .exactMatchSkipAllowed(observedInventory)
    }

    private enum TargetConfigCheckResult {
      case valid
      case mismatch
      case customBootArgumentsCeilingMismatch
    }

    private static func validateTargetConfig(
      _ data: Data,
      target: RecoveryAccountTarget,
      expectedDeviceIdentifier: String?
    ) -> TargetConfigCheckResult {
      guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let schemaNumber = object["schema"] as? NSNumber,
        CFGetTypeID(schemaNumber as CFTypeRef) != CFBooleanGetTypeID(),
        !CFNumberIsFloatType(schemaNumber),
        schemaNumber.intValue == 2,
        object["systemUUID"] as? String == target.systemUUID,
        object["groupUUID"] as? String == target.groupUUID,
        object["prebootUUID"] as? String == target.prebootUUID,
        object["volumeName"] as? String == target.volumeName,
        let espUUID = object["espUUID"] as? String,
        NativeRawPartitionWriter.canonicalUUID(espUUID, uppercase: true) == espUUID,
        let bootMode = object["bootMode"] as? String,
        let stage2Path = object["stage2Path"] as? String
      else {
        return .mismatch
      }

      switch bootMode {
      case "raw":
        guard stage2Path == AuraStage1Format.standardStage2Path else { return .mismatch }
      case "macho":
        guard stage2Path == AuraStage1Format.confinedStage2Path else { return .mismatch }
      default:
        return .mismatch
      }

      let observedCustomBootArgs: Bool
      if let rawCustom = object["allowCustomBootArguments"] {
        guard let flag = rawCustom as? NSNumber,
          CFGetTypeID(flag as CFTypeRef) == CFBooleanGetTypeID()
        else {
          return .customBootArgumentsCeilingMismatch
        }
        observedCustomBootArgs = flag.boolValue
      } else {
        observedCustomBootArgs = false
      }

      if let deviceIdentifier = expectedDeviceIdentifier {
        let allowed = CompiledHardwareCapabilityCeiling.allowsCustomBootArguments(
          for: deviceIdentifier
        )
        guard observedCustomBootArgs == allowed else {
          return .customBootArgumentsCeilingMismatch
        }
      } else if observedCustomBootArgs {
        // Without a verified host device identifier, never skip-trust a config
        // that requests custom bputil boot arguments.
        return .customBootArgumentsCeilingMismatch
      }

      return .valid
    }
  }
#endif
