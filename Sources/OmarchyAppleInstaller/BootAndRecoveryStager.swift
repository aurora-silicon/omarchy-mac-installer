#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import RecoveryAccountCore

  /// Errors raised by `BootAndRecoveryStager` during Stage 1 construction,
  /// per-board ESP layout selection/application, in-session `install.conf`
  /// staging, or fresh Recovery staging.
  public enum BootAndRecoveryStagingError: Error, Equatable, Sendable {
    case invalidUUID(String)
    case invalidStage2Path(String)
    case invalidProxyWindow(UInt32)
    case missingStackbotTail
    case invalidStage1ConfigBlock(String)
    case invalidMachOStage1(String)
    case invalidLegacyM1N1Input(String)
    case invalidCommonStage1Policy(String)
    case unsupportedBootStrategy(String)
    case invalidESPMemberPath(String)
    case missingRequiredESPMember(String)
    case unsafeESPPath(String)
    case recoveryStagingFailed(String)
    case installConfFailed(InSessionInstallConfError)
  }

  /// Recovery enrollment boot mode matching `omarchy_recovery.py` `BOOT_MODES`
  /// and `RecoveryInstallData.stage1Payload`.
  public enum RecoveryBootMode: String, Codable, Equatable, Sendable {
    case raw
    case macho

    public var stage1PayloadRelativePath: String {
      switch self {
      case .raw:
        return "raw/aura-raw.bin"
      case .macho:
        return "macho/aura-boot.macho"
      }
    }

    public var stage2ESPPath: String {
      switch self {
      case .raw:
        return AuraStage1Format.standardStage2Path
      case .macho:
        return AuraStage1Format.confinedStage2Path
      }
    }
  }

  /// Qualification policy carried in image metadata (`aurora_stage1`) gating
  /// use of the common raw Aurora Stage 1 (`esp/aurora/stage1.bin`).
  public struct CommonStage1Policy: Equatable, Sendable {
    public static let expectedKind = "common-raw-v1"

    public let kind: String
    public let qualifiedMachines: [String: [String]]

    public init(
      kind: String = CommonStage1Policy.expectedKind, qualifiedMachines: [String: [String]]
    ) {
      self.kind = kind
      self.qualifiedMachines = qualifiedMachines
    }

    public func isAllowed(deviceClass: String, osFirmware: String) throws -> Bool {
      guard kind == Self.expectedKind else {
        throw BootAndRecoveryStagingError.invalidCommonStage1Policy(
          "unsupported common Stage 1 policy kind"
        )
      }
      return qualifiedMachines[deviceClass]?.contains(osFirmware) ?? false
    }

    public static func parse(from rawObject: Any?) throws -> CommonStage1Policy? {
      guard let rawObject else { return nil }
      guard let dict = rawObject as? [String: Any],
        Set(dict.keys) == ["kind", "qualified_machines"],
        let kind = dict["kind"] as? String,
        kind == expectedKind,
        let rawMachines = dict["qualified_machines"] as? [String: Any]
      else {
        throw BootAndRecoveryStagingError.invalidCommonStage1Policy(
          "invalid common Stage 1 qualification contract"
        )
      }
      var qualified = [String: [String]]()
      for (machine, value) in rawMachines {
        guard let versions = value as? [String] else {
          throw BootAndRecoveryStagingError.invalidCommonStage1Policy(
            "invalid qualified Stage 1 firmware list for \(machine)"
          )
        }
        qualified[machine] = versions
      }
      return CommonStage1Policy(kind: kind, qualifiedMachines: qualified)
    }
  }

  /// Raw Aurora Stage 1 descriptor (board-specific or common raw).
  public struct AuroraBoardStage1Spec: Equatable, Sendable {
    public let member: String
    public let proxyWindowMs: UInt32
    public let osFirmware: String?
    public let macDescription: String

    public init(
      member: String,
      proxyWindowMs: UInt32,
      osFirmware: String?,
      macDescription: String
    ) {
      self.member = member
      self.proxyWindowMs = proxyWindowMs
      self.osFirmware = osFirmware
      self.macDescription = macDescription
    }
  }

  /// Confined Mach-O Stage 1 + confined Stage 2 selection for execute-window
  /// Apple Silicon chips (M4, A18 Pro, M5 and later).
  public struct ConfinedStage1Selection: Equatable, Sendable {
    public let stage1Member: String
    public let stage2Member: String

    public init(stage1Member: String, stage2Member: String) {
      self.stage1Member = stage1Member
      self.stage2Member = stage2Member
    }
  }

  /// Selected Stage 1 boot-object strategy covering all 4 supported paths.
  public enum Stage1BootStrategy: Equatable, Sendable {
    case confinedMachO(ConfinedStage1Selection)
    case commonAuroraRaw(AuroraBoardStage1Spec)
    case boardAuroraRaw(AuroraBoardStage1Spec)
    case legacyM1N1

    public var bootMode: RecoveryBootMode {
      switch self {
      case .confinedMachO:
        return .macho
      case .commonAuroraRaw, .boardAuroraRaw, .legacyM1N1:
        return .raw
      }
    }

    public var isCommonAuroraRaw: Bool {
      if case .commonAuroraRaw = self { return true }
      return false
    }

    public var confinedSelection: ConfinedStage1Selection? {
      if case .confinedMachO(let selection) = self { return selection }
      return nil
    }

    public var boardAuroraSpec: AuroraBoardStage1Spec? {
      switch self {
      case .boardAuroraRaw(let spec):
        return spec
      default:
        return nil
      }
    }
  }

  /// Exact port of `omarchy_asahi.py` Stage 1 strategy resolution, blank-config
  /// Aurora Stage 1 fill, `.28/m1n1.py` + `.28/osinstall.py` legacy chainload
  /// appends, J613/common Aurora raw, and confined Mach-O (delegating Mach-O
  /// validation/expansion/retargeting to `RecoveryAccountCore.AuraStage1`).
  public enum Stage1BootObjectBuilder {
    public static let espSourcePrefix = "esp"
    public static let standardStage2Member = "esp/m1n1/boot.bin"
    public static let commonStage1Member = "esp/aurora/stage1.bin"
    public static let machoStage1Member = "esp/aurora/stage1.macho"
    public static let maxConfinedStage2Bytes = Int(ExecuteWindow.auraSlot)  // 16 MiB
    public static let maxProxyWindowMs: UInt32 = 99_999
    public static let placeholderUUID = "00000000-0000-0000-0000-000000000000"

    static let stage1Magic = Data("AURORA-S1-CFG01\0".utf8)
    static let stackbotTail = Data("STACKBOT".utf8)
    static let stage1BodyBytes = 4 + 4 + 40 + 192  // 240 bytes
    static let stage1BlockBytes = 16 + stage1BodyBytes + 4  // 260 bytes
    static let fdtMagic: [UInt8] = [0xD0, 0x0D, 0xFE, 0xED]
    static let fdtMinimumHeaderBytes = 40

    private static let canonicalLowercaseUUIDPattern =
      #"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$"#

    public static let commonStage1 = AuroraBoardStage1Spec(
      member: commonStage1Member,
      proxyWindowMs: 0,
      osFirmware: nil,
      macDescription: "all admitted Apple Silicon Macs"
    )

    public static let boardStage1Table: [String: AuroraBoardStage1Spec] = [
      "j613ap": AuroraBoardStage1Spec(
        member: "esp/aurora/stage1-j613.bin",
        proxyWindowMs: 0,
        osFirmware: "26.6.2",
        macDescription: "a 13-inch M3 MacBook Air on macOS 26.6.2"
      )
    ]

    public static let preMachOStage1Table: [String: AuroraBoardStage1Spec] = [
      "j700ap": AuroraBoardStage1Spec(
        member: "esp/aurora/stage1-j700.bin",
        proxyWindowMs: 5_000,
        osFirmware: nil,
        macDescription: "the MacBook Neo"
      )
    ]

    public static let preMachOStage2Table: [String: String] = [
      "j700ap": "esp/m1n1/boot-j700.bin"
    ]

    /// Selects which of the 4 Stage 1 boot-object paths applies to this Mac,
    /// chip ID, OS firmware, and payload ESP member set.
    public static func resolveStrategy(
      deviceClass: String,
      chipID: UInt64?,
      osFirmware: String,
      espMembers: [String],
      commonStage1Policy: CommonStage1Policy? = nil,
      nativeRecoveryGUI: Bool = true
    ) throws -> Stage1BootStrategy {
      let memberSet = Set(espMembers)
      let policyAllowed =
        try commonStage1Policy?.isAllowed(deviceClass: deviceClass, osFirmware: osFirmware) ?? false
      let commonAllowed = memberSet.contains(commonStage1Member) && policyAllowed

      let confined = try resolveConfinedStage1(
        deviceClass: deviceClass,
        chipID: chipID,
        members: memberSet
      )
      if let confined {
        guard !commonAllowed else {
          throw BootAndRecoveryStagingError.unsupportedBootStrategy(
            "an M4, A18 Pro or later Mac never boots the raw common Stage 1"
          )
        }
        guard nativeRecoveryGUI else {
          throw BootAndRecoveryStagingError.unsupportedBootStrategy(
            "an M4, A18 Pro or later Mac needs the native Recovery"
          )
        }
        return .confinedMachO(confined)
      }

      if commonAllowed {
        guard memberSet.contains(standardStage2Member) else {
          throw BootAndRecoveryStagingError.missingRequiredESPMember(standardStage2Member)
        }
        return .commonAuroraRaw(commonStage1)
      }

      if let board = resolveBoardStage1(
        deviceClass: deviceClass,
        osFirmware: osFirmware,
        members: memberSet
      ) {
        guard memberSet.contains(board.member) else {
          throw BootAndRecoveryStagingError.missingRequiredESPMember(board.member)
        }
        return .boardAuroraRaw(board)
      }

      return .legacyM1N1
    }

    public static func resolveBoardStage1(
      deviceClass: String,
      osFirmware: String,
      members: Set<String>
    ) -> AuroraBoardStage1Spec? {
      var candidate = boardStage1Table[deviceClass]
      if candidate == nil, !members.contains(machoStage1Member) {
        candidate = preMachOStage1Table[deviceClass]
      }
      guard let board = candidate else { return nil }
      if let requiredFirmware = board.osFirmware, requiredFirmware != osFirmware {
        return nil
      }
      return board
    }

    public static func resolveConfinedStage1(
      deviceClass: String,
      chipID: UInt64?,
      members: Set<String>
    ) throws -> ConfinedStage1Selection? {
      let preMachO = preMachOStage1Table[deviceClass]
      let usesWindow = chipID.map { AuraStage1Format.usesExecuteWindow(chipID: $0) } ?? false
      if boardStage1Table[deviceClass] != nil || !usesWindow {
        if let preMachO, members.contains(machoStage1Member) {
          throw BootAndRecoveryStagingError.unsupportedBootStrategy(
            "\(preMachO.macDescription) boots \(machoStage1Member), but its chip was not read as one with an execute window"
          )
        }
        return nil
      }
      guard members.contains(machoStage1Member) else {
        if preMachO != nil {
          return nil
        }
        throw BootAndRecoveryStagingError.missingRequiredESPMember(machoStage1Member)
      }
      let board =
        deviceClass.hasSuffix("ap") ? String(deviceClass.dropLast(2)) : deviceClass
      let boardSpecificStage2 = "\(espSourcePrefix)/m1n1/boot-ctxr-\(board).bin"
      let sharedStage2 = "\(espSourcePrefix)/\(AuraStage1Format.confinedStage2Path)"
      let stage2Member: String
      if members.contains(boardSpecificStage2) {
        stage2Member = boardSpecificStage2
      } else if members.contains(sharedStage2) {
        stage2Member = sharedStage2
      } else {
        throw BootAndRecoveryStagingError.missingRequiredESPMember(sharedStage2)
      }
      return ConfinedStage1Selection(
        stage1Member: machoStage1Member,
        stage2Member: stage2Member
      )
    }

    // MARK: - Path 1 & 3: Blank-Config Aurora Raw Stage 1 Fill (Common & Board-Specific)

    /// Fills an Aurora raw Stage 1 image's single version-1 config block in
    /// place (`omarchy_asahi.py:742-790`), preserving length and `STACKBOT`
    /// tail while enforcing proxy window (`0...99_999 ms`) and boundary checks.
    public static func fillAuroraStage1(
      image: Data,
      espUUID: String,
      stage2Path: String,
      proxyWindowMs: UInt32
    ) throws -> Data {
      guard image.count >= stackbotTail.count,
        image.suffix(stackbotTail.count) == stackbotTail
      else {
        throw BootAndRecoveryStagingError.missingStackbotTail
      }
      let filled = try fillStage1ConfigBlock(
        in: image,
        espUUID: espUUID,
        stage2Path: stage2Path,
        proxyWindowMs: proxyWindowMs,
        allowedRange: 0..<(image.count - stackbotTail.count)
      )
      do {
        let parsed = try Stage1Configuration.read(filled)
        guard parsed.espUUID == espUUID, parsed.stage2Path == stage2Path else {
          throw BootAndRecoveryStagingError.invalidStage1ConfigBlock(
            "Stage 1 config readback did not match written values"
          )
        }
      } catch let error as BootAndRecoveryStagingError {
        throw error
      } catch {
        throw BootAndRecoveryStagingError.invalidStage1ConfigBlock(
          "Stage 1 config verification failed: \(error.localizedDescription)"
        )
      }
      return filled
    }

    /// Pre-mutation dry-run check for a raw Aurora Stage 1 image using the
    /// placeholder UUID (`omarchy_asahi.py:880-887`).
    public static func validateRawAuroraStage1(
      image: Data,
      nextObject: String = AuraStage1Format.standardStage2Path,
      proxyWindowMs: UInt32
    ) throws {
      _ = try fillAuroraStage1(
        image: image,
        espUUID: placeholderUUID,
        stage2Path: nextObject,
        proxyWindowMs: proxyWindowMs
      )
    }

    // MARK: - Path 2: Legacy m1n1 Chainload Appends

    /// Builds a legacy `m1n1` boot object matching `.28/osinstall.py:181-202`
    /// and `.28/m1n1.py:3-11`, appending `chosen.asahi,efi-system-partition=...`,
    /// `chainload=...`, optional extra config variables, optional Flattened
    /// Device Trees (`0xD00DFEED`), and optional `u-boot.bin` payload.
    public static func buildLegacyM1N1BootObject(
      baseImage: Data,
      efiPartitionUUID: String?,
      nextObject: String?,
      extraVariables: [String] = [],
      dtbs: [Data] = [],
      uBoot: Data? = nil,
      requireStackbotTail: Bool = false
    ) throws -> Data {
      guard !baseImage.isEmpty else {
        throw BootAndRecoveryStagingError.invalidLegacyM1N1Input("base m1n1 image is empty")
      }
      if requireStackbotTail {
        guard baseImage.count >= stackbotTail.count,
          baseImage.suffix(stackbotTail.count) == stackbotTail
        else {
          throw BootAndRecoveryStagingError.missingStackbotTail
        }
      }

      var variables = [String]()
      var normalizedESP: String?
      if let efiPartitionUUID {
        let lower = efiPartitionUUID.lowercased()
        guard lower.range(of: canonicalLowercaseUUIDPattern, options: .regularExpression) != nil,
          lower != placeholderUUID
        else {
          throw BootAndRecoveryStagingError.invalidUUID(efiPartitionUUID)
        }
        normalizedESP = lower
        variables.append("chosen.asahi,efi-system-partition=\(lower)")
      }

      if let nextObject {
        guard let esp = normalizedESP else {
          throw BootAndRecoveryStagingError.invalidLegacyM1N1Input(
            "chainload nextObject requires an EFI partition UUID"
          )
        }
        try validateStage2Path(nextObject)
        variables.append("chainload=\(esp);\(nextObject)")
      }

      for variable in extraVariables {
        guard !variable.isEmpty,
          variable.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F })
        else {
          throw BootAndRecoveryStagingError.invalidLegacyM1N1Input(
            "m1n1 variable contains non-ASCII or control characters"
          )
        }
        variables.append(variable)
      }

      for (index, dtb) in dtbs.enumerated() {
        guard dtb.count >= fdtMinimumHeaderBytes,
          Array(dtb.prefix(fdtMagic.count)) == fdtMagic
        else {
          throw BootAndRecoveryStagingError.invalidLegacyM1N1Input(
            "DTB payload #\(index) lacks valid FDT magic"
          )
        }
      }

      if let uBoot, uBoot.isEmpty {
        throw BootAndRecoveryStagingError.invalidLegacyM1N1Input("u-boot payload is empty")
      }

      var output = Data(capacity: baseImage.count + 256)
      output.append(baseImage)
      for variable in variables {
        output.append(contentsOf: variable.utf8)
        output.append(0x0A)  // '\n'
      }
      output.append(contentsOf: [0x00, 0x00, 0x00, 0x00])
      for dtb in dtbs {
        output.append(dtb)
      }
      if let uBoot {
        output.append(uBoot)
      }
      return output
    }

    /// Extracts ASCII config variables appended after `STACKBOT` up to the
    /// first NUL byte (`.28/m1n1.py:13-22`).
    public static func extractLegacyM1N1Variables(from bootObject: Data) -> [String]? {
      guard let range = bootObject.range(of: stackbotTail) else { return nil }
      let tail = bootObject[range.upperBound...]
      let region = tail.prefix { $0 != 0 }
      guard region.count < tail.count, region.allSatisfy({ $0 < 0x80 }) else { return nil }
      return String(decoding: region, as: UTF8.self)
        .split(separator: "\n")
        .map(String.init)
        .filter { !$0.isEmpty }
    }

    // MARK: - Path 4: Confined Mach-O Stage 1 (Delegating to AuraStage1)

    /// Validates that `image` is a valid Mach-O Stage 1 fileset boot object
    /// whose `__TEXT_EXEC` Recovery can expand for the execute window (delegating
    /// directly to `RecoveryAccountCore.MachOBootObject`), and fills its single
    /// config block inside `__TEXT_EXEC` in place.
    public static func fillMachOStage1(
      image: Data,
      espUUID: String,
      stage2Path: String = AuraStage1Format.confinedStage2Path
    ) throws -> Data {
      let textExecRange = try validatedMachOTextExecRange(image)
      let filled = try fillStage1ConfigBlock(
        in: image,
        espUUID: espUUID,
        stage2Path: stage2Path,
        proxyWindowMs: 0,
        allowedRange: textExecRange
      )
      do {
        try MachOBootObject.check(filled)
        let parsed = try Stage1Configuration.read(filled)
        guard parsed.espUUID == espUUID, parsed.stage2Path == stage2Path else {
          throw BootAndRecoveryStagingError.invalidMachOStage1(
            "Mach-O Stage 1 config readback mismatch"
          )
        }
      } catch let error as BootAndRecoveryStagingError {
        throw error
      } catch {
        throw BootAndRecoveryStagingError.invalidMachOStage1(error.localizedDescription)
      }
      return filled
    }

    /// Pre-mutation dry-run check for a Mach-O Stage 1 image (`omarchy_asahi.py:848-857`).
    public static func validateMachOStage1(image: Data) throws {
      _ = try fillMachOStage1(
        image: image,
        espUUID: placeholderUUID,
        stage2Path: AuraStage1Format.confinedStage2Path
      )
    }

    /// Retargets an already-filled Mach-O Stage 1 to a new Stage 2 path,
    /// delegating directly to `RecoveryAccountCore.Stage1Configuration.retargeted`
    /// and `MachOBootObject.check`.
    public static func retargetMachOStage1(image: Data, stage2Path: String) throws -> Data {
      try validateStage2Path(stage2Path)
      do {
        try MachOBootObject.check(image)
        let retargeted = try Stage1Configuration.retargeted(image, stage2Path: stage2Path)
        try MachOBootObject.check(retargeted)
        return retargeted
      } catch {
        throw BootAndRecoveryStagingError.invalidMachOStage1(error.localizedDescription)
      }
    }

    // MARK: - Internal Config Block Helpers

    private static func validatedMachOTextExecRange(_ image: Data) throws -> Range<Int> {
      let expanded: ExpandedMachOBootObject
      do {
        try MachOBootObject.check(image)
        expanded = try MachOBootObject.expandExecuteWindow(image)
      } catch {
        throw BootAndRecoveryStagingError.invalidMachOStage1(error.localizedDescription)
      }
      let targetCodeSize = ExecuteWindow.codeSize()
      guard targetCodeSize >= expanded.padding else {
        throw BootAndRecoveryStagingError.invalidMachOStage1("invalid __TEXT_EXEC expansion")
      }
      let originalCodeSize = Int(targetCodeSize - expanded.padding)
      let end = expanded.head.count
      let start = end - originalCodeSize
      guard start >= 0, end <= image.count, start < end else {
        throw BootAndRecoveryStagingError.invalidMachOStage1("__TEXT_EXEC range out of bounds")
      }
      return start..<end
    }

    private static func validateStage2Path(_ path: String) throws {
      guard !path.isEmpty else {
        throw BootAndRecoveryStagingError.invalidStage2Path(path)
      }
      guard path.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7F && $0 != 0x3B && $0 != 0x5C }) else {
        throw BootAndRecoveryStagingError.invalidStage2Path(path)
      }
      let components = path.split(separator: "/", omittingEmptySubsequences: false)
      guard components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) else {
        throw BootAndRecoveryStagingError.invalidStage2Path(path)
      }
      guard (";" + path).utf8.count < 192 else {
        throw BootAndRecoveryStagingError.invalidStage2Path(path)
      }
    }

    private static func fillStage1ConfigBlock(
      in image: Data,
      espUUID: String,
      stage2Path: String,
      proxyWindowMs: UInt32,
      allowedRange: Range<Int>
    ) throws -> Data {
      guard espUUID.range(of: canonicalLowercaseUUIDPattern, options: .regularExpression) != nil
      else {
        throw BootAndRecoveryStagingError.invalidUUID(espUUID)
      }
      try validateStage2Path(stage2Path)
      guard proxyWindowMs <= maxProxyWindowMs else {
        throw BootAndRecoveryStagingError.invalidProxyWindow(proxyWindowMs)
      }

      // Normalize indices to 0-based byte offsets.
      let normalized = Data(image)
      guard let firstRange = normalized.range(of: stage1Magic) else {
        throw BootAndRecoveryStagingError.invalidStage1ConfigBlock(
          "Aurora Stage 1 config block is missing"
        )
      }
      if normalized.range(of: stage1Magic, in: firstRange.upperBound..<normalized.endIndex) != nil {
        throw BootAndRecoveryStagingError.invalidStage1ConfigBlock(
          "Aurora Stage 1 config block must occur exactly once"
        )
      }
      let offset = firstRange.lowerBound
      guard offset >= allowedRange.lowerBound else {
        throw BootAndRecoveryStagingError.invalidStage1ConfigBlock(
          "Aurora Stage 1 config block precedes allowed image segment"
        )
      }
      guard offset + stage1BlockBytes <= allowedRange.upperBound else {
        throw BootAndRecoveryStagingError.invalidStage1ConfigBlock(
          "Aurora Stage 1 config block extends past allowed image boundary"
        )
      }

      let versionOffset = offset + stage1Magic.count
      let versionBytes = Array(normalized[versionOffset..<(versionOffset + 4)])
      let existingVersion =
        UInt32(versionBytes[0])
        | (UInt32(versionBytes[1]) << 8)
        | (UInt32(versionBytes[2]) << 16)
        | (UInt32(versionBytes[3]) << 24)
      guard existingVersion == 1 else {
        throw BootAndRecoveryStagingError.invalidStage1ConfigBlock(
          "unsupported Aurora Stage 1 config version \(existingVersion)"
        )
      }

      var body = Data(capacity: stage1BodyBytes)
      var versionLE = UInt32(1).littleEndian
      var windowLE = proxyWindowMs.littleEndian
      withUnsafeBytes(of: &versionLE) { body.append(contentsOf: $0) }
      withUnsafeBytes(of: &windowLE) { body.append(contentsOf: $0) }

      let uuidBytes = Array(espUUID.utf8)
      body.append(contentsOf: uuidBytes)
      body.append(contentsOf: [UInt8](repeating: 0, count: 40 - uuidBytes.count))

      let pathBytes = Array((";" + stage2Path).utf8)
      body.append(contentsOf: pathBytes)
      body.append(contentsOf: [UInt8](repeating: 0, count: 192 - pathBytes.count))

      var crcLE = StreamingCRC32.checksum(body).littleEndian
      var block = Data(capacity: stage1BlockBytes)
      block.append(stage1Magic)
      block.append(body)
      withUnsafeBytes(of: &crcLE) { block.append(contentsOf: $0) }

      var result = normalized
      result.replaceSubrange(offset..<(offset + stage1BlockBytes), with: block)
      return result
    }
  }

  // MARK: - Per-Board ESP Layout (Fixing #288)

  /// Computes and applies the exact per-board ESP file layout from an OS
  /// payload's `esp/` members, ensuring ONLY the board's required Stage 1 and
  /// Stage 2 boot payloads remain on the ESP (explicitly fixing #288 so
  /// `stage1-j700.bin` and other foreign board Stage 1 binaries are NEVER left
  /// on M1/M2 or unrelated ESPs).
  public enum ESPBoardLayout {
    private static let confinedStage2MemberPattern =
      #"^esp/m1n1/boot-ctxr(?:-[jk][0-9]+[a-z]*)?\.bin$"#
    private static let boardStage1MemberPattern =
      #"^esp/aurora/stage1-[a-z0-9-]+\.bin$"#

    /// Returns a map from payload member (`"esp/..."`) to destination ESP
    /// relative path (`"..."`); omitted members are excluded/deleted from the ESP.
    public static func plan(
      deviceClass: String,
      osFirmware: String? = nil,
      members: [String],
      strategy: Stage1BootStrategy
    ) throws -> [String: String] {
      let prefix = Stage1BootObjectBuilder.espSourcePrefix + "/"
      var uniqueMembers = Set<String>()
      for member in members {
        guard member.hasPrefix(prefix),
          uniqueMembers.insert(member).inserted
        else {
          throw BootAndRecoveryStagingError.invalidESPMemberPath(member)
        }
        let relative = String(member.dropFirst(prefix.count))
        let components = relative.split(separator: "/", omittingEmptySubsequences: false)
        guard !relative.isEmpty,
          !relative.contains("\\"),
          !relative.contains("\0"),
          components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." })
        else {
          throw BootAndRecoveryStagingError.invalidESPMemberPath(member)
        }
      }

      let isCommon = strategy.isCommonAuroraRaw
      let confined = strategy.confinedSelection
      let selectedBoardStage1 = strategy.boardAuroraSpec

      if isCommon {
        guard uniqueMembers.contains(Stage1BootObjectBuilder.standardStage2Member) else {
          throw BootAndRecoveryStagingError.missingRequiredESPMember(
            Stage1BootObjectBuilder.standardStage2Member
          )
        }
      }

      // Pre-Mach-O board-specific Stage 2 (e.g. esp/m1n1/boot-j700.bin on
      // pre-Mach-O Neo images) replaces m1n1/boot.bin ONLY on that board when
      // neither common raw nor confined Mach-O is active.
      let ownStage2: String?
      if isCommon || confined != nil
        || uniqueMembers.contains(Stage1BootObjectBuilder.machoStage1Member)
      {
        ownStage2 = nil
      } else {
        ownStage2 = Stage1BootObjectBuilder.preMachOStage2Table[deviceClass]
      }
      if let ownStage2, !uniqueMembers.contains(ownStage2) {
        throw BootAndRecoveryStagingError.missingRequiredESPMember(ownStage2)
      }

      let knownBoardStage1Members = Set(
        Stage1BootObjectBuilder.boardStage1Table.values.map(\.member)
          + Stage1BootObjectBuilder.preMachOStage1Table.values.map(\.member)
      )
      let preMachOStage2Members = Set(Stage1BootObjectBuilder.preMachOStage2Table.values)

      var layout = [String: String]()
      for member in uniqueMembers.sorted() {
        let relative = String(member.dropFirst(prefix.count))

        if let ownStage2, member == ownStage2 {
          layout[member] = AuraStage1Format.standardStage2Path
          continue
        }
        if let confined, member == confined.stage2Member {
          layout[member] = AuraStage1Format.confinedStage2Path
          continue
        }
        // Mach-O Stage 1 lives only in the enrolled boot object, never on ESP.
        if member == Stage1BootObjectBuilder.machoStage1Member {
          continue
        }
        // Drop any unselected confined Stage 2 variants.
        if member.range(of: confinedStage2MemberPattern, options: .regularExpression) != nil {
          continue
        }
        // Drop common raw Stage 1 unless common strategy was explicitly selected.
        if member == Stage1BootObjectBuilder.commonStage1Member {
          if isCommon {
            layout[member] = relative
          }
          continue
        }
        // Drop EVERY foreign/unselected board-specific Stage 1 binary (fixes #288:
        // stage1-j700.bin and stage1-j613.bin NEVER remain on M1/M2 or other ESPs).
        if knownBoardStage1Members.contains(member)
          || member.range(of: boardStage1MemberPattern, options: .regularExpression) != nil
        {
          if let selected = selectedBoardStage1, member == selected.member {
            // Double-check firmware gate if caller passed osFirmware.
            if let osFirmware, let required = selected.osFirmware, required != osFirmware {
              continue
            }
            layout[member] = relative
          }
          continue
        }
        // Drop foreign pre-Mach-O Stage 2 files (e.g. boot-j700.bin on M1/M2/M4).
        if preMachOStage2Members.contains(member) {
          continue
        }
        // Drop generic m1n1/boot.bin when replaced by a board-specific pre-Mach-O Stage 2.
        if ownStage2 != nil, member == Stage1BootObjectBuilder.standardStage2Member {
          continue
        }

        layout[member] = relative
      }
      return layout
    }

    /// Applies `layout` onto an already-extracted ESP root directory: renames
    /// remapped board Stage 2 files, deletes all unselected/dropped files
    /// (never following symlinks), prunes an empty `aurora/` directory if all
    /// Stage 1 binaries were dropped, and removes AppleDouble `._*` sidecars.
    public static func apply(
      layout: [String: String],
      allPayloadMembers: [String],
      to espRoot: URL
    ) throws {
      var rootStat = stat()
      guard lstat(espRoot.path, &rootStat) == 0,
        (rootStat.st_mode & S_IFMT) == S_IFDIR
      else {
        throw BootAndRecoveryStagingError.unsafeESPPath(espRoot.path)
      }

      let prefix = Stage1BootObjectBuilder.espSourcePrefix + "/"
      let installedTargets = Set(layout.values)
      let fm = FileManager.default

      for member in Set(allPayloadMembers).sorted() {
        guard member.hasPrefix(prefix) else {
          throw BootAndRecoveryStagingError.invalidESPMemberPath(member)
        }
        let copied = String(member.dropFirst(prefix.count))
        let target = layout[member]
        if target == copied { continue }

        let copiedURL = try safeChildURL(relative: copied, under: espRoot)
        if let target {
          var sourceStat = stat()
          guard lstat(copiedURL.path, &sourceStat) == 0,
            (sourceStat.st_mode & S_IFMT) == S_IFREG
          else {
            throw BootAndRecoveryStagingError.unsafeESPPath(copiedURL.path)
          }
          let targetURL = try safeChildURL(relative: target, under: espRoot)
          try fm.createDirectory(
            at: targetURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
          )
          guard rename(copiedURL.path, targetURL.path) == 0 else {
            throw BootAndRecoveryStagingError.unsafeESPPath(targetURL.path)
          }
        } else if !installedTargets.contains(copied) {
          var status = stat()
          if lstat(copiedURL.path, &status) == 0 {
            guard (status.st_mode & S_IFMT) == S_IFREG else {
              throw BootAndRecoveryStagingError.unsafeESPPath(copiedURL.path)
            }
            guard unlink(copiedURL.path) == 0 else {
              throw BootAndRecoveryStagingError.unsafeESPPath(copiedURL.path)
            }
          }
        }
      }

      // Prune empty `aurora` directory when all board Stage 1 files were removed.
      let auroraDir = espRoot.appendingPathComponent("aurora", isDirectory: true)
      var auroraStat = stat()
      if lstat(auroraDir.path, &auroraStat) == 0,
        (auroraStat.st_mode & S_IFMT) == S_IFDIR,
        let entries = try? fm.contentsOfDirectory(atPath: auroraDir.path),
        entries.isEmpty
      {
        _ = rmdir(auroraDir.path)
      }

      try RecoveryBundleInventory.removeAppleDoubleSidecars(under: espRoot)
    }

    private static func safeChildURL(relative: String, under root: URL) throws -> URL {
      let components = relative.split(separator: "/", omittingEmptySubsequences: false)
      guard !relative.isEmpty,
        components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("\0") })
      else {
        throw BootAndRecoveryStagingError.unsafeESPPath(relative)
      }
      var current = root
      for (index, component) in components.enumerated() {
        current.appendPathComponent(String(component))
        var status = stat()
        if lstat(current.path, &status) == 0 {
          if (status.st_mode & S_IFMT) == S_IFLNK {
            throw BootAndRecoveryStagingError.unsafeESPPath(current.path)
          }
          if index < components.count - 1, (status.st_mode & S_IFMT) != S_IFDIR {
            throw BootAndRecoveryStagingError.unsafeESPPath(current.path)
          }
        }
      }
      return current
    }
  }

  // MARK: - Fresh Single-Pass Recovery Staging & BootAndRecoveryStager

  /// Source owner bootstrap record embedded in `install-config.json` (matching
  /// `omarchy_recovery.source_bootstrap`).
  public struct RecoverySourceBootstrap: Codable, Equatable, Sendable {
    public let mode: String
    public let sourceSystemUUID: String
    public let sourceGroupUUID: String
    public let ownerUUIDs: [String]

    public init(
      mode: String = "source-volume-owner",
      sourceSystemUUID: String,
      sourceGroupUUID: String,
      ownerUUIDs: [String]
    ) {
      self.mode = mode
      self.sourceSystemUUID = sourceSystemUUID.uppercased()
      self.sourceGroupUUID = sourceGroupUUID.uppercased()
      self.ownerUUIDs = ownerUUIDs.map { $0.uppercased() }
    }
  }

  /// Target-bound `Aurora/Recovery/InstallData/install-config.json` (schema 2).
  public struct RecoveryInstallConfiguration: Codable, Equatable, Sendable {
    public let schema: Int
    public let volumeName: String
    public let systemUUID: String
    public let groupUUID: String
    public let prebootUUID: String
    public let espUUID: String
    public let bootMode: RecoveryBootMode
    public let stage2Path: String
    public let bootstrap: RecoverySourceBootstrap?
    /// Strictly derived from `CompiledHardwareCapabilityCeiling.allowsCustomBootArguments(for:)`,
    /// never from remote catalog data.
    public let allowCustomBootArguments: Bool

    public init(
      target: RecoveryAccountTarget,
      espUUID: String,
      bootMode: RecoveryBootMode,
      deviceIdentifier: String,
      bootstrap: RecoverySourceBootstrap? = nil
    ) throws {
      try target.validate()
      guard let canonicalESP = NativeRawPartitionWriter.canonicalUUID(espUUID, uppercase: true)
      else {
        throw BootAndRecoveryStagingError.invalidUUID(espUUID)
      }
      self.schema = 2
      self.volumeName = target.volumeName
      self.systemUUID = target.systemUUID
      self.groupUUID = target.groupUUID
      self.prebootUUID = target.prebootUUID
      self.espUUID = canonicalESP
      self.bootMode = bootMode
      self.stage2Path = bootMode.stage2ESPPath
      self.bootstrap = bootstrap
      self.allowCustomBootArguments = CompiledHardwareCapabilityCeiling.allowsCustomBootArguments(
        for: deviceIdentifier
      )
    }

    public func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(schema, forKey: .schema)
      try container.encode(volumeName, forKey: .volumeName)
      try container.encode(systemUUID, forKey: .systemUUID)
      try container.encode(groupUUID, forKey: .groupUUID)
      try container.encode(prebootUUID, forKey: .prebootUUID)
      try container.encode(espUUID, forKey: .espUUID)
      try container.encode(bootMode, forKey: .bootMode)
      try container.encode(stage2Path, forKey: .stage2Path)
      if let bootstrap {
        try container.encode(bootstrap, forKey: .bootstrap)
      } else {
        try container.encodeNil(forKey: .bootstrap)
      }
      try container.encode(allowCustomBootArguments, forKey: .allowCustomBootArguments)
    }

    private enum CodingKeys: String, CodingKey {
      case schema
      case volumeName
      case systemUUID
      case groupUUID
      case prebootUUID
      case espUUID
      case bootMode
      case stage2Path
      case bootstrap
      case allowCustomBootArguments
    }
  }

  /// Request to stage the native Recovery app, external `InstallData`, legacy
  /// launcher, `.IAPhysicalMedia`, and `/setup` in a single verified pass.
  public struct FreshRecoveryStagingRequest: Sendable {
    public let target: RecoveryAccountTarget
    public let espUUID: String
    public let deviceIdentifier: String
    public let bootMode: RecoveryBootMode
    public let systemVolumeURL: URL
    public let espMountURL: URL
    public let bootObjectURL: URL
    public let templateAppURL: URL
    public let templateManifestURL: URL?
    public let signingRequirement: String
    public let bootstrap: RecoverySourceBootstrap?
    public let walkOptions: RecoveryBundleInventory.WalkOptions

    public init(
      target: RecoveryAccountTarget,
      espUUID: String,
      deviceIdentifier: String,
      bootMode: RecoveryBootMode,
      systemVolumeURL: URL,
      espMountURL: URL,
      bootObjectURL: URL,
      templateAppURL: URL,
      templateManifestURL: URL? = nil,
      signingRequirement: String,
      bootstrap: RecoverySourceBootstrap? = nil,
      walkOptions: RecoveryBundleInventory.WalkOptions = .init()
    ) {
      self.target = target
      self.espUUID = espUUID
      self.deviceIdentifier = deviceIdentifier
      self.bootMode = bootMode
      self.systemVolumeURL = systemVolumeURL
      self.espMountURL = espMountURL
      self.bootObjectURL = bootObjectURL
      self.templateAppURL = templateAppURL
      self.templateManifestURL = templateManifestURL
      self.signingRequirement = signingRequirement
      self.bootstrap = bootstrap
      self.walkOptions = walkOptions
    }
  }

  /// Verified outputs produced by `BootAndRecoveryStager.stageFreshRecovery`.
  public struct FreshRecoveryStagingResult: Equatable, Sendable {
    public let inventory: RecoveryBundleInventory
    public let configuration: RecoveryInstallConfiguration
    public let stage1SHA256: SHA256Digest
    public let stage2SHA256: SHA256Digest
  }

  /// Coordinates all 4 Stage 1 boot-object paths, per-board ESP layout,
  /// in-session `omarchy/install.conf` staging, and single-pass fresh Recovery
  /// staging (verified by exact bundle inventory + helper-enforced signing
  /// identity + compiled capability ceilings).
  public final class BootAndRecoveryStager: @unchecked Sendable {
    public static let requiredVendorFirmware = [
      "vendorfw/firmware.tar",
      "vendorfw/firmware.cpio",
      "vendorfw/manifest.txt",
    ]
    public static let optionalVendorFirmware = "vendorfw/u-boot/asmedia/asm2214a-apple.bin"

    private let installConfWriter: InSessionInstallConfWriter
    private let signatureVerifier: any BundleCodeSigningVerifying

    public init(
      installConfWriter: InSessionInstallConfWriter = InSessionInstallConfWriter(),
      signatureVerifier: any BundleCodeSigningVerifying = LiveCodesignBundleVerifier()
    ) {
      self.installConfWriter = installConfWriter
      self.signatureVerifier = signatureVerifier
    }

    /// Writes `omarchy/install.conf` directly into the currently mounted ESP,
    /// enforcing replay prevention, descriptor-relative writes, `st_dev` checks,
    /// atomic rename, fsync, readback, and saved-but-unconfirmed semantics.
    public func stageInstallConf(
      _ conf: InstallConf,
      partitionIdentifier: String,
      mountedAt espRoot: URL,
      operation: EngineHandoffOperation = .install,
      nextAction: InstallerNextAction = .enterRecovery
    ) throws -> InstallConfHandoff {
      do {
        return try installConfWriter.write(
          conf,
          partitionIdentifier: partitionIdentifier,
          mountedAt: espRoot,
          operation: operation,
          nextAction: nextAction
        )
      } catch let error as InSessionInstallConfError {
        throw BootAndRecoveryStagingError.installConfFailed(error)
      }
    }

    /// Stages the native Recovery app + external `Aurora/Recovery/InstallData`
    /// + `.IAPhysicalMedia` + relative `step2.sh` + `/setup` launcher in one
    /// verified pass so `RecoveryAccountHandoff` can skip any redundant copy.
    public func stageFreshRecovery(
      _ request: FreshRecoveryStagingRequest
    ) throws -> FreshRecoveryStagingResult {
      let fm = FileManager.default
      let configuration = try RecoveryInstallConfiguration(
        target: request.target,
        espUUID: request.espUUID,
        bootMode: request.bootMode,
        deviceIdentifier: request.deviceIdentifier,
        bootstrap: request.bootstrap
      )

      // 1. Validate source template exact inventory + helper-enforced signature.
      let templateInventory: RecoveryBundleInventory
      do {
        templateInventory = try RecoveryBundleInventory.compute(
          for: request.templateAppURL,
          options: request.walkOptions
        )
      } catch {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "source Recovery template inventory invalid: \(error)"
        )
      }
      if let manifestURL = request.templateManifestURL {
        let manifestData = try AtomicProtectedFileWriter.readRegularFile(
          at: manifestURL,
          maximumBytes: 4 << 20
        )
        let expectedManifest: RecoveryBundleInventory
        do {
          expectedManifest = try RecoveryBundleInventory.decodeManifest(manifestData)
        } catch {
          throw BootAndRecoveryStagingError.recoveryStagingFailed(
            "source Recovery manifest invalid"
          )
        }
        guard expectedManifest == templateInventory else {
          throw BootAndRecoveryStagingError.recoveryStagingFailed(
            "source Recovery template differs from manifest"
          )
        }
      }
      do {
        try signatureVerifier.verifyBundle(
          at: request.templateAppURL,
          requirement: request.signingRequirement
        )
      } catch {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "source Recovery template failed signature verification"
        )
      }

      // 2. Read finalized per-install payloads (never embedded in the template).
      let stage1Bytes = try readBoundedPayload(at: request.bootObjectURL, maxBytes: 256 << 20)
      let stage2MaxBytes =
        request.bootMode == .macho ? Stage1BootObjectBuilder.maxConfinedStage2Bytes : (256 << 20)
      let stage2URL = request.espMountURL.appendingPathComponent(
        request.bootMode.stage2ESPPath,
        isDirectory: false
      )
      let stage2Bytes = try readBoundedPayload(at: stage2URL, maxBytes: stage2MaxBytes)
      var firmwareFiles = [String: Data]()
      for relative in Self.requiredVendorFirmware {
        let limit = relative.hasSuffix(".txt") ? (1 << 20) : (256 << 20)
        let bytes = try readBoundedPayload(
          at: request.espMountURL.appendingPathComponent(relative, isDirectory: false),
          maxBytes: limit
        )
        firmwareFiles[relative] = bytes
      }
      guard
        let manifestText = String(
          data: firmwareFiles["vendorfw/manifest.txt"] ?? Data(), encoding: .utf8),
        !manifestText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "finalized device firmware manifest is empty"
        )
      }
      let optionalFirmwareURL = request.espMountURL.appendingPathComponent(
        Self.optionalVendorFirmware,
        isDirectory: false
      )
      var optionalStat = stat()
      if lstat(optionalFirmwareURL.path, &optionalStat) == 0 {
        firmwareFiles[Self.optionalVendorFirmware] = try readBoundedPayload(
          at: optionalFirmwareURL,
          maxBytes: 16 << 20
        )
      }

      var payloadFiles: [String: Data] = [
        request.bootMode.stage1PayloadRelativePath: stage1Bytes,
        "raw/boot.bin": stage2Bytes,
      ]
      for (name, bytes) in firmwareFiles {
        payloadFiles[name] = bytes
      }

      // 3. Validate existing stub launch marker & legacy step2.sh paths.
      let system = request.systemVolumeURL
      let markerURL = system.appendingPathComponent(".IAPhysicalMedia")
      let markerBytes = try readBoundedPayload(at: markerURL, maxBytes: 65_536)
      guard
        var launchPlist = try PropertyListSerialization.propertyList(
          from: markerBytes,
          format: nil
        ) as? [String: Any]
      else {
        throw BootAndRecoveryStagingError.recoveryStagingFailed("invalid .IAPhysicalMedia plist")
      }
      launchPlist["AppName"] = InstallerProductIdentity.recoveryAppBundleName
      let updatedMarkerData = try PropertyListSerialization.data(
        fromPropertyList: launchPlist,
        format: .xml,
        options: 0
      )
      var markerStat = stat()
      guard lstat(markerURL.path, &markerStat) == 0 else {
        throw BootAndRecoveryStagingError.recoveryStagingFailed("missing .IAPhysicalMedia")
      }
      let markerMode = mode_t(markerStat.st_mode & 0o777)

      let legacyStep2URL = system.appendingPathComponent(
        "Finish Installation.app/Contents/Resources/step2.sh"
      )
      let originalStep2Bytes = try readBoundedPayload(at: legacyStep2URL, maxBytes: 1 << 20)
      let relativeLauncher =
        Data(
          """
          #!/bin/sh
          set -eu
          resources=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
          exec "$resources/../../../\(InstallerProductIdentity.recoveryAppBundleName)/Contents/MacOS/OmarchyRecovery" "$@"
          """.utf8
        ) + Data([0x0A])

      // 4. Encode install-config.json & AuraPayloads/manifest.json.
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
      let configJSON = try encoder.encode(configuration) + Data([0x0A])
      let manifestJSON = try encodePayloadManifest(
        bootMode: request.bootMode,
        firmwareNames: firmwareFiles.keys.sorted(),
        payloadFiles: payloadFiles
      )

      // 5. Stage immutable app and external InstallData atomically into scratch.
      let destinationAppURL = system.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName,
        isDirectory: true
      )
      let installDataURL = try RecoveryInstallData.directory(system: system)
      let scratchURL = system.appendingPathComponent(
        ".omarchy-recovery-stage-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      try fm.createDirectory(
        at: scratchURL,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      defer { try? fm.removeItem(at: scratchURL) }

      let stagedAppURL = scratchURL.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName,
        isDirectory: true
      )
      try copyBundleWithoutAppleDouble(from: request.templateAppURL, to: stagedAppURL)
      try fm.setAttributes(
        [.posixPermissions: 0o755],
        ofItemAtPath: stagedAppURL.appendingPathComponent(
          RecoveryBundleInventory.executableRelativePath
        ).path
      )

      let stagedInventory: RecoveryBundleInventory
      do {
        stagedInventory = try RecoveryBundleInventory.compute(
          for: stagedAppURL,
          options: request.walkOptions
        )
      } catch {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "staged Recovery app inventory verification failed"
        )
      }
      guard stagedInventory == templateInventory else {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "staged Recovery app differs from approved template inventory"
        )
      }
      do {
        try signatureVerifier.verifyBundle(
          at: stagedAppURL,
          requirement: request.signingRequirement
        )
      } catch {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "staged Recovery app failed signature verification"
        )
      }
      try RecoveryFileTransaction.flushTree(stagedAppURL)

      let stagedDataURL = scratchURL.appendingPathComponent("InstallData", isDirectory: true)
      try fm.createDirectory(
        at: stagedDataURL,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      try AtomicProtectedFileWriter.write(
        configJSON,
        to: stagedDataURL.appendingPathComponent("install-config.json"),
        mode: 0o600
      )
      let payloadsRoot = stagedDataURL.appendingPathComponent("AuraPayloads", isDirectory: true)
      for (relativeName, bytes) in payloadFiles.sorted(by: { $0.key < $1.key }) {
        let outputURL = payloadsRoot.appendingPathComponent(relativeName)
        try fm.createDirectory(
          at: outputURL.deletingLastPathComponent(),
          withIntermediateDirectories: true,
          attributes: [.posixPermissions: 0o700]
        )
        try AtomicProtectedFileWriter.write(bytes, to: outputURL, mode: 0o600)
      }
      try AtomicProtectedFileWriter.write(
        manifestJSON,
        to: payloadsRoot.appendingPathComponent("manifest.json"),
        mode: 0o600
      )
      try RecoveryFileTransaction.flushTree(stagedDataURL)

      // 6. Write crash-resumable publication journal before exposing either root.
      let pendingURL = system.appendingPathComponent(".omarchy-recovery-publication.json")
      var pendingStat = stat()
      if lstat(pendingURL.path, &pendingStat) == 0,
        (pendingStat.st_mode & S_IFMT) == S_IFLNK
      {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "unsafe Recovery publication journal"
        )
      }
      struct PublicationJournal: Codable {
        let identityDigest: String
        let launcherBase64: String
        let markerBase64: String
        let markerMode: UInt16
      }
      let identitySeed =
        configJSON + manifestJSON + (try templateInventory.encodedManifestData())
      let expectedIdentityDigest = SHA256Digest(hashing: identitySeed).hexadecimal
      let journal: PublicationJournal
      if lstat(pendingURL.path, &pendingStat) == 0 {
        let existingBytes = try AtomicProtectedFileWriter.readRegularFile(
          at: pendingURL,
          maximumBytes: 128 << 10
        )
        guard
          let existing = try? JSONDecoder().decode(PublicationJournal.self, from: existingBytes),
          existing.identityDigest == expectedIdentityDigest
        else {
          throw BootAndRecoveryStagingError.recoveryStagingFailed(
            "interrupted Recovery publication belongs to another operation"
          )
        }
        journal = existing
      } else {
        journal = PublicationJournal(
          identityDigest: expectedIdentityDigest,
          launcherBase64: originalStep2Bytes.base64EncodedString(),
          markerBase64: markerBytes.base64EncodedString(),
          markerMode: UInt16(markerMode)
        )
      }
      let journalData = try encoder.encode(journal) + Data([0x0A])
      try AtomicProtectedFileWriter.write(journalData, to: pendingURL, mode: 0o600)

      // 7. Publish InstallData and App atomically, then update step2.sh + marker.
      let installDataParent = installDataURL.deletingLastPathComponent()
      try fm.createDirectory(
        at: installDataParent,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      if fm.fileExists(atPath: installDataURL.path) {
        try fm.removeItem(at: installDataURL)
      }
      try fm.moveItem(at: stagedDataURL, to: installDataURL)
      try RecoveryFileTransaction.flushDirectory(installDataParent)

      if fm.fileExists(atPath: destinationAppURL.path) {
        try fm.removeItem(at: destinationAppURL)
      }
      try fm.moveItem(at: stagedAppURL, to: destinationAppURL)
      try RecoveryFileTransaction.flushDirectory(system)

      do {
        try AtomicProtectedFileWriter.write(relativeLauncher, to: legacyStep2URL, mode: 0o755)
        try AtomicProtectedFileWriter.write(updatedMarkerData, to: markerURL, mode: markerMode)
      } catch {
        if let savedLauncher = Data(base64Encoded: journal.launcherBase64),
          let savedMarker = Data(base64Encoded: journal.markerBase64)
        {
          try? AtomicProtectedFileWriter.write(savedLauncher, to: legacyStep2URL, mode: 0o755)
          try? AtomicProtectedFileWriter.write(
            savedMarker,
            to: markerURL,
            mode: mode_t(journal.markerMode)
          )
        }
        throw error
      }
      _ = unlink(pendingURL.path)
      try RecoveryFileTransaction.flushDirectory(system)

      // Convenience /setup launcher for paired 1TR Terminal fallback.
      try? RecoveryAccountHandoff.writeManualSetupLauncher(in: system)

      return FreshRecoveryStagingResult(
        inventory: stagedInventory,
        configuration: configuration,
        stage1SHA256: SHA256Digest(hashing: stage1Bytes),
        stage2SHA256: SHA256Digest(hashing: stage2Bytes)
      )
    }

    // MARK: - Private Helpers

    private func readBoundedPayload(at url: URL, maxBytes: Int) throws -> Data {
      let bytes: Data
      do {
        bytes = try AtomicProtectedFileWriter.readRegularFile(at: url, maximumBytes: maxBytes)
      } catch {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "missing or unsafe payload \(url.lastPathComponent)"
        )
      }
      guard !bytes.isEmpty else {
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "empty payload \(url.lastPathComponent)"
        )
      }
      return bytes
    }

    private func encodePayloadManifest(
      bootMode: RecoveryBootMode,
      firmwareNames: [String],
      payloadFiles: [String: Data]
    ) throws -> Data {
      struct ModeEntry: Encodable {
        let espPath: String
      }
      struct PayloadManifest: Encodable {
        let schema = 2
        let defaultMode: String
        let nestedVirtualization = false
        let modes: [String: ModeEntry]
        let vendorFirmware: [String]
        let files: [String: RecoveryBundleFileIdentity]
      }
      var files = [String: RecoveryBundleFileIdentity]()
      for (name, bytes) in payloadFiles {
        files[name] = RecoveryBundleFileIdentity(
          sha256: SHA256Digest(hashing: bytes).hexadecimal,
          bytes: bytes.count
        )
      }
      let manifest = PayloadManifest(
        defaultMode: bootMode.rawValue,
        modes: [bootMode.rawValue: ModeEntry(espPath: bootMode.stage2ESPPath)],
        vendorFirmware: firmwareNames,
        files: files
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
      return try encoder.encode(manifest) + Data([0x0A])
    }

    private func copyBundleWithoutAppleDouble(from source: URL, to destination: URL) throws {
      let sourceFD = Darwin.open(
        source.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard sourceFD >= 0 else {
        throw BootAndRecoveryStagingError.recoveryStagingFailed("cannot open Recovery template")
      }
      try FileManager.default.createDirectory(
        at: destination,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o755]
      )
      try copyDirectoryDescriptor(
        sourceFD: sourceFD,
        relativePrefix: "",
        destinationRoot: destination
      )
    }

    private func copyDirectoryDescriptor(
      sourceFD: Int32,
      relativePrefix: String,
      destinationRoot: URL
    ) throws {
      guard let dir = fdopendir(sourceFD) else {
        Darwin.close(sourceFD)
        throw BootAndRecoveryStagingError.recoveryStagingFailed(
          "cannot enumerate template directory")
      }
      defer { closedir(dir) }

      var names = [String]()
      while let entry = readdir(dir) {
        let name = withUnsafePointer(to: entry.pointee.d_name) { ptr in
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
        var entryStat = stat()
        guard fstatat(sourceFD, name, &entryStat, AT_SYMLINK_NOFOLLOW) == 0 else {
          throw BootAndRecoveryStagingError.recoveryStagingFailed("unreadable template entry")
        }
        let fileType = entryStat.st_mode & S_IFMT
        let targetURL = destinationRoot.appendingPathComponent(relative)
        if fileType == S_IFDIR {
          let childFD = openat(
            sourceFD,
            name,
            O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
          )
          guard childFD >= 0 else {
            throw BootAndRecoveryStagingError.recoveryStagingFailed("unsafe template directory")
          }
          try FileManager.default.createDirectory(
            at: targetURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
          )
          try copyDirectoryDescriptor(
            sourceFD: childFD,
            relativePrefix: relative,
            destinationRoot: destinationRoot
          )
        } else if fileType == S_IFREG {
          let fileFD = openat(sourceFD, name, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
          guard fileFD >= 0 else {
            throw BootAndRecoveryStagingError.recoveryStagingFailed("unsafe template file")
          }
          defer { Darwin.close(fileFD) }
          var openedStat = stat()
          guard fstat(fileFD, &openedStat) == 0,
            (openedStat.st_mode & S_IFMT) == S_IFREG,
            openedStat.st_size >= 0,
            openedStat.st_size <= Int64(RecoveryBundleInventory.maxFileBytes)
          else {
            throw BootAndRecoveryStagingError.recoveryStagingFailed("invalid template file")
          }
          let bytes = try readFileDescriptor(
            fileFD,
            expectedSize: Int(openedStat.st_size)
          )
          if name.hasPrefix("._"), name.count > 2, name != "._..",
            bytes.count >= RecoveryBundleInventory.appleDoubleMagic.count,
            Array(bytes.prefix(RecoveryBundleInventory.appleDoubleMagic.count))
              == RecoveryBundleInventory.appleDoubleMagic
          {
            let companion = name == "._." ? "." : String(name.dropFirst(2))
            var compStat = stat()
            if fstatat(sourceFD, companion, &compStat, AT_SYMLINK_NOFOLLOW) == 0 {
              continue
            }
          }
          let mode: mode_t =
            relative == RecoveryBundleInventory.executableRelativePath ? 0o755 : 0o644
          try AtomicProtectedFileWriter.write(bytes, to: targetURL, mode: mode)
        } else {
          throw BootAndRecoveryStagingError.recoveryStagingFailed(
            "non-regular entry in Recovery template"
          )
        }
      }
    }

    private func readFileDescriptor(_ fd: Int32, expectedSize: Int) throws -> Data {
      if expectedSize == 0 { return Data() }
      var result = Data(capacity: expectedSize)
      var buffer = [UInt8](repeating: 0, count: min(65_536, expectedSize + 1))
      while true {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
          guard let base = raw.baseAddress else { return 0 }
          return Darwin.read(fd, base, raw.count)
        }
        if count < 0 {
          if errno == EINTR { continue }
          throw BootAndRecoveryStagingError.recoveryStagingFailed("template read failed")
        }
        if count == 0 { break }
        result.append(contentsOf: buffer.prefix(count))
        guard result.count <= expectedSize else {
          throw BootAndRecoveryStagingError.recoveryStagingFailed("template file grew")
        }
      }
      guard result.count == expectedSize else {
        throw BootAndRecoveryStagingError.recoveryStagingFailed("template file truncated")
      }
      return result
    }
  }
#endif
