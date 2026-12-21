#if os(macOS)
  import CryptoKit
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class NativeBtrfsSuperblockTests: XCTestCase {
    private static func makeSuperblock(
      fsid: UUID = UUID(),
      numDevices: UInt64 = 1,
      csumType: UInt16 = 0,
      bytenr: UInt64 = NativeBtrfsSuperblock.primaryOffset,
      sectorSize: UInt32 = 4096,
      nodeSize: UInt32 = 16_384,
      magic: [UInt8] = NativeBtrfsSuperblock.magicBytes
    ) -> Data {
      var bytes = [UInt8](repeating: 0, count: NativeBtrfsSuperblock.superblockBytes)
      let rawUUID = fsid.uuid
      let uuidBytes: [UInt8] = [
        rawUUID.0, rawUUID.1, rawUUID.2, rawUUID.3, rawUUID.4, rawUUID.5, rawUUID.6, rawUUID.7,
        rawUUID.8, rawUUID.9, rawUUID.10, rawUUID.11, rawUUID.12, rawUUID.13, rawUUID.14,
        rawUUID.15,
      ]
      bytes.replaceSubrange(0x20..<0x30, with: uuidBytes)
      writeUInt64LE(bytenr, into: &bytes, at: 0x30)
      bytes.replaceSubrange(0x40..<(0x40 + magic.count), with: magic)
      writeUInt64LE(numDevices, into: &bytes, at: 0x88)
      writeUInt32LE(sectorSize, into: &bytes, at: 0x90)
      writeUInt32LE(nodeSize, into: &bytes, at: 0x94)
      writeUInt16LE(csumType, into: &bytes, at: 0xC4)
      let body = bytes[0x20..<NativeBtrfsSuperblock.superblockBytes]
      switch csumType {
      case 0:
        writeUInt32LE(NativeBtrfsSuperblock.crc32c(body), into: &bytes, at: 0)
      case 2:
        let digest = Array(SHA256.hash(data: Data(body)))
        bytes.replaceSubrange(0..<32, with: digest)
      default:
        break
      }
      return Data(bytes)
    }

    private static func writeUInt16LE(_ value: UInt16, into bytes: inout [UInt8], at offset: Int) {
      bytes[offset] = UInt8(value & 0xFF)
      bytes[offset + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func writeUInt32LE(_ value: UInt32, into bytes: inout [UInt8], at offset: Int) {
      for index in 0..<4 {
        bytes[offset + index] = UInt8((value >> (8 * index)) & 0xFF)
      }
    }

    private static func writeUInt64LE(_ value: UInt64, into bytes: inout [UInt8], at offset: Int) {
      for index in 0..<8 {
        bytes[offset + index] = UInt8((value >> (8 * index)) & 0xFF)
      }
    }

    func testParsesValidSingleAndMultiDeviceBtrfsSuperblocks() throws {
      let fsid = try XCTUnwrap(UUID(uuidString: "2F2D58AC-1BCD-4CE0-A66C-DEF37F2F873A"))
      let single = try XCTUnwrap(
        NativeBtrfsSuperblock(superblock: Self.makeSuperblock(fsid: fsid, numDevices: 1)))
      XCTAssertEqual(single.fsid, fsid.uuidString)
      XCTAssertEqual(single.numDevices, 1)
      XCTAssertFalse(single.isMultiDevice)

      let multi = try XCTUnwrap(
        NativeBtrfsSuperblock(superblock: Self.makeSuperblock(fsid: fsid, numDevices: 2)))
      XCTAssertEqual(multi.fsid, fsid.uuidString)
      XCTAssertEqual(multi.numDevices, 2)
      XCTAssertTrue(multi.isMultiDevice)

      let sha256 = try XCTUnwrap(
        NativeBtrfsSuperblock(
          superblock: Self.makeSuperblock(fsid: fsid, numDevices: 2, csumType: 2)))
      XCTAssertEqual(sha256.csumType, 2)
      XCTAssertTrue(sha256.isMultiDevice)

      for csumType in [UInt16(1), 3] {
        let parsed = try XCTUnwrap(
          NativeBtrfsSuperblock(
            superblock: Self.makeSuperblock(fsid: fsid, numDevices: 3, csumType: csumType)))
        XCTAssertEqual(parsed.numDevices, 3)
        XCTAssertEqual(parsed.csumType, csumType)
      }
    }

    func testRejectsCorruptOrInvalidSuperblocks() {
      var badCRC = Self.makeSuperblock(numDevices: 2, csumType: 0)
      badCRC[0x88] ^= 1
      XCTAssertNil(NativeBtrfsSuperblock(superblock: badCRC))

      var badSHA = Self.makeSuperblock(numDevices: 2, csumType: 2)
      badSHA[0] ^= 1
      XCTAssertNil(NativeBtrfsSuperblock(superblock: badSHA))

      XCTAssertNil(
        NativeBtrfsSuperblock(superblock: Self.makeSuperblock(magic: Array("NOTBTRFS".utf8))))
      XCTAssertNil(NativeBtrfsSuperblock(superblock: Self.makeSuperblock(bytenr: 0)))
      XCTAssertNil(NativeBtrfsSuperblock(superblock: Self.makeSuperblock(numDevices: 0)))
      XCTAssertNil(NativeBtrfsSuperblock(superblock: Self.makeSuperblock(sectorSize: 3000)))
      XCTAssertNil(NativeBtrfsSuperblock(superblock: Self.makeSuperblock(nodeSize: 1024)))
      XCTAssertNil(NativeBtrfsSuperblock(superblock: Self.makeSuperblock(csumType: 99)))
      XCTAssertNil(NativeBtrfsSuperblock(superblock: Data(repeating: 0, count: 512)))
    }

    func testCRC32CMatchesStandardCastagnoliCheckVector() {
      // Standard RFC 3720 / iSCSI CRC-32C check value for ASCII "123456789".
      XCTAssertEqual(NativeBtrfsSuperblock.crc32c(Array("123456789".utf8)), 0xE306_9283)
    }

    func testMultiDeviceEraseNotesSuppressWarningWhenAllMembersAreErasedTogether() {
      let fsid = "2F2D58AC-1BCD-4CE0-A66C-DEF37F2F873A"
      let partA = RemovalPartition(
        identifier: "disk0s3", uuid: "00000000-0000-0000-0000-000000000300",
        type: "Linux Filesystem", offset: 1 << 30, size: 28 << 30, name: "")
      let partB = RemovalPartition(
        identifier: "disk0s4", uuid: "00000000-0000-0000-0000-000000000400",
        type: "Linux Filesystem", offset: 29 << 30, size: 136 << 30, name: "")
      let snapshot = RemovalSnapshot(
        disk: "disk0", devicePath: "/dev/disk0", diskSize: 251_000_193_024,
        macOSStoreUUID: "00000000-0000-0000-0000-000000000002",
        macOSContainerUUID: "00000000-0000-0000-0000-000000000020",
        partitions: [partA, partB], containers: [])
      let superblocks: [String: NativeBtrfsSuperblock] = [
        partA.uuid: NativeBtrfsSuperblock(fsid: fsid, numDevices: 2),
        partB.uuid: NativeBtrfsSuperblock(fsid: fsid, numDevices: 2),
      ]
      let notes = NativeBtrfsSuperblock.multiDeviceEraseNotes(
        erasing: [partA, partB], snapshot: snapshot
      ) { superblocks[$0.uuid] }
      XCTAssertTrue(notes.isEmpty, notes.joined(separator: "\n"))
    }

    func testMultiDevicePreservedSummaryStaysWithinNoticeLimit() throws {
      for peers in [[], ["disk0s3"], ["disk0s3", "disk0s9"], ["disk0s3", "disk0s9", "disk0s10"]] {
        let error = NativePreservedInstallError.multiDeviceRoot(
          rootIdentifier: "disk0s7", deviceCount: UInt64(max(2, peers.count + 1)),
          peerIdentifiers: peers)
        let summary = try XCTUnwrap(NativeInstallerExecutor.preservedSummary(for: error))
        XCTAssertLessThanOrEqual(summary.count, EngineFailureNotice.maximumSummaryCharacters)
        let notice = EngineFailureNotice(
          reason: NativeInstallerExecutor.preservedReason(for: error), exitStatus: 1,
          diskUnchanged: true, summary: summary)
        XCTAssertEqual(notice.summary, summary)
        XCTAssertTrue(summary.contains("disk0s7"), summary)
        XCTAssertTrue(summary.contains("Btrfs"), summary)
        XCTAssertTrue(summary.contains("Partitions"), summary)
        if let firstPeer = peers.first {
          XCTAssertTrue(summary.contains(firstPeer), summary)
        }
      }
    }
  }
#endif
