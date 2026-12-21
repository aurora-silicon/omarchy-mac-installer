#if os(macOS)
  import AuroraFirmware
  import CryptoKit
  import Darwin
  import Foundation

  /// Headless CLI entrypoints for the native installer engine: dry-run planning,
  /// `install.conf` generation/validation, Touch ID sensor calibration assembly,
  /// and vendor firmware package rebuilds.
  public enum NativeInstallerCLI {
    public struct UsageError: Error, CustomStringConvertible, Equatable, Sendable {
      public let description: String
      public init(_ description: String) { self.description = description }
    }

    public struct ExecutionError: Error, CustomStringConvertible, Equatable, Sendable {
      public let description: String
      public init(_ description: String) { self.description = description }
    }

    public static let usageText = """
      usage: AuroraInstallerCLI <subcommand> [options]

      subcommands:
        dry-run       --machine M.json --metadata META.json --payload-digest sha256:HEX
                      [--esp-archive ESP.zip]
        install-conf  --encrypt <0|1> --lane <stable|rc|testing|edge> [--out FILE]
                      or: install-conf --verify FILE
        sensor        (--records DIR | --calibration FILE --seal FILE --trust FILE) --out FILE
        vendorfw      --unit UNIT.json --base-cpio OLD.cpio --base-manifest OLD.txt
                      --machine MACHINE --board BOARD --stub-url URL --work DIR --out DIR
      """

    public static func run(arguments: [String]) async throws -> Data {
      guard let subcommand = arguments.first else {
        throw UsageError(usageText)
      }
      let rest = Array(arguments.dropFirst())
      switch subcommand {
      case "help", "--help", "-h":
        return Data((usageText + "\n").utf8)
      case "dry-run":
        return try await runDryRun(rest)
      case "install-conf":
        return try runInstallConf(rest)
      case "sensor":
        return try runSensor(rest)
      case "vendorfw":
        return try await runVendorFW(rest)
      default:
        throw UsageError("unknown subcommand '\(subcommand)'\n\n\(usageText)")
      }
    }

    static func parseOptions(_ args: [String], allowed: Set<String>) throws -> [String: String] {
      var options = [String: String]()
      var index = 0
      while index < args.count {
        let token = args[index]
        guard token.hasPrefix("--"), index + 1 < args.count else {
          throw UsageError("invalid option '\(token)'\n\n\(usageText)")
        }
        let name = String(token.dropFirst(2))
        guard allowed.contains(name) else {
          throw UsageError("unknown option '--\(name)'\n\n\(usageText)")
        }
        guard options[name] == nil else {
          throw UsageError("duplicate option '--\(name)'")
        }
        options[name] = args[index + 1]
        index += 2
      }
      return options
    }

    private static func requireOption(_ options: [String: String], _ name: String) throws -> String
    {
      guard let value = options[name], !value.isEmpty else {
        throw UsageError("missing required option '--\(name)'")
      }
      return value
    }

    private static func sha256Hex(_ data: Data) -> String {
      SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func jsonLine(_ object: [String: Any]) throws -> Data {
      try JSONSerialization.data(
        withJSONObject: object, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
        + Data("\n".utf8)
    }

    private static func writeFile(_ data: Data, to url: URL, mode: mode_t = 0o644) throws {
      try FileManager.default.createDirectory(
        at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
      guard chmod(url.path, mode) == 0 else {
        throw ExecutionError("chmod failed for \(url.path)")
      }
    }

    // MARK: - dry-run

    private static func runDryRun(_ args: [String]) async throws -> Data {
      let options = try parseOptions(
        args, allowed: ["machine", "metadata", "payload-digest", "esp-archive"])
      let machine = try requireOption(options, "machine")
      let metadata = try requireOption(options, "metadata")
      let digest = try requireOption(options, "payload-digest")
      var archive: IPSWArchive?
      if let path = options["esp-archive"] {
        archive = try await IPSWArchive.open(LocalFileRangeReader(path: path))
      }
      let output = try await NativeInstallerDryRun.run(
        machine: Data(contentsOf: URL(fileURLWithPath: machine)),
        metadata: Data(contentsOf: URL(fileURLWithPath: metadata)),
        payloadDigest: digest, archive: archive)
      return output + Data("\n".utf8)
    }

    // MARK: - install-conf

    private static func runInstallConf(_ args: [String]) throws -> Data {
      let options = try parseOptions(args, allowed: ["encrypt", "lane", "out", "verify"])
      if let verifyPath = options["verify"] {
        guard options.count == 1 else {
          throw UsageError("--verify cannot be combined with other options")
        }
        let data = try Data(contentsOf: URL(fileURLWithPath: verifyPath))
        let parsed = try InstallConf.parse(data)
        return try jsonLine([
          "encrypt": parsed.encrypt,
          "lane": parsed.lane,
          "bytes": data.count,
          "sha256": sha256Hex(data),
        ])
      }
      let encryptRaw = try requireOption(options, "encrypt")
      let encrypt: Bool
      switch encryptRaw {
      case "1", "true": encrypt = true
      case "0", "false": encrypt = false
      default: throw UsageError("--encrypt must be 0 or 1")
      }
      let lane = try requireOption(options, "lane")
      let conf = try InstallConf(encrypt: encrypt, lane: lane)
      let bytes = conf.serializedData
      if let outPath = options["out"] {
        try writeFile(bytes, to: URL(fileURLWithPath: outPath), mode: 0o644)
      }
      return bytes
    }

    // MARK: - sensor

    private static func resolveRecordFile(in dir: URL, exact: [String], prefixes: [String]) throws
      -> URL
    {
      let fm = FileManager.default
      for name in exact {
        let candidate = dir.appendingPathComponent(name)
        if fm.fileExists(atPath: candidate.path) {
          return candidate
        }
      }
      let entries = try fm.contentsOfDirectory(atPath: dir.path).sorted()
      let matches = entries.filter { entry in
        entry != "trustobject-current" && prefixes.contains(where: { entry.hasPrefix($0) })
      }
      guard matches.count == 1, let chosen = matches.first else {
        throw ExecutionError(
          "expected exactly one record matching \(exact + prefixes) in \(dir.path)")
      }
      return dir.appendingPathComponent(chosen)
    }

    private static func runSensor(_ args: [String]) throws -> Data {
      let options = try parseOptions(
        args, allowed: ["records", "calibration", "seal", "trust", "out"])
      let outPath = try requireOption(options, "out")
      let calibrationURL: URL
      let sealURL: URL
      let trustURL: URL
      if let recordsPath = options["records"] {
        guard options["calibration"] == nil, options["seal"] == nil, options["trust"] == nil else {
          throw UsageError("--records cannot be combined with --calibration/--seal/--trust")
        }
        let dir = URL(fileURLWithPath: recordsPath, isDirectory: true)
        calibrationURL = try resolveRecordFile(
          in: dir, exact: ["fscl", "fsc2"], prefixes: ["FSCl-", "FSC2-"])
        sealURL = try resolveRecordFile(in: dir, exact: ["seal"], prefixes: ["seal-"])
        trustURL = try resolveRecordFile(
          in: dir, exact: ["trust-current", "trustobject-current"], prefixes: ["trustobject-"])
      } else {
        calibrationURL = URL(fileURLWithPath: try requireOption(options, "calibration"))
        sealURL = URL(fileURLWithPath: try requireOption(options, "seal"))
        trustURL = URL(fileURLWithPath: try requireOption(options, "trust"))
      }
      let rawCalibration = try Data(contentsOf: calibrationURL)
      let seal = try Data(contentsOf: sealURL)
      let trust = try Data(contentsOf: trustURL)
      let loadable: Data
      if let alreadyPrepared = try? SignedSensorInputs.preparedCalibration(rawCalibration) {
        loadable = alreadyPrepared
      } else {
        let found = try SignedSensorInputs.calibration(in: rawCalibration)
        guard found == rawCalibration else {
          throw ExecutionError("calibration input is not a complete signed calibration record")
        }
        loadable = try SignedSensorInputs.loadableCalibration(found, seal: seal, trust: trust)
      }
      try writeFile(loadable, to: URL(fileURLWithPath: outPath), mode: 0o600)
      return try jsonLine([
        "bytes": loadable.count,
        "sha256": sha256Hex(loadable),
        "unchanged": loadable == rawCalibration,
      ])
    }

    // MARK: - vendorfw

    /// Read a SVR4 `newc` CPIO archive (`070701`) into `path -> data` for regular files.
    static func readNewc(_ data: Data) throws -> [String: Data] {
      var out = [String: Data]()
      var offset = 0
      func hexField(_ fieldOffset: Int) throws -> Int {
        guard
          let text = String(
            data: data[(offset + fieldOffset)..<(offset + fieldOffset + 8)], encoding: .ascii),
          let value = Int(text, radix: 16)
        else { throw ExecutionError("malformed cpio header at offset \(offset)") }
        return value
      }
      while offset + 110 <= data.count {
        guard String(data: data[offset..<(offset + 6)], encoding: .ascii) == "070701" else {
          throw ExecutionError("bad cpio magic at offset \(offset)")
        }
        let mode = try hexField(14)
        let size = try hexField(54)
        let nameSize = try hexField(94)
        guard nameSize >= 1, offset + 110 + nameSize <= data.count else {
          throw ExecutionError("truncated cpio filename at offset \(offset)")
        }
        let nameStart = offset + 110
        let name = String(decoding: data[nameStart..<(nameStart + nameSize - 1)], as: UTF8.self)
        var dataStart = nameStart + nameSize
        dataStart = (dataStart + 3) & ~3
        if name == "TRAILER!!!" { break }
        guard dataStart + size <= data.count else {
          throw ExecutionError("truncated cpio entry '\(name)'")
        }
        if mode & 0o170000 == 0o100000 {
          out[name] = Data(data[dataStart..<(dataStart + size)])
        }
        offset = (dataStart + size + 3) & ~3
      }
      return out
    }

    /// Verify every `FILE` entry and resolve every `LINK` entry in a base `vendorfw`
    /// package (`firmware.cpio` + `manifest.txt`), accepting optional `SOURCE <src>` fields.
    static func parseBasePackage(cpioData: Data, manifestText: String) throws -> [String: Data] {
      let raw = try readNewc(cpioData)
      var result = [String: Data]()
      let lines = manifestText.split(separator: "\n", omittingEmptySubsequences: true)
      var pendingLinks = [(name: String, target: String)]()
      for line in lines {
        let fields = line.split(separator: " ").map(String.init)
        if fields.count >= 4, fields[0] == "FILE", fields[2] == "SHA256" {
          if fields.count != 4 && !(fields.count == 6 && fields[4] == "SOURCE") {
            throw ExecutionError("malformed FILE manifest line: \(line)")
          }
          guard let bytes = raw["vendorfw/" + fields[1]], sha256Hex(bytes) == fields[3] else {
            throw ExecutionError("base file '\(fields[1])' missing or digest mismatch")
          }
          result[fields[1]] = bytes
        } else if fields.count >= 3, fields[0] == "LINK" {
          if fields.count != 3 && !(fields.count == 5 && fields[3] == "SOURCE") {
            throw ExecutionError("malformed LINK manifest line: \(line)")
          }
          pendingLinks.append((name: fields[1], target: fields[2]))
        } else {
          throw ExecutionError("unknown base manifest line: \(line)")
        }
      }
      for link in pendingLinks {
        guard let bytes = result[link.target] else {
          throw ExecutionError("base link '\(link.name)' -> missing '\(link.target)'")
        }
        result[link.name] = bytes
      }
      return result
    }

    private static func runVendorFW(_ args: [String]) async throws -> Data {
      let options = try parseOptions(
        args,
        allowed: [
          "unit", "base-cpio", "base-manifest", "machine", "board", "stub-url", "work", "out",
        ])
      let unitPath = try requireOption(options, "unit")
      let baseCpioPath = try requireOption(options, "base-cpio")
      let baseManifestPath = try requireOption(options, "base-manifest")
      let machine = try requireOption(options, "machine")
      let wifiBoard = try requireOption(options, "board")
      let stubURLString = try requireOption(options, "stub-url")
      guard let stubURL = URL(string: stubURLString) else {
        throw UsageError("invalid --stub-url '\(stubURLString)'")
      }
      let work = URL(fileURLWithPath: try requireOption(options, "work"), isDirectory: true)
      let out = URL(fileURLWithPath: try requireOption(options, "out"), isDirectory: true)
      try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
      guard chmod(work.path, 0o700) == 0 else {
        throw ExecutionError("chmod failed for \(work.path)")
      }
      let owner = getuid()
      guard
        let unit = try JSONSerialization.jsonObject(
          with: Data(contentsOf: URL(fileURLWithPath: unitPath))) as? [String: Any],
        let acousticIDInt = unit["acousticID"] as? Int,
        let board = unit["board"] as? String
      else {
        throw ExecutionError("invalid --unit JSON (requires integer acousticID and string board)")
      }
      var report = [String: Any]()

      let base = try parseBasePackage(
        cpioData: Data(contentsOf: URL(fileURLWithPath: baseCpioPath)),
        manifestText: String(contentsOfFile: baseManifestPath, encoding: .utf8))
      report["base_entries"] = base.count

      guard
        let system = try await NativeSystemWiFiFirmware.stub(
          source: stubURL, machine: machine, board: wifiBoard, owner: owner, workingDirectory: work)
      else {
        throw ExecutionError("the stub image is not covered by a radio recipe")
      }
      let radioSource = try RadioFirmwareRestoreImages.source(
        stubSource: stubURL, machine: machine, board: wifiBoard)
      report["radio_recipe_sha256"] = radioSource.plan.recipeSHA256
      report["radio_build"] = system.build
      report["radio_raw_files"] = system.snapshot.files.count
      guard system.snapshot.unresolved.isEmpty else {
        throw ExecutionError("unresolved radio links: \(system.snapshot.unresolved)")
      }
      let systemSet = try BroadcomFirmware.wifi(
        system.snapshot.files, links: system.snapshot.links)
      guard BroadcomFirmware.carriesWiFi(systemSet, board: wifiBoard) else {
        throw ExecutionError("the System volume set carries no \(wifiBoard) firmware")
      }
      var outputs = try BroadcomFirmware.replacingWiFi(base, board: wifiBoard, with: systemSet)

      let acousticID = UInt32(acousticIDInt)
      let tuningSource = try SpeakerTuningRestoreImages.source(board: board, acousticID: acousticID)
      report["tuning_recipe_sha256"] = tuningSource.plan.recipeSHA256
      report["tuning_build"] = tuningSource.build
      let root = try await NativeFirmwarePreparer(expectedOwnerID: owner).extract(
        tuningSource.plan, in: work)
      let tree = try NativeHandoffFileTree(root, protected: true, owner: owner)
      let device = NativeAudioTuningInputs.Device(
        acousticID: acousticID,
        thieleSmall: (unit["thieleSmall"] as? String).flatMap { Data(base64Encoded: $0) },
        build: tuningSource.build,
        speakerID: (unit["speakerID"] as? Int).map { UInt32($0) },
        board: board, unitID: unit["unitID"] as? String)
      let snapshot = try NativeAudioTuningInputs.snapshot(
        root: root, tree: tree, owner: owner, device: device)
      guard let snapshot else {
        throw ExecutionError("no AID\(acousticID) folder in the tuning restore image")
      }
      let tuning = try NativeAudioTuningInputs.collect({ _ in snapshot }, owner: owner)
      guard !tuning.package.isEmpty else {
        throw ExecutionError("speaker tuning not collected")
      }
      report["tuning_files"] = tuning.package.count
      for (name, data) in tuning.package {
        guard outputs[name] == nil else {
          throw ExecutionError("firmware output conflict: \(name)")
        }
        outputs[name] = data
      }

      let archives = try FirmwarePackageBuilder.build(
        outputs.keys.sorted().map { FirmwarePackageInput(name: $0, bytes: outputs[$0]!) })
      try writeFile(archives.cpio, to: out.appendingPathComponent("vendorfw/firmware.cpio"))
      try writeFile(archives.manifest, to: out.appendingPathComponent("vendorfw/manifest.txt"))
      try writeFile(archives.tar, to: out.appendingPathComponent("vendorfw/firmware.tar"))
      if let asm = outputs["asmedia/asm2214a-apple.bin"] {
        try writeFile(
          asm, to: out.appendingPathComponent("vendorfw/u-boot/asmedia/asm2214a-apple.bin"))
      }
      for (name, data) in tuning.package {
        try writeFile(data, to: out.appendingPathComponent("lib-firmware-vendor/" + name))
      }
      report["package_entries"] = outputs.count
      report["firmware.cpio"] = ["bytes": archives.cpio.count, "sha256": sha256Hex(archives.cpio)]
      report["manifest.txt"] = [
        "bytes": archives.manifest.count, "sha256": sha256Hex(archives.manifest),
      ]
      report["firmware.tar"] = ["bytes": archives.tar.count, "sha256": sha256Hex(archives.tar)]
      if let tuningManifest = tuning.package["apple/audio-tuning/manifest.json"] {
        report["tuning_manifest.json_sha256"] = sha256Hex(tuningManifest)
      }
      let reportBytes = try jsonLine(report)
      try writeFile(reportBytes, to: out.appendingPathComponent("report.json"))
      return reportBytes
    }
  }

  private struct LocalFileRangeReader: FirmwareRangeReading {
    let sizeBytes: Int
    let handle: FileHandle

    init(path: String) throws {
      handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: path))
      sizeBytes = Int(try handle.seekToEnd())
    }

    func read(offset: Int, count: Int) async throws -> Data {
      guard offset >= 0, count >= 0, offset + count <= sizeBytes else {
        throw CocoaError(.fileReadCorruptFile)
      }
      try handle.seek(toOffset: UInt64(offset))
      guard let data = try handle.read(upToCount: count), data.count == count else {
        throw CocoaError(.fileReadCorruptFile)
      }
      return data
    }
  }
#endif
