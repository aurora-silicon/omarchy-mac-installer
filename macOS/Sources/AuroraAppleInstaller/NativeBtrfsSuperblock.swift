#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation

  /// Read-only inspection of a Linux Btrfs primary superblock without mounting.
  struct NativeBtrfsSuperblock: Equatable, Sendable {
    static let primaryOffset: UInt64 = 0x10000
    static let superblockBytes = 4096
    static let magicBytes: [UInt8] = Array("_BHRfS_M".utf8)

    private static let fsidOffset = 0x20
    private static let bytenrOffset = 0x30
    private static let magicOffset = 0x40
    private static let numDevicesOffset = 0x88
    private static let sectorSizeOffset = 0x90
    private static let nodeSizeOffset = 0x94
    private static let csumTypeOffset = 0xC4
    /// `dev_item.uuid`: this device's own UUID, which blkid reports as
    /// UUID_SUB. Every member of one filesystem has its own.
    private static let deviceUUIDOffset = 0x10B

    let fsid: String
    let numDevices: UInt64
    let csumType: UInt16
    /// Nil only for a value made in code rather than parsed.
    let deviceUUID: String?

    var isMultiDevice: Bool { numDevices > 1 }

    init(fsid: String, numDevices: UInt64, csumType: UInt16 = 0, deviceUUID: String? = nil) {
      self.fsid = fsid.uppercased()
      self.numDevices = numDevices
      self.csumType = csumType
      self.deviceUUID = deviceUUID?.uppercased()
    }

    /// Parses a 4 KiB primary Btrfs superblock (offset 0x10000), validating
    /// magic, location, geometry, and checksum when CRC32C or SHA-256 is used.
    init?(superblock data: Data) {
      guard data.count == Self.superblockBytes else { return nil }
      let bytes = [UInt8](data)
      guard Array(bytes[Self.magicOffset..<(Self.magicOffset + 8)]) == Self.magicBytes else {
        return nil
      }
      guard Self.uint64LE(bytes, at: Self.bytenrOffset) == Self.primaryOffset else { return nil }
      let numDevices = Self.uint64LE(bytes, at: Self.numDevicesOffset)
      let sectorSize = Self.uint32LE(bytes, at: Self.sectorSizeOffset)
      let nodeSize = Self.uint32LE(bytes, at: Self.nodeSizeOffset)
      guard numDevices >= 1, Self.isValidBlockSize(sectorSize), Self.isValidBlockSize(nodeSize)
      else { return nil }
      let csumType = Self.uint16LE(bytes, at: Self.csumTypeOffset)
      let body = bytes[Self.fsidOffset..<Self.superblockBytes]
      switch csumType {
      case 0:
        guard Self.uint32LE(bytes, at: 0) == Self.crc32c(body) else { return nil }
      case 2:
        let expected = Array(SHA256.hash(data: Data(body)))
        guard Array(bytes[0..<32]) == expected else { return nil }
      case 1, 3:
        break
      default:
        return nil
      }
      self.fsid = Self.uuid(bytes, at: Self.fsidOffset)
      self.numDevices = numDevices
      self.csumType = csumType
      self.deviceUUID = Self.uuid(bytes, at: Self.deviceUUIDOffset)
    }

    /// Sixteen bytes in the order blkid prints them, upper case.
    static func uuid(_ bytes: [UInt8], at offset: Int) -> String {
      let b = Array(bytes[offset..<(offset + 16)])
      return UUID(
        uuid: (
          b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
          b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
        )
      ).uuidString
    }

    /// Reads the primary Btrfs superblock from `/dev/r<identifier>` read-only.
    static func read(identifier: String, size: UInt64) -> Self? {
      guard NativeInspectionCommands.identifier(identifier),
        size >= primaryOffset + UInt64(superblockBytes)
      else { return nil }
      let path = "/dev/r" + identifier
      let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
      guard descriptor >= 0 else { return nil }
      defer { close(descriptor) }
      var info = stat()
      guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFCHR else { return nil }
      var buffer = [UInt8](repeating: 0, count: superblockBytes)
      var done = 0
      while done < buffer.count {
        let got = buffer.withUnsafeMutableBytes { raw in
          guard let base = raw.baseAddress else { return -1 }
          return pread(
            descriptor, base.advanced(by: done), raw.count - done,
            off_t(primaryOffset) + off_t(done))
        }
        if got < 0, errno == EINTR { continue }
        guard got > 0 else { return nil }
        done += got
      }
      return Self(superblock: Data(buffer))
    }

    /// Returns device count and other Linux partitions on the same disk that
    /// share `root`'s Btrfs FSID whenever `root` is a multi-device Btrfs volume.
    static func multiDevicePeerPartitions(
      for root: RemovalPartition, in snapshot: RemovalSnapshot,
      read: (RemovalPartition) -> Self?
    ) -> (deviceCount: UInt64, peers: [RemovalPartition])? {
      guard root.type == "Linux Filesystem", let info = read(root), info.isMultiDevice else {
        return nil
      }
      let peers = snapshot.partitions
        .filter { $0.uuid != root.uuid && $0.type == "Linux Filesystem" }
        .sorted { $0.offset < $1.offset }
        .filter { read($0)?.fsid == info.fsid }
      return (info.numDevices, peers)
    }

    /// Review notes warning when per-row Erase deletes part of a multi-device
    /// Btrfs filesystem while another member stays outside the erased row.
    static func multiDeviceEraseNotes(
      erasing members: [RemovalPartition], snapshot: RemovalSnapshot,
      read: (RemovalPartition) -> Self?
    ) -> [String] {
      let erasedLinux = members.filter { $0.type == "Linux Filesystem" }
        .sorted { $0.offset < $1.offset }
      guard !erasedLinux.isEmpty else { return [] }
      let erasedBtrfs = erasedLinux.compactMap { part in
        read(part).flatMap { $0.isMultiDevice ? (partition: part, info: $0) : nil }
      }
      guard !erasedBtrfs.isEmpty else { return [] }
      let erasedUUIDs = Set(members.map(\.uuid))
      let keptBtrfs = snapshot.partitions
        .filter { !erasedUUIDs.contains($0.uuid) && $0.type == "Linux Filesystem" }
        .sorted { $0.offset < $1.offset }
        .compactMap { part in read(part).map { (partition: part, info: $0) } }
      var seenFSIDs = Set<String>()
      var notes = [String]()
      for entry in erasedBtrfs where seenFSIDs.insert(entry.info.fsid).inserted {
        let erasedGroup = erasedBtrfs.filter { $0.info.fsid == entry.info.fsid }
        let keptPeers = keptBtrfs.filter { $0.info.fsid == entry.info.fsid }.map(\.partition)
        if keptPeers.isEmpty && UInt64(erasedGroup.count) >= entry.info.numDevices { continue }
        let erasedIDs = erasedGroup.map(\.partition.identifier).joined(separator: ", ")
        let verb = erasedGroup.count == 1 ? "is" : "are"
        if !keptPeers.isEmpty {
          let peerDetails = keptPeers.map { "\($0.identifier) (\(RemovalText.size($0.size)))" }
            .joined(separator: ", ")
          let peerIDs = keptPeers.map(\.identifier).joined(separator: ", ")
          let target = keptPeers.count == 1 ? "that row" : "those rows"
          notes.append(
            "\(erasedIDs) \(verb) part of a \(entry.info.numDevices)-device Btrfs filesystem "
              + "with \(peerDetails). Erasing this row alone leaves \(peerIDs) behind as an "
              + "unreadable partial filesystem; erase \(target) too for a clean reinstall across "
              + "all of that space.")
        } else {
          notes.append(
            "\(erasedIDs) \(verb) part of a \(entry.info.numDevices)-device Btrfs filesystem "
              + "whose other member is not among the remaining partitions on this disk. Erasing "
              + "it removes this member and leaves its space free.")
        }
      }
      return notes
    }

    /// Castagnoli CRC-32C (polynomial 0x82F63B78), matching Linux Btrfs.
    static func crc32c<S: Sequence>(_ bytes: S) -> UInt32 where S.Element == UInt8 {
      var crc: UInt32 = 0xFFFF_FFFF
      for byte in bytes {
        crc ^= UInt32(byte)
        for _ in 0..<8 {
          crc = (crc & 1) == 1 ? (crc >> 1) ^ 0x82F6_3B78 : (crc >> 1)
        }
      }
      return ~crc
    }

    private static func isValidBlockSize(_ value: UInt32) -> Bool {
      value >= 4096 && value <= 65_536 && (value & (value - 1)) == 0
    }

    private static func uint16LE(_ bytes: [UInt8], at offset: Int) -> UInt16 {
      UInt16(bytes[offset]) | (UInt16(bytes[offset + 1]) << 8)
    }

    private static func uint32LE(_ bytes: [UInt8], at offset: Int) -> UInt32 {
      UInt32(bytes[offset])
        | (UInt32(bytes[offset + 1]) << 8)
        | (UInt32(bytes[offset + 2]) << 16)
        | (UInt32(bytes[offset + 3]) << 24)
    }

    private static func uint64LE(_ bytes: [UInt8], at offset: Int) -> UInt64 {
      var value: UInt64 = 0
      for index in 0..<8 {
        value |= UInt64(bytes[offset + index]) << (8 * index)
      }
      return value
    }
  }
#endif
