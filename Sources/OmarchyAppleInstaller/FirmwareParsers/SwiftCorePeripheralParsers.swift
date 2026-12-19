#if os(macOS)
  import Darwin
  import Foundation

  /// Errors thrown by the core peripheral firmware parsers
  /// (Bluetooth, Wi-Fi, ISP Camera, Multitouch, Kernel/ASMedia, and ALS).
  public enum SwiftPeripheralParserError: Error, Equatable, Sendable {
    case wifiError(String)
    case ispError(String)
    case multitouchError(String)
    case kernelError(String)
    case asmediaError(String)
    case alsError(String)
    case bluetoothError(String)
  }

  // MARK: - Bluetooth (exact port of .28/asahi_firmware/bluetooth.py)

  public struct SwiftBluetoothChip: Equatable, Hashable, Sendable {
    public let chip: String
    public let stepping: String
    public let boardType: String
    public let vendor: String?

    public init(chip: String, stepping: String, boardType: String, vendor: String?) {
      self.chip = chip
      self.stepping = stepping
      self.boardType = boardType
      self.vendor = vendor
    }
  }

  public enum SwiftBluetoothFirmwareParser {
    public static let vendorMap: [String: String?] = [
      "AMKOR": "a",
      "MUR": "m",
      "USI": "u",
      "GEN": nil,
    ]
    public static let stripSuffixes = ["ES2"]
    public static let incompleteChips: Set<String> = [
      "4388|b0|apple,tokara",
      "4388|b0|apple,amami",
    ]

    public static func parseFilename(_ stem: String) -> SwiftBluetoothChip? {
      let parts = stem.split(separator: "_", omittingEmptySubsequences: false).map(String.init)
      guard !parts.isEmpty else { return nil }

      let first = parts[0].lowercased()
      guard let (chip, stepping) = parseChipAndStepping(first) else {
        return nil
      }

      guard let pcieOffset = parts.firstIndex(of: "PCIE") else {
        return nil
      }

      var btOffset = pcieOffset + 1
      guard btOffset < parts.count else { return nil }
      if parts[btOffset] == "macOS" {
        btOffset += 1
      }
      guard btOffset < parts.count else { return nil }
      if parts[btOffset] == "Willamette" {
        btOffset += 1
      }
      guard btOffset < parts.count else { return nil }

      var boardType = parts[btOffset]
      // Exact parity with Python `str.rstrip(i)` (character-set strip from right).
      for suffix in stripSuffixes {
        let stripChars = Set(suffix)
        while let last = boardType.last, stripChars.contains(last) {
          boardType.removeLast()
        }
      }
      boardType = "apple," + boardType.lowercased()

      var otpValues = Set<String?>()
      for (vendorKey, otpValue) in vendorMap {
        if parts.contains(vendorKey) {
          otpValues.insert(otpValue)
        }
      }
      guard otpValues.count == 1, let vendor = otpValues.first else {
        return nil
      }

      return SwiftBluetoothChip(
        chip: chip,
        stepping: stepping,
        boardType: boardType,
        vendor: vendor
      )
    }

    /// Scans `sourceDirectory` and emits deterministic sorted `(packagePath, SwiftFirmwareFile)` pairs.
    public static func collect(
      from sourceDirectory: URL,
      allowConfinedSymlinks: Bool = false,
      maxFiles: Int = 4096
    ) throws -> [(String, SwiftFirmwareFile)] {
      let resolvedRoot = try SwiftBoundedFileReader.realpathURL(of: sourceDirectory)
      let rawNames: [String]
      do {
        rawNames = try FileManager.default.contentsOfDirectory(atPath: resolvedRoot.path).sorted()
      } catch {
        throw SwiftPeripheralParserError.bluetoothError(
          "cannot list Bluetooth firmware directory: \(error)"
        )
      }
      guard rawNames.count <= maxFiles else {
        throw SwiftPeripheralParserError.bluetoothError("Bluetooth directory exceeds file limit")
      }

      var entries: [SwiftBluetoothChip: (bin: SwiftFirmwareFile?, ptb: SwiftFirmwareFile?)] = [:]

      for fname in rawNames {
        let (root, ext) = splitExtension(fname)
        let isBin: Bool
        if ext == ".bin" {
          isBin = true
        } else if ext == ".ptb" {
          isBin = false
        } else {
          continue
        }

        if root.contains("_DEV") {
          continue
        }

        guard let chip = parseFilename(root) else {
          continue
        }

        var slot = entries[chip] ?? (nil, nil)
        if isBin && slot.bin != nil {
          continue
        }
        if !isBin && slot.ptb != nil {
          continue
        }

        let candidate = resolvedRoot.appendingPathComponent(fname)
        let targetURL: URL
        if allowConfinedSymlinks {
          guard
            let resolved = try SwiftBoundedFileReader.resolveConfined(
              candidate,
              within: resolvedRoot
            )
          else {
            continue
          }
          targetURL = resolved
        } else {
          targetURL = candidate
        }

        let data = try SwiftBoundedFileReader.readRegularFile(
          at: targetURL,
          followSymlinks: false
        )
        let fw = SwiftFirmwareFile(name: fname, data: data)
        if isBin {
          slot.bin = fw
        } else {
          slot.ptb = fw
        }
        entries[chip] = slot
      }

      var output: [(String, SwiftFirmwareFile)] = []
      for (chip, pair) in entries {
        var base = "brcm/brcmbt\(chip.chip)\(chip.stepping)-\(chip.boardType)"
        if let vendor = chip.vendor {
          base += "-\(vendor)"
        }
        guard let bin = pair.bin else {
          continue
        }
        output.append((base + ".bin", bin))
        if let ptb = pair.ptb {
          output.append((base + ".ptb", ptb))
        }
      }
      return output.sorted(by: { $0.0 < $1.0 })
    }

    private static func parseChipAndStepping(_ token: String) -> (String, String)? {
      let chars = Array(token)
      // Fullmatch: bcm(43[0-9]{2})([a-z][0-9]) -> exact length 9
      guard chars.count == 9,
        chars[0] == "b", chars[1] == "c", chars[2] == "m",
        chars[3] == "4", chars[4] == "3",
        chars[5] >= "0" && chars[5] <= "9",
        chars[6] >= "0" && chars[6] <= "9",
        chars[7] >= "a" && chars[7] <= "z",
        chars[8] >= "0" && chars[8] <= "9"
      else {
        return nil
      }
      return (String(chars[3...6]), String(chars[7...8]))
    }

    private static func splitExtension(_ filename: String) -> (root: String, ext: String) {
      // Matches Python os.path.splitext behavior (leading dots are not extensions).
      let chars = Array(filename)
      guard let lastDot = chars.lastIndex(of: ".") else {
        return (filename, "")
      }
      let firstNonDot = chars.firstIndex(where: { $0 != "." })
      guard let firstNonDot, lastDot > firstNonDot else {
        return (filename, "")
      }
      return (String(chars[..<lastDot]), String(chars[lastDot...]))
    }
  }

  // MARK: - Wi-Fi (exact port of .28/asahi_firmware/wifi.py + omarchy_wifi.py)

  public enum WiFiFirmwareSource: String, Equatable, Sendable {
    case recovery
    case system
  }

  public enum SwiftWiFiFirmwareParser {
    public static let extMap: [String: String] = [
      "trx": "bin",
      "txt": "txt",
      "clmb": "clm_blob",
      "txcb": "txcap_blob",
      "sig": "sig",
    ]
    public static let dims = ["C", "s", "P", "M", "V", "m", "A"]
    public static let antennaSKUs = ["ID", "X0", "X2", "X3"]
    public static let upstreamSkippedDir = "C-4388__s-C2"
    public static let skippedChip = "4388c2"
    public static let broadcomWLANPrefix = Data("wlan-pcie,bcm".utf8)
    public static let broadcomPCIVendor: UInt32 = 0x14E4

    private final class TrieNode: Equatable {
      var this: SwiftFirmwareFile?
      var leaves: [String: TrieNode] = [:]

      static func == (lhs: TrieNode, rhs: TrieNode) -> Bool {
        lhs.this == rhs.this && lhs.leaves == rhs.leaves
      }
    }

    /// Walks a Wi-Fi firmware tree (`sourceDirectory`), applies trie pruning and NVRAM
    /// cleanup, and emits deterministic sorted `(packagePath, SwiftFirmwareFile)` pairs.
    public static func collect(
      from sourceDirectory: URL,
      skipUpstreamC2: Bool = false,
      allowConfinedSymlinkAliases: Bool = true,
      maxDepth: Int = 8,
      maxFiles: Int = 8192
    ) throws -> [(String, SwiftFirmwareFile)] {
      let resolvedRoot = try SwiftBoundedFileReader.realpathURL(of: sourceDirectory)
      let root = TrieNode()
      var visitedFiles = 0

      func walk(directory: URL, subpath: String, depth: Int) throws {
        guard depth <= maxDepth else {
          throw SwiftPeripheralParserError.wifiError("Wi-Fi directory nesting exceeds limit")
        }
        let entries: [String]
        do {
          entries = try FileManager.default.contentsOfDirectory(atPath: directory.path).sorted()
        } catch {
          throw SwiftPeripheralParserError.wifiError(
            "cannot list Wi-Fi directory \(directory.path): \(error)"
          )
        }

        var subdirs: [(URL, String)] = []
        var files: [String] = []

        for name in entries {
          let child = directory.appendingPathComponent(name)
          var lst = stat()
          guard lstat(child.path, &lst) == 0 else {
            throw SwiftPeripheralParserError.wifiError("cannot stat \(child.path)")
          }
          let fmt = lst.st_mode & S_IFMT
          if fmt == S_IFDIR {
            if name == "perf" || name == "assert" {
              continue
            }
            if skipUpstreamC2 && name == upstreamSkippedDir {
              continue
            }
            let nextSubpath = subpath == "." ? name : "\(subpath)/\(name)"
            subdirs.append((child, nextSubpath))
          } else if fmt == S_IFLNK {
            guard allowConfinedSymlinkAliases else {
              throw SwiftPeripheralParserError.wifiError(
                "symlink forbidden in Wi-Fi firmware tree: \(child.path)"
              )
            }
            files.append(name)
          } else if fmt == S_IFREG {
            files.append(name)
          }
        }

        for rawName in files {
          visitedFiles += 1
          guard visitedFiles <= maxFiles else {
            throw SwiftPeripheralParserError.wifiError("Wi-Fi firmware tree exceeds file limit")
          }
          guard let dotIdx = rawName.lastIndex(of: ".") else { continue }
          let candidateExt = String(rawName[rawName.index(after: dotIdx)...])
          guard extMap[candidateExt] != nil else { continue }
          if rawName.contains("_gen") { continue }

          let childURL = directory.appendingPathComponent(rawName)
          let relpath = subpath == "." ? rawName : "\(subpath)/\(rawName)"

          var lst = stat()
          guard lstat(childURL.path, &lst) == 0 else { continue }
          let fileURL: URL
          if (lst.st_mode & S_IFMT) == S_IFLNK {
            guard allowConfinedSymlinkAliases else {
              throw SwiftPeripheralParserError.wifiError(
                "symlink forbidden in Wi-Fi firmware tree: \(relpath)"
              )
            }
            guard
              let resolved = try SwiftBoundedFileReader.resolveConfined(
                childURL,
                within: resolvedRoot
              )
            else {
              // Confined dangling firmware alias (e.g. 25G83 C-4388__s-C2/aruba.trx -> paradise.trx).
              continue
            }
            fileURL = resolved
          } else {
            fileURL = childURL
          }

          let effectiveName = rawName.hasSuffix(".txt") ? rawName : ("P-" + rawName)
          let joined = subpath == "." ? effectiveName : "\(subpath)/\(effectiveName)"
          guard let extSplit = joined.lastIndex(of: ".") else {
            throw SwiftPeripheralParserError.wifiError("missing extension in \(joined)")
          }
          let idpath = String(joined[..<extSplit])
          let ext = String(joined[joined.index(after: extSplit)...])

          var props: [String: String] = [:]
          let normalizedTokens = idpath.replacingOccurrences(of: "/", with: "_").split(
            separator: "_"
          )
          for tokenSub in normalizedTokens {
            if tokenSub.isEmpty { continue }
            let token = String(tokenSub)
            guard let dashIdx = token.firstIndex(of: "-") else {
              throw SwiftPeripheralParserError.wifiError("malformed Wi-Fi token \(token)")
            }
            let k = String(token[..<dashIdx])
            let v = String(token[token.index(after: dashIdx)...])
            if k == "P", let antDash = v.firstIndex(of: "-") {
              props["P"] = String(v[..<antDash])
              props["A"] = String(v[v.index(after: antDash)...])
            } else {
              props[k] = v
            }
          }

          var ident = [ext]
          for dim in dims {
            if let value = props.removeValue(forKey: dim) {
              ident.append(value)
            }
          }
          guard props.isEmpty else {
            throw SwiftPeripheralParserError.wifiError(
              "unknown Wi-Fi property keys: \(props.keys.sorted().joined(separator: ","))"
            )
          }
          guard ident.count >= 3 else {
            throw SwiftPeripheralParserError.wifiError(
              "incomplete Wi-Fi firmware identifier for \(relpath)"
            )
          }

          var data = try SwiftBoundedFileReader.readRegularFile(at: fileURL, followSymlinks: false)
          if rawName.hasSuffix(".txt") {
            data = try processNVRAM(data)
          }

          var node = root
          for key in ident {
            if let existing = node.leaves[key] {
              node = existing
            } else {
              let created = TrieNode()
              node.leaves[key] = created
              node = created
            }
          }
          node.this = SwiftFirmwareFile(name: relpath, data: data)
        }

        for (subdirURL, nextSubpath) in subdirs {
          try walk(directory: subdirURL, subpath: nextSubpath, depth: depth + 1)
        }
      }

      try walk(directory: resolvedRoot, subpath: ".", depth: 0)
      prune(root, depth: 0)

      var results: [(String, SwiftFirmwareFile)] = []
      func collectFiles(_ node: TrieNode, ident: [String]) throws {
        if let file = node.this {
          guard ident.count >= 3, let mappedExt = extMap[ident[0]] else {
            throw SwiftPeripheralParserError.wifiError("invalid Wi-Fi trie leaf identifier")
          }
          let chip = ident[1]
          let rev = ident[2].lowercased()
          let rest = ident.dropFirst(3)
          let restSuffix = rest.isEmpty ? "" : "," + rest.joined(separator: "-")
          let filename = "brcm/brcmfmac\(chip)\(rev)-pcie.apple\(restSuffix).\(mappedExt)"
          results.append((filename, file))
        }
        for key in node.leaves.keys.sorted() {
          if let child = node.leaves[key] {
            try collectFiles(child, ident: ident + [key])
          }
        }
      }
      try collectFiles(root, ident: [])
      return results.sorted(by: { $0.0 < $1.0 })
    }

    private static func prune(_ node: TrieNode, depth: Int) {
      for child in node.leaves.values {
        prune(child, depth: depth + 1)
      }
      if node.this == nil && !node.leaves.isEmpty && depth > 3 {
        let children = Array(node.leaves.values)
        if let first = children.first, children.allSatisfy({ $0 == first }) {
          node.this = first.this
        }
      }
      var canClearLeaves = true
      for child in node.leaves.values {
        if child.this == nil || node.this == nil || child.this != node.this {
          canClearLeaves = false
          break
        }
      }
      if canClearLeaves {
        node.leaves.removeAll()
      }
    }

    /// Exact port of `WiFiFWCollection.process_nvram`.
    public static func processNVRAM(_ data: Data) throws -> Data {
      guard data.allSatisfy({ $0 <= 0x7F }),
        let text = String(data: data, encoding: .ascii)
      else {
        throw SwiftPeripheralParserError.wifiError("NVRAM file is not valid ASCII")
      }
      var lines: [String] = []
      for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
        if rawLine.isEmpty {
          continue
        }
        guard let eqIdx = rawLine.firstIndex(of: "=") else {
          throw SwiftPeripheralParserError.wifiError("malformed NVRAM line missing '='")
        }
        let key = trimASCIIWhitespace(String(rawLine[..<eqIdx]))
        let value = String(rawLine[rawLine.index(after: eqIdx)...])
        lines.append("\(key)=\(value)\n")
      }
      return Data(lines.joined().utf8)
    }

    // MARK: - omarchy_wifi.py Board Detection & Selection

    public static func admittedBoardName(_ value: Data) -> String? {
      let prefix: Data
      if let nulIdx = value.firstIndex(of: 0) {
        prefix = value[..<nulIdx]
      } else {
        prefix = value
      }
      let text = String(decoding: prefix, as: UTF8.self)
      let bytes = Array(text.utf8)
      guard !bytes.isEmpty, bytes.count <= 32,
        bytes[0] >= UInt8(ascii: "a") && bytes[0] <= UInt8(ascii: "z"),
        bytes.allSatisfy({
          ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z"))
            || ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
        })
      else {
        return nil
      }
      return text
    }

    public static func isBroadcomCompatible(_ value: Any?) -> Bool {
      let raw: Data
      if let data = value as? Data {
        raw = data
      } else if let str = value as? String {
        raw = Data(str.utf8)
      } else {
        return false
      }
      for entry in raw.split(separator: 0, omittingEmptySubsequences: false) {
        if entry.starts(with: broadcomWLANPrefix) {
          return true
        }
      }
      return false
    }

    public static func pciBroadcom(_ node: [String: Any]) -> Bool? {
      var vid: UInt32?
      if let vendorData = node["vendor-id"] as? Data {
        if vendorData.count == 2 {
          vid = UInt32(readLittleEndianUInt16(vendorData, at: 0))
        } else if vendorData.count == 4 {
          vid = readLittleEndianUInt32(vendorData, at: 0)
        }
      } else if let number = node["vendor-id"] as? NSNumber,
        CFGetTypeID(number) != CFBooleanGetTypeID()
      {
        let signed = number.int64Value
        if signed > 0 && signed < 0xFFFF {
          vid = UInt32(signed)
        }
      }
      if let vid, vid > 0 && vid < 0xFFFF {
        return vid == broadcomPCIVendor
      }

      let compatibleRaw: Data?
      if let data = node["compatible"] as? Data {
        compatibleRaw = data
      } else if let str = node["compatible"] as? String {
        compatibleRaw = Data(str.utf8)
      } else {
        compatibleRaw = nil
      }

      if let compatibleRaw {
        var vendors = Set<UInt32>()
        for entry in compatibleRaw.split(separator: 0, omittingEmptySubsequences: false) {
          let text = String(decoding: entry, as: UTF8.self).lowercased()
          if let parsed = parsePCIVendorPrefix(text), parsed > 0 && parsed < 0xFFFF {
            vendors.insert(parsed)
          }
        }
        if !vendors.isEmpty {
          return vendors.contains(broadcomPCIVendor)
        }
      }
      return nil
    }

    /// Exact port of `omarchy_wifi.board` operating on pre-acquired `ioreg` plist bytes.
    public static func parseBroadcomBoard(fromIORegPlist data: Data) throws -> String? {
      let trimmed = trimASCIIWhitespace(String(decoding: data, as: UTF8.self))
      if trimmed.isEmpty {
        return nil
      }
      let plistObject: Any
      do {
        plistObject = try PropertyListSerialization.propertyList(
          from: data,
          options: [],
          format: nil
        )
      } catch {
        throw SwiftPeripheralParserError.wifiError(
          "cannot read the device tree's wlan node: \(error)"
        )
      }
      let rawNodes: [Any]
      if let array = plistObject as? [Any] {
        rawNodes = array
      } else {
        rawNodes = [plistObject]
      }
      let nodes = rawNodes.compactMap { $0 as? [String: Any] }
      let pciVendors = nodes.compactMap { pciBroadcom($0) }
      if !pciVendors.isEmpty && !pciVendors.contains(true) {
        return nil
      }
      guard nodes.contains(where: { isBroadcomCompatible($0["compatible"]) }) else {
        return nil
      }
      for node in nodes {
        if let value = node["module-instance"] as? Data {
          return admittedBoardName(value)
        }
      }
      return nil
    }

    public static func carriesWiFi(outputs: [String: Data], board: String) -> Bool {
      outputs.contains { name, data in
        !data.isEmpty
          && name.hasPrefix("brcm/brcmfmac")
          && name.hasSuffix(".bin")
          && (name.contains("-pcie.apple,\(board).") || name.contains("-pcie.apple,\(board)-"))
      }
    }

    public static func boardChips(outputs: [String: Data], board: String) -> Set<String> {
      let prefix = "brcm/brcmfmac"
      let suffixDot = "-pcie.apple,\(board)."
      let suffixDash = "-pcie.apple,\(board)-"
      var chips = Set<String>()
      for name in outputs.keys {
        guard name.hasPrefix(prefix) else { continue }
        let afterPrefix = name.dropFirst(prefix.count)
        let matchRange = afterPrefix.range(of: suffixDot) ?? afterPrefix.range(of: suffixDash)
        guard let matchRange else { continue }
        let chip = String(afterPrefix[..<matchRange.lowerBound])
        guard !chip.isEmpty,
          chip.utf8.allSatisfy({
            ($0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9"))
              || ($0 >= UInt8(ascii: "a") && $0 <= UInt8(ascii: "z"))
          })
        else { continue }
        chips.insert(chip)
      }
      return chips
    }

    public static func selectWiFiSource(
      board: String?,
      system: [String: Data]?,
      recovery: [String: Data]? = nil
    ) -> WiFiFirmwareSource {
      guard let board, !board.isEmpty, let system, carriesWiFi(outputs: system, board: board) else {
        return .recovery
      }
      if let recovery, carriesWiFi(outputs: recovery, board: board) {
        let combinedChips = boardChips(outputs: system, board: board)
          .union(boardChips(outputs: recovery, board: board))
        if !combinedChips.contains(skippedChip) {
          return .recovery
        }
      }
      return .system
    }

    public static func missingWiFi(
      outputs: [String: Data],
      chip: String,
      board: String
    ) -> [String] {
      let base = "brcm/brcmfmac\(chip)-pcie.apple"
      let named = Set(outputs.compactMap { $0.value.isEmpty ? nil : $0.key })

      func hasNVRAM(stem: String, skuSpecific: Bool) -> Bool {
        for name in named {
          guard name.hasSuffix(".txt") else { continue }
          if name == stem + ".txt" {
            return true
          }
          guard name.hasPrefix(stem + "-") else { continue }
          if skuSpecific {
            return true
          }
          let rest = String(name.dropFirst(stem.count + 1))
          let firstToken =
            rest.split(maxSplits: 1, whereSeparator: { $0 == "-" || $0 == "." })
            .first.map(String.init) ?? ""
          if !antennaSKUs.contains(firstToken) {
            return true
          }
        }
        return false
      }

      var missing: [String] = []
      for sku in [""] + antennaSKUs {
        let stems = (sku.isEmpty ? [] : ["\(base),\(board)-\(sku)"]) + ["\(base),\(board)"]
        for ext in ["bin", "clm_blob"] {
          let candidates = stems.map { "\($0).\(ext)" } + ["\(base).\(ext)"]
          if !candidates.contains(where: { named.contains($0) }) {
            missing.append(candidates[0])
          }
        }
        let present =
          (!sku.isEmpty && hasNVRAM(stem: stems[0], skuSpecific: true))
          || hasNVRAM(stem: "\(base),\(board)", skuSpecific: false)
          || named.contains("\(base).txt")
        if !present {
          missing.append(stems[0] + ".txt")
        }
      }
      return missing
    }

    public static func missingBluetooth(
      outputs: [String: Data],
      chip: String,
      board: String
    ) -> [String] {
      let stem = "brcm/brcmbt\(chip)-apple,\(board)"
      for vendor in ["-a", "-m", "-u", ""] {
        let hasBin = !(outputs["\(stem)\(vendor).bin"]?.isEmpty ?? true)
        let hasPtb = !(outputs["\(stem)\(vendor).ptb"]?.isEmpty ?? true)
        if hasBin && hasPtb {
          return []
        }
      }
      return ["\(stem)-u.bin", "\(stem)-u.ptb"]
    }

    public static func validateBroadcomRadios(
      machine: String,
      board: String?,
      sources: [[String: Data]],
      selectedWiFi: [String: Data],
      bluetooth: [String: Data]
    ) throws {
      guard let board else { return }
      var chips = Set<String>()
      for source in sources {
        chips.formUnion(boardChips(outputs: source, board: board))
      }
      if chips.isEmpty {
        throw SwiftPeripheralParserError.wifiError(
          "\(machine): neither Recovery nor the installed macOS has firmware for the device tree's Wi-Fi board \(board)"
        )
      }
      if !chips.contains(skippedChip) {
        return
      }
      let missing =
        missingWiFi(outputs: selectedWiFi, chip: skippedChip, board: board)
        + missingBluetooth(outputs: bluetooth, chip: skippedChip, board: board)
      if !missing.isEmpty {
        throw SwiftPeripheralParserError.wifiError(
          "\(machine): the firmware package lacks " + missing.joined(separator: ", ")
        )
      }
    }

    private static func parsePCIVendorPrefix(_ text: String) -> UInt32? {
      guard text.hasPrefix("pci") else { return nil }
      let rest = text.dropFirst(3)
      guard let comma = rest.firstIndex(of: ",") else { return nil }
      let vendorHex = String(rest[..<comma])
      let deviceHex = String(rest[rest.index(after: comma)...])
      guard (1...4).contains(vendorHex.count), !deviceHex.isEmpty,
        vendorHex.allSatisfy(\.isHexDigit),
        deviceHex.allSatisfy(\.isHexDigit)
      else { return nil }
      return UInt32(vendorHex, radix: 16)
    }

    private static func trimASCIIWhitespace(_ text: String) -> String {
      let whitespace: Set<Character> = [" ", "\t", "\r", "\n", "\u{0B}", "\u{0C}"]
      var start = text.startIndex
      var end = text.endIndex
      while start < end && whitespace.contains(text[start]) {
        start = text.index(after: start)
      }
      while end > start {
        let prev = text.index(before: end)
        if whitespace.contains(text[prev]) {
          end = prev
        } else {
          break
        }
      }
      return String(text[start..<end])
    }
  }

  // MARK: - ISP Camera (exact port of .28/asahi_firmware/isp.py + omarchy_isp.py)

  public struct ISPSetFileSpec: Equatable, Hashable, Sendable {
    public let sensor: UInt32
    public let magic: UInt32
    public let name: String
    public let size: Int

    public init(sensor: UInt32, magic: UInt32, name: String, size: Int) {
      self.sensor = sensor
      self.magic = magic
      self.name = name
      self.size = size
    }
  }

  public enum SwiftISPFirmwareParser {
    public static let alignment = 0x1000
    public static let daemonNames = ["appleh13camerad", "appleh16camerad"]
    public static let daemonSubdirs = ["sbin", "libexec"]
    public static let neoRequiredSensors = ["1921_01XX", "1922_02XX", "1925_03XX"]

    /// Upstream `.28/asahi_firmware/isp.py` inherited setfile entries.
    public static let inheritedSetfiles: [ISPSetFileSpec] = [
      ISPSetFileSpec(sensor: 0x248, magic: 0x1820_0103, name: "1820_01XX", size: 0x442C),
      ISPSetFileSpec(sensor: 0x248, magic: 0x1822_0201, name: "1822_02XX", size: 0x442C),
      ISPSetFileSpec(sensor: 0x364, magic: 0x8720_0103, name: "8720_01XX", size: 0x36AC),
      ISPSetFileSpec(sensor: 0x364, magic: 0x8723_0101, name: "8723_01XX", size: 0x361C),
      ISPSetFileSpec(sensor: 0x558, magic: 0x1921_0106, name: "1921_01XX", size: 0xAD40),
      ISPSetFileSpec(sensor: 0x558, magic: 0x1922_0201, name: "1922_02XX", size: 0xAD40),
    ]

    public static let imx558Setfile1925 = ISPSetFileSpec(
      sensor: 0x558, magic: 0x1925_0306, name: "1925_03XX", size: 0xCBC0)
    public static let imx958Setfile2224 = ISPSetFileSpec(
      sensor: 0x958, magic: 0x2224_0106, name: "2224_01XX", size: 0x6FF4)
    public static let imx958Setfile2226 = ISPSetFileSpec(
      sensor: 0x958, magic: 0x2226_0201, name: "2226_02XX", size: 0x6FF4)

    public static let extraSetfiles: [ISPSetFileSpec] = [
      imx558Setfile1925, imx958Setfile2224, imx958Setfile2226,
    ]

    public static func extendedSetfiles(
      _ inherited: [ISPSetFileSpec] = inheritedSetfiles
    ) throws -> [ISPSetFileSpec] {
      var entriesByMagic: [UInt32: ISPSetFileSpec] = [:]
      var magicByName: [String: UInt32] = [:]
      var ordered: [ISPSetFileSpec] = []
      for entry in inherited + extraSetfiles {
        if let previous = entriesByMagic[entry.magic] {
          if previous != entry {
            throw SwiftPeripheralParserError.ispError(
              String(format: "conflicting ISP registry entry 0x%x", entry.magic)
            )
          }
          continue
        }
        if let existingMagic = magicByName[entry.name], existingMagic != entry.magic {
          throw SwiftPeripheralParserError.ispError("conflicting ISP firmware name \(entry.name)")
        }
        if entry.size < 32 || entry.name.isEmpty || entry.name.contains("/")
          || entry.name.contains("\\")
        {
          throw SwiftPeripheralParserError.ispError("invalid ISP setfile registry entry")
        }
        entriesByMagic[entry.magic] = entry
        magicByName[entry.name] = entry.magic
        ordered.append(entry)
      }
      return ordered
    }

    public static func isValidHeader(_ hdr: [UInt32]) -> Bool {
      guard hdr.count == 8 else { return false }
      return hdr[2] == 0
        && hdr[3] == 0
        && hdr[6] == 0
        && hdr[4] != 0
        && (hdr[4] & 0xFF00_0000) == hdr[4]
        && hdr[5] != 0
        && (hdr[5] & 0xFFFF_0000) == hdr[5]
        && hdr[7] == 0x03C0_0000
    }

    /// Extracts all known 4 KiB-aligned ISP setfiles from one camera daemon binary.
    public static func extract(
      from rawData: Data,
      setfiles: [ISPSetFileSpec] = inheritedSetfiles
    ) throws -> [String: Data] {
      let data = rawData.startIndex == 0 ? rawData : Data(rawData)
      let knownList = try extendedSetfiles(setfiles)
      let known = Dictionary(uniqueKeysWithValues: knownList.map { ($0.magic, $0) })
      var files: [String: Data] = [:]
      guard data.count >= 32 else { return files }

      var offset = 0
      while offset + 32 <= data.count {
        let header: [UInt32] = (0..<8).map { readBigEndianUInt32(data, at: offset + $0 * 4) }
        if isValidHeader(header), let entry = known[header[0]] {
          let alignedSize = (entry.size + 63) & ~63
          guard offset + alignedSize <= data.count else {
            throw SwiftPeripheralParserError.ispError(
              String(format: "truncated ISP setfile %@ at 0x%x", entry.name, offset)
            )
          }
          let name = "apple/isp_\(entry.name).dat"
          let blob = data.subdata(in: offset..<(offset + alignedSize))
          if let existing = files[name], existing != blob {
            throw SwiftPeripheralParserError.ispError("conflicting copies of \(name)")
          }
          files[name] = blob
        }
        offset += alignment
      }
      return files
    }

    /// Locates one Recovery camera daemon in `usr/sbin` or `usr/libexec`, confined to `recoveryRoot/usr`.
    public static func findDaemon(recoveryRoot: URL, daemonName: String) throws -> URL? {
      guard !daemonName.isEmpty, daemonName != ".", daemonName != "..",
        !daemonName.contains("/"), !daemonName.contains("\\")
      else {
        throw SwiftPeripheralParserError.ispError("invalid ISP daemon name: \(daemonName)")
      }
      try requireNoTraversal(recoveryRoot)
      var rootStat = stat()
      if lstat(recoveryRoot.path, &rootStat) != 0 {
        if errno == ENOENT { return nil }
        throw SwiftPeripheralParserError.ispError("cannot stat \(recoveryRoot.path)")
      }
      let resolvedRoot = try SwiftBoundedFileReader.realpathURL(of: recoveryRoot)
      var resolvedRootStat = stat()
      guard stat(resolvedRoot.path, &resolvedRootStat) == 0,
        (resolvedRootStat.st_mode & S_IFMT) == S_IFDIR
      else {
        throw SwiftPeripheralParserError.ispError(
          "ISP recovery root is not a directory: \(recoveryRoot.path)"
        )
      }

      guard
        let resolvedUsr = try resolveConfinedISP(
          recoveryRoot.appendingPathComponent("usr"),
          within: resolvedRoot
        )
      else {
        return nil
      }
      try requireDirectory(resolvedUsr)

      struct DevIno: Hashable {
        let dev: dev_t
        let ino: ino_t
      }
      var found: [URL] = []
      var seen = Set<DevIno>()
      for subdir in daemonSubdirs {
        guard
          let resolvedDir = try resolveConfinedISP(
            resolvedUsr.appendingPathComponent(subdir),
            within: resolvedUsr
          )
        else {
          continue
        }
        try requireDirectory(resolvedDir)
        let candidate = resolvedDir.appendingPathComponent(daemonName)
        guard let resolvedFile = try resolveConfinedISP(candidate, within: resolvedUsr) else {
          continue
        }
        var fileStat = stat()
        guard stat(resolvedFile.path, &fileStat) == 0,
          (fileStat.st_mode & S_IFMT) == S_IFREG
        else {
          throw SwiftPeripheralParserError.ispError(
            "ISP daemon is not a regular file: \(candidate.path)"
          )
        }
        guard resolvedFile.lastPathComponent == daemonName else {
          throw SwiftPeripheralParserError.ispError(
            "ISP daemon symlink resolves to unexpected filename: \(candidate.path)"
          )
        }
        let key = DevIno(dev: fileStat.st_dev, ino: fileStat.st_ino)
        if seen.insert(key).inserted {
          found.append(resolvedFile)
        }
      }

      guard let first = found.first else { return nil }
      if found.count > 1 {
        let firstBytes = try SwiftBoundedFileReader.readRegularFile(at: first)
        for other in found.dropFirst() {
          let otherBytes = try SwiftBoundedFileReader.readRegularFile(at: other)
          if otherBytes != firstBytes {
            throw SwiftPeripheralParserError.ispError("conflicting copies of \(daemonName)")
          }
        }
      }
      return first
    }

    /// Scans Recovery camera daemon directories (`usr/sbin` + `usr/libexec`), flat directory, or one file.
    public static func collect(
      from sourcePath: URL,
      setfiles: [ISPSetFileSpec] = inheritedSetfiles,
      names: [String] = daemonNames
    ) throws -> [(String, SwiftFirmwareFile)] {
      try requireNoTraversal(sourcePath)
      let daemonPaths = try iterDaemonPaths(sourcePath: sourcePath, names: names)
      var files: [String: Data] = [:]
      for daemonPath in daemonPaths {
        let data = try SwiftBoundedFileReader.readRegularFile(at: daemonPath)
        for (name, blob) in try extract(from: data, setfiles: setfiles) {
          if let existing = files[name], existing != blob {
            throw SwiftPeripheralParserError.ispError("conflicting copies of \(name)")
          }
          files[name] = blob
        }
      }
      return files.keys.sorted().compactMap { name in
        files[name].map { (name, SwiftFirmwareFile(name: name, data: $0)) }
      }
    }

    private static func iterDaemonPaths(sourcePath: URL, names: [String]) throws -> [URL] {
      let lastName = sourcePath.lastPathComponent
      let parentName = sourcePath.deletingLastPathComponent().lastPathComponent
      let isRecoveryDaemonDir =
        (daemonSubdirs.contains(lastName) && parentName == "usr") || lastName == "usr"
      let hasTrailingSep = sourcePath.path.hasSuffix("/") && sourcePath.path != "/"

      if !isRecoveryDaemonDir && !hasTrailingSep {
        var lst = stat()
        if lstat(sourcePath.path, &lst) != 0 {
          if errno == ENOENT { return [] }
          throw SwiftPeripheralParserError.ispError("cannot stat \(sourcePath.path)")
        }
        var targetStat = stat()
        let isDir =
          stat(sourcePath.path, &targetStat) == 0 && (targetStat.st_mode & S_IFMT) == S_IFDIR
        if !isDir {
          let resolved: URL
          if (lst.st_mode & S_IFMT) == S_IFLNK {
            let parentResolved = try SwiftBoundedFileReader.realpathURL(
              of: sourcePath.deletingLastPathComponent()
            )
            guard let confined = try resolveConfinedISP(sourcePath, within: parentResolved) else {
              return []
            }
            resolved = confined
          } else {
            resolved = sourcePath
          }
          var st = stat()
          guard stat(resolved.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SwiftPeripheralParserError.ispError(
              "ISP daemon is not a regular file: \(sourcePath.path)"
            )
          }
          return [resolved]
        }
      }

      let searchEntries = try daemonSearchRoots(sourcePath)
      if searchEntries.isEmpty { return [] }

      struct DevIno: Hashable {
        let dev: dev_t
        let ino: ino_t
      }
      var seen = Set<DevIno>()
      var result: [URL] = []

      for (confinementRoot, directory) in searchEntries {
        guard let resolvedDir = try resolveConfinedISP(directory, within: confinementRoot) else {
          continue
        }
        try requireDirectory(resolvedDir)
        for name in names {
          guard !name.isEmpty, name != ".", name != "..",
            !name.contains("/"), !name.contains("\\")
          else {
            throw SwiftPeripheralParserError.ispError("invalid ISP daemon name: \(name)")
          }
          let candidate = resolvedDir.appendingPathComponent(name)
          guard let resolvedFile = try resolveConfinedISP(candidate, within: confinementRoot) else {
            continue
          }
          var st = stat()
          guard stat(resolvedFile.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw SwiftPeripheralParserError.ispError(
              "ISP daemon is not a regular file: \(candidate.path)"
            )
          }
          let key = DevIno(dev: st.st_dev, ino: st.st_ino)
          if seen.insert(key).inserted {
            result.append(resolvedFile)
          }
        }
      }
      return result
    }

    private static func daemonSearchRoots(_ source: URL) throws -> [(URL, URL)] {
      let lastName = source.lastPathComponent
      let parent = source.deletingLastPathComponent()
      let parentName = parent.lastPathComponent

      if daemonSubdirs.contains(lastName) && parentName == "usr" {
        let recoveryRoot = parent.deletingLastPathComponent()
        guard FileManager.default.fileExists(atPath: recoveryRoot.path) else { return [] }
        let resolvedRecovery = try SwiftBoundedFileReader.realpathURL(of: recoveryRoot)
        guard let resolvedUsr = try resolveConfinedISP(parent, within: resolvedRecovery) else {
          return []
        }
        try requireDirectory(resolvedUsr)
        return daemonSubdirs.map { (resolvedUsr, resolvedUsr.appendingPathComponent($0)) }
      }

      if lastName == "usr" {
        let recoveryRoot = parent
        guard FileManager.default.fileExists(atPath: recoveryRoot.path) else { return [] }
        let resolvedRecovery = try SwiftBoundedFileReader.realpathURL(of: recoveryRoot)
        guard let resolvedUsr = try resolveConfinedISP(source, within: resolvedRecovery) else {
          return []
        }
        try requireDirectory(resolvedUsr)
        return [(resolvedUsr, resolvedUsr)]
          + daemonSubdirs.map { (resolvedUsr, resolvedUsr.appendingPathComponent($0)) }
      }

      guard FileManager.default.fileExists(atPath: source.path) else { return [] }
      try requireDirectory(source)
      let resolvedSource = try SwiftBoundedFileReader.realpathURL(of: source)
      if let resolvedUsr = try resolveConfinedISP(
        source.appendingPathComponent("usr"),
        within: resolvedSource
      ) {
        try requireDirectory(resolvedUsr)
        return [(resolvedSource, resolvedSource)]
          + daemonSubdirs.map { (resolvedUsr, resolvedUsr.appendingPathComponent($0)) }
      }
      return [(resolvedSource, resolvedSource)]
    }

    private static func requireNoTraversal(_ url: URL) throws {
      if url.pathComponents.contains("..") {
        throw SwiftPeripheralParserError.ispError("unsafe ISP path traversal: \(url.path)")
      }
    }

    private static func requireDirectory(_ url: URL) throws {
      var st = stat()
      guard stat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
        throw SwiftPeripheralParserError.ispError(
          "ISP daemon directory is not a directory: \(url.path)")
      }
    }

    private static func resolveConfinedISP(_ path: URL, within resolvedRoot: URL) throws -> URL? {
      do {
        return try SwiftBoundedFileReader.resolveConfined(path, within: resolvedRoot)
      } catch let error as SwiftFirmwareCoreError {
        throw SwiftPeripheralParserError.ispError("ISP path confinement violation: \(error)")
      }
    }
  }

  // MARK: - Multitouch (exact port of .28/asahi_firmware/multitouch.py + C1FE Neo trackpad key)

  public enum SwiftMultitouchDeviceKind: String, Equatable, Sendable {
    case trackpad
    case touchbar
    case unknown
  }

  /// Insertion-order-preserving plist value required for exact byte-for-byte parity
  /// with Python's ordered `dict` serialization in `plist_to_bin_trackpad`.
  public indirect enum OrderedPlistValue: Equatable, Sendable {
    case dict([(String, OrderedPlistValue)])
    case array([OrderedPlistValue])
    case string(String)
    case integer(Int64)
    case bool(Bool)
    case data(Data)
    case null

    public static func == (lhs: OrderedPlistValue, rhs: OrderedPlistValue) -> Bool {
      switch (lhs, rhs) {
      case (.dict(let a), .dict(let b)):
        return a.count == b.count && zip(a, b).allSatisfy { $0.0 == $1.0 && $0.1 == $1.1 }
      case (.array(let a), .array(let b)):
        return a == b
      case (.string(let a), .string(let b)):
        return a == b
      case (.integer(let a), .integer(let b)):
        return a == b
      case (.bool(let a), .bool(let b)):
        return a == b
      case (.data(let a), .data(let b)):
        return a == b
      case (.null, .null):
        return true
      default:
        return false
      }
    }

    func lookup(_ key: String) -> OrderedPlistValue? {
      guard case .dict(let pairs) = self else { return nil }
      return pairs.first(where: { $0.0 == key })?.1
    }
  }

  public enum SwiftMultitouchFirmwareParser {
    private static let loadCommandInitPayload: UInt32 = 0
    private static let loadCommandSendBlob: UInt32 = 1
    private static let loadCommandSendCalibration: UInt32 = 2

    public static func deviceKeyToKind(_ key: String) -> SwiftMultitouchDeviceKind {
      if key.hasPrefix("C1FD") || key.hasPrefix("C1FE") {
        return .trackpad
      }
      if key.hasPrefix("C1FB") {
        return .touchbar
      }
      return .unknown
    }

    /// Parses Apple Multitouch XML plist (including `ID`/`IDREF` reference compression)
    /// into an insertion-order-preserving `OrderedPlistValue`.
    public static func parsePlistXML(_ rawData: Data) throws -> OrderedPlistValue {
      let trimmed = trimTrailingNULs(rawData)
      guard let ascii = String(data: trimmed, encoding: .ascii) else {
        throw SwiftPeripheralParserError.multitouchError("multitouch plist is not ASCII XML")
      }
      let document: XMLDocument
      do {
        document = try XMLDocument(xmlString: ascii, options: [.nodeLoadExternalEntitiesNever])
      } catch {
        throw SwiftPeripheralParserError.multitouchError("invalid multitouch XML: \(error)")
      }
      guard let root = document.rootElement() else {
        throw SwiftPeripheralParserError.multitouchError("multitouch XML missing root element")
      }

      var idMap: [String: XMLElement] = [:]
      func unmunge(_ element: XMLElement, depth: Int) throws -> XMLElement {
        guard depth <= 64 else {
          throw SwiftPeripheralParserError.multitouchError("multitouch XML depth exceeded")
        }
        if let idref = element.attribute(forName: "IDREF")?.stringValue {
          guard let referenced = idMap[idref],
            let copied = referenced.copy() as? XMLElement
          else {
            throw SwiftPeripheralParserError.multitouchError("unknown XML IDREF \(idref)")
          }
          return copied
        }
        let copy = XMLElement(name: element.name ?? "")
        if let attrs = element.attributes {
          for attr in attrs {
            if let attrCopy = attr.copy() as? XMLNode {
              copy.addAttribute(attrCopy)
            }
          }
        }
        let childElements = element.children?.compactMap { $0 as? XMLElement } ?? []
        if childElements.isEmpty {
          copy.stringValue = element.stringValue
        } else {
          for child in childElements {
            copy.addChild(try unmunge(child, depth: depth + 1))
          }
        }
        if let id = element.attribute(forName: "ID")?.stringValue {
          idMap[id] = copy
        }
        return copy
      }

      let unmungedRoot = try unmunge(root, depth: 0)
      let payloadElement: XMLElement
      if unmungedRoot.name == "plist" {
        guard let first = unmungedRoot.children?.compactMap({ $0 as? XMLElement }).first else {
          throw SwiftPeripheralParserError.multitouchError("empty <plist> element")
        }
        payloadElement = first
      } else {
        payloadElement = unmungedRoot
      }
      return try decodeXMLElement(payloadElement, depth: 0)
    }

    private static func decodeXMLElement(
      _ element: XMLElement,
      depth: Int
    ) throws -> OrderedPlistValue {
      guard depth <= 64 else {
        throw SwiftPeripheralParserError.multitouchError("plist nesting depth exceeded")
      }
      switch element.name {
      case "dict":
        let children = element.children?.compactMap { $0 as? XMLElement } ?? []
        guard children.count % 2 == 0 else {
          throw SwiftPeripheralParserError.multitouchError("odd number of children in <dict>")
        }
        var pairs: [(String, OrderedPlistValue)] = []
        var idx = 0
        while idx < children.count {
          let keyEl = children[idx]
          guard keyEl.name == "key" else {
            throw SwiftPeripheralParserError.multitouchError("expected <key> in <dict>")
          }
          let key = keyEl.stringValue ?? ""
          let value = try decodeXMLElement(children[idx + 1], depth: depth + 1)
          if let existingIdx = pairs.firstIndex(where: { $0.0 == key }) {
            pairs[existingIdx] = (key, value)
          } else {
            pairs.append((key, value))
          }
          idx += 2
        }
        return .dict(pairs)
      case "array":
        let children = element.children?.compactMap { $0 as? XMLElement } ?? []
        return .array(try children.map { try decodeXMLElement($0, depth: depth + 1) })
      case "string":
        return .string(element.stringValue ?? "")
      case "integer":
        let raw = (element.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let parsed: Int64?
        if raw.hasPrefix("0x") || raw.hasPrefix("0X") {
          parsed = UInt64(raw.dropFirst(2), radix: 16).map { Int64(bitPattern: $0) }
        } else {
          parsed = Int64(raw, radix: 10)
        }
        guard let value = parsed else {
          throw SwiftPeripheralParserError.multitouchError("invalid <integer> \(raw)")
        }
        return .integer(value)
      case "true":
        return .bool(true)
      case "false":
        return .bool(false)
      case "data":
        let cleaned = (element.stringValue ?? "").filter { !$0.isWhitespace }
        guard let decoded = Data(base64Encoded: cleaned) else {
          throw SwiftPeripheralParserError.multitouchError("invalid base64 in <data>")
        }
        return .data(decoded)
      default:
        throw SwiftPeripheralParserError.multitouchError(
          "unsupported plist XML element <\(element.name ?? "")>"
        )
      }
    }

    /// Exact port of `asahi_firmware.multitouch.plist_to_bin_touchbar`.
    public static func serializeTouchbar(_ plist: OrderedPlistValue) throws -> Data {
      guard case .array(let items) = plist else {
        throw SwiftPeripheralParserError.multitouchError("touchbar plist must be an array")
      }
      var out = Data()
      out.append(contentsOf: "Z2FW".utf8)
      appendLittleEndianUInt32(1, to: &out)

      for item in items {
        guard case .string("Config") = item.lookup("Type") else { continue }
        guard let config = item.lookup("Config"),
          let spiConfig = config.lookup("SPI Config"),
          case .data(let initPayload) = spiConfig.lookup("Init Payload")
        else {
          throw SwiftPeripheralParserError.multitouchError("missing Touch Bar SPI Init Payload")
        }
        appendLittleEndianUInt32(loadCommandInitPayload, to: &out)
        appendLittleEndianUInt32(UInt32(initPayload.count), to: &out)
        out.append(initPayload)
        let realign = initPayload.count % 4
        if realign != 0 {
          out.append(Data(count: 4 - realign))
        }
      }

      for item in items {
        guard case .string(let type) = item.lookup("Type") else { continue }
        var pktLen = 0
        switch type {
        case "Binary":
          guard case .data(let payload) = item.lookup("Payload"),
            case .integer(let addr) = item.lookup("Address")
          else {
            throw SwiftPeripheralParserError.multitouchError("malformed Touch Bar Binary command")
          }
          let wordCount = (payload.count + 3) / 4
          guard wordCount <= Int(UInt16.max) else {
            throw SwiftPeripheralParserError.multitouchError("Touch Bar Binary payload too large")
          }
          pktLen = 14 + payload.count
          appendLittleEndianUInt32(loadCommandSendBlob, to: &out)
          appendLittleEndianUInt32(UInt32(pktLen), to: &out)
          var hdr = Data()
          appendLittleEndianUInt16(0x3001, to: &hdr)
          appendLittleEndianUInt16(UInt16(wordCount), to: &hdr)
          appendLittleEndianUInt32(UInt32(truncatingIfNeeded: addr), to: &hdr)
          out.append(hdr)
          let hdrSum = hdr.dropFirst(2).reduce(UInt32(0)) { $0 + UInt32($1) }
          appendLittleEndianUInt16(UInt16(truncatingIfNeeded: hdrSum), to: &out)
          out.append(payload)
          let payloadSum = payload.reduce(UInt32(0)) { $0 &+ UInt32($1) }
          appendLittleEndianUInt32(payloadSum, to: &out)
        case "Property":
          guard case .integer(let addr) = item.lookup("Address") else {
            throw SwiftPeripheralParserError.multitouchError("malformed Touch Bar Property command")
          }
          appendLittleEndianUInt32(loadCommandSendCalibration, to: &out)
          appendLittleEndianUInt32(UInt32(truncatingIfNeeded: addr), to: &out)
        case "RequestCalibration":
          pktLen = 2
          appendLittleEndianUInt32(loadCommandSendBlob, to: &out)
          appendLittleEndianUInt32(UInt32(pktLen), to: &out)
          appendLittleEndianUInt16(0x1F01, to: &out)
        case "ReadModifyWrite":
          guard case .integer(let addr) = item.lookup("Address"),
            case .integer(let mask) = item.lookup("Mask"),
            case .integer(let value) = item.lookup("Value")
          else {
            throw SwiftPeripheralParserError.multitouchError(
              "malformed Touch Bar ReadModifyWrite command"
            )
          }
          pktLen = 16
          appendLittleEndianUInt32(loadCommandSendBlob, to: &out)
          appendLittleEndianUInt32(UInt32(pktLen), to: &out)
          var cmdData = Data()
          appendLittleEndianUInt16(0x1E33, to: &cmdData)
          appendLittleEndianUInt32(UInt32(truncatingIfNeeded: addr), to: &cmdData)
          appendLittleEndianUInt32(UInt32(truncatingIfNeeded: mask), to: &cmdData)
          appendLittleEndianUInt32(UInt32(truncatingIfNeeded: value), to: &cmdData)
          out.append(cmdData)
          let cmdSum = cmdData.dropFirst(2).reduce(UInt32(0)) { $0 + UInt32($1) }
          appendLittleEndianUInt16(UInt16(truncatingIfNeeded: cmdSum), to: &out)
        default:
          break
        }
        let realign = pktLen % 4
        if realign != 0 {
          out.append(Data(count: 4 - realign))
        }
      }
      return out
    }

    /// Exact port of `asahi_firmware.multitouch.plist_to_bin_trackpad`.
    public static func serializeTrackpad(_ plist: OrderedPlistValue) throws -> Data {
      guard case .array(var items) = plist else {
        throw SwiftPeripheralParserError.multitouchError("trackpad plist must be an array")
      }

      for idx in items.indices {
        guard case .dict(var itemPairs) = items[idx],
          case .string("Config") = itemPairs.first(where: { $0.0 == "Type" })?.1,
          let cfgIdx = itemPairs.firstIndex(where: { $0.0 == "Config" }),
          case .dict(var cfgPairs) = itemPairs[cfgIdx].1,
          let ifaceIdx = cfgPairs.firstIndex(where: { $0.0 == "Interface Config" }),
          case .array(var ifaces) = cfgPairs[ifaceIdx].1
        else { continue }

        for jIdx in ifaces.indices {
          guard case .dict(var jPairs) = ifaces[jIdx] else { continue }
          if jPairs.contains(where: { $0.0 == "HIDRecorder Descriptor" }) {
            continue
          }
          if let existing = jPairs.firstIndex(where: { $0.0 == "bInterfaceNumber" }) {
            jPairs[existing] = ("bInterfaceNumber", .null)
          } else {
            jPairs.append(("bInterfaceNumber", .null))
          }
          ifaces[jIdx] = .dict(jPairs)
        }
        cfgPairs[ifaceIdx] = ("Interface Config", .array(ifaces))
        itemPairs[cfgIdx] = ("Config", .dict(cfgPairs))
        items[idx] = .dict(itemPairs)
      }

      enum Token {
        case bytes(Data)
        case ifacePlaceholder
        case align(Int, Int)
      }

      var tokens: [Token] = []
      func emit(_ value: OrderedPlistValue) throws {
        switch value {
        case .null:
          tokens.append(.ifacePlaceholder)
        case .bool(true):
          tokens.append(.bytes(Data([0xF5])))
        case .bool(false):
          tokens.append(.bytes(Data([0x00])))
        case .dict(let pairs):
          guard pairs.count < 0x10 else {
            throw SwiftPeripheralParserError.multitouchError("unsupported trackpad dict size")
          }
          tokens.append(.bytes(Data([UInt8(0xA0 + pairs.count)])))
          for (k, v) in pairs {
            try emit(.string(k))
            try emit(v)
          }
        case .array(let elements):
          guard elements.count < 0x18 else {
            throw SwiftPeripheralParserError.multitouchError("unsupported trackpad array size")
          }
          tokens.append(.bytes(Data([UInt8(0x80 + elements.count)])))
          for element in elements {
            try emit(element)
          }
        case .string(let text):
          var raw = Data(text.utf8)
          raw.append(0)
          if raw.count < 0x18 {
            tokens.append(.bytes(Data([UInt8(0x60 + raw.count)])))
          } else if raw.count <= 0xFF {
            tokens.append(.bytes(Data([0x78, UInt8(raw.count)])))
          } else {
            throw SwiftPeripheralParserError.multitouchError("unsupported trackpad string length")
          }
          tokens.append(.bytes(raw))
        case .integer(let signed):
          guard signed >= 0, signed <= Int64(UInt32.max) else {
            throw SwiftPeripheralParserError.multitouchError("unsupported trackpad integer")
          }
          let val = UInt32(signed)
          if val < 0x18 {
            tokens.append(.bytes(Data([UInt8(val)])))
          } else if val <= 0xFF {
            tokens.append(.bytes(Data([0x18, UInt8(val)])))
          } else if val <= 0xFFFF {
            var buf = Data([0x19])
            appendBigEndianUInt16(UInt16(val), to: &buf)
            tokens.append(.bytes(buf))
          } else {
            var buf = Data([0x1A])
            appendBigEndianUInt32(val, to: &buf)
            tokens.append(.bytes(buf))
          }
        case .data(let raw):
          guard raw.count <= 0xFFFF else {
            throw SwiftPeripheralParserError.multitouchError("unsupported trackpad blob length")
          }
          tokens.append(.align(4, 3))
          var hdr = Data([0x59])
          appendBigEndianUInt16(UInt16(raw.count), to: &hdr)
          tokens.append(.bytes(hdr))
          tokens.append(.bytes(raw))
        }
      }

      try emit(.array(items))

      var ifaceOffset: Int?
      var blob = Data()
      for token in tokens {
        switch token {
        case .ifacePlaceholder:
          guard ifaceOffset == nil else {
            throw SwiftPeripheralParserError.multitouchError(
              "multiple bInterfaceNumber placeholders in trackpad plist"
            )
          }
          ifaceOffset = blob.count
          blob.append(0x00)
        case .align(let alignment, let prefixBytes):
          let rem = (blob.count + prefixBytes) % alignment
          if rem != 0 {
            let pad = alignment - rem
            blob.append(Data(repeating: 0xD3, count: pad))
          }
        case .bytes(let chunk):
          blob.append(chunk)
        }
      }

      guard let resolvedIfaceOffset = ifaceOffset else {
        throw SwiftPeripheralParserError.multitouchError(
          "trackpad plist missing bInterfaceNumber placeholder"
        )
      }

      var header = Data()
      header.append(contentsOf: "HIDF".utf8)
      appendLittleEndianUInt32(1, to: &header)
      appendLittleEndianUInt32(32, to: &header)
      appendLittleEndianUInt32(UInt32(blob.count), to: &header)
      appendLittleEndianUInt32(UInt32(resolvedIfaceOffset), to: &header)
      header.append(Data(count: 12))
      header.append(blob)
      return header
    }

    public static func extractFromIM4P(
      machine: String,
      im4pData: Data
    ) throws -> [(String, SwiftFirmwareFile)] {
      let extracted = try IMG4PayloadExtractor.extract(from: im4pData)
      guard extracted.type == "mtfw" else {
        throw SwiftPeripheralParserError.multitouchError(
          "expected IM4P type 'mtfw', got '\(extracted.type)'"
        )
      }
      let plist = try parsePlistXML(extracted.data)
      guard case .dict(let pairs) = plist else {
        throw SwiftPeripheralParserError.multitouchError("multitouch plist root must be a <dict>")
      }
      var collected = Set<String>()
      var results: [(String, SwiftFirmwareFile)] = []
      for (key, value) in pairs {
        let kind = deviceKeyToKind(key)
        guard kind != .unknown else { continue }
        let filename: String
        let binary: Data
        switch kind {
        case .trackpad:
          filename = "apple/tpmtfw-\(machine).bin"
          binary = try serializeTrackpad(value)
        case .touchbar:
          filename = "apple/dfrmtfw-\(machine).bin"
          binary = try serializeTouchbar(value)
        case .unknown:
          continue
        }
        guard collected.insert(filename).inserted else {
          throw SwiftPeripheralParserError.multitouchError(
            "tried to collect firmware \(filename) twice"
          )
        }
        results.append((filename, SwiftFirmwareFile(name: filename, data: binary)))
      }
      return results.sorted(by: { $0.0 < $1.0 })
    }

    /// Scans `fudFirmwareDirectory` (`j*/Multitouch.im4p`) and returns sorted firmware files.
    public static func collect(
      from fudFirmwareDirectory: URL,
      allowConfinedSymlinks: Bool = false
    ) throws -> [(String, SwiftFirmwareFile)] {
      guard FileManager.default.fileExists(atPath: fudFirmwareDirectory.path) else {
        return []
      }
      let resolvedRoot = try SwiftBoundedFileReader.realpathURL(of: fudFirmwareDirectory)
      let entries: [String]
      do {
        entries = try FileManager.default.contentsOfDirectory(atPath: resolvedRoot.path).sorted()
      } catch {
        throw SwiftPeripheralParserError.multitouchError(
          "cannot list fud_firmware directory: \(error)"
        )
      }

      var output: [(String, SwiftFirmwareFile)] = []
      for fname in entries {
        guard fname.hasPrefix("j") else { continue }
        let machineDir = resolvedRoot.appendingPathComponent(fname)
        var dirStat = stat()
        guard stat(machineDir.path, &dirStat) == 0, (dirStat.st_mode & S_IFMT) == S_IFDIR else {
          continue
        }
        let mtfwURL = machineDir.appendingPathComponent("Multitouch.im4p")
        let resolvedURL: URL
        if allowConfinedSymlinks {
          guard
            let confined = try SwiftBoundedFileReader.resolveConfined(mtfwURL, within: resolvedRoot)
          else {
            continue
          }
          resolvedURL = confined
        } else {
          var st = stat()
          if lstat(mtfwURL.path, &st) != 0 {
            continue
          }
          resolvedURL = mtfwURL
        }
        let im4p = try SwiftBoundedFileReader.readRegularFile(
          at: resolvedURL, followSymlinks: false)
        output.append(contentsOf: try extractFromIM4P(machine: fname, im4pData: im4p))
      }
      return output.sorted(by: { $0.0 < $1.0 })
    }

    private static func trimTrailingNULs(_ data: Data) -> Data {
      var end = data.endIndex
      while end > data.startIndex && data[data.index(before: end)] == 0 {
        end = data.index(before: end)
      }
      return Data(data[data.startIndex..<end])
    }
  }

  // MARK: - ASMedia & Kernel (exact port of .28/asahi_firmware/{asmedia.py, kernel.py})

  public enum SwiftASMediaExtractor {
    public static let magic = Data("2214A_RCFG".utf8)
    public static let expectedSize = 0x18000
    public static let firmwareName = "asmedia/asm2214a-apple.bin"

    public static func extract(from rawKernel: Data) throws -> SwiftFirmwareFile {
      let kernel = rawKernel.startIndex == 0 ? rawKernel : Data(rawKernel)
      guard let range = kernel.range(of: magic) else {
        throw SwiftPeripheralParserError.asmediaError("Could not find ASMedia firmware")
      }
      let offset = range.lowerBound
      guard offset + 0x33 <= kernel.count else {
        throw SwiftPeripheralParserError.asmediaError("Truncated ASMedia firmware header")
      }
      let size = Int(readLittleEndianUInt32(kernel, at: offset + 0x2F))
      guard size == expectedSize else {
        throw SwiftPeripheralParserError.asmediaError(
          String(format: "Unexpected ASMedia firmware size 0x%x", size)
        )
      }
      let dataStart = offset + 0x33
      guard dataStart + size <= kernel.count else {
        throw SwiftPeripheralParserError.asmediaError("Truncated ASMedia firmware payload")
      }
      let blob = kernel.subdata(in: dataStart..<(dataStart + size))
      return SwiftFirmwareFile(name: firmwareName, data: blob)
    }
  }

  public enum SwiftKernelFirmwareParser {
    public static func collect(from sourcePath: URL) throws -> [(String, SwiftFirmwareFile)] {
      var st = stat()
      guard stat(sourcePath.path, &st) == 0 else {
        throw SwiftPeripheralParserError.kernelError("Kernel path not found: \(sourcePath.path)")
      }
      let kernelURL: URL
      if (st.st_mode & S_IFMT) == S_IFDIR {
        let entries: [String]
        do {
          entries = try FileManager.default.contentsOfDirectory(atPath: sourcePath.path).sorted()
        } catch {
          throw SwiftPeripheralParserError.kernelError(
            "cannot list kernel directory \(sourcePath.path): \(error)"
          )
        }
        guard let match = entries.first(where: { $0.hasPrefix("kernelcache") }) else {
          throw SwiftPeripheralParserError.kernelError("Could not find kernelcache")
        }
        kernelURL = sourcePath.appendingPathComponent(match)
      } else {
        kernelURL = sourcePath
      }

      let im4p = try SwiftBoundedFileReader.readRegularFile(
        at: kernelURL,
        maxBytes: 256 * 1024 * 1024,
        followSymlinks: false
      )
      return try collect(fromKernelIM4PData: im4p)
    }

    public static func collect(fromKernelIM4PData im4p: Data) throws -> [(
      String, SwiftFirmwareFile
    )] {
      let extracted = try IMG4PayloadExtractor.extract(from: im4p)
      let asmedia = try SwiftASMediaExtractor.extract(from: extracted.data)
      return [(asmedia.name, asmedia)]
    }
  }

  // MARK: - ALS (exact port of .28/asahi_firmware/als.py + omarchy_als.py)

  public enum SwiftALSFirmwareParser {
    public static let legacyFirmwareName = "apple/aop-als-cal.bin"
    public static let neoFirmwareName = "apple/j700-aop-als-cal.bin"
    public static let lsciSize = 156
    public static let neoSetupOpcode: UInt64 = 0x0746_B8D6_6515_2E31

    /// Exact port of `omarchy_als.calibration`: converts a 156-byte LSCI 4.5 record
    /// into the 80-byte J700 CT817 AOP setup ABI (`<QQ14f8x`).
    public static func compileNeoCalibration(lsci raw: Data) throws -> Data {
      let lsci = raw.startIndex == 0 ? raw : Data(raw)
      guard lsci.count == lsciSize else {
        throw SwiftPeripheralParserError.alsError("expected a 156-byte exbright LSCI record")
      }
      guard lsci[0] == 0x05 && lsci[1] == 0x04 else {
        throw SwiftPeripheralParserError.alsError(
          "unsupported exbright LSCI version (expected 4.5)")
      }
      guard Int(readLittleEndianUInt16(lsci, at: 4)) == lsciSize else {
        throw SwiftPeripheralParserError.alsError(
          "exbright LSCI size field disagrees with its record")
      }

      var floats: [Float] = []
      floats.reserveCapacity(14)
      for idx in 0..<5 {
        let rawCoeff = readLittleEndianInt32(lsci, at: 28 + idx * 4)
        floats.append(Float(Double(rawCoeff) / 65536.0))
      }
      floats.append(1.0)

      let gainGroups = [[58, 62, 66], [60, 64, 68]]
      for offsets in gainGroups {
        let values = offsets.map { readLittleEndianUInt16(lsci, at: $0) }
        if values.contains(0) {
          throw SwiftPeripheralParserError.alsError("exbright LSCI contains a zero gain ratio")
        }
        floats.append(1.0)
        for value in values {
          floats.append(Float(Double(value) / 255.0))
        }
      }

      var out = Data()
      out.reserveCapacity(80)
      appendLittleEndianUInt64(neoSetupOpcode, to: &out)
      appendLittleEndianUInt64(56, to: &out)
      for value in floats {
        appendLittleEndianUInt32(value.bitPattern, to: &out)
      }
      out.append(Data(count: 8))
      return out
    }

    /// Exact port of `omarchy_als.from_ioreg`: locates exactly one `exbright` node's
    /// `LSCI` property anywhere in the IORegistry plist tree and validates it.
    public static func parseExbrightLSCI(fromIORegPlist data: Data) throws -> Data {
      let plistObject: Any
      do {
        plistObject = try PropertyListSerialization.propertyList(
          from: data,
          options: [],
          format: nil
        )
      } catch {
        throw SwiftPeripheralParserError.alsError(
          "invalid exbright IORegistry property list: \(error)"
        )
      }
      guard let roots = plistObject as? [Any] else {
        throw SwiftPeripheralParserError.alsError(
          "expected IORegistry roots in the exbright property list"
        )
      }

      var found: [Data] = []
      var pending = roots
      while let current = pending.popLast() {
        guard let node = current as? [String: Any] else {
          throw SwiftPeripheralParserError.alsError(
            "invalid IORegistry entry in exbright property list"
          )
        }
        if (node["IORegistryEntryName"] as? String) == "exbright",
          let rawLSCI = node["LSCI"]
        {
          guard let lsciData = rawLSCI as? Data else {
            throw SwiftPeripheralParserError.alsError("expected a 156-byte exbright LSCI record")
          }
          found.append(lsciData)
        }
        if let rawChildren = node["IORegistryEntryChildren"] {
          guard let children = rawChildren as? [Any] else {
            throw SwiftPeripheralParserError.alsError(
              "invalid IORegistry children in exbright property list"
            )
          }
          pending.append(contentsOf: children)
        }
      }

      guard found.count == 1 else {
        throw SwiftPeripheralParserError.alsError(
          "expected one exbright LSCI record, found \(found.count)"
        )
      }
      _ = try compileNeoCalibration(lsci: found[0])
      return found[0]
    }

    /// Collects J700 Neo ALS firmware (`apple/j700-aop-als-cal.bin`) and raw 156-byte LSCI
    /// from pre-acquired `exbright` IORegistry plist bytes.
    public static func collectNeo(
      fromExbrightIORegPlist data: Data
    ) throws -> (file: SwiftFirmwareFile, rawLSCI: Data) {
      let rawLSCI = try parseExbrightLSCI(fromIORegPlist: data)
      let compiled = try compileNeoCalibration(lsci: rawLSCI)
      return (SwiftFirmwareFile(name: neoFirmwareName, data: compiled), rawLSCI)
    }

    /// Exact port of `.28/asahi_firmware/als.py`: parses pre-acquired `als` IORegistry
    /// plist bytes and optional pre-acquired `HmCA*` raw factorydata files.
    public static func collectLegacy(
      fromALSIORegPlist plistData: Data?,
      factoryDataDirectory: URL? = nil
    ) throws -> [(String, SwiftFirmwareFile)] {
      guard let plistData, !plistData.isEmpty else {
        return []
      }
      let plistObject: Any
      do {
        plistObject = try PropertyListSerialization.propertyList(
          from: plistData,
          options: [],
          format: nil
        )
      } catch {
        return []
      }
      guard let tree = plistObject as? [[String: Any]],
        let level0 = tree.first,
        let c1 = level0["IORegistryEntryChildren"] as? [[String: Any]],
        let level1 = c1.first,
        let c2 = level1["IORegistryEntryChildren"] as? [[String: Any]],
        let level2 = c2.first,
        let c3 = level2["IORegistryEntryChildren"] as? [[String: Any]],
        let level3 = c3.first,
        let calData = level3["CalibrationData"] as? Data
      else {
        return []
      }

      var output: [(String, SwiftFirmwareFile)] = [
        (legacyFirmwareName, SwiftFirmwareFile(name: legacyFirmwareName, data: calData))
      ]

      if let factoryDataDirectory {
        output.append(contentsOf: collectRawHmCA(from: factoryDataDirectory))
      }
      return output.sorted(by: { $0.0 < $1.0 })
    }

    public static func collectRawHmCA(from factoryDirectory: URL) -> [(String, SwiftFirmwareFile)] {
      guard
        let entries = try? FileManager.default.contentsOfDirectory(atPath: factoryDirectory.path)
      else {
        return []
      }
      var results: [(String, SwiftFirmwareFile)] = []
      for name in entries.sorted() where name.hasPrefix("HmCA") {
        let url = factoryDirectory.appendingPathComponent(name)
        guard let data = try? SwiftBoundedFileReader.readRegularFile(at: url, followSymlinks: false)
        else { continue }
        let fwName = "apple/\(name)"
        results.append((fwName, SwiftFirmwareFile(name: fwName, data: data)))
      }
      return results
    }
  }
#endif
