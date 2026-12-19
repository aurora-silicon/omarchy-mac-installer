#if os(macOS)
  import Darwin
  import Foundation

  // MARK: - Board Families, Required Peripherals & Warnings

  public enum SwiftOfflineFirmwareBoardFamily: String, Codable, Equatable, Hashable, Sendable {
    case m1
    case m2
    case m3
    case m4
    case neo

    public static func infer(fromDeviceClass deviceClass: String) -> Self {
      let lower = deviceClass.lowercased()
      if lower == "j700ap" {
        return .neo
      }
      if lower.hasPrefix("j71") || lower.hasPrefix("j604") || lower.hasPrefix("j614")
        || lower.hasPrefix("j616") || lower.hasPrefix("j623") || lower.hasPrefix("j624")
        || lower.hasPrefix("j713") || lower.hasPrefix("j715")
      {
        return .m4
      }
      if lower.hasPrefix("j504") || lower.hasPrefix("j514") || lower.hasPrefix("j516")
        || lower.hasPrefix("j613") || lower.hasPrefix("j615") || lower.hasPrefix("j433")
        || lower.hasPrefix("j434")
      {
        return .m3
      }
      if lower.hasPrefix("j413") || lower.hasPrefix("j414") || lower.hasPrefix("j415")
        || lower.hasPrefix("j416") || lower.hasPrefix("j473") || lower.hasPrefix("j474")
        || lower.hasPrefix("j475") || lower.hasPrefix("j493")
      {
        return .m2
      }
      return .m1
    }
  }

  public enum SwiftNeoRequiredPeripheral: String, Codable, Equatable, Hashable, Sendable {
    case radio
    case touchID = "touch-id"
  }

  public struct SwiftOfflineFirmwareWarning: Equatable, Sendable {
    public enum Code: String, Equatable, Sendable {
      case installedMacOSWiFiUnreadable = "installed_macos_wifi_unreadable"
      case neoRadioOptionalUnavailable = "neo_radio_optional_unavailable"
      case neoWiFiPolicyOptionalUnavailable = "neo_wifi_policy_optional_unavailable"
      case neoTouchIDOptionalUnavailable = "neo_touch_id_optional_unavailable"
    }

    public let code: Code
    public let message: String

    public init(code: Code, message: String) {
      self.code = code
      self.message = message
    }
  }

  public enum NativeSwiftOfflineFirmwareError: Error, Equatable, Sendable {
    case invalidInputDescriptor(String)
    case wifiFirmwareFailed(String)
    case bluetoothFirmwareFailed(String)
    case multitouchFirmwareFailed(String)
    case cameraFirmwareFailed(String)
    case kernelFirmwareFailed(String)
    case neoALSCalibrationFailed(String)
    case neoRadioFirmwareFailed(String)
    case neoTouchIDFailed(String)
    case neoFirmwareIncomplete([String])
    case archiveEmissionFailed(String)
  }

  // MARK: - Pre-Acquired Symlink-Free Offline Input Descriptor

  /// Pre-acquired, bounded, symlink-free input descriptor consumed by Adapter B
  /// (`NativeSwiftOfflineFirmwareParser`). Contains ZERO live host probes, ZERO raw
  /// `/dev/rdisk` handles, and ZERO device-private root-key inputs (`MSRk-*`).
  public struct SwiftOfflineFirmwareInputDescriptor: Equatable, Sendable {
    public let deviceClass: String
    public let boardFamily: SwiftOfflineFirmwareBoardFamily
    public let requiredNeoPeripherals: Set<SwiftNeoRequiredPeripheral>

    /// Pre-acquired Recovery `usr/share/firmware` tree (`wifi/`, `bluetooth/`).
    public let recoveryFirmwareDirectory: URL
    /// Optional pre-acquired installed-macOS `/usr/share/firmware/wifi` tree.
    public let installedSystemWiFiDirectory: URL?
    /// Optional pre-acquired `fud_firmware/` directory (`j*/Multitouch.im4p`).
    public let fudFirmwareDirectory: URL?
    /// Optional pre-acquired Recovery root containing `usr/sbin` and/or `usr/libexec` camera daemons.
    public let recoveryCameraRoot: URL?
    /// Optional pre-acquired `kernelcache` IM4P/IMG4 file (or directory containing one).
    public let kernelcachePath: URL?

    /// Pre-acquired `ioreg -a -r -p IODeviceTree -n wlan -d 1` plist bytes (ignored on `j700ap`).
    public let wlanIORegPlist: Data?
    /// Signals that privileged acquisition failed to query the `wlan` IORegistry node.
    public let wlanIORegQueryFailed: Bool
    /// Pre-acquired ALS IORegistry plist bytes (`als` on M1–M4; `exbright` on `j700ap`).
    public let alsIORegPlist: Data?
    /// Optional pre-acquired factory-data directory containing ONLY allowlisted records
    /// (`HmCA*` on M1–M4; `seal-*`, `trustobject-*`, `BWC2-*` on Neo — never `MSRk-*`).
    public let factoryDataDirectory: URL?

    /// Optional pre-acquired pinned 25G83 Neo radio root (`IZUBA/`, `usr/share/firmware/bluetooth/`).
    public let neoRadioRoot: URL?
    /// Pre-acquired `/chosen` IORegistry plist bytes for Neo Bluetooth address.
    public let neoChosenIORegPlist: Data?
    /// Pre-acquired `arm-io` IORegistry plist bytes for Neo built-in Touch ID (`spi2`) check.
    public let neoArmIOIORegPlist: Data?
    /// Pre-acquired bounded regular-file copy of the `Apple_APFS_ISC` container for Neo Mesa FSC2 carving.
    public let neoISCContainerPath: URL?

    /// Policy pin configuration (defaults to `.pinned25G83`; tests may pass `.unpinnedSynthetic`).
    public let policyPinConfiguration: SwiftMT7932PolicyPinConfiguration
    /// Enforces symlink-free verification across all pre-acquired input directories before parsing.
    public let requireSymlinkFreeInputs: Bool
    /// Allows strictly-confined internal symlink aliases in Wi-Fi trees (e.g. raw Recovery/macOS layouts).
    /// Must be `false` when `requireSymlinkFreeInputs` is `true`.
    public let allowConfinedWiFiAliases: Bool

    public init(
      deviceClass: String,
      boardFamily: SwiftOfflineFirmwareBoardFamily? = nil,
      requiredNeoPeripherals: Set<SwiftNeoRequiredPeripheral> = [],
      recoveryFirmwareDirectory: URL,
      installedSystemWiFiDirectory: URL? = nil,
      fudFirmwareDirectory: URL? = nil,
      recoveryCameraRoot: URL? = nil,
      kernelcachePath: URL? = nil,
      wlanIORegPlist: Data? = nil,
      wlanIORegQueryFailed: Bool = false,
      alsIORegPlist: Data? = nil,
      factoryDataDirectory: URL? = nil,
      neoRadioRoot: URL? = nil,
      neoChosenIORegPlist: Data? = nil,
      neoArmIOIORegPlist: Data? = nil,
      neoISCContainerPath: URL? = nil,
      policyPinConfiguration: SwiftMT7932PolicyPinConfiguration = .pinned25G83,
      requireSymlinkFreeInputs: Bool = true,
      allowConfinedWiFiAliases: Bool = false
    ) {
      self.deviceClass = deviceClass
      self.boardFamily =
        boardFamily ?? SwiftOfflineFirmwareBoardFamily.infer(fromDeviceClass: deviceClass)
      self.requiredNeoPeripherals = requiredNeoPeripherals
      self.recoveryFirmwareDirectory = recoveryFirmwareDirectory
      self.installedSystemWiFiDirectory = installedSystemWiFiDirectory
      self.fudFirmwareDirectory = fudFirmwareDirectory
      self.recoveryCameraRoot = recoveryCameraRoot
      self.kernelcachePath = kernelcachePath
      self.wlanIORegPlist = wlanIORegPlist
      self.wlanIORegQueryFailed = wlanIORegQueryFailed
      self.alsIORegPlist = alsIORegPlist
      self.factoryDataDirectory = factoryDataDirectory
      self.neoRadioRoot = neoRadioRoot
      self.neoChosenIORegPlist = neoChosenIORegPlist
      self.neoArmIOIORegPlist = neoArmIOIORegPlist
      self.neoISCContainerPath = neoISCContainerPath
      self.policyPinConfiguration = policyPinConfiguration
      self.requireSymlinkFreeInputs = requireSymlinkFreeInputs
      self.allowConfinedWiFiAliases = allowConfinedWiFiAliases
    }

    public var isNeo: Bool {
      deviceClass == "j700ap"
    }

    public var machineShortName: String {
      deviceClass.hasSuffix("ap") ? String(deviceClass.dropLast(2)) : deviceClass
    }
  }

  public struct SwiftOfflineFirmwareParseResult: Equatable, Sendable {
    public let deviceClass: String
    public let boardFamily: SwiftOfflineFirmwareBoardFamily
    public let selectedWiFiSource: WiFiFirmwareSource
    public let broadcomBoard: String?
    public let outputs: SwiftFirmwareOutputArtifacts
    public let warnings: [SwiftOfflineFirmwareWarning]

    public init(
      deviceClass: String,
      boardFamily: SwiftOfflineFirmwareBoardFamily,
      selectedWiFiSource: WiFiFirmwareSource,
      broadcomBoard: String?,
      outputs: SwiftFirmwareOutputArtifacts,
      warnings: [SwiftOfflineFirmwareWarning]
    ) {
      self.deviceClass = deviceClass
      self.boardFamily = boardFamily
      self.selectedWiFiSource = selectedWiFiSource
      self.broadcomBoard = broadcomBoard
      self.outputs = outputs
      self.warnings = warnings
    }
  }

  // MARK: - Adapter B Orchestrator (Pure-Swift Offline Firmware Parser)

  /// Self-contained pure-Swift offline firmware parser (Adapter B) designed to plug
  /// cleanly behind Phase 5B's `OfflineFirmwareParsing` seam.
  ///
  /// Consumes pre-acquired bounded inputs, runs the target board's collectors
  /// (`M1`, `M2`, `M3`, `M4`/`J715`, `Neo`/`J700`), enforces exact required-vs-optional
  /// peripheral contracts, and emits the exact 5-artifact output contract into a `0700`
  /// output directory.
  public struct NativeSwiftOfflineFirmwareParser: Sendable {
    public init() {}

    public func parse(
      input: SwiftOfflineFirmwareInputDescriptor,
      outputDirectory: URL
    ) throws -> SwiftOfflineFirmwareParseResult {
      try validateDescriptor(input)

      var builder = SwiftFirmwareArchiveBuilder()
      var warnings: [SwiftOfflineFirmwareWarning] = []
      var fallbackEntries: [SwiftFallbackArchiveEntry] = []

      let allowAliases = !input.requireSymlinkFreeInputs && input.allowConfinedWiFiAliases

      // 1. Wi-Fi (Recovery + optional installed-macOS fallback per omarchy_wifi.py)
      let recoveryWiFiDir = input.recoveryFirmwareDirectory.appendingPathComponent(
        "wifi", isDirectory: true)
      let recoveryWiFiFiles: [(String, SwiftFirmwareFile)]
      do {
        recoveryWiFiFiles = try SwiftWiFiFirmwareParser.collect(
          from: recoveryWiFiDir,
          skipUpstreamC2: false,
          allowConfinedSymlinkAliases: allowAliases
        )
      } catch {
        throw NativeSwiftOfflineFirmwareError.wifiFirmwareFailed(
          "Recovery Wi-Fi firmware collection failed: \(error)"
        )
      }
      let recoveryWiFiMap = Dictionary(
        uniqueKeysWithValues: recoveryWiFiFiles.map { ($0.0, $0.1.data) })

      var broadcomBoard: String?
      var wifiSources: [[String: Data]] = [recoveryWiFiMap]
      var selectedWiFiFiles = recoveryWiFiFiles
      var selectedWiFiMap = recoveryWiFiMap
      var selectedWiFiSource: WiFiFirmwareSource = .recovery

      if !input.isNeo {
        if input.wlanIORegQueryFailed {
          throw NativeSwiftOfflineFirmwareError.wifiFirmwareFailed(
            "\(input.machineShortName): cannot read the device tree's wlan node"
          )
        }
        if let wlanPlist = input.wlanIORegPlist {
          do {
            broadcomBoard = try SwiftWiFiFirmwareParser.parseBroadcomBoard(
              fromIORegPlist: wlanPlist)
          } catch {
            throw NativeSwiftOfflineFirmwareError.wifiFirmwareFailed(
              "\(input.machineShortName): \(error)"
            )
          }
        }
        if let board = broadcomBoard, let systemWiFiDir = input.installedSystemWiFiDirectory {
          do {
            let systemFiles = try SwiftWiFiFirmwareParser.collect(
              from: systemWiFiDir,
              skipUpstreamC2: false,
              allowConfinedSymlinkAliases: allowAliases
            )
            let systemMap = Dictionary(uniqueKeysWithValues: systemFiles.map { ($0.0, $0.1.data) })
            wifiSources.append(systemMap)
            if SwiftWiFiFirmwareParser.selectWiFiSource(
              board: board,
              system: systemMap,
              recovery: recoveryWiFiMap
            ) == .system {
              selectedWiFiFiles = systemFiles
              selectedWiFiMap = systemMap
              selectedWiFiSource = .system
            }
          } catch {
            warnings.append(
              SwiftOfflineFirmwareWarning(
                code: .installedMacOSWiFiUnreadable,
                message: "Installed macOS Wi-Fi firmware unreadable: \(error)"
              )
            )
          }
        }
      }

      try addToBuilder(&builder, files: selectedWiFiFiles)

      // 2. Bluetooth (Recovery)
      let recoveryBTDir = input.recoveryFirmwareDirectory.appendingPathComponent(
        "bluetooth", isDirectory: true)
      let bluetoothFiles: [(String, SwiftFirmwareFile)]
      do {
        bluetoothFiles = try SwiftBluetoothFirmwareParser.collect(
          from: recoveryBTDir,
          allowConfinedSymlinks: allowAliases
        )
      } catch {
        throw NativeSwiftOfflineFirmwareError.bluetoothFirmwareFailed(
          "Bluetooth firmware collection failed: \(error)"
        )
      }
      let bluetoothMap = Dictionary(uniqueKeysWithValues: bluetoothFiles.map { ($0.0, $0.1.data) })
      try addToBuilder(&builder, files: bluetoothFiles)

      // 3. Broadcom radio requirement enforcement (omarchy_wifi.Radios.require)
      if !input.isNeo {
        do {
          try SwiftWiFiFirmwareParser.validateBroadcomRadios(
            machine: input.machineShortName,
            board: broadcomBoard,
            sources: wifiSources,
            selectedWiFi: selectedWiFiMap,
            bluetooth: bluetoothMap
          )
        } catch {
          throw NativeSwiftOfflineFirmwareError.wifiFirmwareFailed(
            "Wi-Fi firmware collection failed: \(error)"
          )
        }
      }

      // 4. Multitouch (fud_firmware, including C1FD, C1FE Neo trackpad, and C1FB Touch Bar)
      if let fudDir = input.fudFirmwareDirectory {
        let multitouchFiles: [(String, SwiftFirmwareFile)]
        do {
          multitouchFiles = try SwiftMultitouchFirmwareParser.collect(
            from: fudDir,
            allowConfinedSymlinks: allowAliases
          )
        } catch {
          throw NativeSwiftOfflineFirmwareError.multitouchFirmwareFailed(
            "Multitouch firmware collection failed: \(error)"
          )
        }
        try addToBuilder(&builder, files: multitouchFiles)
      }

      // 5. ISP Camera (all boards: appleh13camerad + appleh16camerad across usr/sbin + usr/libexec,
      //    with Phase 0 IMX958 2224_01XX / 2226_02XX and IMX558 1925_03XX decoupled from j700ap!)
      var foundCameraDaemons: [(name: String, url: URL)] = []
      if let cameraRoot = input.recoveryCameraRoot {
        let ispFiles: [(String, SwiftFirmwareFile)]
        do {
          ispFiles = try SwiftISPFirmwareParser.collect(from: cameraRoot)
          for daemonName in SwiftISPFirmwareParser.daemonNames {
            if let daemonURL = try SwiftISPFirmwareParser.findDaemon(
              recoveryRoot: cameraRoot,
              daemonName: daemonName
            ) {
              foundCameraDaemons.append((daemonName, daemonURL))
            }
          }
        } catch {
          throw NativeSwiftOfflineFirmwareError.cameraFirmwareFailed(
            "Camera firmware collection failed: \(error)"
          )
        }
        if input.isNeo {
          let collectedNames = Set(ispFiles.map(\.0))
          let requiredISP = Set(
            SwiftISPFirmwareParser.neoRequiredSensors.map { "apple/isp_\($0).dat" }
          )
          let missingISP = requiredISP.subtracting(collectedNames).sorted()
          if !missingISP.isEmpty {
            throw NativeSwiftOfflineFirmwareError.cameraFirmwareFailed(
              "MacBook Neo camera firmware is missing: " + missingISP.joined(separator: ", ")
            )
          }
        }
        try addToBuilder(&builder, files: ispFiles)
      } else if input.isNeo {
        let missingISP = SwiftISPFirmwareParser.neoRequiredSensors.map { "apple/isp_\($0).dat" }
          .sorted()
        throw NativeSwiftOfflineFirmwareError.cameraFirmwareFailed(
          "MacBook Neo camera firmware is missing: " + missingISP.joined(separator: ", ")
        )
      }

      // 6. Kernel / ASMedia
      if let kernelPath = input.kernelcachePath {
        let kernelFiles: [(String, SwiftFirmwareFile)]
        do {
          kernelFiles = try SwiftKernelFirmwareParser.collect(from: kernelPath)
        } catch {
          throw NativeSwiftOfflineFirmwareError.kernelFirmwareFailed(
            "Kernel firmware collection failed: \(error)"
          )
        }
        try addToBuilder(&builder, files: kernelFiles)
      }

      // 7. ALS (Neo exbright/LSCI vs non-Neo legacy als + HmCA*)
      var alsOutputFiles: [(String, SwiftFirmwareFile)] = []
      var neoRawLSCI: Data?
      if input.isNeo {
        guard let exbrightPlist = input.alsIORegPlist else {
          throw NativeSwiftOfflineFirmwareError.neoALSCalibrationFailed(
            "MacBook Neo ALS calibration collection failed: missing exbright IORegistry plist"
          )
        }
        do {
          let collected = try SwiftALSFirmwareParser.collectNeo(
            fromExbrightIORegPlist: exbrightPlist
          )
          alsOutputFiles = [(collected.file.name, collected.file)]
          neoRawLSCI = collected.rawLSCI
        } catch {
          throw NativeSwiftOfflineFirmwareError.neoALSCalibrationFailed(
            "MacBook Neo ALS calibration collection failed: \(error)"
          )
        }
      } else {
        do {
          alsOutputFiles = try SwiftALSFirmwareParser.collectLegacy(
            fromALSIORegPlist: input.alsIORegPlist,
            factoryDataDirectory: input.factoryDataDirectory
          )
        } catch {
          alsOutputFiles = []
        }
      }
      try addToBuilder(&builder, files: alsOutputFiles)

      // 8. Neo MT7932 radios + J7RP country policy (exact required vs optional rules)
      if input.isNeo {
        let radioRequired = input.requiredNeoPeripherals.contains(.radio)
        try collectNeoRadios(
          input: input,
          required: radioRequired,
          builder: &builder,
          warnings: &warnings
        )

        // 9. Neo Mesa Touch ID calibration (exact required vs optional rules, ZERO MSRk root keys)
        let touchIDRequired = input.requiredNeoPeripherals.contains(.touchID)
        try collectNeoTouchID(
          input: input,
          required: touchIDRequired,
          builder: &builder,
          warnings: &warnings
        )

        // 10. Neo firmware completeness verification (_validate_neo_firmware_package)
        try validateNeoFirmwareCompleteness(manifestLines: builder.manifestLines)
      }

      // 11. Assemble deterministic fallback archive entries (`asahi/all_firmware.tar.gz`)
      try collectFallbackArchiveEntries(
        input: input,
        selectedWiFiSource: selectedWiFiSource,
        cameraDaemons: foundCameraDaemons,
        alsFiles: alsOutputFiles,
        neoRawLSCI: neoRawLSCI,
        allowAliases: allowAliases,
        into: &fallbackEntries
      )

      // 12. Emit 5-artifact output contract into 0700 outputDirectory
      let artifacts: SwiftFirmwareOutputArtifacts
      do {
        artifacts = try builder.writeOutputContract(
          to: outputDirectory,
          fallbackEntries: fallbackEntries
        )
      } catch {
        throw NativeSwiftOfflineFirmwareError.archiveEmissionFailed("\(error)")
      }

      return SwiftOfflineFirmwareParseResult(
        deviceClass: input.deviceClass,
        boardFamily: input.boardFamily,
        selectedWiFiSource: selectedWiFiSource,
        broadcomBoard: broadcomBoard,
        outputs: artifacts,
        warnings: warnings
      )
    }

    // MARK: - Validation & Helpers

    private func validateDescriptor(_ input: SwiftOfflineFirmwareInputDescriptor) throws {
      let bytes = Array(input.deviceClass.utf8)
      guard (2...32).contains(bytes.count),
        bytes[0] >= UInt8(ascii: "a") && bytes[0] <= UInt8(ascii: "z"),
        bytes.allSatisfy({
          ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z"))
            || ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
        })
      else {
        throw NativeSwiftOfflineFirmwareError.invalidInputDescriptor(
          "invalid deviceClass: \(input.deviceClass)"
        )
      }

      if input.requireSymlinkFreeInputs {
        let requiredDirs: [URL] = [input.recoveryFirmwareDirectory]
        let optionalPaths: [URL?] = [
          input.installedSystemWiFiDirectory,
          input.fudFirmwareDirectory,
          input.recoveryCameraRoot,
          input.kernelcachePath,
          input.factoryDataDirectory,
          input.neoRadioRoot,
          input.neoISCContainerPath,
        ]
        for url in requiredDirs {
          do {
            try SwiftBoundedFileReader.ensureNoSymlinks(in: url)
          } catch {
            throw NativeSwiftOfflineFirmwareError.invalidInputDescriptor(
              "symlink-free check failed for \(url.path): \(error)"
            )
          }
        }
        for case let url? in optionalPaths {
          do {
            try SwiftBoundedFileReader.ensureNoSymlinks(in: url)
          } catch {
            throw NativeSwiftOfflineFirmwareError.invalidInputDescriptor(
              "symlink-free check failed for \(url.path): \(error)"
            )
          }
        }
      }
    }

    private func addToBuilder(
      _ builder: inout SwiftFirmwareArchiveBuilder,
      files: [(String, SwiftFirmwareFile)]
    ) throws {
      do {
        try builder.addFiles(files)
      } catch {
        throw NativeSwiftOfflineFirmwareError.archiveEmissionFailed("\(error)")
      }
    }

    private func collectNeoRadios(
      input: SwiftOfflineFirmwareInputDescriptor,
      required: Bool,
      builder: inout SwiftFirmwareArchiveBuilder,
      warnings: inout [SwiftOfflineFirmwareWarning]
    ) throws {
      do {
        guard let radioRoot = input.neoRadioRoot else {
          throw SwiftMT7932Error.missingInput("missing pre-acquired Neo 25G83 radio root")
        }
        guard let chosenPlist = input.neoChosenIORegPlist else {
          throw SwiftMT7932Error.invalidBluetoothAddress("missing pre-acquired /chosen plist")
        }

        let baseFiles = try SwiftMT7932FirmwareParser.collect(
          fromRoot: radioRoot,
          factoryDataDirectory: input.factoryDataDirectory,
          chosenPlistData: chosenPlist,
          includePolicy: false,
          policyPins: input.policyPinConfiguration
        )

        var policyFiles: [String: Data] = [:]
        var policyError: Error?
        do {
          let derived = try SwiftMT7932FirmwareParser.deriveCountryPolicy(
            fromRoot: radioRoot,
            pins: input.policyPinConfiguration
          )
          let missingBaseline = SwiftMT7932PolicyCompiler.requiredBaselinePolicies
            .map(\.path)
            .filter { derived[$0]?.isEmpty ?? true }
            .sorted()
          if !missingBaseline.isEmpty {
            throw SwiftMT7932Error.policyError(
              "missing required files: " + missingBaseline.joined(separator: ", ")
            )
          }
          policyFiles = derived
        } catch {
          policyError = error
        }

        var requiredNames = SwiftMT7932FirmwareParser.requiredBaseFirmwareNames
        if required {
          if let policyError {
            throw SwiftMT7932Error.policyError("Wi-Fi country policy: \(policyError)")
          }
          for item in SwiftMT7932PolicyCompiler.requiredBaselinePolicies {
            requiredNames.insert(item.path)
          }
        }

        var combined = baseFiles
        for (path, data) in policyFiles {
          combined[path] = data
        }
        let missing = requiredNames.filter { combined[$0]?.isEmpty ?? true }.sorted()
        if !missing.isEmpty {
          throw SwiftMT7932Error.missingInput(
            "missing required files: " + missing.joined(separator: ", ")
          )
        }

        if let policyError {
          warnings.append(
            SwiftOfflineFirmwareWarning(
              code: .neoWiFiPolicyOptionalUnavailable,
              message: "MacBook Neo Wi-Fi country policy unavailable: \(policyError)"
            )
          )
        }

        let sortedEntries = combined.keys.sorted().map { name in
          (name, SwiftFirmwareFile(name: name, data: combined[name]!))
        }
        try addToBuilder(&builder, files: sortedEntries)
      } catch let error as NativeSwiftOfflineFirmwareError {
        throw error
      } catch {
        if required {
          throw NativeSwiftOfflineFirmwareError.neoRadioFirmwareFailed(
            "MacBook Neo radio firmware collection failed: \(error)"
          )
        }
        warnings.append(
          SwiftOfflineFirmwareWarning(
            code: .neoRadioOptionalUnavailable,
            message: "MacBook Neo radio firmware unavailable: \(error)"
          )
        )
      }
    }

    private func collectNeoTouchID(
      input: SwiftOfflineFirmwareInputDescriptor,
      required: Bool,
      builder: inout SwiftFirmwareArchiveBuilder,
      warnings: inout [SwiftOfflineFirmwareWarning]
    ) throws {
      do {
        guard let armIOPlist = input.neoArmIOIORegPlist else {
          throw SwiftMesaError.invalidHardwareQuery("missing arm-io IORegistry plist")
        }
        let hasSensor = try SwiftMesaFirmwareParser.hasBuiltinSensor(
          fromArmIOIORegPlist: armIOPlist
        )
        if !hasSensor {
          return
        }
        guard let iscPath = input.neoISCContainerPath else {
          throw SwiftMesaError.containerError("missing pre-acquired ISC container image")
        }
        guard let factoryDir = input.factoryDataDirectory else {
          throw SwiftMesaError.invalidFactoryRecord("missing pre-acquired factory data directory")
        }
        let files = try SwiftMesaFirmwareParser.collect(
          iscContainerFile: iscPath,
          factoryDirectory: factoryDir
        )
        guard
          files.contains(where: {
            $0.0 == SwiftMesaFirmwareParser.firmwareName && !$0.1.data.isEmpty
          })
        else {
          throw SwiftMesaError.invalidCalibration("sensor is present but calibration is missing")
        }
        try addToBuilder(&builder, files: files)
      } catch let error as NativeSwiftOfflineFirmwareError {
        throw error
      } catch {
        if required {
          throw NativeSwiftOfflineFirmwareError.neoTouchIDFailed(
            "MacBook Neo Touch ID collection failed: \(error)"
          )
        }
        warnings.append(
          SwiftOfflineFirmwareWarning(
            code: .neoTouchIDOptionalUnavailable,
            message: "MacBook Neo Touch ID calibration unavailable: \(error)"
          )
        )
      }
    }

    private func validateNeoFirmwareCompleteness(manifestLines: [String]) throws {
      var names = Set<String>()
      for line in manifestLines {
        let parts = line.split(separator: " ")
        if parts.count >= 2 {
          names.insert(String(parts[1]))
        }
      }
      var required: Set<String> = [
        "apple/tpmtfw-j700.bin",
        SwiftALSFirmwareParser.neoFirmwareName,
      ]
      for sensor in SwiftISPFirmwareParser.neoRequiredSensors {
        required.insert("apple/isp_\(sensor).dat")
      }
      let missing = required.subtracting(names).sorted()
      if !missing.isEmpty {
        throw NativeSwiftOfflineFirmwareError.neoFirmwareIncomplete(missing)
      }
    }

    private func collectFallbackArchiveEntries(
      input: SwiftOfflineFirmwareInputDescriptor,
      selectedWiFiSource: WiFiFirmwareSource,
      cameraDaemons: [(name: String, url: URL)],
      alsFiles: [(String, SwiftFirmwareFile)],
      neoRawLSCI: Data?,
      allowAliases: Bool,
      into entries: inout [SwiftFallbackArchiveEntry]
    ) throws {
      if let fudDir = input.fudFirmwareDirectory {
        try appendDirectoryTree(
          from: fudDir,
          archivePrefix: "fud_firmware",
          skipTopLevel: [],
          allowAliases: allowAliases,
          into: &entries
        )
      }

      if selectedWiFiSource == .system, let systemWiFi = input.installedSystemWiFiDirectory {
        try appendDirectoryTree(
          from: input.recoveryFirmwareDirectory,
          archivePrefix: "firmware",
          skipTopLevel: ["wifi"],
          allowAliases: allowAliases,
          into: &entries
        )
        try appendDirectoryTree(
          from: systemWiFi,
          archivePrefix: "firmware/wifi",
          skipTopLevel: [],
          allowAliases: allowAliases,
          into: &entries
        )
      } else {
        try appendDirectoryTree(
          from: input.recoveryFirmwareDirectory,
          archivePrefix: "firmware",
          skipTopLevel: [],
          allowAliases: allowAliases,
          into: &entries
        )
      }

      for (daemonName, daemonURL) in cameraDaemons {
        let data = try SwiftBoundedFileReader.readRegularFile(at: daemonURL, followSymlinks: false)
        entries.append(SwiftFallbackArchiveEntry(path: daemonName, data: data))
      }

      for (name, file) in alsFiles {
        entries.append(SwiftFallbackArchiveEntry(path: name, data: file.data))
      }

      // Preserve only allowlisted raw ALS HmCA* factory files (NEVER MSRk-* root keys!).
      if !input.isNeo, let factoryDir = input.factoryDataDirectory {
        for (_, hmca) in SwiftALSFirmwareParser.collectRawHmCA(from: factoryDir) {
          let fileName = (hmca.name as NSString).lastPathComponent
          entries.append(
            SwiftFallbackArchiveEntry(
              path: "com.apple.factorydata/\(fileName)",
              data: hmca.data
            )
          )
        }
      }

      if let neoRawLSCI {
        entries.append(SwiftFallbackArchiveEntry(path: "j700-exbright-LSCI.bin", data: neoRawLSCI))
      }
    }

    private func appendDirectoryTree(
      from root: URL,
      archivePrefix: String,
      skipTopLevel: Set<String>,
      allowAliases: Bool,
      into entries: inout [SwiftFallbackArchiveEntry]
    ) throws {
      let resolvedRoot = try SwiftBoundedFileReader.realpathURL(of: root)
      func walk(_ directory: URL, relPrefix: String, isTopLevel: Bool) throws {
        let children: [String]
        do {
          children = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        } catch {
          throw NativeSwiftOfflineFirmwareError.archiveEmissionFailed(
            "cannot list fallback source \(directory.path): \(error)"
          )
        }
        for name in children {
          if isTopLevel && skipTopLevel.contains(name) {
            continue
          }
          // Defense-in-depth: never archive device-private MSRk records into fallback tarballs.
          if name.hasPrefix("MSRk-") {
            continue
          }
          let child = directory.appendingPathComponent(name)
          let memberPath = "\(relPrefix)/\(name)"
          var lst = stat()
          guard lstat(child.path, &lst) == 0 else { continue }
          let fmt = lst.st_mode & S_IFMT
          if fmt == S_IFDIR {
            try walk(child, relPrefix: memberPath, isTopLevel: false)
          } else if fmt == S_IFREG {
            let data = try SwiftBoundedFileReader.readRegularFile(at: child, followSymlinks: false)
            entries.append(SwiftFallbackArchiveEntry(path: memberPath, data: data))
          } else if fmt == S_IFLNK && allowAliases {
            // Preserve only confined relative symlink targets.
            var linkBuf = [CChar](repeating: 0, count: Int(PATH_MAX))
            let count = readlink(child.path, &linkBuf, linkBuf.count - 1)
            guard count > 0 else { continue }
            linkBuf[count] = 0
            let target = SwiftBoundedFileReader.decodeCStringBuffer(linkBuf, length: count)
            try SwiftArchivePathValidator.validateConfinedSymlink(
              memberPath: memberPath,
              target: target
            )
            // Verify target does not escape resolvedRoot.
            _ = try SwiftBoundedFileReader.resolveConfined(child, within: resolvedRoot)
            entries.append(SwiftFallbackArchiveEntry(path: memberPath, symlinkTarget: target))
          }
        }
      }
      try walk(resolvedRoot, relPrefix: archivePrefix, isTopLevel: true)
    }
  }
#endif
