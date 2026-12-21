import CommonCrypto
import Foundation

/// Who holds the key that signs this Mac's Stage 2, chosen at setup. Stage 1
/// accepts a Stage 2 signed by any key in its key block.
public enum StartupKeyOwner: String, CaseIterable, Codable {
  /// Aurora signs the startup software it ships. The Mac holds no private key.
  case aurora
  /// Setup makes a key for this Mac and its owner signs updates with it.
  case owner
  /// Stage 1 accepts Aurora's keys and the owner's.
  case both

  public var title: String {
    switch self {
    case .aurora: return "Aurora-managed"
    case .owner: return "My own key"
    case .both: return "Both"
    }
  }
}

/// Aurora's Stage 2 signing keys, as raw 32-byte Ed25519 public keys.
public enum AuroraStage2Keys {
  /// Aurora's release keys. Empty until the release key exists; until then an
  /// Aurora-managed setup leaves the key block as aura built it.
  public static let release: [Data] = []

  /// `aurora-lab-20261111` (key id ac020765a9ed5164), the lab key that signs
  /// test builds. Only an install-config.json with `secureBootLabKey` trusts it.
  public static let lab20261111 = Data([
    0xdb, 0x81, 0xb5, 0x28, 0x32, 0x4a, 0xc8, 0x17, 0xe1, 0xc9, 0x1e, 0x62, 0x79, 0xe8, 0x3f, 0x5b,
    0xc0, 0x4d, 0xef, 0x2c, 0x51, 0xb8, 0xb5, 0x8d, 0x4e, 0xbc, 0x53, 0x21, 0x06, 0x7a, 0xe6, 0x2b,
  ])

  /// The Aurora keys a Stage 1 accepts: the release keys, plus the lab key
  /// on a lab install.
  public static func trusted(lab: Bool) -> [Data] {
    release + (lab ? [lab20261111] : [])
  }
}

/// The keys one setup puts in Stage 1's key block. A set made at setup also
/// holds the owner key's seed for the startup partition; a set rebuilt from a
/// record holds only public keys.
public struct StartupKeys {
  /// Stage 1 refuses Stage 2 signatures below this security version.
  public static let minimumSecurityVersion: UInt32 = 1

  public let owner: StartupKeyOwner
  public let auroraKeys: [Data]
  public let ownerPublicKey: Data?
  /// The owner key's 32-byte RFC 8032 seed. It goes only to the startup
  /// partition, never to a log or record.
  let ownerSeed: Data?

  /// Makes a set for `owner`, with a new owner key unless Aurora alone
  /// signs. `seed` makes the owner key's 32-byte seed.
  public static func make(
    _ owner: StartupKeyOwner, aurora: [Data] = AuroraStage2Keys.trusted(lab: false),
    seed: () throws -> Data = Ed25519.newSeed
  ) throws -> StartupKeys {
    guard owner != .aurora else {
      return StartupKeys(owner: owner, auroraKeys: aurora, ownerPublicKey: nil, ownerSeed: nil)
    }
    let made = try seed()
    return StartupKeys(
      owner: owner, auroraKeys: aurora, ownerPublicKey: Ed25519.publicKey(seed: made),
      ownerSeed: made)
  }

  /// Rebuilds a recorded set. Its owner key, if any, is public only.
  public static func recorded(
    _ owner: StartupKeyOwner, ownerPublicKey: Data?,
    aurora: [Data] = AuroraStage2Keys.trusted(lab: false)
  ) throws -> StartupKeys {
    guard (owner == .aurora) == (ownerPublicKey == nil),
      ownerPublicKey.map({ $0.count == Stage1KeyBlock.keyBytes }) ?? true
    else { throw Stage1KeyBlock.Invalid(reason: "the recorded owner key doesn't match its choice") }
    return StartupKeys(
      owner: owner, auroraKeys: aurora, ownerPublicKey: ownerPublicKey, ownerSeed: nil)
  }

  /// The set a setup receipt records, nil for a setup made before the choice existed.
  public static func recorded(
    receipt: [String: Any], aurora: [Data] = AuroraStage2Keys.trusted(lab: false)
  ) throws -> StartupKeys? {
    guard let value = receipt["startupKeys"] else { return nil }
    guard let name = value as? String, let owner = StartupKeyOwner(rawValue: name) else {
      throw Stage1KeyBlock.Invalid(reason: "the recorded key owner is unknown")
    }
    return try recorded(
      owner, ownerPublicKey: (receipt["ownerStage2PublicKey"] as? String).flatMap(bytes(hex:)),
      aurora: aurora)
  }

  /// What a setup receipt records so a later Stage 1 update fills the same
  /// keys: the choice and the owner's public key, never its seed.
  public var receiptFields: [String: String] {
    var fields = ["startupKeys": owner.rawValue]
    if let ownerPublicKey { fields["ownerStage2PublicKey"] = Self.hex(ownerPublicKey) }
    return fields
  }

  /// The keys in Stage 1's key block: Aurora's first, then the owner's.
  public var stage1Keys: [Data] {
    switch owner {
    case .aurora: return auroraKeys
    case .owner: return ownerPublicKey.map { [$0] } ?? []
    case .both: return auroraKeys + (ownerPublicKey.map { [$0] } ?? [])
    }
  }

  /// `stage1` with these keys filled in, at the minimum security version,
  /// checking without enforcing. With no keys to fill (Aurora-managed before a
  /// release key exists) the block stays as built, so Stage 1 keeps the key
  /// built into it.
  public func filled(_ stage1: Data) throws -> Data {
    if stage1Keys.isEmpty { return stage1 }
    return try Stage1KeyBlock.filled(
      stage1, keys: stage1Keys, minimumSecurityVersion: Self.minimumSecurityVersion)
  }

  /// One line for the installer log: the choice and key ids, never key bytes.
  public var summary: String {
    let choice = "Startup security keys: \(owner.title.lowercased()) (\(owner.rawValue))"
    if stage1Keys.isEmpty {
      return choice
        + ": no Aurora release key yet, so the Stage 1 key block is left empty and Stage 1 keeps its built-in key; signatures checked, not enforced."
    }
    let missing =
      owner == .both && auroraKeys.isEmpty
      ? " No Aurora release key yet, so only the owner key." : ""
    return choice + "; Stage 1 key ids " + stage1Keys.map(Self.keyID).joined(separator: ", ")
      + "; minimum security version \(Self.minimumSecurityVersion); signatures checked, not enforced."
      + missing
  }

  /// aura's key id: the first 8 bytes of the public key's SHA-256, in hex.
  public static func keyID(_ publicKey: Data) -> String {
    var digest = [UInt8](repeating: 0, count: Int(CC_SHA256_DIGEST_LENGTH))
    Data(publicKey).withUnsafeBytes {
      _ = CC_SHA256($0.baseAddress, CC_LONG(publicKey.count), &digest)
    }
    return hex(Data(digest.prefix(8)))
  }

  public static func hex(_ bytes: Data) -> String {
    bytes.map { String(format: "%02x", $0) }.joined()
  }

  public static func bytes(hex: String) -> Data? {
    guard hex.count % 2 == 0, hex.allSatisfy(\.isHexDigit) else { return nil }
    var result = Data()
    var index = hex.startIndex
    while index < hex.endIndex {
      let next = hex.index(index, offsetBy: 2)
      guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
      result.append(byte)
      index = next
    }
    return result
  }
}

/// The startup security policy Linux's first boot reads from the startup
/// partition. Measured boot and attestation never stop a Mac from starting;
/// enforcing refuses to start software that fails verification.
public struct StartupSecurityPolicy: Equatable {
  public let measuredBoot: Bool
  public let enforce: Bool

  public init(measuredBoot: Bool, enforce: Bool) {
    self.measuredBoot = measuredBoot
    self.enforce = enforce
  }

  /// The policy an installation's configuration asks for, or nil when it sets
  /// neither key, so setup writes no policy file and Linux keeps both off.
  public static func configured(measuredBoot: Bool?, enforce: Bool?) -> StartupSecurityPolicy? {
    guard measuredBoot != nil || enforce != nil else { return nil }
    return StartupSecurityPolicy(measuredBoot: measuredBoot ?? false, enforce: enforce ?? false)
  }

  /// `MEASURED_BOOT=on|off` and `ENFORCE=on|off`, one per line.
  public var recordBytes: Data {
    Data("MEASURED_BOOT=\(Self.word(measuredBoot))\nENFORCE=\(Self.word(enforce))\n".utf8)
  }

  /// What a setup receipt records so later updates keep the same policy.
  public var receiptFields: [String: String] {
    ["measuredBoot": Self.word(measuredBoot), "secureBootEnforce": Self.word(enforce)]
  }

  /// One line for the installer log.
  public var summary: String {
    "Startup security policy: measured boot \(Self.word(measuredBoot)), enforcing \(Self.word(enforce))."
  }

  private static func word(_ on: Bool) -> String { on ? "on" : "off" }
}

/// The owner key hand-off on the startup partition. Linux's first boot moves
/// the key into its encrypted root and wipes these copies.
public enum StartupKeyFiles {
  /// The 32-byte owner key seed.
  public static let privateKey = "aurora/secboot/stage2.key"
  /// The owner key's 32-byte public key.
  public static let publicKey = "aurora/secboot/stage2.pub"
  /// `KEY_OWNER=aurora|owner|both`.
  public static let ownerRecord = "aurora/secboot/owner"
  /// `MEASURED_BOOT=on|off` and `ENFORCE=on|off`. Absent means both off.
  public static let policyRecord = "aurora/secboot/policy"

  public struct Changed: Error, LocalizedError {
    public var errorDescription: String? {
      "The startup partition's security key files changed; the setup record was kept."
    }
  }

  public static func ownerRecordBytes(_ owner: StartupKeyOwner) -> Data {
    Data("KEY_OWNER=\(owner.rawValue)\n".utf8)
  }

  /// The files a set leaves on the startup partition, relative to its root.
  /// An Aurora-managed set leaves only the owner record.
  public static func contents(_ keys: StartupKeys) throws -> [(path: String, bytes: Data)] {
    let record = (ownerRecord, ownerRecordBytes(keys.owner))
    guard keys.owner != .aurora else { return [record] }
    guard let seed = keys.ownerSeed, let pub = keys.ownerPublicKey,
      seed.count == Stage1KeyBlock.keyBytes, pub.count == Stage1KeyBlock.keyBytes
    else { throw Stage1KeyBlock.Invalid(reason: "the owner key is missing") }
    return [(publicKey, pub), (privateKey, seed), record]
  }

  /// Writes the set's files with `save` and removes an earlier owner key that
  /// an Aurora-managed set no longer uses.
  public static func write(
    _ keys: StartupKeys, esp: URL, save: (Data, URL) throws -> Void
  ) throws {
    let files = try contents(keys)
    if keys.owner == .aurora {
      for path in [privateKey, publicKey] {
        try removeIfPresent(esp.appendingPathComponent(path))
      }
    }
    for file in files { try save(file.bytes, esp.appendingPathComponent(file.path)) }
  }

  /// Writes the startup security policy with `save`.
  public static func write(
    _ policy: StartupSecurityPolicy, esp: URL, save: (Data, URL) throws -> Void
  ) throws {
    try save(policy.recordBytes, esp.appendingPathComponent(policyRecord))
  }

  /// Checks the policy record on the partition against `policy`.
  public static func verify(_ policy: StartupSecurityPolicy, esp: URL) throws {
    guard (try? Data(contentsOf: esp.appendingPathComponent(policyRecord))) == policy.recordBytes
    else { throw Changed() }
  }

  /// Checks that the partition holds no policy record, as after a setup that
  /// configures none.
  public static func verifyNoPolicy(esp: URL) throws {
    guard !FileManager.default.fileExists(atPath: esp.appendingPathComponent(policyRecord).path)
    else { throw Changed() }
  }

  /// Removes a policy record an earlier setup left, so a setup without one
  /// leaves both measured boot and enforcing off.
  public static func removePolicy(esp: URL) throws {
    try removeIfPresent(esp.appendingPathComponent(policyRecord))
  }

  /// Removes every hand-off file, as when setup is rolled back.
  public static func remove(esp: URL) throws {
    for path in [privateKey, publicKey, ownerRecord, policyRecord] {
      try removeIfPresent(esp.appendingPathComponent(path))
    }
  }

  /// Checks the owner record and public key on the partition against `keys`.
  public static func verify(_ keys: StartupKeys, esp: URL) throws {
    let record = try? Data(contentsOf: esp.appendingPathComponent(ownerRecord))
    let pub = try? Data(contentsOf: esp.appendingPathComponent(publicKey))
    guard record == ownerRecordBytes(keys.owner),
      keys.owner == .aurora || (pub != nil && pub == keys.ownerPublicKey)
    else { throw Changed() }
  }

  private static func removeIfPresent(_ url: URL) throws {
    // A hand-off file may be absent. Never recursively remove a directory
    // that happens to have the same name on the startup partition.
    if unlink(url.path) != 0 {
      let code = errno
      if code != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
    }
  }
}
