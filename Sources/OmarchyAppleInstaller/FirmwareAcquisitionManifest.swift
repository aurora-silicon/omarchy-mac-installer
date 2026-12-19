#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation

  /// Categories of bounded, allowlisted host inputs captured into a private
  /// `0700` firmware acquisition bundle.
  public enum FirmwareCaptureCategory: String, Codable, CaseIterable, Equatable, Hashable, Sendable
  {
    case iscFactory = "isc_factory"
    case ioregSnapshot = "ioreg_snapshot"
    case recoveryInput = "recovery_input"
    case ipswInput = "ipsw_input"
    case installedSystemWiFi = "installed_system_wifi"

    /// Canonical top-level directory prefix inside a bundle for this category.
    public var directoryPrefix: String {
      switch self {
      case .iscFactory:
        return "isc_factory"
      case .ioregSnapshot:
        return "ioreg_snapshots"
      case .recoveryInput:
        return "recovery_inputs"
      case .ipswInput:
        return "ipsw_inputs"
      case .installedSystemWiFi:
        return "installed_system_wifi"
      }
    }
  }

  /// Peripherals whose firmware collection outcome can be declared required or
  /// optional in a host's acquisition manifest.
  public enum FirmwarePeripheralRequirement:
    String, Codable, CaseIterable, Equatable, Hashable, Sendable
  {
    case wifi = "wifi"
    case bluetooth = "bluetooth"
    case camera = "camera"
    case multitouch = "multitouch"
    case kernel = "kernel"
    case als = "als"
    case asmedia = "asmedia"
    case radio = "radio"
    case touchID = "touch-id"
  }

  /// Byte and file-count bounds enforced during acquisition and bundle validation.
  public struct FirmwareCaptureLimits: Codable, Equatable, Sendable {
    public let maxManifestBytes: UInt64
    public let maxFileCount: Int
    public let maxISCFactoryBytes: UInt64
    public let maxFactoryMetadataFileBytes: UInt64
    public let maxIORegSnapshotsBytes: UInt64
    public let maxRecoveryInputsBytes: UInt64
    public let maxIPSWInputsBytes: UInt64
    public let maxInstalledSystemWiFiBytes: UInt64
    public let maxTotalBundleBytes: UInt64

    /// Default production bounds matching `omarchy_mesa.CONTAINER_MAXIMUM` (1 GiB)
    /// and bounded firmware capture budgets across M1–M5 and Neo Macs.
    public static let `default` = FirmwareCaptureLimits(
      maxManifestBytes: 4 * 1_024 * 1_024,
      maxFileCount: 4_096,
      maxISCFactoryBytes: 1_073_741_824,
      maxFactoryMetadataFileBytes: 16 * 1_024 * 1_024,
      maxIORegSnapshotsBytes: 32 * 1_024 * 1_024,
      maxRecoveryInputsBytes: 512 * 1_024 * 1_024,
      maxIPSWInputsBytes: 512 * 1_024 * 1_024,
      maxInstalledSystemWiFiBytes: 256 * 1_024 * 1_024,
      maxTotalBundleBytes: 1_610_612_736
    )

    public init(
      maxManifestBytes: UInt64 = 4 * 1_024 * 1_024,
      maxFileCount: Int = 4_096,
      maxISCFactoryBytes: UInt64 = 1_073_741_824,
      maxFactoryMetadataFileBytes: UInt64 = 16 * 1_024 * 1_024,
      maxIORegSnapshotsBytes: UInt64 = 32 * 1_024 * 1_024,
      maxRecoveryInputsBytes: UInt64 = 512 * 1_024 * 1_024,
      maxIPSWInputsBytes: UInt64 = 512 * 1_024 * 1_024,
      maxInstalledSystemWiFiBytes: UInt64 = 256 * 1_024 * 1_024,
      maxTotalBundleBytes: UInt64 = 1_610_612_736
    ) {
      self.maxManifestBytes = maxManifestBytes
      self.maxFileCount = maxFileCount
      self.maxISCFactoryBytes = maxISCFactoryBytes
      self.maxFactoryMetadataFileBytes = maxFactoryMetadataFileBytes
      self.maxIORegSnapshotsBytes = maxIORegSnapshotsBytes
      self.maxRecoveryInputsBytes = maxRecoveryInputsBytes
      self.maxIPSWInputsBytes = maxIPSWInputsBytes
      self.maxInstalledSystemWiFiBytes = maxInstalledSystemWiFiBytes
      self.maxTotalBundleBytes = maxTotalBundleBytes
    }

    public func categoryLimit(for category: FirmwareCaptureCategory) -> UInt64 {
      switch category {
      case .iscFactory:
        return maxISCFactoryBytes
      case .ioregSnapshot:
        return maxIORegSnapshotsBytes
      case .recoveryInput:
        return maxRecoveryInputsBytes
      case .ipswInput:
        return maxIPSWInputsBytes
      case .installedSystemWiFi:
        return maxInstalledSystemWiFiBytes
      }
    }
  }

  /// Verified regular `0600` file entry inside a firmware acquisition bundle.
  public struct FirmwareCapturedFile: Codable, Equatable, Hashable, Sendable {
    public let relativePath: String
    public let sizeBytes: UInt64
    public let sha256: String
    public let category: FirmwareCaptureCategory

    enum CodingKeys: String, CaseIterable, CodingKey {
      case relativePath = "relative_path"
      case sizeBytes = "size_bytes"
      case sha256 = "sha256"
      case category = "category"
    }

    public init(
      relativePath: String,
      sizeBytes: UInt64,
      sha256: String,
      category: FirmwareCaptureCategory
    ) {
      self.relativePath = relativePath
      self.sizeBytes = sizeBytes
      self.sha256 = sha256
      self.category = category
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "captured_file"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      relativePath = try container.decode(String.self, forKey: .relativePath)
      sizeBytes = try container.decode(UInt64.self, forKey: .sizeBytes)
      sha256 = try container.decode(String.self, forKey: .sha256)
      category = try container.decode(FirmwareCaptureCategory.self, forKey: .category)
    }
  }

  /// Host metadata identifying the Mac and peripheral policy captured into the
  /// acquisition manifest.
  public struct FirmwareHostMetadata: Codable, Equatable, Sendable {
    public let deviceClass: String
    public let deviceIdentifier: String
    public let chipID: String
    public let macOSVersion: String
    public let sfrVersion: String
    public let requiredPeripherals: [FirmwarePeripheralRequirement]
    public let optionalPeripherals: [FirmwarePeripheralRequirement]

    enum CodingKeys: String, CaseIterable, CodingKey {
      case deviceClass = "device_class"
      case deviceIdentifier = "device_identifier"
      case chipID = "chip_id"
      case macOSVersion = "macos_version"
      case sfrVersion = "sfr_version"
      case requiredPeripherals = "required_peripherals"
      case optionalPeripherals = "optional_peripherals"
    }

    public init(
      deviceClass: String,
      deviceIdentifier: String,
      chipID: String,
      macOSVersion: String,
      sfrVersion: String,
      requiredPeripherals: [FirmwarePeripheralRequirement] = [],
      optionalPeripherals: [FirmwarePeripheralRequirement] = []
    ) {
      self.deviceClass = deviceClass
      self.deviceIdentifier = deviceIdentifier
      self.chipID = chipID
      self.macOSVersion = macOSVersion
      self.sfrVersion = sfrVersion
      self.requiredPeripherals = requiredPeripherals
      self.optionalPeripherals = optionalPeripherals
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "host"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      deviceClass = try container.decode(String.self, forKey: .deviceClass)
      deviceIdentifier = try container.decode(String.self, forKey: .deviceIdentifier)
      chipID = try container.decode(String.self, forKey: .chipID)
      macOSVersion = try container.decode(String.self, forKey: .macOSVersion)
      sfrVersion = try container.decode(String.self, forKey: .sfrVersion)
      requiredPeripherals = try container.decode(
        [FirmwarePeripheralRequirement].self,
        forKey: .requiredPeripherals
      )
      optionalPeripherals = try container.decode(
        [FirmwarePeripheralRequirement].self,
        forKey: .optionalPeripherals
      )
    }
  }

  /// Allowlisted `Apple_APFS_ISC` and Mesa/ALS factory-cache captures.
  ///
  /// Explicitly excludes device-private root keys (`MSRk-*`, `apple/msrk-j700.bin`;
  /// see `omarchy_asahi.py` `COLLECT_NEO_ROOT_KEY = False` and `architecture_review_plan.md`
  /// §3.1.7). Only bounded `Apple_APFS_ISC` partition reads, `seal-*` (excluding
  /// `*-current`), SHA-256-matched `trustobject-<sha256>` (plus optional matching
  /// `trustobject-current`), and non-Neo `HmCA*` ALS records are admitted.
  public struct ISCFactoryCaptureSection: Codable, Equatable, Sendable {
    public let iscPartitionImage: FirmwareCapturedFile?
    public let sealRecord: FirmwareCapturedFile?
    public let trustObject: FirmwareCapturedFile?
    public let trustObjectCurrent: FirmwareCapturedFile?
    public let hmcaRecords: [FirmwareCapturedFile]

    enum CodingKeys: String, CaseIterable, CodingKey {
      case iscPartitionImage = "isc_partition_image"
      case sealRecord = "seal_record"
      case trustObject = "trust_object"
      case trustObjectCurrent = "trust_object_current"
      case hmcaRecords = "hmca_records"
    }

    public init(
      iscPartitionImage: FirmwareCapturedFile? = nil,
      sealRecord: FirmwareCapturedFile? = nil,
      trustObject: FirmwareCapturedFile? = nil,
      trustObjectCurrent: FirmwareCapturedFile? = nil,
      hmcaRecords: [FirmwareCapturedFile] = []
    ) {
      self.iscPartitionImage = iscPartitionImage
      self.sealRecord = sealRecord
      self.trustObject = trustObject
      self.trustObjectCurrent = trustObjectCurrent
      self.hmcaRecords = hmcaRecords
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "isc_factory"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      iscPartitionImage = try container.decodeIfPresent(
        FirmwareCapturedFile.self,
        forKey: .iscPartitionImage
      )
      sealRecord = try container.decodeIfPresent(FirmwareCapturedFile.self, forKey: .sealRecord)
      trustObject = try container.decodeIfPresent(FirmwareCapturedFile.self, forKey: .trustObject)
      trustObjectCurrent = try container.decodeIfPresent(
        FirmwareCapturedFile.self,
        forKey: .trustObjectCurrent
      )
      hmcaRecords = try container.decode([FirmwareCapturedFile].self, forKey: .hmcaRecords)
    }

    public var allFiles: [FirmwareCapturedFile] {
      var list: [FirmwareCapturedFile] = []
      if let iscPartitionImage { list.append(iscPartitionImage) }
      if let sealRecord { list.append(sealRecord) }
      if let trustObject { list.append(trustObject) }
      if let trustObjectCurrent { list.append(trustObjectCurrent) }
      list.append(contentsOf: hmcaRecords)
      return list
    }
  }

  /// Captured IORegistry snapshots (`chosen`, `exbright`/`LSCI`, `als`, `wlan`,
  /// `arm-io`/`spi2`) and machine-specific `BWC2-*` factory calibration record.
  public struct IORegSnapshotsCaptureSection: Codable, Equatable, Sendable {
    public let chosenPlist: FirmwareCapturedFile?
    public let exbrightLSCIPlist: FirmwareCapturedFile?
    public let alsPlist: FirmwareCapturedFile?
    public let wlanPlist: FirmwareCapturedFile?
    public let armIOSPI2Plist: FirmwareCapturedFile?
    public let bwc2Record: FirmwareCapturedFile?

    enum CodingKeys: String, CaseIterable, CodingKey {
      case chosenPlist = "chosen_plist"
      case exbrightLSCIPlist = "exbright_lsci_plist"
      case alsPlist = "als_plist"
      case wlanPlist = "wlan_plist"
      case armIOSPI2Plist = "arm_io_spi2_plist"
      case bwc2Record = "bwc2_record"
    }

    public init(
      chosenPlist: FirmwareCapturedFile? = nil,
      exbrightLSCIPlist: FirmwareCapturedFile? = nil,
      alsPlist: FirmwareCapturedFile? = nil,
      wlanPlist: FirmwareCapturedFile? = nil,
      armIOSPI2Plist: FirmwareCapturedFile? = nil,
      bwc2Record: FirmwareCapturedFile? = nil
    ) {
      self.chosenPlist = chosenPlist
      self.exbrightLSCIPlist = exbrightLSCIPlist
      self.alsPlist = alsPlist
      self.wlanPlist = wlanPlist
      self.armIOSPI2Plist = armIOSPI2Plist
      self.bwc2Record = bwc2Record
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "ioreg_snapshots"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      chosenPlist = try container.decodeIfPresent(FirmwareCapturedFile.self, forKey: .chosenPlist)
      exbrightLSCIPlist = try container.decodeIfPresent(
        FirmwareCapturedFile.self,
        forKey: .exbrightLSCIPlist
      )
      alsPlist = try container.decodeIfPresent(FirmwareCapturedFile.self, forKey: .alsPlist)
      wlanPlist = try container.decodeIfPresent(FirmwareCapturedFile.self, forKey: .wlanPlist)
      armIOSPI2Plist = try container.decodeIfPresent(
        FirmwareCapturedFile.self,
        forKey: .armIOSPI2Plist
      )
      bwc2Record = try container.decodeIfPresent(FirmwareCapturedFile.self, forKey: .bwc2Record)
    }

    public var allFiles: [FirmwareCapturedFile] {
      [chosenPlist, exbrightLSCIPlist, alsPlist, wlanPlist, armIOSPI2Plist, bwc2Record].compactMap {
        $0
      }
    }
  }

  /// Captured Recovery ramdisk inputs (Wi-Fi, Bluetooth, camera daemons in
  /// `usr/sbin` and `usr/libexec` for both `appleh13camerad` and
  /// `appleh16camerad`, multitouch, kernel, ALS, and ASMedia).
  public struct RecoveryInputsCaptureSection: Codable, Equatable, Sendable {
    public let wifiFiles: [FirmwareCapturedFile]
    public let bluetoothFiles: [FirmwareCapturedFile]
    public let cameraDaemons: [FirmwareCapturedFile]
    public let multitouchFiles: [FirmwareCapturedFile]
    public let kernelFiles: [FirmwareCapturedFile]
    public let alsFiles: [FirmwareCapturedFile]
    public let asmediaFiles: [FirmwareCapturedFile]

    enum CodingKeys: String, CaseIterable, CodingKey {
      case wifiFiles = "wifi_files"
      case bluetoothFiles = "bluetooth_files"
      case cameraDaemons = "camera_daemons"
      case multitouchFiles = "multitouch_files"
      case kernelFiles = "kernel_files"
      case alsFiles = "als_files"
      case asmediaFiles = "asmedia_files"
    }

    public init(
      wifiFiles: [FirmwareCapturedFile] = [],
      bluetoothFiles: [FirmwareCapturedFile] = [],
      cameraDaemons: [FirmwareCapturedFile] = [],
      multitouchFiles: [FirmwareCapturedFile] = [],
      kernelFiles: [FirmwareCapturedFile] = [],
      alsFiles: [FirmwareCapturedFile] = [],
      asmediaFiles: [FirmwareCapturedFile] = []
    ) {
      self.wifiFiles = wifiFiles
      self.bluetoothFiles = bluetoothFiles
      self.cameraDaemons = cameraDaemons
      self.multitouchFiles = multitouchFiles
      self.kernelFiles = kernelFiles
      self.alsFiles = alsFiles
      self.asmediaFiles = asmediaFiles
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "recovery_inputs"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      wifiFiles = try container.decode([FirmwareCapturedFile].self, forKey: .wifiFiles)
      bluetoothFiles = try container.decode([FirmwareCapturedFile].self, forKey: .bluetoothFiles)
      cameraDaemons = try container.decode([FirmwareCapturedFile].self, forKey: .cameraDaemons)
      multitouchFiles = try container.decode([FirmwareCapturedFile].self, forKey: .multitouchFiles)
      kernelFiles = try container.decode([FirmwareCapturedFile].self, forKey: .kernelFiles)
      alsFiles = try container.decode([FirmwareCapturedFile].self, forKey: .alsFiles)
      asmediaFiles = try container.decode([FirmwareCapturedFile].self, forKey: .asmediaFiles)
    }

    public var allFiles: [FirmwareCapturedFile] {
      wifiFiles + bluetoothFiles + cameraDaemons + multitouchFiles + kernelFiles + alsFiles
        + asmediaFiles
    }
  }

  /// Captured IPSW FUD/IM4P/kernelcache inputs and pinned Apple 25G83 Neo
  /// MT7932 radio inputs.
  ///
  /// Audit note on upstream `.28/stub.py:475-482` factory-cache archiving:
  /// Upstream `stub.py` passed `-C os.path.dirname(FACTORY_DIR) com.apple.factorydata`
  /// directly to `tar czf all_firmware.tar.gz`, which would archive the entire
  /// live factory-cache directory — including device-private `MSRk-*` root keys
  /// alongside `HmCA*` ALS files. This contract explicitly breaks with that
  /// behavior: neither `ipswInputs` nor `iscFactory` ever captures or archives
  /// the raw `com.apple.factorydata` directory or any device-private root key.
  /// Only explicitly allowlisted `HmCA*` (for non-Neo ALS), `seal-*` + validated
  /// `trustobject-*` (for Mesa FSC2 resealing), and `BWC2-*` (for MT7932) enter
  /// the bundle as regular `0600` files, and FUD `.im4p` entries are materialized
  /// as regular `0600` files (eliminating `.28/stub.py:443` symlinks and
  /// `omarchy_apple_aea.py:687` live factory-data symlinks).
  public struct IPSWInputsCaptureSection: Codable, Equatable, Sendable {
    public let fudFirmwareFiles: [FirmwareCapturedFile]
    public let kernelcache: FirmwareCapturedFile?
    public let pinnedRadio25G83Files: [FirmwareCapturedFile]

    enum CodingKeys: String, CaseIterable, CodingKey {
      case fudFirmwareFiles = "fud_firmware_files"
      case kernelcache = "kernelcache"
      case pinnedRadio25G83Files = "pinned_radio_25g83_files"
    }

    public init(
      fudFirmwareFiles: [FirmwareCapturedFile] = [],
      kernelcache: FirmwareCapturedFile? = nil,
      pinnedRadio25G83Files: [FirmwareCapturedFile] = []
    ) {
      self.fudFirmwareFiles = fudFirmwareFiles
      self.kernelcache = kernelcache
      self.pinnedRadio25G83Files = pinnedRadio25G83Files
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "ipsw_inputs"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      fudFirmwareFiles = try container.decode(
        [FirmwareCapturedFile].self,
        forKey: .fudFirmwareFiles
      )
      kernelcache = try container.decodeIfPresent(FirmwareCapturedFile.self, forKey: .kernelcache)
      pinnedRadio25G83Files = try container.decode(
        [FirmwareCapturedFile].self,
        forKey: .pinnedRadio25G83Files
      )
    }

    public var allFiles: [FirmwareCapturedFile] {
      var list = fudFirmwareFiles
      if let kernelcache { list.append(kernelcache) }
      list.append(contentsOf: pinnedRadio25G83Files)
      return list
    }
  }

  /// Bounded installed-system Wi-Fi fallback tree captured from the sealed,
  /// read-only macOS system volume (`/usr/share/firmware/wifi`), replacing live
  /// symlink traversal in `omarchy_wifi.py`.
  public struct InstalledSystemWiFiCaptureSection: Codable, Equatable, Sendable {
    public let sourceVolumeReadOnly: Bool
    public let files: [FirmwareCapturedFile]

    enum CodingKeys: String, CaseIterable, CodingKey {
      case sourceVolumeReadOnly = "source_volume_read_only"
      case files = "files"
    }

    public init(
      sourceVolumeReadOnly: Bool = false,
      files: [FirmwareCapturedFile] = []
    ) {
      self.sourceVolumeReadOnly = sourceVolumeReadOnly
      self.files = files
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "installed_system_wifi"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      sourceVolumeReadOnly = try container.decode(Bool.self, forKey: .sourceVolumeReadOnly)
      files = try container.decode([FirmwareCapturedFile].self, forKey: .files)
    }
  }

  /// Errors thrown when validating a firmware acquisition manifest or on-disk
  /// bundle.
  public enum FirmwareAcquisitionManifestError: Error, Equatable, Sendable {
    case invalidBundlePath(String)
    case symlinkEncountered(String)
    case unsafeDirectoryPermissions(path: String, mode: UInt16)
    case unexpectedOwner(path: String, expected: uid_t, actual: uid_t)
    case crossDeviceBoundary(String)
    case missingManifest
    case manifestTooLarge(UInt64)
    case invalidManifestJSON(String)
    case duplicateJSONKey(String)
    case unsupportedSchemaVersion(Int)
    case invalidHostMetadata(String)
    case invalidCapturedFilePath(String)
    case forbiddenKeyFile(String)
    case disallowedFileInSection(section: String, path: String)
    case categoryMismatch(
      path: String, expected: FirmwareCaptureCategory, actual: FirmwareCaptureCategory)
    case duplicateCapturedPath(String)
    case invalidSHA256Format(String)
    case emptyCapturedFile(String)
    case trustObjectMismatch(String)
    case nonReadOnlySystemWiFiSource
    case fileCountExceeded(count: Int, limit: Int)
    case categoryByteLimitExceeded(category: FirmwareCaptureCategory, bytes: UInt64, limit: UInt64)
    case totalByteLimitExceeded(bytes: UInt64, limit: UInt64)
    case nonRegularFile(String)
    case hardlinkedFile(path: String, linkCount: UInt64)
    case unsafeFilePermissions(path: String, mode: UInt16)
    case duplicateInode(String)
    case missingBundleFile(String)
    case unlistedBundleEntry(String)
    case emptyUnlistedDirectory(String)
    case sizeMismatch(path: String, expected: UInt64, actual: UInt64)
    case digestMismatch(path: String, expected: String, actual: String)
    case ioError(path: String, errno: Int32)
  }

  /// A validated, symlink-free, SHA-256-verified firmware acquisition bundle on
  /// disk ready to cross the `OfflineFirmwareParsing` seam.
  public struct AcquiredFirmwareBundle: Equatable, Sendable {
    public let bundleDirectoryURL: URL
    public let manifest: FirmwareAcquisitionManifest
    public let manifestSHA256: String
    public let totalBytes: UInt64

    public init(
      bundleDirectoryURL: URL,
      manifest: FirmwareAcquisitionManifest,
      manifestSHA256: String,
      totalBytes: UInt64
    ) {
      self.bundleDirectoryURL = bundleDirectoryURL
      self.manifest = manifest
      self.manifestSHA256 = manifestSHA256
      self.totalBytes = totalBytes
    }
  }

  /// Versioned (`schemaVersion = 1`) allowlisted, symlink-free contract
  /// separating privileged host acquisition from offline firmware parsing.
  public struct FirmwareAcquisitionManifest: Codable, Equatable, Sendable {
    public static let currentSchemaVersion = 1
    public static let manifestFileName = "acquisition-manifest.json"

    public let schemaVersion: Int
    public let host: FirmwareHostMetadata
    public let iscFactory: ISCFactoryCaptureSection
    public let ioregSnapshots: IORegSnapshotsCaptureSection
    public let recoveryInputs: RecoveryInputsCaptureSection
    public let ipswInputs: IPSWInputsCaptureSection
    public let installedSystemWiFi: InstalledSystemWiFiCaptureSection

    enum CodingKeys: String, CaseIterable, CodingKey {
      case schemaVersion = "schema_version"
      case host = "host"
      case iscFactory = "isc_factory"
      case ioregSnapshots = "ioreg_snapshots"
      case recoveryInputs = "recovery_inputs"
      case ipswInputs = "ipsw_inputs"
      case installedSystemWiFi = "installed_system_wifi"
    }

    public init(
      schemaVersion: Int = FirmwareAcquisitionManifest.currentSchemaVersion,
      host: FirmwareHostMetadata,
      iscFactory: ISCFactoryCaptureSection = ISCFactoryCaptureSection(),
      ioregSnapshots: IORegSnapshotsCaptureSection = IORegSnapshotsCaptureSection(),
      recoveryInputs: RecoveryInputsCaptureSection = RecoveryInputsCaptureSection(),
      ipswInputs: IPSWInputsCaptureSection = IPSWInputsCaptureSection(),
      installedSystemWiFi: InstalledSystemWiFiCaptureSection = InstalledSystemWiFiCaptureSection()
    ) {
      self.schemaVersion = schemaVersion
      self.host = host
      self.iscFactory = iscFactory
      self.ioregSnapshots = ioregSnapshots
      self.recoveryInputs = recoveryInputs
      self.ipswInputs = ipswInputs
      self.installedSystemWiFi = installedSystemWiFi
    }

    public init(from decoder: any Decoder) throws {
      try StrictJSONKeyValidator.rejectUnknownKeys(
        from: decoder,
        allowed: Set(CodingKeys.allCases.map(\.rawValue)),
        context: "manifest"
      )
      let container = try decoder.container(keyedBy: CodingKeys.self)
      schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
      host = try container.decode(FirmwareHostMetadata.self, forKey: .host)
      iscFactory = try container.decode(ISCFactoryCaptureSection.self, forKey: .iscFactory)
      ioregSnapshots = try container.decode(
        IORegSnapshotsCaptureSection.self,
        forKey: .ioregSnapshots
      )
      recoveryInputs = try container.decode(
        RecoveryInputsCaptureSection.self,
        forKey: .recoveryInputs
      )
      ipswInputs = try container.decode(IPSWInputsCaptureSection.self, forKey: .ipswInputs)
      installedSystemWiFi = try container.decode(
        InstalledSystemWiFiCaptureSection.self,
        forKey: .installedSystemWiFi
      )
    }

    /// All files enumerated across every typed section, in deterministic section
    /// order.
    public var allCapturedFiles: [FirmwareCapturedFile] {
      iscFactory.allFiles + ioregSnapshots.allFiles + recoveryInputs.allFiles + ipswInputs.allFiles
        + installedSystemWiFi.files
    }

    /// Deterministically encodes the manifest to canonical sorted-key UTF-8 JSON.
    public func canonicalJSONData() throws -> Data {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
      var data = try encoder.encode(self)
      data.append(0x0A)
      return data
    }

    /// Validates manifest schema, allowlists, forbidden key rules, trust object
    /// invariants, and byte/file caps without touching the filesystem.
    public func validateStructure(limits: FirmwareCaptureLimits = .default) throws {
      guard schemaVersion == Self.currentSchemaVersion else {
        throw FirmwareAcquisitionManifestError.unsupportedSchemaVersion(schemaVersion)
      }
      try Self.validateHostMetadata(host)

      if !installedSystemWiFi.files.isEmpty && !installedSystemWiFi.sourceVolumeReadOnly {
        throw FirmwareAcquisitionManifestError.nonReadOnlySystemWiFiSource
      }

      var seenExactPaths: Set<String> = []
      var seenLowercasePaths: Set<String> = []
      var categoryBytes: [FirmwareCaptureCategory: UInt64] = [:]
      var totalBytes: UInt64 = 0
      var totalCount = 0

      func record(
        _ file: FirmwareCapturedFile,
        expectedCategory: FirmwareCaptureCategory,
        maxFileBytes: UInt64? = nil
      ) throws {
        guard file.category == expectedCategory else {
          throw FirmwareAcquisitionManifestError.categoryMismatch(
            path: file.relativePath,
            expected: expectedCategory,
            actual: file.category
          )
        }
        try Self.validateRelativeBundlePath(
          file.relativePath,
          requiredPrefix: expectedCategory.directoryPrefix
        )
        if Self.isForbiddenKeyPath(file.relativePath) {
          throw FirmwareAcquisitionManifestError.forbiddenKeyFile(file.relativePath)
        }
        guard file.sizeBytes > 0 else {
          throw FirmwareAcquisitionManifestError.emptyCapturedFile(file.relativePath)
        }
        guard Self.isLowercaseSHA256Hex(file.sha256) else {
          throw FirmwareAcquisitionManifestError.invalidSHA256Format(file.relativePath)
        }
        let lower = file.relativePath.lowercased()
        if !seenExactPaths.insert(file.relativePath).inserted
          || !seenLowercasePaths.insert(lower).inserted
        {
          throw FirmwareAcquisitionManifestError.duplicateCapturedPath(file.relativePath)
        }
        totalCount += 1
        guard totalCount <= limits.maxFileCount else {
          throw FirmwareAcquisitionManifestError.fileCountExceeded(
            count: totalCount,
            limit: limits.maxFileCount
          )
        }
        if let maxFileBytes, file.sizeBytes > maxFileBytes {
          throw FirmwareAcquisitionManifestError.categoryByteLimitExceeded(
            category: expectedCategory,
            bytes: file.sizeBytes,
            limit: maxFileBytes
          )
        }
        let (newCat, catOverflow) = (categoryBytes[expectedCategory] ?? 0).addingReportingOverflow(
          file.sizeBytes
        )
        let catLimit = limits.categoryLimit(for: expectedCategory)
        if catOverflow || newCat > catLimit {
          throw FirmwareAcquisitionManifestError.categoryByteLimitExceeded(
            category: expectedCategory,
            bytes: catOverflow ? UInt64.max : newCat,
            limit: catLimit
          )
        }
        categoryBytes[expectedCategory] = newCat

        let (newTotal, totalOverflow) = totalBytes.addingReportingOverflow(file.sizeBytes)
        if totalOverflow || newTotal > limits.maxTotalBundleBytes {
          throw FirmwareAcquisitionManifestError.totalByteLimitExceeded(
            bytes: totalOverflow ? UInt64.max : newTotal,
            limit: limits.maxTotalBundleBytes
          )
        }
        totalBytes = newTotal
      }

      // 1. iscFactory strict allowlist
      if let isc = iscFactory.iscPartitionImage {
        guard isc.relativePath == "isc_factory/isc_partition.img" else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "isc_factory.isc_partition_image",
            path: isc.relativePath
          )
        }
        try record(isc, expectedCategory: .iscFactory)
      }
      if let seal = iscFactory.sealRecord {
        let base = Self.basename(of: seal.relativePath)
        guard seal.relativePath == "isc_factory/factory/\(base)",
          Self.isAllowlistedSealName(base)
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "isc_factory.seal_record",
            path: seal.relativePath
          )
        }
        try record(
          seal,
          expectedCategory: .iscFactory,
          maxFileBytes: limits.maxFactoryMetadataFileBytes
        )
      }
      if let trust = iscFactory.trustObject {
        let base = Self.basename(of: trust.relativePath)
        guard trust.relativePath == "isc_factory/factory/\(base)",
          let suffix = Self.allowlistedTrustObjectDigest(base)
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "isc_factory.trust_object",
            path: trust.relativePath
          )
        }
        guard suffix == trust.sha256 else {
          throw FirmwareAcquisitionManifestError.trustObjectMismatch(
            "trustobject filename digest \(suffix) does not match SHA-256 \(trust.sha256)"
          )
        }
        try record(
          trust,
          expectedCategory: .iscFactory,
          maxFileBytes: limits.maxFactoryMetadataFileBytes
        )
      }
      if let trustCurrent = iscFactory.trustObjectCurrent {
        guard trustCurrent.relativePath == "isc_factory/factory/trustobject-current" else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "isc_factory.trust_object_current",
            path: trustCurrent.relativePath
          )
        }
        guard let trust = iscFactory.trustObject else {
          throw FirmwareAcquisitionManifestError.trustObjectMismatch(
            "trustobject-current requires a matching named trustobject-<sha256>"
          )
        }
        guard trustCurrent.sha256 == trust.sha256 else {
          throw FirmwareAcquisitionManifestError.trustObjectMismatch(
            "trustobject-current SHA-256 differs from named trustobject"
          )
        }
        try record(
          trustCurrent,
          expectedCategory: .iscFactory,
          maxFileBytes: limits.maxFactoryMetadataFileBytes
        )
      }
      for hmca in iscFactory.hmcaRecords {
        let base = Self.basename(of: hmca.relativePath)
        guard hmca.relativePath == "isc_factory/hmca/\(base)",
          Self.isAllowlistedHmCAName(base)
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "isc_factory.hmca_records",
            path: hmca.relativePath
          )
        }
        try record(
          hmca,
          expectedCategory: .iscFactory,
          maxFileBytes: limits.maxFactoryMetadataFileBytes
        )
      }

      // 2. ioregSnapshots
      for plist in [
        ioregSnapshots.chosenPlist,
        ioregSnapshots.exbrightLSCIPlist,
        ioregSnapshots.alsPlist,
        ioregSnapshots.wlanPlist,
        ioregSnapshots.armIOSPI2Plist,
      ].compactMap({ $0 }) {
        let parts = plist.relativePath.split(separator: "/")
        guard parts.count == 2,
          parts[0] == "ioreg_snapshots",
          plist.relativePath.hasSuffix(".plist")
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "ioreg_snapshots",
            path: plist.relativePath
          )
        }
        try record(
          plist,
          expectedCategory: .ioregSnapshot,
          maxFileBytes: limits.maxFactoryMetadataFileBytes
        )
      }
      if let bwc2 = ioregSnapshots.bwc2Record {
        let base = Self.basename(of: bwc2.relativePath)
        guard bwc2.relativePath == "ioreg_snapshots/\(base)",
          Self.isAllowlistedBWC2Name(base)
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "ioreg_snapshots.bwc2_record",
            path: bwc2.relativePath
          )
        }
        try record(
          bwc2,
          expectedCategory: .ioregSnapshot,
          maxFileBytes: limits.maxFactoryMetadataFileBytes
        )
      }

      // 3. recoveryInputs
      for file in recoveryInputs.wifiFiles {
        guard file.relativePath.hasPrefix("recovery_inputs/wifi/"),
          Self.isAllowlistedWiFiRelativePath(file.relativePath)
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "recovery_inputs.wifi_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .recoveryInput)
      }
      for file in recoveryInputs.bluetoothFiles {
        guard file.relativePath.hasPrefix("recovery_inputs/bluetooth/") else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "recovery_inputs.bluetooth_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .recoveryInput)
      }
      for daemon in recoveryInputs.cameraDaemons {
        guard Self.isAllowlistedCameraDaemonRelativePath(daemon.relativePath) else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "recovery_inputs.camera_daemons",
            path: daemon.relativePath
          )
        }
        try record(daemon, expectedCategory: .recoveryInput)
      }
      for file in recoveryInputs.multitouchFiles {
        guard file.relativePath.hasPrefix("recovery_inputs/multitouch/") else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "recovery_inputs.multitouch_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .recoveryInput)
      }
      for file in recoveryInputs.kernelFiles {
        guard file.relativePath.hasPrefix("recovery_inputs/kernel/") else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "recovery_inputs.kernel_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .recoveryInput)
      }
      for file in recoveryInputs.alsFiles {
        guard file.relativePath.hasPrefix("recovery_inputs/als/") else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "recovery_inputs.als_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .recoveryInput)
      }
      for file in recoveryInputs.asmediaFiles {
        guard file.relativePath.hasPrefix("recovery_inputs/asmedia/") else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "recovery_inputs.asmedia_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .recoveryInput)
      }

      // 4. ipswInputs
      for file in ipswInputs.fudFirmwareFiles {
        guard file.relativePath.hasPrefix("ipsw_inputs/fud_firmware/"),
          file.relativePath.hasSuffix(".im4p")
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "ipsw_inputs.fud_firmware_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .ipswInput)
      }
      if let kernelcache = ipswInputs.kernelcache {
        let base = Self.basename(of: kernelcache.relativePath)
        guard kernelcache.relativePath == "ipsw_inputs/kernelcache/\(base)",
          base.hasPrefix("kernelcache.")
        else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "ipsw_inputs.kernelcache",
            path: kernelcache.relativePath
          )
        }
        try record(kernelcache, expectedCategory: .ipswInput)
      }
      for file in ipswInputs.pinnedRadio25G83Files {
        guard Self.isAllowlistedPinned25G83RelativePath(file.relativePath) else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "ipsw_inputs.pinned_radio_25g83_files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .ipswInput)
      }

      // 5. installedSystemWiFi
      for file in installedSystemWiFi.files {
        guard Self.isAllowlistedWiFiRelativePath(file.relativePath) else {
          throw FirmwareAcquisitionManifestError.disallowedFileInSection(
            section: "installed_system_wifi.files",
            path: file.relativePath
          )
        }
        try record(file, expectedCategory: .installedSystemWiFi)
      }
    }

    /// Strictly validates an on-disk firmware acquisition bundle at `bundleURL`
    /// using descriptor-relative `O_NOFOLLOW | O_NONBLOCK`, `S_IFREG`,
    /// `st_nlink == 1`, `st_dev` containment, `0700` dir / `0600` file modes,
    /// per-category and total byte caps, exact SHA-256 verification of every
    /// listed file, and rejection of unlisted/extra entries or forbidden keys.
    public static func validateBundle(
      at bundleURL: URL,
      expectedOwner: uid_t = geteuid(),
      limits: FirmwareCaptureLimits = .default
    ) throws -> AcquiredFirmwareBundle {
      let canonicalBundleURL = try FirmwareBundlePOSIX.validateNoSymlinkAncestors(
        for: bundleURL,
        leafMustExist: true
      )
      let rootFD = try FirmwareBundlePOSIX.openValidatedPrivateDirectory(
        at: canonicalBundleURL,
        expectedOwner: expectedOwner
      )
      defer { Darwin.close(rootFD) }

      var rootStat = stat()
      guard fstat(rootFD, &rootStat) == 0 else {
        throw FirmwareAcquisitionManifestError.ioError(
          path: canonicalBundleURL.path,
          errno: errno
        )
      }
      let rootDev = rootStat.st_dev

      // Read and strictly decode acquisition-manifest.json via descriptor-relative O_NOFOLLOW.
      let manifestFD = openat(
        rootFD,
        manifestFileName,
        O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
      )
      guard manifestFD >= 0 else {
        if errno == ELOOP {
          throw FirmwareAcquisitionManifestError.symlinkEncountered(manifestFileName)
        }
        if errno == ENOENT {
          throw FirmwareAcquisitionManifestError.missingManifest
        }
        throw FirmwareAcquisitionManifestError.ioError(path: manifestFileName, errno: errno)
      }
      defer { Darwin.close(manifestFD) }

      var manifestStat = stat()
      guard fstat(manifestFD, &manifestStat) == 0 else {
        throw FirmwareAcquisitionManifestError.ioError(path: manifestFileName, errno: errno)
      }
      try FirmwareBundlePOSIX.validateRegularFileStat(
        manifestStat,
        relativePath: manifestFileName,
        expectedOwner: expectedOwner,
        expectedDevice: rootDev
      )
      guard manifestStat.st_size > 0 else {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("manifest is empty")
      }
      if UInt64(manifestStat.st_size) > limits.maxManifestBytes {
        throw FirmwareAcquisitionManifestError.manifestTooLarge(UInt64(manifestStat.st_size))
      }

      let (manifestData, manifestSHA) = try FirmwareBundlePOSIX.readBoundedFileAndHash(
        fd: manifestFD,
        relativePath: manifestFileName,
        maxBytes: limits.maxManifestBytes
      )
      try StrictJSONKeyValidator.rejectDuplicateKeys(in: manifestData)

      let manifest: FirmwareAcquisitionManifest
      do {
        manifest = try JSONDecoder().decode(FirmwareAcquisitionManifest.self, from: manifestData)
      } catch let error as FirmwareAcquisitionManifestError {
        throw error
      } catch {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON(error.localizedDescription)
      }

      try manifest.validateStructure(limits: limits)

      var expectedByPath: [String: FirmwareCapturedFile] = [:]
      for file in manifest.allCapturedFiles {
        expectedByPath[file.relativePath] = file
      }

      var visitedPaths: Set<String> = []
      var seenInodes: Set<FirmwareBundlePOSIX.FileIdentity> = [
        FirmwareBundlePOSIX.FileIdentity(dev: manifestStat.st_dev, ino: manifestStat.st_ino)
      ]
      var observedCategoryBytes: [FirmwareCaptureCategory: UInt64] = [:]
      var observedTotalBytes: UInt64 = 0

      func walkDirectory(dirFD: Int32, relativePrefix: String) throws -> Int {
        let dupFD = dup(dirFD)
        guard dupFD >= 0 else {
          throw FirmwareAcquisitionManifestError.ioError(
            path: relativePrefix.isEmpty ? "." : relativePrefix,
            errno: errno
          )
        }
        guard let dirStream = fdopendir(dupFD) else {
          let err = errno
          Darwin.close(dupFD)
          throw FirmwareAcquisitionManifestError.ioError(
            path: relativePrefix.isEmpty ? "." : relativePrefix,
            errno: err
          )
        }
        defer { closedir(dirStream) }

        var childNames: [String] = []
        while true {
          errno = 0
          guard let entryPtr = readdir(dirStream) else {
            if errno != 0 {
              throw FirmwareAcquisitionManifestError.ioError(
                path: relativePrefix.isEmpty ? "." : relativePrefix,
                errno: errno
              )
            }
            break
          }
          let name = withUnsafePointer(to: entryPtr.pointee.d_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
              String(cString: $0)
            }
          }
          if name == "." || name == ".." {
            continue
          }
          childNames.append(name)
        }
        childNames.sort()

        var regularFilesSeenHere = 0
        for name in childNames {
          let relPath = relativePrefix.isEmpty ? name : "\(relativePrefix)/\(name)"
          if relativePrefix.isEmpty && name == manifestFileName {
            continue
          }
          if isForbiddenKeyPath(relPath) {
            throw FirmwareAcquisitionManifestError.forbiddenKeyFile(relPath)
          }

          var childLstat = stat()
          guard fstatat(dirFD, name, &childLstat, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw FirmwareAcquisitionManifestError.ioError(path: relPath, errno: errno)
          }
          let fileType = childLstat.st_mode & S_IFMT
          if fileType == S_IFLNK {
            throw FirmwareAcquisitionManifestError.symlinkEncountered(relPath)
          }
          if fileType == S_IFDIR {
            let subFD = openat(
              dirFD,
              name,
              O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
            )
            guard subFD >= 0 else {
              if errno == ELOOP {
                throw FirmwareAcquisitionManifestError.symlinkEncountered(relPath)
              }
              throw FirmwareAcquisitionManifestError.ioError(path: relPath, errno: errno)
            }
            defer { Darwin.close(subFD) }

            var subStat = stat()
            guard fstat(subFD, &subStat) == 0 else {
              throw FirmwareAcquisitionManifestError.ioError(path: relPath, errno: errno)
            }
            guard (subStat.st_mode & S_IFMT) == S_IFDIR else {
              throw FirmwareAcquisitionManifestError.nonRegularFile(relPath)
            }
            guard subStat.st_uid == expectedOwner else {
              throw FirmwareAcquisitionManifestError.unexpectedOwner(
                path: relPath,
                expected: expectedOwner,
                actual: subStat.st_uid
              )
            }
            guard subStat.st_dev == rootDev else {
              throw FirmwareAcquisitionManifestError.crossDeviceBoundary(relPath)
            }
            let dirMode = UInt16(subStat.st_mode & 0o7777)
            guard dirMode == 0o700 else {
              throw FirmwareAcquisitionManifestError.unsafeDirectoryPermissions(
                path: relPath,
                mode: dirMode
              )
            }
            let nestedCount = try walkDirectory(dirFD: subFD, relativePrefix: relPath)
            if nestedCount == 0 {
              throw FirmwareAcquisitionManifestError.emptyUnlistedDirectory(relPath)
            }
            regularFilesSeenHere += nestedCount
          } else if fileType == S_IFREG {
            guard let expected = expectedByPath[relPath] else {
              throw FirmwareAcquisitionManifestError.unlistedBundleEntry(relPath)
            }
            let fileFD = openat(
              dirFD,
              name,
              O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC
            )
            guard fileFD >= 0 else {
              if errno == ELOOP {
                throw FirmwareAcquisitionManifestError.symlinkEncountered(relPath)
              }
              throw FirmwareAcquisitionManifestError.ioError(path: relPath, errno: errno)
            }
            defer { Darwin.close(fileFD) }

            var fileStat = stat()
            guard fstat(fileFD, &fileStat) == 0 else {
              throw FirmwareAcquisitionManifestError.ioError(path: relPath, errno: errno)
            }
            try FirmwareBundlePOSIX.validateRegularFileStat(
              fileStat,
              relativePath: relPath,
              expectedOwner: expectedOwner,
              expectedDevice: rootDev
            )
            let identity = FirmwareBundlePOSIX.FileIdentity(
              dev: fileStat.st_dev,
              ino: fileStat.st_ino
            )
            guard seenInodes.insert(identity).inserted else {
              throw FirmwareAcquisitionManifestError.duplicateInode(relPath)
            }
            let statSize = UInt64(fileStat.st_size)
            guard statSize == expected.sizeBytes else {
              throw FirmwareAcquisitionManifestError.sizeMismatch(
                path: relPath,
                expected: expected.sizeBytes,
                actual: statSize
              )
            }

            let (actualBytes, actualSHA) = try FirmwareBundlePOSIX.streamHashBoundedFile(
              fd: fileFD,
              relativePath: relPath,
              maxBytes: expected.sizeBytes
            )
            guard actualBytes == expected.sizeBytes else {
              throw FirmwareAcquisitionManifestError.sizeMismatch(
                path: relPath,
                expected: expected.sizeBytes,
                actual: actualBytes
              )
            }
            guard actualSHA == expected.sha256 else {
              throw FirmwareAcquisitionManifestError.digestMismatch(
                path: relPath,
                expected: expected.sha256,
                actual: actualSHA
              )
            }

            let catLimit = limits.categoryLimit(for: expected.category)
            let (newCat, catOverflow) = (observedCategoryBytes[expected.category] ?? 0)
              .addingReportingOverflow(actualBytes)
            if catOverflow || newCat > catLimit {
              throw FirmwareAcquisitionManifestError.categoryByteLimitExceeded(
                category: expected.category,
                bytes: catOverflow ? UInt64.max : newCat,
                limit: catLimit
              )
            }
            observedCategoryBytes[expected.category] = newCat

            let (newTotal, totalOverflow) = observedTotalBytes.addingReportingOverflow(actualBytes)
            if totalOverflow || newTotal > limits.maxTotalBundleBytes {
              throw FirmwareAcquisitionManifestError.totalByteLimitExceeded(
                bytes: totalOverflow ? UInt64.max : newTotal,
                limit: limits.maxTotalBundleBytes
              )
            }
            observedTotalBytes = newTotal
            visitedPaths.insert(relPath)
            regularFilesSeenHere += 1
          } else {
            throw FirmwareAcquisitionManifestError.nonRegularFile(relPath)
          }
        }
        return regularFilesSeenHere
      }

      _ = try walkDirectory(dirFD: rootFD, relativePrefix: "")

      for path in expectedByPath.keys.sorted() where !visitedPaths.contains(path) {
        throw FirmwareAcquisitionManifestError.missingBundleFile(path)
      }

      return AcquiredFirmwareBundle(
        bundleDirectoryURL: canonicalBundleURL,
        manifest: manifest,
        manifestSHA256: manifestSHA,
        totalBytes: observedTotalBytes
      )
    }

    // MARK: - Allowlists, Denylists, and Path Validators

    /// Returns true if any component of `path` names a forbidden device-private
    /// key or SEP secret record (`MSRk-*`, `root_key`, `private_key`, `sep`, etc.).
    public static func isForbiddenKeyPath(_ path: String) -> Bool {
      let components = path.split(separator: "/").map { String($0).lowercased() }
      let forbiddenSubstrings = [
        "msrk",
        "root_key",
        "root-key",
        "rootkey",
        "private_key",
        "private-key",
        "privatekey",
        "secret_key",
        "secret-key",
        "sep_key",
        "sep-key",
        "sepkey",
        "id_rsa",
        "id_ed25519",
      ]
      for component in components {
        if component == "sep" || component.hasPrefix("sep-") || component.hasPrefix("sep_")
          || component.hasSuffix(".pem") || component.hasSuffix(".p12")
          || component.hasSuffix(".key")
        {
          return true
        }
        for token in forbiddenSubstrings where component.contains(token) {
          return true
        }
      }
      return false
    }

    public static func isAllowlistedSealName(_ name: String) -> Bool {
      guard name.hasPrefix("seal-"),
        !name.hasSuffix("-current"),
        name.count > "seal-".count,
        name.count <= 128,
        !isForbiddenKeyPath(name)
      else {
        return false
      }
      return isSafeFilenameCharacters(name)
    }

    /// Returns the 64-char lowercase hex digest if `name` is `trustobject-<64hex>`.
    public static func allowlistedTrustObjectDigest(_ name: String) -> String? {
      guard name.hasPrefix("trustobject-") else {
        return nil
      }
      let suffix = String(name.dropFirst("trustobject-".count)).lowercased()
      guard isLowercaseSHA256Hex(suffix) else {
        return nil
      }
      return suffix
    }

    public static func isAllowlistedBWC2Name(_ name: String) -> Bool {
      guard name.hasPrefix("BWC2-"),
        !name.hasSuffix("-current"),
        name.count > "BWC2-".count,
        name.count <= 128,
        !isForbiddenKeyPath(name)
      else {
        return false
      }
      return isSafeFilenameCharacters(name)
    }

    public static func isAllowlistedHmCAName(_ name: String) -> Bool {
      guard name.hasPrefix("HmCA"),
        name.count > "HmCA".count,
        name.count <= 128,
        !isForbiddenKeyPath(name)
      else {
        return false
      }
      return isSafeFilenameCharacters(name)
    }

    public static func isAllowlistedCameraDaemonRelativePath(_ relativePath: String) -> Bool {
      let parts = relativePath.split(separator: "/").map(String.init)
      // Canonical layout: recovery_inputs/usr/{sbin|libexec}/{appleh13camerad|appleh16camerad}
      guard parts.count == 4,
        parts[0] == FirmwareCaptureCategory.recoveryInput.directoryPrefix,
        parts[1] == "usr",
        parts[2] == "sbin" || parts[2] == "libexec",
        CompiledHardwareCapabilityCeiling.isAllowedCameraDaemon(parts[3])
      else {
        return false
      }
      return true
    }

    public static func isAllowlistedWiFiRelativePath(_ relativePath: String) -> Bool {
      let allowedExtensions: Set<String> = ["trx", "txt", "clmb", "txcb", "sig"]
      let parts = relativePath.split(separator: "/").map(String.init)
      guard let fileName = parts.last,
        !parts.contains("perf"),
        !parts.contains("assert"),
        !fileName.contains("_gen"),
        let dotIdx = fileName.lastIndex(of: ".")
      else {
        return false
      }
      let ext = String(fileName[fileName.index(after: dotIdx)...])
      return allowedExtensions.contains(ext)
    }

    public static func isAllowlistedPinned25G83RelativePath(_ relativePath: String) -> Bool {
      let parts = relativePath.split(separator: "/").map(String.init)
      // Canonical layout: ipsw_inputs/radio_25g83/{sunrise|bluetooth}/<filename>
      guard parts.count == 4,
        parts[0] == FirmwareCaptureCategory.ipswInput.directoryPrefix,
        parts[1] == "radio_25g83",
        parts[2] == "sunrise" || parts[2] == "bluetooth",
        isSafeFilenameCharacters(parts[3]),
        !isForbiddenKeyPath(parts[3])
      else {
        return false
      }
      return true
    }

    public static func isLowercaseSHA256Hex(_ value: String) -> Bool {
      let bytes = Array(value.utf8)
      guard bytes.count == 64 else { return false }
      return bytes.allSatisfy { b in
        (b >= 48 && b <= 57) || (b >= 97 && b <= 102)
      }
    }

    static func validateHostMetadata(_ host: FirmwareHostMetadata) throws {
      let deviceClassBytes = Array(host.deviceClass.utf8)
      guard (2...32).contains(deviceClassBytes.count),
        let first = deviceClassBytes.first,
        first >= 97 && first <= 122,
        deviceClassBytes.allSatisfy({ ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) })
      else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata("device_class")
      }
      guard (3...64).contains(host.deviceIdentifier.utf8.count),
        host.deviceIdentifier.utf8.allSatisfy({
          ($0 >= 97 && $0 <= 122) || ($0 >= 48 && $0 <= 57) || $0 == 44 || $0 == 45 || $0 == 95
        }),
        host.deviceIdentifier.contains(",")
      else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata("device_identifier")
      }
      guard HardwareProfileValidation.isChipIdentifier(host.chipID) else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata("chip_id")
      }
      guard HardwareProfileValidation.isDottedNumericVersion(host.macOSVersion) else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata("macos_version")
      }
      guard HardwareProfileValidation.isSFRVersion(host.sfrVersion) else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata("sfr_version")
      }
      let requiredSet = Set(host.requiredPeripherals)
      let optionalSet = Set(host.optionalPeripherals)
      guard requiredSet.count == host.requiredPeripherals.count else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata("duplicate required_peripherals")
      }
      guard optionalSet.count == host.optionalPeripherals.count else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata("duplicate optional_peripherals")
      }
      guard requiredSet.isDisjoint(with: optionalSet) else {
        throw FirmwareAcquisitionManifestError.invalidHostMetadata(
          "required_peripherals and optional_peripherals must be disjoint"
        )
      }
    }

    static func validateRelativeBundlePath(
      _ path: String,
      requiredPrefix: String? = nil
    ) throws {
      guard !path.isEmpty,
        path.utf8.count <= 1_024,
        !path.hasPrefix("/"),
        !path.hasSuffix("/"),
        !path.contains("\\"),
        !path.contains("//"),
        path != manifestFileName,
        path.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F })
      else {
        throw FirmwareAcquisitionManifestError.invalidCapturedFilePath(path)
      }
      let parts = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
      guard parts.count >= 2 else {
        throw FirmwareAcquisitionManifestError.invalidCapturedFilePath(path)
      }
      for part in parts {
        guard !part.isEmpty,
          part != ".",
          part != "..",
          !part.hasPrefix(".")
        else {
          throw FirmwareAcquisitionManifestError.invalidCapturedFilePath(path)
        }
      }
      if let requiredPrefix, parts.first != requiredPrefix {
        throw FirmwareAcquisitionManifestError.invalidCapturedFilePath(path)
      }
    }

    private static func isSafeFilenameCharacters(_ name: String) -> Bool {
      !name.isEmpty
        && !name.hasPrefix(".")
        && name.utf8.allSatisfy { b in
          (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122)
            || b == 45 || b == 46 || b == 95
        }
    }

    private static func basename(of relativePath: String) -> String {
      relativePath.split(separator: "/").last.map(String.init) ?? ""
    }
  }

  // MARK: - Strict JSON Duplicate & Unknown Key Validator

  enum StrictJSONKeyValidator {
    static func rejectUnknownKeys(
      from decoder: any Decoder,
      allowed: Set<String>,
      context: String
    ) throws {
      let container = try decoder.container(keyedBy: AnyCodingKey.self)
      for key in container.allKeys.sorted(by: { $0.stringValue < $1.stringValue })
      where !allowed.contains(key.stringValue) {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON(
          "unknown key \(context).\(key.stringValue)"
        )
      }
    }

    /// Recursively scans raw UTF-8 JSON bytes and rejects duplicate object keys
    /// at every nesting depth before `JSONDecoder` decodes the payload.
    static func rejectDuplicateKeys(in data: Data) throws {
      var scanner = JSONDuplicateKeyScanner(bytes: Array(data))
      try scanner.scanDocument()
    }
  }

  private struct JSONDuplicateKeyScanner {
    let bytes: [UInt8]
    var index: Int = 0
    var depth: Int = 0
    static let maxDepth = 64

    mutating func scanDocument() throws {
      skipWhitespace()
      try scanValue()
      skipWhitespace()
      if index != bytes.count {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("trailing garbage in JSON")
      }
    }

    private mutating func skipWhitespace() {
      while index < bytes.count {
        switch bytes[index] {
        case 0x20, 0x09, 0x0A, 0x0D:
          index += 1
        default:
          return
        }
      }
    }

    private mutating func scanValue() throws {
      skipWhitespace()
      guard index < bytes.count else {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("unexpected end of JSON")
      }
      switch bytes[index] {
      case 0x7B:  // '{'
        try scanObject()
      case 0x5B:  // '['
        try scanArray()
      case 0x22:  // '"'
        _ = try scanString()
      case 0x74:  // true
        try expectLiteral("true")
      case 0x66:  // false
        try expectLiteral("false")
      case 0x6E:  // null
        try expectLiteral("null")
      case 0x2D, 0x30...0x39:
        try scanNumber()
      default:
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("unexpected JSON token")
      }
    }

    private mutating func scanObject() throws {
      depth += 1
      guard depth <= Self.maxDepth else {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("JSON nesting too deep")
      }
      defer { depth -= 1 }

      index += 1  // '{'
      skipWhitespace()
      var seenKeys: Set<String> = []
      if index < bytes.count && bytes[index] == 0x7D {
        index += 1
        return
      }
      while true {
        skipWhitespace()
        guard index < bytes.count && bytes[index] == 0x22 else {
          throw FirmwareAcquisitionManifestError.invalidManifestJSON("expected object key string")
        }
        let key = try scanString()
        if !seenKeys.insert(key).inserted {
          throw FirmwareAcquisitionManifestError.duplicateJSONKey(key)
        }
        skipWhitespace()
        guard index < bytes.count && bytes[index] == 0x3A else {
          throw FirmwareAcquisitionManifestError.invalidManifestJSON("expected ':' after key")
        }
        index += 1
        try scanValue()
        skipWhitespace()
        guard index < bytes.count else {
          throw FirmwareAcquisitionManifestError.invalidManifestJSON("unterminated JSON object")
        }
        if bytes[index] == 0x2C {  // ','
          index += 1
          continue
        }
        if bytes[index] == 0x7D {  // '}'
          index += 1
          return
        }
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("expected ',' or '}' in object")
      }
    }

    private mutating func scanArray() throws {
      depth += 1
      guard depth <= Self.maxDepth else {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("JSON nesting too deep")
      }
      defer { depth -= 1 }

      index += 1  // '['
      skipWhitespace()
      if index < bytes.count && bytes[index] == 0x5D {
        index += 1
        return
      }
      while true {
        try scanValue()
        skipWhitespace()
        guard index < bytes.count else {
          throw FirmwareAcquisitionManifestError.invalidManifestJSON("unterminated JSON array")
        }
        if bytes[index] == 0x2C {
          index += 1
          continue
        }
        if bytes[index] == 0x5D {
          index += 1
          return
        }
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("expected ',' or ']' in array")
      }
    }

    private mutating func scanString() throws -> String {
      let start = index
      index += 1  // '"'
      while index < bytes.count {
        let byte = bytes[index]
        if byte == 0x22 {  // '"'
          index += 1
          let slice = Data(bytes[start..<index])
          guard let decoded = try? JSONDecoder().decode(String.self, from: slice) else {
            throw FirmwareAcquisitionManifestError.invalidManifestJSON("invalid JSON string")
          }
          return decoded
        }
        if byte == 0x5C {  // '\'
          index += 1
          guard index < bytes.count else {
            throw FirmwareAcquisitionManifestError.invalidManifestJSON("unterminated escape")
          }
          if bytes[index] == 0x75 {  // \uXXXX
            guard index + 4 < bytes.count else {
              throw FirmwareAcquisitionManifestError.invalidManifestJSON("truncated unicode escape")
            }
            index += 5
          } else {
            index += 1
          }
          continue
        }
        if byte < 0x20 {
          throw FirmwareAcquisitionManifestError.invalidManifestJSON("control character in string")
        }
        index += 1
      }
      throw FirmwareAcquisitionManifestError.invalidManifestJSON("unterminated JSON string")
    }

    private mutating func expectLiteral(_ literal: String) throws {
      let expected = Array(literal.utf8)
      guard index + expected.count <= bytes.count,
        Array(bytes[index..<(index + expected.count)]) == expected
      else {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("invalid JSON literal")
      }
      index += expected.count
    }

    private mutating func scanNumber() throws {
      if bytes[index] == 0x2D { index += 1 }
      guard index < bytes.count else {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("invalid JSON number")
      }
      if bytes[index] == 0x30 {
        index += 1
      } else if (0x31...0x39).contains(bytes[index]) {
        while index < bytes.count && (0x30...0x39).contains(bytes[index]) {
          index += 1
        }
      } else {
        throw FirmwareAcquisitionManifestError.invalidManifestJSON("invalid JSON number")
      }
      if index < bytes.count && bytes[index] == 0x2E {
        index += 1
        guard index < bytes.count && (0x30...0x39).contains(bytes[index]) else {
          throw FirmwareAcquisitionManifestError.invalidManifestJSON("invalid JSON fraction")
        }
        while index < bytes.count && (0x30...0x39).contains(bytes[index]) {
          index += 1
        }
      }
      if index < bytes.count && (bytes[index] == 0x65 || bytes[index] == 0x45) {
        index += 1
        if index < bytes.count && (bytes[index] == 0x2B || bytes[index] == 0x2D) {
          index += 1
        }
        guard index < bytes.count && (0x30...0x39).contains(bytes[index]) else {
          throw FirmwareAcquisitionManifestError.invalidManifestJSON("invalid JSON exponent")
        }
        while index < bytes.count && (0x30...0x39).contains(bytes[index]) {
          index += 1
        }
      }
    }
  }

  // MARK: - Shared Descriptor-Relative POSIX Helpers

  enum FirmwareBundlePOSIX {
    struct FileIdentity: Hashable {
      let dev: dev_t
      let ino: ino_t
    }

    static let allowedSystemSymlinks: [String: String] = [
      "/var": "private/var",
      "/tmp": "private/tmp",
      "/etc": "private/etc",
    ]

    static func validateNoSymlinkAncestors(
      for url: URL,
      leafMustExist: Bool
    ) throws -> URL {
      guard url.isFileURL else {
        throw FirmwareAcquisitionManifestError.invalidBundlePath(url.absoluteString)
      }
      let rawPath = url.path
      guard rawPath.hasPrefix("/"),
        !rawPath.contains("\0"),
        !rawPath.contains("\\"),
        rawPath.utf8.allSatisfy({ $0 >= 0x20 && $0 != 0x7F })
      else {
        throw FirmwareAcquisitionManifestError.invalidBundlePath(rawPath)
      }
      let rawComponents = rawPath.split(separator: "/", omittingEmptySubsequences: false).map(
        String.init
      )
      guard !rawComponents.contains("..") else {
        throw FirmwareAcquisitionManifestError.invalidBundlePath(rawPath)
      }

      let cleanComponents = rawComponents.filter { !$0.isEmpty && $0 != "." }
      var currentPath = ""
      for (idx, comp) in cleanComponents.enumerated() {
        currentPath += "/" + comp
        let isLeaf = idx == cleanComponents.count - 1
        var st = stat()
        if lstat(currentPath, &st) != 0 {
          if isLeaf && !leafMustExist && errno == ENOENT {
            break
          }
          throw FirmwareAcquisitionManifestError.ioError(path: currentPath, errno: errno)
        }
        if (st.st_mode & S_IFMT) == S_IFLNK {
          if isLeaf {
            throw FirmwareAcquisitionManifestError.symlinkEncountered(currentPath)
          }
          guard let allowedTarget = allowedSystemSymlinks[currentPath],
            let actualTarget = readlinkString(at: currentPath),
            actualTarget == allowedTarget
          else {
            throw FirmwareAcquisitionManifestError.symlinkEncountered(currentPath)
          }
        }
      }

      if leafMustExist {
        guard let resolved = realpathString(at: rawPath) else {
          throw FirmwareAcquisitionManifestError.ioError(path: rawPath, errno: errno)
        }
        return URL(fileURLWithPath: resolved, isDirectory: true)
      }
      return URL(fileURLWithPath: rawPath, isDirectory: true).standardizedFileURL
    }

    static func openValidatedPrivateDirectory(
      at url: URL,
      expectedOwner: uid_t
    ) throws -> Int32 {
      let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard fd >= 0 else {
        if errno == ELOOP {
          throw FirmwareAcquisitionManifestError.symlinkEncountered(url.path)
        }
        throw FirmwareAcquisitionManifestError.ioError(path: url.path, errno: errno)
      }
      var st = stat()
      guard fstat(fd, &st) == 0 else {
        let err = errno
        Darwin.close(fd)
        throw FirmwareAcquisitionManifestError.ioError(path: url.path, errno: err)
      }
      guard (st.st_mode & S_IFMT) == S_IFDIR else {
        Darwin.close(fd)
        throw FirmwareAcquisitionManifestError.nonRegularFile(url.path)
      }
      guard st.st_uid == expectedOwner else {
        Darwin.close(fd)
        throw FirmwareAcquisitionManifestError.unexpectedOwner(
          path: url.path,
          expected: expectedOwner,
          actual: st.st_uid
        )
      }
      let mode = UInt16(st.st_mode & 0o7777)
      guard mode == 0o700 else {
        Darwin.close(fd)
        throw FirmwareAcquisitionManifestError.unsafeDirectoryPermissions(
          path: url.path,
          mode: mode
        )
      }
      return fd
    }

    static func validateRegularFileStat(
      _ st: stat,
      relativePath: String,
      expectedOwner: uid_t,
      expectedDevice: dev_t
    ) throws {
      let kind = st.st_mode & S_IFMT
      if kind == S_IFLNK {
        throw FirmwareAcquisitionManifestError.symlinkEncountered(relativePath)
      }
      guard kind == S_IFREG else {
        throw FirmwareAcquisitionManifestError.nonRegularFile(relativePath)
      }
      guard st.st_nlink == 1 else {
        throw FirmwareAcquisitionManifestError.hardlinkedFile(
          path: relativePath,
          linkCount: UInt64(st.st_nlink)
        )
      }
      guard st.st_uid == expectedOwner else {
        throw FirmwareAcquisitionManifestError.unexpectedOwner(
          path: relativePath,
          expected: expectedOwner,
          actual: st.st_uid
        )
      }
      guard st.st_dev == expectedDevice else {
        throw FirmwareAcquisitionManifestError.crossDeviceBoundary(relativePath)
      }
      let mode = UInt16(st.st_mode & 0o7777)
      guard mode == 0o600 else {
        throw FirmwareAcquisitionManifestError.unsafeFilePermissions(
          path: relativePath,
          mode: mode
        )
      }
    }

    static func readBoundedFileAndHash(
      fd: Int32,
      relativePath: String,
      maxBytes: UInt64
    ) throws -> (Data, String) {
      var data = Data()
      var hasher = SHA256()
      var buffer = [UInt8](repeating: 0, count: 65_536)
      var total: UInt64 = 0
      while true {
        let n = Darwin.read(fd, &buffer, buffer.count)
        if n == 0 {
          break
        }
        if n < 0 {
          if errno == EINTR { continue }
          throw FirmwareAcquisitionManifestError.ioError(path: relativePath, errno: errno)
        }
        total += UInt64(n)
        if total > maxBytes {
          throw FirmwareAcquisitionManifestError.manifestTooLarge(total)
        }
        data.append(contentsOf: buffer[0..<n])
        hasher.update(data: buffer[0..<n])
      }
      let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
      return (data, digest)
    }

    static func streamHashBoundedFile(
      fd: Int32,
      relativePath: String,
      maxBytes: UInt64
    ) throws -> (UInt64, String) {
      var hasher = SHA256()
      var buffer = [UInt8](repeating: 0, count: 262_144)
      var total: UInt64 = 0
      while true {
        let n = Darwin.read(fd, &buffer, buffer.count)
        if n == 0 {
          break
        }
        if n < 0 {
          if errno == EINTR { continue }
          throw FirmwareAcquisitionManifestError.ioError(path: relativePath, errno: errno)
        }
        total += UInt64(n)
        if total > maxBytes {
          throw FirmwareAcquisitionManifestError.sizeMismatch(
            path: relativePath,
            expected: maxBytes,
            actual: total
          )
        }
        hasher.update(data: buffer[0..<n])
      }
      let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
      return (total, digest)
    }

    static func readlinkString(at path: String) -> String? {
      var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
      let length = Darwin.readlink(path, &buffer, Int(PATH_MAX))
      guard length > 0 else { return nil }
      buffer[length] = 0
      let bytes = buffer[0..<length].map { UInt8(bitPattern: $0) }
      return String(decoding: bytes, as: UTF8.self)
    }

    static func realpathString(at path: String) -> String? {
      var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
      guard Darwin.realpath(path, &buffer) != nil else { return nil }
      let length = buffer.firstIndex(of: 0) ?? buffer.count
      let utf8Bytes = buffer[0..<length].map { UInt8(bitPattern: $0) }
      return String(decoding: utf8Bytes, as: UTF8.self)
    }

    static func pathsOverlap(_ lhs: URL, _ rhs: URL) -> Bool {
      let a = (realpathString(at: lhs.path) ?? lhs.standardizedFileURL.path)
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let b = (realpathString(at: rhs.path) ?? rhs.standardizedFileURL.path)
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      if a == b { return true }
      if a.isEmpty || b.isEmpty { return true }
      return a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }

    static func removeTreeDescriptorRelative(parentFD: Int32, name: String) {
      var st = stat()
      guard fstatat(parentFD, name, &st, AT_SYMLINK_NOFOLLOW) == 0 else { return }
      if (st.st_mode & S_IFMT) != S_IFDIR {
        _ = unlinkat(parentFD, name, 0)
        return
      }
      let dirFD = openat(parentFD, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      guard dirFD >= 0 else { return }
      let dupFD = dup(dirFD)
      if dupFD >= 0, let stream = fdopendir(dupFD) {
        var children: [String] = []
        while let ent = readdir(stream) {
          let child = withUnsafePointer(to: ent.pointee.d_name) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) {
              String(cString: $0)
            }
          }
          if child != "." && child != ".." {
            children.append(child)
          }
        }
        closedir(stream)
        for child in children {
          removeTreeDescriptorRelative(parentFD: dirFD, name: child)
        }
      } else if dupFD >= 0 {
        Darwin.close(dupFD)
      }
      Darwin.close(dirFD)
      _ = unlinkat(parentFD, name, AT_REMOVEDIR)
    }
  }
#endif
