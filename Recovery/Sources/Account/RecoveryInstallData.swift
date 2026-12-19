import Darwin
import Foundation

/// Installation-specific inputs live beside the immutable signed Recovery app.
public enum RecoveryInstallData {
  public static let relativePath = "Aurora/Recovery/InstallData"

  public static func directory(system: URL) throws -> URL {
    var path = system
    for name in relativePath.split(separator: "/") {
      path.appendPathComponent(String(name), isDirectory: true)
      var info = stat()
      if lstat(path.path, &info) == 0 {
        guard info.st_mode & S_IFMT == S_IFDIR else {
          throw AccountSetupFailure("The Recovery installation data path is unsuitable.")
        }
      } else if errno != ENOENT {
        throw AccountSetupFailure("The Recovery installation data path could not be read.")
      }
    }
    return path
  }

  public static func configuration(system: URL, appName: String) throws -> URL {
    let external = try directory(system: system)
    if FileManager.default.fileExists(atPath: external.path) {
      return external.appendingPathComponent("install-config.json")
    }
    // Read old embedded data only to discover/migrate a prior installation.
    return system.appendingPathComponent(appName + "/Contents/Resources/install-config.json")
  }

  @discardableResult public static func migrateLegacy(
    system: URL, appName: String, target: RecoveryAccountTarget,
    read: (URL, Int) throws -> Data = RecoveryAccountInstaller.protectedRead
  ) throws -> URL {
    let fm = FileManager.default
    let destination = try directory(system: system)
    if fm.fileExists(atPath: destination.path) {
      _ = try verifiedBaseline(resources: destination, target: target, read: read)
      return destination
    }
    let resources = system.appendingPathComponent(appName + "/Contents/Resources")
    var legacy = system
    for name in [appName, "Contents", "Resources"] {
      legacy.appendPathComponent(name)
      try requireDirectory(legacy)
    }
    let (config, manifest, verified) = try verifiedBaseline(
      resources: resources, target: target, read: read)
    let parent = destination.deletingLastPathComponent()
    try fm.createDirectory(
      at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    _ = try directory(system: system)
    let temporary = parent.appendingPathComponent(".install-data-" + UUID().uuidString)
    try fm.createDirectory(
      at: temporary, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? fm.removeItem(at: temporary) }
    try RecoveryFileTransaction.write(
      config, to: temporary.appendingPathComponent("install-config.json"))
    for (name, bytes) in verified {
      let output = temporary.appendingPathComponent("AuraPayloads/" + name)
      try fm.createDirectory(
        at: output.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try RecoveryFileTransaction.write(bytes, to: output)
    }
    try RecoveryFileTransaction.write(
      manifest, to: temporary.appendingPathComponent("AuraPayloads/manifest.json"))
    try RecoveryFileTransaction.flushTree(temporary)
    try fm.moveItem(at: temporary, to: destination)
    try RecoveryFileTransaction.flushDirectory(parent)
    return destination
  }

  public static func payloadDirectory(system: URL) throws -> URL {
    let path = try directory(system: system).appendingPathComponent("AuraPayloads")
    try requireDirectory(path)
    return path
  }

  private static func requireDirectory(_ path: URL) throws {
    var info = stat()
    guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
      throw AccountSetupFailure("The Recovery payload directory is unsuitable.")
    }
  }

  private static func verifiedBaseline(
    resources: URL, target: RecoveryAccountTarget, read: (URL, Int) throws -> Data
  ) throws -> (Data, Data, [String: Data]) {
    let config = try read(resources.appendingPathComponent("install-config.json"), 65536)
    try validateTarget(config, target)
    let stage1 = try stage1Payload(config)
    let payloads = resources.appendingPathComponent("AuraPayloads")
    try requireDirectory(payloads)
    let manifest = try read(payloads.appendingPathComponent("manifest.json"), 1 << 20)
    guard let value = try JSONSerialization.jsonObject(with: manifest) as? [String: Any],
      value["schema"] as? Int == 2,
      let files = value["files"] as? [String: [String: Any]]
    else { throw AccountSetupFailure("The old Recovery payload manifest is invalid.") }
    let required: Set<String> = [
      stage1, "raw/boot.bin", "vendorfw/firmware.tar",
      "vendorfw/firmware.cpio", "vendorfw/manifest.txt",
    ]
    let allowed = required.union(["vendorfw/u-boot/asmedia/asm2214a-apple.bin"])
    guard required.isSubset(of: files.keys), Set(files.keys).isSubset(of: allowed) else {
      throw AccountSetupFailure("The old Recovery payload inventory is invalid.")
    }
    var verified: [String: Data] = [:]
    for (name, entry) in files {
      var path = payloads
      for component in name.split(separator: "/") {
        path.appendPathComponent(String(component))
        var info = stat()
        guard lstat(path.path, &info) == 0, info.st_mode & S_IFMT != S_IFLNK else {
          throw AccountSetupFailure("The old Recovery payload path is unsuitable.")
        }
      }
      let bytes = try read(path, name.hasSuffix(".txt") ? 1 << 20 : 256 << 20)
      let hash = RecoveryDigest.sha256(bytes)
      guard entry["bytes"] as? Int == bytes.count, entry["sha256"] as? String == hash else {
        throw AccountSetupFailure("The old Recovery payload changed before migration.")
      }
      verified[name] = bytes
    }
    return (config, manifest, verified)
  }

  /// The Stage 1 payload an installation of this boot mode keeps
  /// (AuraBootMode.stage1Path; omarchy_recovery.py BOOT_MODES): the raw image
  /// on M1 to M3 and a Neo installed raw, aura's Mach-O boot object on an
  /// execute-window chip (M4, A18 Pro and later). An installation recorded
  /// before boot modes is raw.
  static func stage1Payload(_ config: Data) throws -> String {
    guard let object = try JSONSerialization.jsonObject(with: config) as? [String: Any] else {
      throw AccountSetupFailure("The Recovery data belongs to another installation.")
    }
    guard let value = object["bootMode"] else { return "raw/aura-raw.bin" }
    switch value as? String {
    case "raw"?: return "raw/aura-raw.bin"
    case "macho"?: return "macho/aura-boot.macho"
    default: throw AccountSetupFailure("The old Recovery payload manifest is invalid.")
    }
  }

  private static func validateTarget(_ config: Data, _ target: RecoveryAccountTarget) throws {
    guard let object = try JSONSerialization.jsonObject(with: config) as? [String: Any],
      object["schema"] as? Int == 2,
      object["systemUUID"] as? String == target.systemUUID,
      object["groupUUID"] as? String == target.groupUUID,
      object["prebootUUID"] as? String == target.prebootUUID
    else { throw AccountSetupFailure("The Recovery data belongs to another installation.") }
  }

  public static func appInventory(at appURL: URL) throws -> RecoveryAppInventory {
    let rootPath = stripTrailingSlashes(appURL.path)
    var rootInfo = stat()
    guard lstat(rootPath, &rootInfo) == 0, (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
      throw AccountSetupFailure("native Recovery app template is missing")
    }
    var files: [String: RecoveryAppInventoryEntry] = [:]
    try walkAppInventory(directoryPath: rootPath, relativePrefix: "", files: &files)
    return RecoveryAppInventory(schema: 1, buildMode: "recovery", files: files)
  }

  public static func encodeAppInventoryJSON(_ inventory: RecoveryAppInventory) -> Data {
    var lines: [String] = []
    lines.append("{")
    lines.append("  \"buildMode\": \(jsonEscapeASCII(inventory.buildMode)),")
    let sortedPaths = inventory.files.keys.sorted {
      $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars)
    }
    if sortedPaths.isEmpty {
      lines.append("  \"files\": {},")
    } else {
      lines.append("  \"files\": {")
      for (index, relativePath) in sortedPaths.enumerated() {
        let entry = inventory.files[relativePath]!
        let suffix = index + 1 == sortedPaths.count ? "" : ","
        lines.append("    \(jsonEscapeASCII(relativePath)): {")
        lines.append("      \"bytes\": \(entry.bytes),")
        lines.append("      \"sha256\": \(jsonEscapeASCII(entry.sha256))")
        lines.append("    }\(suffix)")
      }
      lines.append("  },")
    }
    lines.append("  \"schema\": \(inventory.schema)")
    lines.append("}")
    return Data((lines.joined(separator: "\n") + "\n").utf8)
  }

  public static func appInventoryJSON(at appURL: URL) throws -> Data {
    encodeAppInventoryJSON(try appInventory(at: appURL))
  }

  public static func writeAppInventory(appURL: URL, outputURL: URL) throws {
    let outputPath = stripTrailingSlashes(outputURL.path)
    var existingInfo = stat()
    if lstat(outputPath, &existingInfo) == 0 {
      guard (existingInfo.st_mode & S_IFMT) == S_IFREG else {
        throw AccountSetupFailure("refusing to write Recovery inventory to a non-regular entry")
      }
    } else if errno != ENOENT {
      throw AccountSetupFailure("Recovery inventory output path cannot be inspected")
    }
    let parentPath = stripTrailingSlashes(outputURL.deletingLastPathComponent().path)
    var parentInfo = stat()
    guard stat(parentPath, &parentInfo) == 0, (parentInfo.st_mode & S_IFMT) == S_IFDIR else {
      throw AccountSetupFailure("Recovery inventory output directory is missing")
    }
    let encoded = try appInventoryJSON(at: appURL)
    try RecoveryFileTransaction.write(encoded, to: outputURL, protect: false)
  }

  private static let appleDoubleMagic: [UInt8] = [0x00, 0x05, 0x16, 0x07]

  private static func stripTrailingSlashes(_ path: String) -> String {
    var trimmed = path
    while trimmed.count > 1 && trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    return trimmed
  }

  private static func walkAppInventory(
    directoryPath: String,
    relativePrefix: String,
    files: inout [String: RecoveryAppInventoryEntry]
  ) throws {
    let fd = open(directoryPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      throw AccountSetupFailure("native Recovery app template is incomplete")
    }
    guard let directory = fdopendir(fd) else {
      close(fd)
      throw AccountSetupFailure("native Recovery app template is incomplete")
    }
    defer { closedir(directory) }

    var names: [String] = []
    while true {
      errno = 0
      guard let entry = readdir(directory) else {
        if errno != 0 {
          throw AccountSetupFailure("native Recovery app template is incomplete")
        }
        break
      }
      let name = withUnsafePointer(to: entry.pointee.d_name) { pointer in
        pointer.withMemoryRebound(to: CChar.self, capacity: Int(MAXNAMLEN) + 1) { cString in
          String(cString: cString)
        }
      }
      if name == "." || name == ".." {
        continue
      }
      names.append(name)
    }

    names.sort { $0.unicodeScalars.lexicographicallyPrecedes($1.unicodeScalars) }

    for name in names {
      let childPath = directoryPath == "/" ? "/" + name : directoryPath + "/" + name
      let relativePath = relativePrefix.isEmpty ? name : relativePrefix + "/" + name
      var info = stat()
      guard lstat(childPath, &info) == 0 else {
        throw AccountSetupFailure("native Recovery app template is incomplete")
      }
      switch info.st_mode & S_IFMT {
      case S_IFDIR:
        try walkAppInventory(directoryPath: childPath, relativePrefix: relativePath, files: &files)
      case S_IFREG:
        if isAppleDoubleSidecar(path: childPath, name: name, parentPath: directoryPath) {
          continue
        }
        let bytes = try readRegularFile(at: childPath)
        files[relativePath] = RecoveryAppInventoryEntry(
          bytes: bytes.count, sha256: RecoveryDigest.sha256(bytes))
      default:
        throw AccountSetupFailure("native Recovery app contains a non-regular entry")
      }
    }
  }

  private static func isAppleDoubleSidecar(path: String, name: String, parentPath: String) -> Bool {
    guard name.hasPrefix("._"), name != "._" else { return false }
    let companionPath: String
    if name == "._." {
      companionPath = parentPath
    } else if name == "._.." {
      return false
    } else {
      let companionName = String(name.dropFirst(2))
      companionPath = parentPath == "/" ? "/" + companionName : parentPath + "/" + companionName
    }
    var companionInfo = stat()
    guard lstat(companionPath, &companionInfo) == 0 else { return false }
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return false }
    defer { close(fd) }
    var fileInfo = stat()
    guard fstat(fd, &fileInfo) == 0, (fileInfo.st_mode & S_IFMT) == S_IFREG else { return false }
    var header = [UInt8](repeating: 0, count: appleDoubleMagic.count)
    let expectedCount = header.count
    var totalRead = 0
    while totalRead < expectedCount {
      let n = header.withUnsafeMutableBytes { buffer in
        read(fd, buffer.baseAddress!.advanced(by: totalRead), buffer.count - totalRead)
      }
      if n < 0 {
        if errno == EINTR { continue }
        return false
      }
      if n == 0 { return false }
      totalRead += n
    }
    return header == appleDoubleMagic
  }

  private static func readRegularFile(at path: String) throws -> Data {
    let fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else {
      throw AccountSetupFailure("native Recovery app template is incomplete")
    }
    defer { close(fd) }
    var info = stat()
    guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
      throw AccountSetupFailure("native Recovery app contains a non-regular entry")
    }
    var data = Data()
    if info.st_size > 0 && info.st_size <= 256 << 20 {
      data.reserveCapacity(Int(info.st_size))
    }
    var buffer = [UInt8](repeating: 0, count: 65536)
    while true {
      let count = buffer.withUnsafeMutableBytes { raw in
        read(fd, raw.baseAddress!, raw.count)
      }
      if count < 0 {
        if errno == EINTR { continue }
        throw AccountSetupFailure("native Recovery app template is incomplete")
      }
      if count == 0 { break }
      data.append(contentsOf: buffer[0..<count])
    }
    return data
  }

  private static func hex4(_ value: UInt32) -> String {
    let digits: [Character] = [
      "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f",
    ]
    return String([
      digits[Int((value >> 12) & 0xF)],
      digits[Int((value >> 8) & 0xF)],
      digits[Int((value >> 4) & 0xF)],
      digits[Int(value & 0xF)],
    ])
  }

  private static func jsonEscapeASCII(_ value: String) -> String {
    var result = "\""
    for scalar in value.unicodeScalars {
      let v = scalar.value
      switch v {
      case 0x22:
        result += "\\\""
      case 0x5C:
        result += "\\\\"
      case 0x08:
        result += "\\b"
      case 0x0C:
        result += "\\f"
      case 0x0A:
        result += "\\n"
      case 0x0D:
        result += "\\r"
      case 0x09:
        result += "\\t"
      case 0x20...0x7E:
        result.unicodeScalars.append(scalar)
      case 0x00...0x1F, 0x7F...0xFFFF:
        result += "\\u" + hex4(v)
      default:
        let adjusted = v - 0x10000
        let high = 0xD800 + (adjusted >> 10)
        let low = 0xDC00 + (adjusted & 0x3FF)
        result += "\\u" + hex4(high) + "\\u" + hex4(low)
      }
    }
    result += "\""
    return result
  }
}

public struct RecoveryAppInventoryEntry: Equatable, Sendable {
  public let bytes: Int
  public let sha256: String

  public init(bytes: Int, sha256: String) {
    self.bytes = bytes
    self.sha256 = sha256
  }
}

public struct RecoveryAppInventory: Equatable, Sendable {
  public let schema: Int
  public let buildMode: String
  public let files: [String: RecoveryAppInventoryEntry]

  public init(
    schema: Int = 1,
    buildMode: String = "recovery",
    files: [String: RecoveryAppInventoryEntry]
  ) {
    self.schema = schema
    self.buildMode = buildMode
    self.files = files
  }
}
