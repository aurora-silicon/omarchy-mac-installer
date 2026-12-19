#if os(macOS)
  import Compression
  import CryptoKit
  import Darwin
  import Foundation
  import OmarchyInstallerSystem
  import XCTest
  import zlib

  @testable import OmarchyAppleInstallerTrustCore

  final class AppleStubBuilderTests: XCTestCase {
    private var tempRoot: URL!

    private let sourceVGID = "AAAAAAAA-1111-4111-8111-111111111111"
    private let targetPartUUID = "BBBBBBBB-2222-4222-8222-222222222222"
    private let stubVGID = "CCCCCCCC-3333-4333-8333-333333333333"
    private let stubSystemUUID = "DDDDDDDD-4444-4444-8444-444444444444"
    private let stubDataUUID = "EEEEEEEE-5555-4555-8555-555555555555"
    private let stubPrebootUUID = "FFFFFFFF-6666-4666-8666-666666666666"
    private let stubRecoveryUUID = "12121212-7777-4777-8777-777777777777"

    private let m1ProHost = StubHostIdentity(
      deviceIdentifier: "apple,j314s",
      deviceClass: "j314sap",
      boardID: 0x06,
      chipID: 0x6000
    )

    private let neoHost = StubHostIdentity(
      deviceIdentifier: "apple,j700",
      deviceClass: "j700ap",
      boardID: 0x18,
      chipID: 0x8140
    )

    override func setUpWithError() throws {
      try super.setUpWithError()
      let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("omarchy-stub-tests-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(
        at: dir,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      XCTAssertEqual(chmod(dir.path, 0o700), 0)
      tempRoot = dir
    }

    override func tearDownWithError() throws {
      if let tempRoot {
        try? FileManager.default.removeItem(at: tempRoot)
      }
      try super.tearDownWithError()
    }

    // MARK: - 1. Real macOS APFS AppleDecmpfsWriter Kernel Readback Tests

    func testDecmpfsInlineSmallFileRealAPFSKernelReadback() throws {
      let plistText = String(
        repeating: "<key>ProductVersion</key><string>26.6.2</string>\n",
        count: 60
      )
      let input = Data(plistText.utf8)
      let targetURL = tempRoot.appendingPathComponent("SystemVersion.plist", isDirectory: false)

      let receipt = try AppleDecmpfsWriter.writeCompressed(
        data: input,
        to: targetURL,
        mode: 0o644,
        storagePolicy: .automatic
      )

      XCTAssertEqual(receipt.storageMode, .inlineLZFSE)
      XCTAssertEqual(receipt.uncompressedSize, UInt64(input.count))
      XCTAssertEqual(receipt.chunkCount, 1)
      XCTAssertEqual(receipt.sha256, SHA256Digest(hashing: input))
      XCTAssertTrue(receipt.readbackVerified)

      // Inspect raw com.apple.decmpfs header via XATTR_SHOWCOMPRESSION.
      let header = try XCTUnwrap(try AppleDecmpfsWriter.readDecmpfsHeader(at: targetURL))
      XCTAssertEqual(header.magic, AppleDecmpfsWriter.headerMagic)
      XCTAssertEqual(header.compressionType, AppleDecmpfsWriter.inlineLZFSEType)
      XCTAssertEqual(header.uncompressedSize, UInt64(input.count))
      XCTAssertFalse(header.inlinePayload.isEmpty)
      XCTAssertLessThanOrEqual(
        AppleDecmpfsWriter.headerSize + header.inlinePayload.count,
        AppleDecmpfsWriter.maxInlineAttributeSize
      )

      // Verify UF_COMPRESSED flag and mode.
      var st = stat()
      XCTAssertEqual(lstat(targetURL.path, &st), 0)
      XCTAssertNotEqual(UInt32(st.st_flags) & OMARCHY_UF_COMPRESSED, 0)
      XCTAssertEqual(st.st_mode & 0o777, 0o644)

      // Real macOS kernel transparent decompression readback.
      let kernelReadback = try Data(contentsOf: targetURL)
      XCTAssertEqual(kernelReadback, input)
    }

    func testDecmpfsLargeMultiChunkResourceForkRealAPFSKernelReadback() throws {
      // > 192 KiB spanning 4 64-KiB chunks (e.g. kernelcache / Bootability / BaseSystem).
      var input = Data()
      for idx in 0..<4096 {
        let line = String(format: "Omarchy APFS LZFSE chunk-block %04d: Apple Silicon stub!\n", idx)
        input.append(Data(line.utf8))
      }
      XCTAssertGreaterThan(input.count, 192 * 1024)

      let targetURL = tempRoot.appendingPathComponent("kernelcache.bin", isDirectory: false)
      let receipt = try AppleDecmpfsWriter.writeCompressed(
        data: input,
        to: targetURL,
        mode: 0o644,
        storagePolicy: .automatic
      )

      XCTAssertEqual(receipt.storageMode, .resourceForkLZFSE)
      XCTAssertGreaterThanOrEqual(receipt.chunkCount, 4)
      XCTAssertTrue(receipt.readbackVerified)

      let header = try XCTUnwrap(try AppleDecmpfsWriter.readDecmpfsHeader(at: targetURL))
      XCTAssertEqual(header.magic, AppleDecmpfsWriter.headerMagic)
      XCTAssertEqual(header.compressionType, AppleDecmpfsWriter.resourceForkLZFSEType)
      XCTAssertEqual(header.uncompressedSize, UInt64(input.count))
      XCTAssertTrue(header.inlinePayload.isEmpty)

      // Verify com.apple.ResourceFork exists and begins with the expected table offset.
      let fd = Darwin.open(targetURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(fd, 0)
      defer { Darwin.close(fd) }
      let rsrcSize = omarchy_fgetxattr(
        fd,
        AppleDecmpfsWriter.resourceForkXattrName,
        nil,
        0,
        0,
        OMARCHY_XATTR_SHOWCOMPRESSION
      )
      XCTAssertGreaterThan(rsrcSize, (receipt.chunkCount + 1) * 4)

      // Real macOS kernel transparent decompression readback.
      let kernelReadback = try Data(contentsOf: targetURL)
      XCTAssertEqual(kernelReadback, input)
    }

    func testDecmpfsIncompressibleMultiChunkFallbackRealAPFSKernelReadback() throws {
      // Deterministic pseudo-random incompressible payload > 130 KiB (3 chunks).
      var input = Data(count: 140_123)
      var state: UInt64 = 0x517cc1b7_27220a95
      input.withUnsafeMutableBytes { raw in
        let bytes = raw.bindMemory(to: UInt8.self)
        for idx in 0..<bytes.count {
          state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
          bytes[idx] = UInt8(truncatingIfNeeded: state >> 56)
        }
      }

      let targetURL = tempRoot.appendingPathComponent("incompressible.bin", isDirectory: false)
      let receipt = try AppleDecmpfsWriter.writeCompressed(
        data: input,
        to: targetURL,
        mode: 0o644,
        storagePolicy: .automatic
      )

      XCTAssertEqual(receipt.storageMode, .resourceForkLZFSE)
      XCTAssertEqual(receipt.chunkCount, 3)
      XCTAssertTrue(receipt.readbackVerified)

      // Real macOS kernel transparent readback across 0xFF fallback chunks.
      let kernelReadback = try Data(contentsOf: targetURL)
      XCTAssertEqual(kernelReadback, input)
    }

    func testDecmpfs128KiBHighlyCompressibleUsesResourceForkNotInline() throws {
      // XNU inline type 11 silently fails on > 64 KiB even if compressed < 3802 bytes.
      let input = Data(repeating: 0x00, count: 128 * 1024)
      let targetURL = tempRoot.appendingPathComponent("zeros-128k.bin", isDirectory: false)

      let receipt = try AppleDecmpfsWriter.writeCompressed(
        data: input,
        to: targetURL,
        mode: 0o644,
        storagePolicy: .automatic
      )

      XCTAssertEqual(receipt.storageMode, .resourceForkLZFSE)
      XCTAssertEqual(receipt.chunkCount, 2)
      let header = try XCTUnwrap(try AppleDecmpfsWriter.readDecmpfsHeader(at: targetURL))
      XCTAssertEqual(header.compressionType, AppleDecmpfsWriter.resourceForkLZFSEType)
      XCTAssertEqual(try Data(contentsOf: targetURL), input)
    }

    func testDecmpfsStreamMultiChunkWithIrregularReadsAndChecksumVerification() throws {
      let input =
        Data(
          repeating: 0x41,
          count: 70_000
        )
        + Data(
          repeating: 0x42,
          count: 95_000
        )
      let expectedCRC = Self.crc32(input)
      let expectedSHA = SHA256Digest(hashing: input)
      let targetURL = tempRoot.appendingPathComponent("streamed-basesystem.dmg", isDirectory: false)

      var cursor = 0
      let receipt = try AppleDecmpfsWriter.writeCompressedStream(
        uncompressedSize: UInt64(input.count),
        to: targetURL,
        mode: 0o644,
        storagePolicy: .forceResourceFork,
        expectedSHA256: expectedSHA,
        expectedCRC32: expectedCRC
      ) { maxBytes in
        guard cursor < input.count else { return Data() }
        // Intentionally deliver irregular short reads (< 64 KiB) to verify exact reassembly.
        let take = min(maxBytes, 13_337, input.count - cursor)
        let slice = input.subdata(in: cursor..<(cursor + take))
        cursor += take
        return slice
      }

      XCTAssertEqual(receipt.storageMode, .resourceForkLZFSE)
      XCTAssertEqual(receipt.chunkCount, 3)
      XCTAssertEqual(receipt.sha256, expectedSHA)
      XCTAssertEqual(receipt.crc32, expectedCRC)
      XCTAssertEqual(try Data(contentsOf: targetURL), input)

      // Wrong CRC32 must fail and never publish destination.
      let badURL = tempRoot.appendingPathComponent("bad-crc.dmg", isDirectory: false)
      var cursor2 = 0
      XCTAssertThrowsError(
        try AppleDecmpfsWriter.writeCompressedStream(
          uncompressedSize: UInt64(input.count),
          to: badURL,
          expectedCRC32: expectedCRC ^ 0xFFFF_FFFF
        ) { maxBytes in
          guard cursor2 < input.count else { return Data() }
          let take = min(maxBytes, input.count - cursor2)
          let slice = input.subdata(in: cursor2..<(cursor2 + take))
          cursor2 += take
          return slice
        }
      ) { error in
        XCTAssertEqual(error as? AppleDecmpfsError, .inputChecksumMismatch(algorithm: "CRC32"))
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: badURL.path))
    }

    func testDecmpfsEmptyFileAndSymlinkRejection() throws {
      let emptyURL = tempRoot.appendingPathComponent("empty.bin", isDirectory: false)
      let receipt = try AppleDecmpfsWriter.writeCompressed(data: Data(), to: emptyURL)
      XCTAssertEqual(receipt.storageMode, .emptyUncompressed)
      XCTAssertEqual(try Data(contentsOf: emptyURL), Data())
      XCTAssertNil(try AppleDecmpfsWriter.readDecmpfsHeader(at: emptyURL))

      let victimURL = tempRoot.appendingPathComponent("victim.bin", isDirectory: false)
      try Data("original".utf8).write(to: victimURL)
      let linkURL = tempRoot.appendingPathComponent("link.bin", isDirectory: false)
      try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: victimURL)

      XCTAssertThrowsError(
        try AppleDecmpfsWriter.writeCompressed(data: Data("overwrite".utf8), to: linkURL)
      ) { error in
        guard case .symlinkTargetRejected = error as? AppleDecmpfsError else {
          XCTFail("Expected symlinkTargetRejected, got \(error)")
          return
        }
      }
      XCTAssertEqual(try Data(contentsOf: victimURL), Data("original".utf8))
    }

    func testDecmpfsBXDIFF50PBZXRecompressionRealAPFSKernelReadback() throws {
      let chunk1 = Data(repeating: 0x33, count: 70_000)
      let chunk2 = Data("Uncompressed PBZX tail block for OTA BaseSystem!".utf8)
      let fullPlain = chunk1 + chunk2

      // Compress chunk1 with XZ (COMPRESSION_LZMA) and keep chunk2 raw.
      let xzChunk1 = try Self.encodeXZ(chunk1)
      let sha1 = Data(Insecure.SHA1.hash(data: fullPlain))

      var stream = Data("BXDIFF50".utf8)
      stream.append(Data(repeating: 0, count: 8))
      Self.appendLE64(UInt64(fullPlain.count), to: &stream)
      Self.appendLE64(0, to: &stream)  // csize == 0
      Self.appendLE64(UInt64(xzChunk1.count + chunk2.count), to: &stream)
      stream.append(sha1)
      stream.append(Data("pbzx".utf8))
      Self.appendBE64(0x0100_0000, to: &stream)
      // Chunk 1 (XZ compressed)
      Self.appendBE64(UInt64(chunk1.count), to: &stream)
      Self.appendBE64(UInt64(xzChunk1.count), to: &stream)
      stream.append(xzChunk1)
      // Chunk 2 (uncompressed)
      Self.appendBE64(UInt64(chunk2.count), to: &stream)
      Self.appendBE64(UInt64(chunk2.count), to: &stream)
      stream.append(chunk2)

      let outputURL = tempRoot.appendingPathComponent("ota-basesystem.dmg", isDirectory: false)
      let receipt = try AppleDecmpfsWriter.writeRecompressedBXDIFF50(from: stream, to: outputURL)
      XCTAssertEqual(receipt.storageMode, .resourceForkLZFSE)
      XCTAssertEqual(receipt.uncompressedSize, UInt64(fullPlain.count))
      XCTAssertEqual(try Data(contentsOf: outputURL), fullPlain)
    }

    func testCShimsXattrFlagsAndAPFSBootableValidation() throws {
      let fileURL = tempRoot.appendingPathComponent("cshim-test.bin", isDirectory: false)
      try Data("shim".utf8).write(to: fileURL)

      let fd = Darwin.open(fileURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(fd, 0)
      defer { Darwin.close(fd) }

      let payload = Data("omarchy-xattr-value".utf8)
      let setRC: Int32 = payload.withUnsafeBytes { raw in
        omarchy_fsetxattr(fd, "com.omarchy.test", raw.baseAddress, raw.count, 0, 0)
      }
      XCTAssertEqual(setRC, 0)

      var readBuf = Data(count: payload.count)
      let getRC: Int = readBuf.withUnsafeMutableBytes { raw in
        omarchy_fgetxattr(fd, "com.omarchy.test", raw.baseAddress, raw.count, 0, 0)
      }
      XCTAssertEqual(getRC, payload.count)
      XCTAssertEqual(readBuf, payload)
      XCTAssertEqual(omarchy_fremovexattr(fd, "com.omarchy.test", 0), 0)

      // Set and clear UF_NODUMP (unprivileged user flag) via omarchy_update_flags.
      XCTAssertEqual(omarchy_update_flags(fileURL.path, UInt32(UF_NODUMP), 0), 0)
      var st = stat()
      XCTAssertEqual(lstat(fileURL.path, &st), 0)
      XCTAssertNotEqual(UInt32(st.st_flags) & UInt32(UF_NODUMP), 0)
      XCTAssertEqual(omarchy_update_flags(fileURL.path, 0, UInt32(UF_NODUMP)), 0)
      XCTAssertEqual(lstat(fileURL.path, &st), 0)
      XCTAssertEqual(UInt32(st.st_flags) & UInt32(UF_NODUMP), 0)

      // APFS bootable C shim rejects empty path with EINVAL without touching any real volume.
      errno = 0
      XCTAssertEqual(omarchy_set_apfs_volume_bootable("", 1), -1)
      XCTAssertEqual(errno, EINVAL)
      var queried: Int32 = -1
      errno = 0
      XCTAssertEqual(omarchy_get_apfs_volume_bootable("", &queried), -1)
      XCTAssertEqual(errno, EINVAL)
    }

    // MARK: - 2. Duplicate APFS Role Bug-Fix Tests (.28/stub.py:61-69)

    func testValidateAndClassifyContainerRolesAcceptsSingleRolesAndUnroled() throws {
      let volumes = [
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s1", uuid: "U1", name: "Omarchy - Data", roles: ["Data"]),
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s2", uuid: "U2", name: "Omarchy", roles: ["System"]),
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s3", uuid: "U3", name: "Preboot", roles: ["Preboot"]),
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s4", uuid: "U4", name: "Recovery", roles: ["Recovery"]),
      ]
      let classified = try AppleStubBuilder.validateAndClassifyContainerRoles(volumes)
      XCTAssertEqual(classified.data?.deviceIdentifier, "disk4s1")
      XCTAssertEqual(classified.system?.deviceIdentifier, "disk4s2")
      XCTAssertEqual(classified.preboot?.deviceIdentifier, "disk4s3")
      XCTAssertEqual(classified.recovery?.deviceIdentifier, "disk4s4")
      XCTAssertTrue(classified.unroled.isEmpty)
    }

    func testValidateAndClassifyContainerRolesFixesDuplicateRoleBugForAllFourRoles() {
      for role in ["System", "Data", "Preboot", "Recovery"] {
        let volumes = [
          APFSContainerVolumeRecord(
            deviceIdentifier: "disk4s1", uuid: "U1", name: "A", roles: [role]),
          APFSContainerVolumeRecord(
            deviceIdentifier: "disk4s2", uuid: "U2", name: "B", roles: [role]),
        ]
        XCTAssertThrowsError(try AppleStubBuilder.validateAndClassifyContainerRoles(volumes)) {
          error in
          XCTAssertEqual(
            error as? AppleStubBuilderError,
            .duplicateAPFSVolumeRole(role: role, volumes: ["disk4s1", "disk4s2"])
          )
        }
      }
    }

    func testValidateAndClassifyContainerRolesRejectsMultiRoleAmbiguity() {
      let combinedCritical = [
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s1",
          uuid: "U1",
          name: "Combined",
          roles: ["System", "Data"]
        )
      ]
      XCTAssertThrowsError(
        try AppleStubBuilder.validateAndClassifyContainerRoles(combinedCritical)
      ) { error in
        XCTAssertEqual(
          error as? AppleStubBuilderError,
          .ambiguousAPFSVolumeRoles(volume: "disk4s1", roles: ["System", "Data"])
        )
      }

      let criticalPlusExtra = [
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s1",
          uuid: "U1",
          name: "Hybrid",
          roles: ["Data", "VM"]
        )
      ]
      XCTAssertThrowsError(
        try AppleStubBuilder.validateAndClassifyContainerRoles(criticalPlusExtra)
      ) { error in
        XCTAssertEqual(
          error as? AppleStubBuilderError,
          .ambiguousAPFSVolumeRoles(volume: "disk4s1", roles: ["Data", "VM"])
        )
      }

      // Duplicate role even when one volume carries multiple roles.
      let duplicateViaMultiRole = [
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s1", uuid: "U1", name: "A", roles: ["Data"]),
        APFSContainerVolumeRecord(
          deviceIdentifier: "disk4s2",
          uuid: "U2",
          name: "B",
          roles: ["Data", "Recovery"]
        ),
      ]
      XCTAssertThrowsError(
        try AppleStubBuilder.validateAndClassifyContainerRoles(duplicateViaMultiRole)
      ) { error in
        XCTAssertEqual(
          error as? AppleStubBuilderError,
          .duplicateAPFSVolumeRole(role: "Data", volumes: ["disk4s1", "disk4s2"])
        )
      }
    }

    // MARK: - 3. Admission Safety Tests (Overlap, Non-Empty, AdminUserRecoveryInfo)

    func testBuildStubRefusesSourceTargetContainerOverlapWithoutMutating() async throws {
      let fixture = try makeStubTestFixture(host: m1ProHost, targetSharesSourceContainer: true)
      do {
        _ = try await fixture.builder.buildStub(fixture.request)
        XCTFail("Expected targetOverlapsSource")
      } catch let error as AppleStubBuilderError {
        guard case .targetOverlapsSource = error else {
          XCTFail("Expected targetOverlapsSource, got \(error)")
          return
        }
      }
      XCTAssertTrue(fixture.diskRunner.recordedActions.isEmpty)
    }

    func testBuildStubRefusesNonEmptyTargetVolumeBeforeAnyMutation() async throws {
      // Case A: CapacityInUse > 16 MiB
      let usedFixture = try makeStubTestFixture(
        host: m1ProHost,
        targetCapacityInUseBytes: 32 * 1_024 * 1_024
      )
      do {
        _ = try await usedFixture.builder.buildStub(usedFixture.request)
        XCTFail("Expected targetPartitionNotEmpty for CapacityInUse > 16 MiB")
      } catch let error as AppleStubBuilderError {
        guard case .targetPartitionNotEmpty = error else {
          XCTFail("Expected targetPartitionNotEmpty, got \(error)")
          return
        }
      }
      XCTAssertTrue(usedFixture.diskRunner.recordedActions.isEmpty)

      // Case B: Unexpected user file inside mounted target volume
      let dirtyFixture = try makeStubTestFixture(host: m1ProHost)
      try Data("important user data".utf8).write(
        to: dirtyFixture.targetInitialMount.appendingPathComponent("Documents.txt")
      )
      do {
        _ = try await dirtyFixture.builder.buildStub(dirtyFixture.request)
        XCTFail("Expected targetPartitionNotEmpty for existing file")
      } catch let error as AppleStubBuilderError {
        guard case .targetPartitionNotEmpty = error else {
          XCTFail("Expected targetPartitionNotEmpty, got \(error)")
          return
        }
      }
      XCTAssertTrue(dirtyFixture.diskRunner.recordedActions.isEmpty)

      // Case C: Encrypted target volume
      let encFixture = try makeStubTestFixture(host: m1ProHost, targetEncrypted: true)
      do {
        _ = try await encFixture.builder.buildStub(encFixture.request)
        XCTFail("Expected targetPartitionNotEmpty for encrypted volume")
      } catch let error as AppleStubBuilderError {
        guard case .targetPartitionNotEmpty = error else {
          XCTFail("Expected targetPartitionNotEmpty, got \(error)")
          return
        }
      }
      XCTAssertTrue(encFixture.diskRunner.recordedActions.isEmpty)

      // Case D: Target partition UUID mismatch
      let mismatchFixture = try makeStubTestFixture(
        host: m1ProHost,
        observedTargetUUID: "99999999-9999-4999-8999-999999999999"
      )
      do {
        _ = try await mismatchFixture.builder.buildStub(mismatchFixture.request)
        XCTFail("Expected targetPartitionUUIDMismatch")
      } catch let error as AppleStubBuilderError {
        guard case .targetPartitionUUIDMismatch = error else {
          XCTFail("Expected targetPartitionUUIDMismatch, got \(error)")
          return
        }
      }
      XCTAssertTrue(mismatchFixture.diskRunner.recordedActions.isEmpty)
    }

    func testAdminUserRecoveryInfoValidationRefusesMissingFields() throws {
      let emptyDict = try PropertyListSerialization.data(
        fromPropertyList: [String: Any](),
        format: .xml,
        options: 0
      )
      XCTAssertThrowsError(try AppleStubBuilder.parseAndValidateAdminUserRecoveryInfo(emptyDict))

      let missingUID = try PropertyListSerialization.data(
        fromPropertyList: ["maralc": ["RealName": "Marcelo"]],
        format: .xml,
        options: 0
      )
      XCTAssertThrowsError(try AppleStubBuilder.parseAndValidateAdminUserRecoveryInfo(missingUID))

      let missingRealName = try PropertyListSerialization.data(
        fromPropertyList: ["maralc": ["GeneratedUID": "11111111-1111-4111-8111-111111111111"]],
        format: .xml,
        options: 0
      )
      XCTAssertThrowsError(
        try AppleStubBuilder.parseAndValidateAdminUserRecoveryInfo(missingRealName)
      )

      let validPlist = try PropertyListSerialization.data(
        fromPropertyList: [
          "maralc": [
            "GeneratedUID": "11111111-1111-4111-8111-111111111111",
            "RealName": "Marcelo Alcantara",
          ]
        ],
        format: .xml,
        options: 0
      )
      let parsed = try AppleStubBuilder.parseAndValidateAdminUserRecoveryInfo(validPlist)
      XCTAssertEqual(
        parsed["maralc"],
        StubAdminUserRecord(
          uid: "11111111-1111-4111-8111-111111111111",
          realName: "Marcelo Alcantara"
        )
      )
    }

    func testBuildStubRefusesMissingAdminUserRecoveryInfoFieldsBeforeMutating() async throws {
      let brokenPlist = try PropertyListSerialization.data(
        fromPropertyList: ["maralc": ["RealName": "No UID"]],
        format: .xml,
        options: 0
      )
      let fixture = try makeStubTestFixture(
        host: m1ProHost,
        overrideSourceAdminPlist: brokenPlist
      )
      do {
        _ = try await fixture.builder.buildStub(fixture.request)
        XCTFail("Expected invalidAdminUserRecoveryInfo")
      } catch let error as AppleStubBuilderError {
        guard case .invalidAdminUserRecoveryInfo = error else {
          XCTFail("Expected invalidAdminUserRecoveryInfo, got \(error)")
          return
        }
      }
      XCTAssertTrue(fixture.diskRunner.recordedActions.isEmpty)
    }

    // MARK: - 4. BuildManifest Selection, RestoreBundlePath & Apple CDN URL Tests

    func testBuildManifestIdentitySelectionFilteredManifestAndDefaultRestoreBundlePath() throws {
      let archive = try makeMockIPSWArchive(
        includeRestoreBundlePathInBootcaches: false,
        aeaEncryptedRecovery: false
      )

      let selectedM1 = try AppleStubBuilder.selectBuildIdentity(from: archive, host: m1ProHost)
      XCTAssertEqual(selectedM1.buildNumber, "25G83")
      XCTAssertEqual(selectedM1.deviceClass, "j314sap")
      XCTAssertEqual(selectedM1.boardID, "0x06")
      XCTAssertEqual(selectedM1.chipID, "0x6000")
      XCTAssertEqual(selectedM1.restoreBundlePath, "./Restore")

      // Filtered BuildManifest.plist must contain ONLY the matched identity.
      let filteredPlist = try XCTUnwrap(
        try PropertyListSerialization.propertyList(
          from: selectedM1.filteredBuildManifestPlistData,
          options: [],
          format: nil
        ) as? [String: Any]
      )
      let filteredIdentities = try XCTUnwrap(filteredPlist["BuildIdentities"] as? [[String: Any]])
      XCTAssertEqual(filteredIdentities.count, 1)
      let info = try XCTUnwrap(filteredIdentities[0]["Info"] as? [String: Any])
      XCTAssertEqual(info["DeviceClass"] as? String, "j314sap")

      // Selecting Neo matches the j700ap identity cleanly.
      let selectedNeo = try AppleStubBuilder.selectBuildIdentity(from: archive, host: neoHost)
      XCTAssertEqual(selectedNeo.deviceClass, "j700ap")
      XCTAssertEqual(selectedNeo.boardID, "0x18")
      XCTAssertEqual(selectedNeo.chipID, "0x8140")

      // Unknown host board fails closed.
      let unknownHost = StubHostIdentity(
        deviceIdentifier: "apple,j999",
        deviceClass: "j999ap",
        boardID: 0x99,
        chipID: 0x9999
      )
      XCTAssertThrowsError(
        try AppleStubBuilder.selectBuildIdentity(from: archive, host: unknownHost)
      ) {
        error in
        guard case .buildIdentityNotFound = error as? AppleStubBuilderError else {
          XCTFail("Expected buildIdentityNotFound, got \(error)")
          return
        }
      }
    }

    func testRestoreBundlePathConfinementRejectsTraversalAndSymlinks() throws {
      let pbVGID = tempRoot.appendingPathComponent("pb-vgid", isDirectory: true)
      try FileManager.default.createDirectory(at: pbVGID, withIntermediateDirectories: true)

      for badPath in [
        "",
        ".",
        "./",
        "/etc/passwd",
        "../escape",
        "Restore/../../escape",
        "Restore\\Sub",
        "Restore\nEvil",
      ] {
        XCTAssertThrowsError(
          try AppleStubBuilder.validateRestoreBundlePath(
            prebootVolumeGroupRoot: pbVGID,
            rawPath: badPath,
            requireExists: false
          ),
          "Expected rejection for \(badPath)"
        ) { error in
          guard case .unsafeRestoreBundlePath = error as? AppleStubBuilderError else {
            XCTFail("Expected unsafeRestoreBundlePath for \(badPath), got \(error)")
            return
          }
        }
      }

      // Symlink inside pb_vgid must be rejected via O_NOFOLLOW.
      let outsideDir = tempRoot.appendingPathComponent("outside", isDirectory: true)
      try FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
      let symlinkRestore = pbVGID.appendingPathComponent("Restore", isDirectory: false)
      try FileManager.default.createSymbolicLink(at: symlinkRestore, withDestinationURL: outsideDir)

      XCTAssertThrowsError(
        try AppleStubBuilder.validateRestoreBundlePath(
          prebootVolumeGroupRoot: pbVGID,
          rawPath: "./Restore",
          requireExists: false
        )
      ) { error in
        guard case .unsafeRestoreBundlePath = error as? AppleStubBuilderError else {
          XCTFail("Expected unsafeRestoreBundlePath for symlinked Restore, got \(error)")
          return
        }
      }

      // Valid confined directory succeeds.
      let validDir = pbVGID.appendingPathComponent("ValidRestore", isDirectory: true)
      try FileManager.default.createDirectory(at: validDir, withIntermediateDirectories: true)
      let resolved = try AppleStubBuilder.validateRestoreBundlePath(
        prebootVolumeGroupRoot: pbVGID,
        rawPath: "./ValidRestore",
        requireExists: true
      )
      XCTAssertEqual(resolved.standardizedFileURL, validDir.standardizedFileURL)
    }

    func testAppleCDNURLAllowlistValidation() throws {
      let validIPSW = try XCTUnwrap(
        URL(
          string:
            "https://updates.cdn-apple.com/2026SummerFCS/fullrestores/140-75212/UniversalMac_26.6.2_25G83_Restore.ipsw"
        )
      )
      XCTAssertNoThrow(try StubIPSWURLValidator.validateRemoteURL(validIPSW))

      let validOTA = try XCTUnwrap(
        URL(string: "https://updates.cdn-apple.com/2026SummerFCS/ota/ota-update.zip")
      )
      XCTAssertNoThrow(try StubIPSWURLValidator.validateRemoteURL(validOTA))

      let rejected = [
        "http://updates.cdn-apple.com/Restore.ipsw",
        "https://evil.example.com/Restore.ipsw",
        "https://updates.cdn-apple.com.evil.com/Restore.ipsw",
        "https://updates.cdn-apple.com:8443/Restore.ipsw",
        "https://updates.cdn-apple.com:443/Restore.ipsw",
        "https://user:pass@updates.cdn-apple.com/Restore.ipsw",
        "https://updates.cdn-apple.com/Restore.ipsw?token=abc",
        "https://updates.cdn-apple.com/Restore.ipsw#frag",
        "https://updates.cdn-apple.com/%2e%2e/Restore.ipsw",
        "https://updates.cdn-apple.com/a/../Restore.ipsw",
        "https://updates.cdn-apple.com/Restore.dmg",
      ]
      for raw in rejected {
        let url = try XCTUnwrap(URL(string: raw))
        XCTAssertThrowsError(
          try StubIPSWURLValidator.validateRemoteURL(url),
          "Expected disallowed URL: \(raw)"
        ) { error in
          guard case .disallowedIPSWURL = error as? AppleStubBuilderError else {
            XCTFail("Expected disallowedIPSWURL for \(raw), got \(error)")
            return
          }
        }
      }
    }

    func testLocalPinnedIPSWStagingAndRealZIPArchiveParsing() throws {
      let privateDir = tempRoot.appendingPathComponent("private-ipsw", isDirectory: true)
      let stageDir = tempRoot.appendingPathComponent("stage-ipsw", isDirectory: true)
      try FileManager.default.createDirectory(at: privateDir, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
      XCTAssertEqual(chmod(privateDir.path, 0o700), 0)
      XCTAssertEqual(chmod(stageDir.path, 0o700), 0)

      let storedPayload = Data("Hello Stored IPSW Entry!".utf8)
      let deflatedPayload = Data(
        String(repeating: "Deflated Apple BuildManifest payload line\n", count: 100).utf8
      )
      let zipBytes = try Self.makeZIPArchive([
        ("stored.txt", storedPayload, false),
        ("deflated.txt", deflatedPayload, true),
      ])
      let ipswURL = privateDir.appendingPathComponent("UniversalMac_Restore.ipsw")
      try zipBytes.write(to: ipswURL)
      XCTAssertEqual(chmod(ipswURL.path, 0o600), 0)

      let digest = SHA256Digest(hashing: zipBytes)
      let fetcher = LiveStubIPSWFetcher()
      let archive = try fetcher.openArchive(
        source: .localPinned(version: "26.6.2", url: ipswURL, expectedSHA256: digest),
        stagingDirectory: stageDir
      )
      XCTAssertFalse(archive.isOTA)
      XCTAssertEqual(try archive.listEntryPaths(), ["stored.txt", "deflated.txt"])
      XCTAssertEqual(try archive.readEntry(at: "stored.txt"), storedPayload)
      XCTAssertEqual(try archive.readEntry(at: "deflated.txt"), deflatedPayload)

      // Digest mismatch must fail closed.
      let wrongDigest = SHA256Digest(hashing: Data("different".utf8))
      XCTAssertThrowsError(
        try fetcher.openArchive(
          source: .localPinned(version: "26.6.2", url: ipswURL, expectedSHA256: wrongDigest),
          stagingDirectory: stageDir
        )
      ) { error in
        guard case .ipswDigestMismatch = error as? AppleStubBuilderError else {
          XCTFail("Expected ipswDigestMismatch, got \(error)")
          return
        }
      }

      // World-readable 0644 local IPSW must fail closed.
      XCTAssertEqual(chmod(ipswURL.path, 0o644), 0)
      XCTAssertThrowsError(
        try fetcher.openArchive(
          source: .localPinned(version: "26.6.2", url: ipswURL, expectedSHA256: digest),
          stagingDirectory: stageDir
        )
      ) { error in
        guard case .unsafeLocalIPSW = error as? AppleStubBuilderError else {
          XCTFail("Expected unsafeLocalIPSW for 0644 file, got \(error)")
          return
        }
      }
    }

    // MARK: - 5. hdiutil st_dev Ownership Verification Tests

    func testRecoveryRamdiskOwnershipNormalAttachAndDetach() throws {
      let mountCtrl = MockStubMountController()
      let parentURL = tempRoot.appendingPathComponent("ramdisk-parent", isDirectory: true)
      let mountPoint = parentURL.appendingPathComponent("recovery", isDirectory: true)
      let imageURL = tempRoot.appendingPathComponent("arm64eBaseSystem.dmg", isDirectory: false)

      mountCtrl.deviceIdentities[parentURL.standardizedFileURL.path] = StubPathDeviceIdentity(
        deviceID: 100,
        isDirectory: true,
        isSymbolicLink: false
      )
      mountCtrl.deviceIdentities[mountPoint.standardizedFileURL.path] = StubPathDeviceIdentity(
        deviceID: 100,
        isDirectory: true,
        isSymbolicLink: false
      )
      mountCtrl.onAttach = { mp in
        mountCtrl.deviceIdentities[mp.standardizedFileURL.path] = StubPathDeviceIdentity(
          deviceID: 200,
          isDirectory: true,
          isSymbolicLink: false
        )
      }

      let bodyRan = try StubRecoveryRamdiskSession.withAttachedImage(
        imageURL: imageURL,
        mountPoint: mountPoint,
        mountController: mountCtrl
      ) { mp in
        XCTAssertEqual(mp, mountPoint.standardizedFileURL)
        return true
      }

      XCTAssertTrue(bodyRan)
      XCTAssertEqual(mountCtrl.attachCalls.count, 1)
      XCTAssertEqual(mountCtrl.detachCalls.count, 1)
      XCTAssertEqual(mountCtrl.detachCalls[0].force, false)
    }

    func testRecoveryRamdiskOwnershipRefusesTamperedDeviceOrSymlinkOnNormalAndErrorCleanup() {
      let parentURL = tempRoot.appendingPathComponent("ramdisk-parent", isDirectory: true)
      let mountPoint = parentURL.appendingPathComponent("recovery", isDirectory: true)
      let imageURL = tempRoot.appendingPathComponent("arm64eBaseSystem.dmg", isDirectory: false)

      func runScenario(throwInBody: Bool, tamper: (MockStubMountController) -> Void) {
        let mountCtrl = MockStubMountController()
        mountCtrl.deviceIdentities[parentURL.standardizedFileURL.path] = StubPathDeviceIdentity(
          deviceID: 100,
          isDirectory: true,
          isSymbolicLink: false
        )
        mountCtrl.deviceIdentities[mountPoint.standardizedFileURL.path] = StubPathDeviceIdentity(
          deviceID: 100,
          isDirectory: true,
          isSymbolicLink: false
        )
        mountCtrl.onAttach = { mp in
          mountCtrl.deviceIdentities[mp.standardizedFileURL.path] = StubPathDeviceIdentity(
            deviceID: 200,
            isDirectory: true,
            isSymbolicLink: false
          )
        }

        XCTAssertThrowsError(
          try StubRecoveryRamdiskSession.withAttachedImage(
            imageURL: imageURL,
            mountPoint: mountPoint,
            mountController: mountCtrl
          ) { _ in
            tamper(mountCtrl)
            if throwInBody {
              throw AppleStubBuilderError.ioFailed(operation: "body", detail: "simulated")
            }
          }
        ) { error in
          guard case .ramdiskOwnershipViolation = error as? AppleStubBuilderError else {
            XCTFail("Expected ramdiskOwnershipViolation, got \(error)")
            return
          }
        }
        // Detach MUST NEVER be called when ownership verification fails!
        XCTAssertTrue(mountCtrl.detachCalls.isEmpty)
      }

      // 1. Mountpoint replaced with symlink: rejected identically on normal & error paths.
      for throwInBody in [false, true] {
        runScenario(throwInBody: throwInBody) { ctrl in
          ctrl.deviceIdentities[mountPoint.standardizedFileURL.path] = StubPathDeviceIdentity(
            deviceID: 200,
            isDirectory: false,
            isSymbolicLink: true
          )
        }
      }

      // 2. Mountpoint st_dev changed to an unowned device: rejected identically on normal & error paths.
      for throwInBody in [false, true] {
        runScenario(throwInBody: throwInBody) { ctrl in
          ctrl.deviceIdentities[mountPoint.standardizedFileURL.path] = StubPathDeviceIdentity(
            deviceID: 999,
            isDirectory: true,
            isSymbolicLink: false
          )
        }
      }
    }

    func testRecoveryRamdiskErrorCleanupDetachesOwnedMountWithForceFallback() {
      let mountCtrl = MockStubMountController()
      let parentURL = tempRoot.appendingPathComponent("ramdisk-parent", isDirectory: true)
      let mountPoint = parentURL.appendingPathComponent("recovery", isDirectory: true)
      let imageURL = tempRoot.appendingPathComponent("arm64eBaseSystem.dmg", isDirectory: false)

      mountCtrl.deviceIdentities[parentURL.standardizedFileURL.path] = StubPathDeviceIdentity(
        deviceID: 100,
        isDirectory: true,
        isSymbolicLink: false
      )
      mountCtrl.deviceIdentities[mountPoint.standardizedFileURL.path] = StubPathDeviceIdentity(
        deviceID: 100,
        isDirectory: true,
        isSymbolicLink: false
      )
      mountCtrl.onAttach = { mp in
        mountCtrl.deviceIdentities[mp.standardizedFileURL.path] = StubPathDeviceIdentity(
          deviceID: 200,
          isDirectory: true,
          isSymbolicLink: false
        )
      }
      mountCtrl.failNonForceDetach = true

      struct BodyFailure: Error, Equatable {}
      XCTAssertThrowsError(
        try StubRecoveryRamdiskSession.withAttachedImage(
          imageURL: imageURL,
          mountPoint: mountPoint,
          mountController: mountCtrl
        ) { _ in
          throw BodyFailure()
        }
      ) { error in
        XCTAssertEqual(error as? BodyFailure, BodyFailure())
      }

      // First attempted normal detach, then fell back to -force detach, both after verifying st_dev!
      XCTAssertEqual(mountCtrl.detachCalls.count, 2)
      XCTAssertEqual(mountCtrl.detachCalls[0].force, false)
      XCTAssertEqual(mountCtrl.detachCalls[1].force, true)
    }

    // MARK: - 6. In-Process RestoreImageCore Linking Smoke Test

    func testInProcessRestoreImageCoreLinkingAndVerifyStage1() async throws {
      let decryptor = InProcessRestoreImageDecryptor()
      // 32 KiB (16 KiB aligned, > 2048 B) valid raw Stage 1 blob.
      let stage1Data = Data(repeating: 0xAA, count: 32_768)
      let stage1URL = tempRoot.appendingPathComponent("stage1.bin", isDirectory: false)
      try stage1Data.write(to: stage1URL)
      let sha = SHA256Digest(hashing: stage1Data).hexadecimal

      // Succeeds directly in-process via linked RestoreImageCore.verifyStage1.
      XCTAssertNoThrow(
        try decryptor.verifyStage1(
          input: stage1URL,
          expectedSHA256: sha,
          expectedSizeBytes: stage1Data.count
        )
      )

      // Digest mismatch fails closed through RestoreImageCore.RestoreFailure.
      XCTAssertThrowsError(
        try decryptor.verifyStage1(
          input: stage1URL,
          expectedSHA256: String(repeating: "0", count: 64),
          expectedSizeBytes: stage1Data.count
        )
      ) { error in
        guard case .aeaDecryptionFailed(let msg) = error as? AppleStubBuilderError else {
          XCTFail("Expected aeaDecryptionFailed, got \(error)")
          return
        }
        XCTAssertTrue(msg.contains("Stage 1"), "Unexpected message: \(msg)")
      }

      // In-process decodeImage rejects malformed digest immediately before touching network.
      let outURL = tempRoot.appendingPathComponent("decoded.dmg", isDirectory: false)
      do {
        try await decryptor.decryptAEAImage(
          input: stage1URL,
          expectedSHA256: "not-a-valid-sha256",
          output: outURL
        )
        XCTFail("Expected decodeImage to reject invalid digest")
      } catch let error as AppleStubBuilderError {
        guard case .aeaDecryptionFailed(let msg) = error else {
          XCTFail("Expected aeaDecryptionFailed, got \(error)")
          return
        }
        XCTAssertTrue(msg.contains("Invalid input digest"), "Unexpected message: \(msg)")
      }
    }

    // MARK: - 7. Full Mocked End-to-End buildStub Tests (M1 Pro & MacBook Neo)

    func testEndToEndBuildStubM1ProOrderBootabilityStep2AndReceipt() async throws {
      let fixture = try makeStubTestFixture(host: m1ProHost, aeaEncryptedRecovery: false)
      let result = try await fixture.builder.buildStub(fixture.request)

      // 1. Exact APFS diskutil mutation ordering.
      XCTAssertEqual(
        fixture.diskRunner.recordedActions,
        [
          ["apfs", "changeVolumeRole", "disk4s1", "D"],
          ["rename", "disk4s1", "Omarchy - Data"],
          ["apfs", "addVolume", "disk4", "apfs", "Omarchy", "-role", "S", "-groupWith", "disk4s1"],
          ["apfs", "addVolume", "disk4", "apfs", "Preboot", "-role", "B"],
          ["apfs", "addVolume", "disk4", "apfs", "Recovery", "-role", "R"],
          ["mount", "disk4s3"],
          ["mount", "disk4s4"],
          ["mount", "disk4s2"],
          ["mount", "disk4s1"],
        ]
      )

      // 2. Mount controller calls: FinderInfo, APFSIOC_VOL_BOOTABLE, and SF_IMMUTABLE schg.
      XCTAssertEqual(fixture.mountController.finderInfoPaths, [result.systemMountURL.path])
      XCTAssertEqual(
        fixture.mountController.bootableCalls.map(\.path),
        [result.systemMountURL.path]
      )
      XCTAssertEqual(fixture.mountController.bootableCalls.map(\.bootable), [true])
      let expectedAdminPath = result.prebootMountURL
        .appendingPathComponent(stubVGID)
        .appendingPathComponent("var/db/AdminUserRecoveryInfo.plist").path
      XCTAssertEqual(fixture.mountController.immutableCalls.count, 1)
      XCTAssertEqual(fixture.mountController.immutableCalls[0].path, expectedAdminPath)
      XCTAssertEqual(fixture.mountController.immutableCalls[0].immutable, true)

      // 3. System volume layout + Bootability + explicit 0755 modes.
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.systemMountURL.appendingPathComponent("usr/standalone/bootcaches.plist")
            .path
        )
      )
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.systemMountURL.appendingPathComponent(".VolumeIcon.icns").path
        )
      )
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.systemMountURL
            .appendingPathComponent("System/Library/CoreServices/PlatformSupport.plist").path
        )
      )
      let stubSysVer = try XCTUnwrap(
        try PropertyListSerialization.propertyList(
          from: Data(
            contentsOf: result.systemMountURL
              .appendingPathComponent("System/Library/CoreServices/SystemVersion.plist")
          ),
          options: [],
          format: nil
        ) as? [String: Any]
      )
      XCTAssertEqual(stubSysVer["ProductUserVisibleVersion"] as? String, "26.6.2 (stub)")

      // Verify explicit 0755 permissions on Finish Installation.app dirs, launcher, and step2.sh.
      let launcherURL = result.systemMountURL
        .appendingPathComponent("Finish Installation.app/Contents/MacOS/step2_launcher.sh")
      var launcherStat = stat()
      XCTAssertEqual(lstat(launcherURL.path, &launcherStat), 0)
      XCTAssertEqual(launcherStat.st_mode & 0o777, 0o755)
      var step2Stat = stat()
      XCTAssertEqual(lstat(result.step2ScriptURL.path, &step2Stat), 0)
      XCTAssertEqual(step2Stat.st_mode & 0o777, 0o755)

      // 4. STEP2_SCRIPT on M1 Pro MUST use -nc (NEVER -nca!) via CompiledHardwareCapabilityCeiling.
      let step2Text = try String(contentsOf: result.step2ScriptURL, encoding: .utf8)
      XCTAssertTrue(step2Text.contains("bputil -nc -v \"$VGID\""))
      XCTAssertFalse(step2Text.contains("bputil -nca"))
      XCTAssertFalse(step2Text.contains("Custom Aura boot arguments"))
      XCTAssertTrue(step2Text.contains("VGID=\"\(stubVGID)\""))
      XCTAssertTrue(step2Text.contains("PREBOOT=\"\(stubPrebootUUID)\""))
      XCTAssertTrue(step2Text.contains("OWNER=\"maralc\""))

      // 5. Data volume & Preboot Bootability layout.
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.dataMountURL.appendingPathComponent("private/var/db/dslocal").path
        )
      )
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.restoreBundleURL.appendingPathComponent("BuildManifest.plist").path
        )
      )
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.restoreBundleURL
            .appendingPathComponent("Bootability/Bootability.trustcache").path
        )
      )
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.restoreBundleURL
            .appendingPathComponent("Bootability/Bootability.dmg").path
        )
      )
      XCTAssertEqual(result.kernelcacheURL?.lastPathComponent, "kernelcache.release.mac13")
      XCTAssertTrue(
        FileManager.default.fileExists(atPath: try XCTUnwrap(result.kernelcacheURL).path)
      )

      // 6. Recovery arm64eBaseSystem.dmg transparently compressed on real APFS & reads back intact!
      let baseHeader = try XCTUnwrap(
        try AppleDecmpfsWriter.readDecmpfsHeader(at: result.recoveryBaseSystemURL)
      )
      XCTAssertEqual(baseHeader.compressionType, AppleDecmpfsWriter.resourceForkLZFSEType)
      XCTAssertEqual(try Data(contentsOf: result.recoveryBaseSystemURL), fixture.plainBaseSystemDMG)
      XCTAssertTrue(fixture.decryptor.decryptedInputs.isEmpty)

      // 7. Visibility transitions (.28/stub.py:130-158).
      try Data("fake-boot-bin".utf8).write(to: result.bootObjectURL)
      XCTAssertTrue(AppleStubBuilder.checkExistingStub(systemMount: result.systemMountURL))
      try AppleStubBuilder.prepareForStep2(systemMount: result.systemMountURL)
      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: result.systemMountURL
            .appendingPathComponent("System/Library/CoreServices/SystemVersion.plist").path
        )
      )
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.systemMountURL
            .appendingPathComponent("System/Library/CoreServices/SystemVersion-disabled.plist").path
        )
      )
      try AppleStubBuilder.prepareForBless(systemMount: result.systemMountURL)
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: result.systemMountURL
            .appendingPathComponent("System/Library/CoreServices/SystemVersion.plist").path
        )
      )

      // 8. Versioned atomic 0600 asahi/stub_info.json receipt + legacy reader compatibility!
      let receiptURL = try XCTUnwrap(result.receiptURL)
      var receiptStat = stat()
      XCTAssertEqual(lstat(receiptURL.path, &receiptStat), 0)
      XCTAssertEqual(receiptStat.st_mode & 0o777, 0o600)

      let decoded = try JSONDecoder().decode(
        AppleStubOwnershipReceipt.self,
        from: Data(contentsOf: receiptURL)
      )
      XCTAssertEqual(decoded.schemaVersion, AppleStubOwnershipReceipt.currentSchemaVersion)
      XCTAssertEqual(decoded.vgid, stubVGID)
      XCTAssertEqual(decoded.systemUUID, stubSystemUUID)
      XCTAssertEqual(decoded.dataUUID, stubDataUUID)
      XCTAssertEqual(decoded.prebootUUID, stubPrebootUUID)
      XCTAssertEqual(decoded.recoveryUUID, stubRecoveryUUID)
      XCTAssertEqual(decoded.bootObjPath, result.bootObjectURL.path)
      XCTAssertEqual(decoded.osVersion, "26.6.2")
      XCTAssertEqual(decoded.ipswVersion, "26.6.2")
      XCTAssertEqual(decoded.adminUsers["maralc"]?.realName, "Marcelo Alcantara")

      // Cross-check compatibility with existing LegacyAsahiReceiptReader!
      let legacy = try LegacyAsahiReceiptReader.readStubInfo(
        underESPRoot: fixture.receiptDir
      )
      XCTAssertEqual(legacy.volumeGroupUUID, stubVGID)
      XCTAssertEqual(legacy.version, "26.6.2")
    }

    func testEndToEndBuildStubMacBookNeoUsesNCAAndDecryptsAEAImagesInPlace() async throws {
      let fixture = try makeStubTestFixture(host: neoHost, aeaEncryptedRecovery: true)
      let result = try await fixture.builder.buildStub(fixture.request)

      // 1. MacBook Neo (apple,j700) gets -nca + disclosure via CompiledHardwareCapabilityCeiling.
      let step2Text = try String(contentsOf: result.step2ScriptURL, encoding: .utf8)
      XCTAssertTrue(step2Text.contains("bputil -nca -v \"$VGID\""))
      XCTAssertTrue(
        step2Text.contains(
          "Custom Aura boot arguments, including USB proxy mode, will be allowed."
        )
      )

      // 2. Both AEA-encrypted arm64eBaseSystem.dmg and ExclaveOS.dmg.aea were decrypted in place!
      XCTAssertEqual(fixture.decryptor.decryptedInputs.count, 2)
      let decryptedBaseBytes = try Data(contentsOf: result.recoveryBaseSystemURL)
      XCTAssertGreaterThanOrEqual(decryptedBaseBytes.count, 512)
      let trailer = decryptedBaseBytes.subdata(
        in: (decryptedBaseBytes.count - 512)..<(decryptedBaseBytes.count - 508)
      )
      XCTAssertEqual(trailer, Data("koly".utf8))

      let exclaveURL = result.restoreBundleURL.appendingPathComponent("ExclaveOS.dmg.aea")
      XCTAssertEqual(
        try Data(contentsOf: exclaveURL),
        Data("DECRYPTED-EXCLAVE-OS-PAYLOAD".utf8)
      )

      // 3. Per-run private staging temp directory was cleaned up completely.
      let stagingLeftovers = try FileManager.default.contentsOfDirectory(
        atPath: fixture.stagingParent.path
      )
      XCTAssertTrue(stagingLeftovers.isEmpty, "Leftover staging dirs: \(stagingLeftovers)")
    }

    func testDecryptStubImagesRejectsMissingKolyTrailerAndSymlinkInRestoreBundle() async throws {
      let recBaseURL = tempRoot.appendingPathComponent("arm64eBaseSystem.dmg", isDirectory: false)
      try (Data("AEA1".utf8) + Data(repeating: 0xAA, count: 1024)).write(to: recBaseURL)
      let pbVGID = tempRoot.appendingPathComponent("pb-vgid-aea", isDirectory: true)
      let restoreDir = pbVGID.appendingPathComponent("Restore", isDirectory: true)
      try FileManager.default.createDirectory(at: restoreDir, withIntermediateDirectories: true)

      // 1. Decrypted BaseSystem lacking UDIF 'koly' trailer fails closed.
      let badDecryptor = MockStubImageDecryptor(decryptedDMG: Data(repeating: 0x11, count: 1024))
      let badBuilder = AppleStubBuilder(
        diskRunner: MockStubDiskCommandRunner(
          sourceVGID: sourceVGID,
          sourcePrebootMount: tempRoot.path,
          targetPartitionUUID: targetPartUUID,
          targetInitialMount: tempRoot.path,
          targetSharesSourceContainer: false,
          targetCapacityInUseBytes: 0,
          targetEncrypted: false,
          stubVGID: stubVGID,
          stubSystemUUID: stubSystemUUID,
          stubDataUUID: stubDataUUID,
          stubPrebootUUID: stubPrebootUUID,
          stubRecoveryUUID: stubRecoveryUUID,
          stubSystemMount: tempRoot.path,
          stubDataMount: tempRoot.path,
          stubPrebootMount: tempRoot.path,
          stubRecoveryMount: tempRoot.path
        ),
        mountController: MockStubMountController(),
        imageDecryptor: badDecryptor
      )
      do {
        try await badBuilder.decryptStubImagesIfNeeded(
          recoveryBaseSystemURL: recBaseURL,
          prebootVolumeGroupRoot: pbVGID,
          restoreBundlePath: "./Restore",
          stagingParent: tempRoot
        )
        XCTFail("Expected invalidRecoveryDiskImage")
      } catch let error as AppleStubBuilderError {
        guard case .invalidRecoveryDiskImage = error else {
          XCTFail("Expected invalidRecoveryDiskImage, got \(error)")
          return
        }
      }

      // 2. Symlink inside RestoreBundlePath fails closed.
      let victim = tempRoot.appendingPathComponent("victim-exclave.aea")
      try Data("AEA1secret".utf8).write(to: victim)
      try FileManager.default.createSymbolicLink(
        at: restoreDir.appendingPathComponent("evil.aea"),
        withDestinationURL: victim
      )
      let goodDecryptor = MockStubImageDecryptor(decryptedDMG: Self.makeFakeUDIFDMG(size: 2048))
      let builder2 = AppleStubBuilder(
        diskRunner: LiveStubDiskCommandRunner(),
        mountController: MockStubMountController(),
        imageDecryptor: goodDecryptor
      )
      do {
        try await builder2.decryptStubImagesIfNeeded(
          recoveryBaseSystemURL: recBaseURL,
          prebootVolumeGroupRoot: pbVGID,
          restoreBundlePath: "./Restore",
          stagingParent: tempRoot
        )
        XCTFail("Expected unsafeRestoreBundlePath for symlink inside RestoreBundlePath")
      } catch let error as AppleStubBuilderError {
        guard case .unsafeRestoreBundlePath = error else {
          XCTFail("Expected unsafeRestoreBundlePath, got \(error)")
          return
        }
      }
    }

    func testExtractFUDFirmwareOTAMappingAndLiveFinderCustomIcon() throws {
      XCTAssertEqual(
        AppleStubBuilder.archiveMemberPath("BuildManifest.plist", isOTA: true),
        "AssetData/boot/BuildManifest.plist"
      )
      XCTAssertEqual(
        AppleStubBuilder.archiveMemberPath("BootabilityBundle/Restore/Bootability", isOTA: true),
        "AssetData/Restore/BootabilityBundle/Restore/Bootability"
      )
      XCTAssertEqual(
        AppleStubBuilder.archiveMemberPath("BuildManifest.plist", isOTA: false),
        "BuildManifest.plist"
      )

      let archive = InMemoryStubIPSWArchive(
        isOTA: false,
        files: [
          "Firmware/fud/mtp.im4p": Data("fud-mtp-payload".utf8),
          "Firmware/all_flash/iboot.im4p": Data("iboot-payload".utf8),
        ]
      )
      let identity = StubBuildIdentity(
        buildNumber: "25G83",
        variant: "macOS Customer",
        restoreBehavior: "Erase",
        deviceClass: "j700ap",
        boardID: "0x18",
        chipID: "0x8140",
        baseSystemPath: "094-00001.dmg",
        restoreBundlePath: "./Restore",
        manifestAssets: [
          StubManifestAsset(
            manifestKey: "Multitouch",
            relativePath: "Firmware/fud/mtp.im4p",
            isFUDFirmware: true,
            isLoadedByiBoot: false,
            isLoadedByiBootStage1: false
          ),
          StubManifestAsset(
            manifestKey: "iBoot",
            relativePath: "Firmware/all_flash/iboot.im4p",
            isFUDFirmware: true,
            isLoadedByiBoot: true,
            isLoadedByiBootStage1: false
          ),
        ],
        filteredBuildManifestPlistData: Data()
      )
      let fudDir = tempRoot.appendingPathComponent("fud-out", isDirectory: true)
      try FileManager.default.createDirectory(at: fudDir, withIntermediateDirectories: true)
      let extracted = try AppleStubBuilder.extractFUDFirmware(
        from: archive,
        identity: identity,
        into: fudDir
      )
      XCTAssertEqual(extracted.count, 1)
      let deviceCopy = fudDir.appendingPathComponent("j700/Multitouch.im4p")
      XCTAssertEqual(try Data(contentsOf: deviceCopy), Data("fud-mtp-payload".utf8))
      // Must be a regular file (symlink-free) rather than a symlink.
      var st = stat()
      XCTAssertEqual(lstat(deviceCopy.path, &st), 0)
      XCTAssertEqual(st.st_mode & S_IFMT, S_IFREG)

      // LiveStubMountController sets com.apple.FinderInfo custom icon xattr on a real temp dir.
      let iconDir = tempRoot.appendingPathComponent("custom-icon-dir", isDirectory: true)
      try FileManager.default.createDirectory(at: iconDir, withIntermediateDirectories: true)
      try LiveStubMountController().setFinderCustomIconFlag(at: iconDir)
      let fd = Darwin.open(iconDir.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(fd, 0)
      defer { Darwin.close(fd) }
      var finderInfo = Data(count: 32)
      let readLen = finderInfo.withUnsafeMutableBytes { raw in
        omarchy_fgetxattr(fd, "com.apple.FinderInfo", raw.baseAddress, raw.count, 0, 0)
      }
      XCTAssertEqual(readLen, 32)
      XCTAssertEqual(finderInfo, LiveStubMountController.finderCustomIconInfo)
    }

    func testStep2ScriptRejectsInvalidOwnerTitleOrNilUUID() {
      XCTAssertThrowsError(
        try AppleStubBuilder.renderStep2Script(
          host: m1ProHost,
          volumeGroupUUID: stubVGID,
          prebootVolumeGroupUUID: stubPrebootUUID,
          machineOwner: "bad;rm -rf /",
          installerTitle: "Omarchy installer"
        )
      )
      XCTAssertThrowsError(
        try AppleStubBuilder.renderStep2Script(
          host: m1ProHost,
          volumeGroupUUID: stubVGID,
          prebootVolumeGroupUUID: stubPrebootUUID,
          machineOwner: "maralc",
          installerTitle: "Bad`Title`"
        )
      )
      XCTAssertThrowsError(
        try AppleStubBuilder.renderStep2Script(
          host: m1ProHost,
          volumeGroupUUID: "00000000-0000-0000-0000-000000000000",
          prebootVolumeGroupUUID: stubPrebootUUID,
          machineOwner: "maralc",
          installerTitle: "Omarchy installer"
        )
      )
    }

    // MARK: - Test Fixtures & Mocks

    private struct StubTestFixture {
      let builder: AppleStubBuilder
      let request: StubBuildRequest
      let diskRunner: MockStubDiskCommandRunner
      let mountController: MockStubMountController
      let decryptor: MockStubImageDecryptor
      let targetInitialMount: URL
      let receiptDir: URL
      let stagingParent: URL
      let plainBaseSystemDMG: Data
    }

    private func makeStubTestFixture(
      host: StubHostIdentity,
      aeaEncryptedRecovery: Bool = false,
      targetSharesSourceContainer: Bool = false,
      targetCapacityInUseBytes: UInt64 = 1_048_576,
      targetEncrypted: Bool = false,
      observedTargetUUID: String? = nil,
      overrideSourceAdminPlist: Data? = nil
    ) throws -> StubTestFixture {
      let fm = FileManager.default
      let sourcePreboot = tempRoot.appendingPathComponent("mnt-source-preboot", isDirectory: true)
      let targetInitial = tempRoot.appendingPathComponent("mnt-target-initial", isDirectory: true)
      let stubSystem = tempRoot.appendingPathComponent("mnt-stub-system", isDirectory: true)
      let stubData = tempRoot.appendingPathComponent("mnt-stub-data", isDirectory: true)
      let stubPreboot = tempRoot.appendingPathComponent("mnt-stub-preboot", isDirectory: true)
      let stubRecovery = tempRoot.appendingPathComponent("mnt-stub-recovery", isDirectory: true)
      let receiptDir = tempRoot.appendingPathComponent("esp-receipt", isDirectory: true)
      let stagingParent = tempRoot.appendingPathComponent("staging-parent", isDirectory: true)

      for dir in [
        sourcePreboot, targetInitial, stubSystem, stubData, stubPreboot, stubRecovery, receiptDir,
        stagingParent,
      ] {
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
      }

      // Allowed Apple metadata inside empty target mount should NOT trigger refusal.
      try fm.createDirectory(
        at: targetInitial.appendingPathComponent(".fseventsd", isDirectory: true),
        withIntermediateDirectories: true
      )

      // Source macOS AdminUserRecoveryInfo.plist
      let sourceDBDir =
        sourcePreboot
        .appendingPathComponent(sourceVGID, isDirectory: true)
        .appendingPathComponent("var/db", isDirectory: true)
      try fm.createDirectory(at: sourceDBDir, withIntermediateDirectories: true)
      let adminPlist: Data
      if let overrideSourceAdminPlist {
        adminPlist = overrideSourceAdminPlist
      } else {
        adminPlist = try PropertyListSerialization.data(
          fromPropertyList: [
            "maralc": [
              "GeneratedUID": "55555555-5555-4555-8555-555555555555",
              "RealName": "Marcelo Alcantara",
            ]
          ],
          format: .xml,
          options: 0
        )
      }
      try adminPlist.write(to: sourceDBDir.appendingPathComponent("AdminUserRecoveryInfo.plist"))

      let diskRunner = MockStubDiskCommandRunner(
        sourceVGID: sourceVGID,
        sourcePrebootMount: sourcePreboot.path,
        targetPartitionUUID: observedTargetUUID ?? targetPartUUID,
        targetInitialMount: targetInitial.path,
        targetSharesSourceContainer: targetSharesSourceContainer,
        targetCapacityInUseBytes: targetCapacityInUseBytes,
        targetEncrypted: targetEncrypted,
        stubVGID: stubVGID,
        stubSystemUUID: stubSystemUUID,
        stubDataUUID: stubDataUUID,
        stubPrebootUUID: stubPrebootUUID,
        stubRecoveryUUID: stubRecoveryUUID,
        stubSystemMount: stubSystem.path,
        stubDataMount: stubData.path,
        stubPrebootMount: stubPreboot.path,
        stubRecoveryMount: stubRecovery.path
      )

      let mountController = MockStubMountController()
      let plainDMG = Self.makeFakeUDIFDMG(size: 140_000)
      let archive = try makeMockIPSWArchive(
        includeRestoreBundlePathInBootcaches: true,
        aeaEncryptedRecovery: aeaEncryptedRecovery,
        plainBaseSystemDMG: plainDMG
      )
      let fetcher = MockStubIPSWFetcher(archive: archive)
      let decryptor = MockStubImageDecryptor(decryptedDMG: plainDMG)

      let builder = AppleStubBuilder(
        diskRunner: diskRunner,
        mountController: mountController,
        imageDecryptor: decryptor,
        ipswFetcher: fetcher
      )

      let ipswURL = try XCTUnwrap(
        URL(string: "https://updates.cdn-apple.com/2026SummerFCS/UniversalMac_26.6.2_Restore.ipsw")
      )
      let request = StubBuildRequest(
        targetPartition: "disk0s4",
        expectedPartitionUUID: targetPartUUID,
        expectedDisk: "disk0",
        expectedOffsetBytes: 200_000_000_000,
        expectedSizeBytes: 5_000_000_000,
        sourceOSVolumeGroupUUID: sourceVGID,
        host: host,
        ipsw: .remoteHTTPS(version: "26.6.2", url: ipswURL),
        volumeLabel: "Omarchy",
        machineOwner: "maralc",
        installerTitle: "Omarchy installer",
        assetsDirectory: nil,
        logoIconData: Data("icns-fake-logo".utf8),
        receiptDirectory: receiptDir,
        stagingParentDirectory: stagingParent
      )

      return StubTestFixture(
        builder: builder,
        request: request,
        diskRunner: diskRunner,
        mountController: mountController,
        decryptor: decryptor,
        targetInitialMount: targetInitial,
        receiptDir: receiptDir,
        stagingParent: stagingParent,
        plainBaseSystemDMG: plainDMG
      )
    }

    private func makeMockIPSWArchive(
      includeRestoreBundlePathInBootcaches: Bool,
      aeaEncryptedRecovery: Bool,
      plainBaseSystemDMG: Data? = nil
    ) throws -> InMemoryStubIPSWArchive {
      let baseDMGPayload: Data
      if aeaEncryptedRecovery {
        baseDMGPayload = Data("AEA1".utf8) + Data(repeating: 0xEE, count: 80_000)
      } else {
        baseDMGPayload = plainBaseSystemDMG ?? Self.makeFakeUDIFDMG(size: 140_000)
      }

      let exclavePayload =
        aeaEncryptedRecovery
        ? Data("AEA1".utf8) + Data("encrypted-exclave".utf8)
        : Data("plain-exclave".utf8)

      let m1Identity: [String: Any] = [
        "ApBoardID": "0x06",
        "ApChipID": "0x6000",
        "Info": [
          "BuildNumber": "25G83",
          "DeviceClass": "j314sap",
          "RestoreBehavior": "Erase",
          "Variant": "macOS Customer",
        ],
        "Manifest": [
          "BaseSystem": ["Info": ["Path": "094-00001.dmg"]],
          "OS": ["Info": ["Path": "094-00002.dmg"]],
          "Cryptex1,SystemOS": ["Info": ["Path": "cryptex.dmg"]],
          "KernelCache": ["Info": ["Path": "kernelcache.release.mac13"]],
          "iBoot": ["Info": ["Path": "Firmware/all_flash/iBoot.j314s.RELEASE.im4p"]],
          "ExclaveOS": ["Info": ["Path": "ExclaveOS.dmg.aea"]],
        ],
      ]
      let neoIdentity: [String: Any] = [
        "ApBoardID": "0x18",
        "ApChipID": "0x8140",
        "Info": [
          "BuildNumber": "25G83",
          "DeviceClass": "j700ap",
          "RestoreBehavior": "Erase",
          "Variant": "macOS Customer",
        ],
        "Manifest": [
          "BaseSystem": ["Info": ["Path": "094-00001.dmg"]],
          "KernelCache": ["Info": ["Path": "kernelcache.release.mac18"]],
          "ExclaveOS": ["Info": ["Path": "ExclaveOS.dmg.aea"]],
        ],
      ]

      let manifestData = try PropertyListSerialization.data(
        fromPropertyList: [
          "ProductVersion": "26.6.2",
          "BuildIdentities": [m1Identity, neoIdentity],
        ],
        format: .xml,
        options: 0
      )
      var bless2: [String: Any] = ["Version": 2]
      if includeRestoreBundlePathInBootcaches {
        bless2["RestoreBundlePath"] = "./Restore"
      }
      let bootcachesData = try PropertyListSerialization.data(
        fromPropertyList: ["bless2": bless2],
        format: .xml,
        options: 0
      )
      let sysVerData = try PropertyListSerialization.data(
        fromPropertyList: [
          "ProductVersion": "26.6.2",
          "ProductBuildVersion": "25G83",
          "ProductUserVisibleVersion": "26.6.2",
        ],
        format: .xml,
        options: 0
      )
      let restoreVerData = try PropertyListSerialization.data(
        fromPropertyList: ["ProductVersion": "26.6.2"],
        format: .xml,
        options: 0
      )
      let platformSupportData = try PropertyListSerialization.data(
        fromPropertyList: ["SupportedBoardIds": ["j314sap", "j700ap"]],
        format: .xml,
        options: 0
      )

      return InMemoryStubIPSWArchive(
        isOTA: false,
        files: [
          "BuildManifest.plist": manifestData,
          "usr/standalone/bootcaches.plist": bootcachesData,
          "SystemVersion.plist": sysVerData,
          "RestoreVersion.plist": restoreVerData,
          "PlatformSupport.plist": platformSupportData,
          "BootabilityBundle/Restore/Bootability/Bootability.dmg": Data("bootability-dmg".utf8),
          "BootabilityBundle/Restore/Firmware/Bootability.dmg.trustcache": Data("trustcache".utf8),
          "Firmware/Manifests/restore/macOS Customer/manifest.plist": Data("rm".utf8),
          "kernelcache.release.mac13": Data("kernelcache-m1pro".utf8),
          "kernelcache.release.mac18": Data("kernelcache-neo".utf8),
          "Firmware/all_flash/iBoot.j314s.RELEASE.im4p": Data("iboot-im4p".utf8),
          "ExclaveOS.dmg.aea": exclavePayload,
          "094-00001.dmg": baseDMGPayload,
        ]
      )
    }

    private static func makeFakeUDIFDMG(size: Int) -> Data {
      var data = Data(repeating: 0x55, count: max(size, 1024))
      let trailerOffset = data.count - 512
      data.replaceSubrange(trailerOffset..<(trailerOffset + 4), with: Data("koly".utf8))
      return data
    }

    private static func crc32(_ data: Data) -> UInt32 {
      let initial = uLong(zlib.crc32(0, nil, 0))
      return data.withUnsafeBytes { raw in
        guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
        return UInt32(truncatingIfNeeded: zlib.crc32(initial, ptr, uInt(raw.count)))
      }
    }

    private static func encodeXZ(_ plain: Data) throws -> Data {
      var out = Data(count: plain.count + 4096)
      let capacity = out.count
      let written: Int = out.withUnsafeMutableBytes { outRaw in
        plain.withUnsafeBytes { inRaw in
          compression_encode_buffer(
            outRaw.bindMemory(to: UInt8.self).baseAddress!,
            capacity,
            inRaw.bindMemory(to: UInt8.self).baseAddress!,
            plain.count,
            nil,
            COMPRESSION_LZMA
          )
        }
      }
      XCTAssertGreaterThan(written, 0)
      return Data(out.prefix(written))
    }

    private static func makeZIPArchive(_ members: [(String, Data, Bool)]) throws -> Data {
      var body = Data()
      var central = Data()
      var count: UInt16 = 0

      for (name, plain, deflate) in members {
        let crc = crc32(plain)
        let compressed: Data
        let method: UInt16
        if deflate {
          var out = Data(count: plain.count + 1024)
          let cap = out.count
          let n = out.withUnsafeMutableBytes { outRaw in
            plain.withUnsafeBytes { inRaw in
              compression_encode_buffer(
                outRaw.bindMemory(to: UInt8.self).baseAddress!,
                cap,
                inRaw.bindMemory(to: UInt8.self).baseAddress!,
                plain.count,
                nil,
                COMPRESSION_ZLIB
              )
            }
          }
          XCTAssertGreaterThan(n, 0)
          compressed = Data(out.prefix(n))
          method = 8
        } else {
          compressed = plain
          method = 0
        }

        let nameBytes = Data(name.utf8)
        let localOffset = UInt32(body.count)

        // Local file header
        appendLE32(0x0403_4b50, to: &body)
        appendLE16(20, to: &body)
        appendLE16(0, to: &body)
        appendLE16(method, to: &body)
        appendLE16(0, to: &body)
        appendLE16(0, to: &body)
        appendLE32(crc, to: &body)
        appendLE32(UInt32(compressed.count), to: &body)
        appendLE32(UInt32(plain.count), to: &body)
        appendLE16(UInt16(nameBytes.count), to: &body)
        appendLE16(0, to: &body)
        body.append(nameBytes)
        body.append(compressed)

        // Central directory header
        appendLE32(0x0201_4b50, to: &central)
        appendLE16(0x031E, to: &central)
        appendLE16(20, to: &central)
        appendLE16(0, to: &central)
        appendLE16(method, to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE32(crc, to: &central)
        appendLE32(UInt32(compressed.count), to: &central)
        appendLE32(UInt32(plain.count), to: &central)
        appendLE16(UInt16(nameBytes.count), to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE16(0, to: &central)
        appendLE32(UInt32(0o100644) << 16, to: &central)
        appendLE32(localOffset, to: &central)
        central.append(nameBytes)
        count += 1
      }

      let cdOffset = UInt32(body.count)
      let cdSize = UInt32(central.count)
      body.append(central)

      // End of central directory
      appendLE32(0x0605_4b50, to: &body)
      appendLE16(0, to: &body)
      appendLE16(0, to: &body)
      appendLE16(count, to: &body)
      appendLE16(count, to: &body)
      appendLE32(cdSize, to: &body)
      appendLE32(cdOffset, to: &body)
      appendLE16(0, to: &body)
      return body
    }

    private static func appendLE16(_ v: UInt16, to data: inout Data) {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE32(_ v: UInt32, to data: inout Data) {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendLE64(_ v: UInt64, to data: inout Data) {
      var le = v.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private static func appendBE64(_ v: UInt64, to data: inout Data) {
      var be = v.bigEndian
      withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
    }
  }

  // MARK: - Test Doubles

  private final class InMemoryStubIPSWArchive: StubIPSWArchive, @unchecked Sendable {
    let isOTA: Bool
    let files: [String: Data]

    init(isOTA: Bool, files: [String: Data]) {
      self.isOTA = isOTA
      self.files = files
    }

    func listEntryPaths() throws -> [String] {
      files.keys.sorted()
    }

    func entryInfo(at path: String) throws -> StubIPSWEntryInfo? {
      guard let data = files[path] else { return nil }
      let crc = data.withUnsafeBytes { raw -> UInt32 in
        guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
        let initial = uLong(zlib.crc32(0, nil, 0))
        return UInt32(truncatingIfNeeded: zlib.crc32(initial, ptr, uInt(raw.count)))
      }
      return StubIPSWEntryInfo(
        path: path,
        uncompressedSize: UInt64(data.count),
        crc32: crc
      )
    }

    func readEntry(at path: String) throws -> Data {
      guard let data = files[path] else {
        throw AppleStubBuilderError.ipswArchiveError("missing mock IPSW entry: \(path)")
      }
      return data
    }

    func streamEntry(
      at path: String,
      chunkSize: Int,
      consumer: (Data) throws -> Void
    ) throws {
      let data = try readEntry(at: path)
      var offset = 0
      while offset < data.count {
        let end = min(offset + chunkSize, data.count)
        try consumer(data.subdata(in: offset..<end))
        offset = end
      }
    }
  }

  private struct MockStubIPSWFetcher: StubIPSWFetching {
    let archive: InMemoryStubIPSWArchive

    func openArchive(
      source: StubIPSWSource,
      stagingDirectory: URL
    ) throws -> any StubIPSWArchive {
      archive
    }
  }

  private final class MockStubImageDecryptor: StubImageDecrypting, @unchecked Sendable {
    let decryptedDMG: Data
    var decryptedInputs: [(input: URL, sha256: String)] = []

    init(decryptedDMG: Data) {
      self.decryptedDMG = decryptedDMG
    }

    func decryptAEAImage(input: URL, expectedSHA256: String, output: URL) async throws {
      decryptedInputs.append((input, expectedSHA256))
      if input.lastPathComponent == "arm64eBaseSystem.dmg" {
        try decryptedDMG.write(to: output)
      } else {
        try Data("DECRYPTED-EXCLAVE-OS-PAYLOAD".utf8).write(to: output)
      }
    }

    func extractFirmwareRanges(
      recipePath: URL,
      expectedSHA256: String,
      outputDirectory: URL
    ) async throws {}

    func verifyStage1(input: URL, expectedSHA256: String, expectedSizeBytes: Int) throws {}
  }

  private final class MockStubMountController: StubMountControlling, @unchecked Sendable {
    var bootableCalls: [(path: String, bootable: Bool)] = []
    var immutableCalls: [(path: String, immutable: Bool)] = []
    var finderInfoPaths: [String] = []
    var attachCalls: [(image: URL, mountPoint: URL, readOnly: Bool)] = []
    var detachCalls: [(mountPoint: URL, force: Bool)] = []
    var deviceIdentities: [String: StubPathDeviceIdentity] = [:]
    var onAttach: ((URL) -> Void)?
    var failNonForceDetach = false

    func setAPFSVolumeBootable(mountPath: URL, bootable: Bool) throws {
      bootableCalls.append((mountPath.path, bootable))
    }

    func isAPFSVolumeBootable(mountPath: URL) throws -> Bool {
      bootableCalls.last { $0.path == mountPath.path }?.bootable ?? false
    }

    func setImmutableFlag(at url: URL, immutable: Bool) throws {
      immutableCalls.append((url.path, immutable))
    }

    func setFinderCustomIconFlag(at directoryURL: URL) throws {
      finderInfoPaths.append(directoryURL.path)
    }

    func attachDiskImage(
      imageURL: URL,
      mountPoint: URL,
      readOnly: Bool
    ) throws -> StubAttachedDiskImage {
      attachCalls.append((imageURL, mountPoint, readOnly))
      onAttach?(mountPoint)
      return StubAttachedDiskImage(mountPoint: mountPoint, deviceNode: "/dev/disk9s1")
    }

    func detachDiskImage(mountPoint: URL, force: Bool) throws {
      detachCalls.append((mountPoint, force))
      if failNonForceDetach && !force {
        throw AppleStubBuilderError.ramdiskOperationFailed("resource busy")
      }
    }

    func statDeviceIdentity(at url: URL) throws -> StubPathDeviceIdentity? {
      deviceIdentities[url.standardizedFileURL.path]
    }
  }

  private final class MockStubDiskCommandRunner: StubDiskCommandRunning, @unchecked Sendable {
    let sourceVGID: String
    let sourcePrebootMount: String
    let targetPartitionUUID: String
    let targetInitialMount: String
    let targetSharesSourceContainer: Bool
    let targetCapacityInUseBytes: UInt64
    let targetEncrypted: Bool
    let stubVGID: String
    let stubSystemUUID: String
    let stubDataUUID: String
    let stubPrebootUUID: String
    let stubRecoveryUUID: String
    let stubSystemMount: String
    let stubDataMount: String
    let stubPrebootMount: String
    let stubRecoveryMount: String

    var recordedActions: [[String]] = []
    private var targetVolumes: [[String: Any]]
    private var targetVolumeGroups: [[String: Any]] = []

    init(
      sourceVGID: String,
      sourcePrebootMount: String,
      targetPartitionUUID: String,
      targetInitialMount: String,
      targetSharesSourceContainer: Bool,
      targetCapacityInUseBytes: UInt64,
      targetEncrypted: Bool,
      stubVGID: String,
      stubSystemUUID: String,
      stubDataUUID: String,
      stubPrebootUUID: String,
      stubRecoveryUUID: String,
      stubSystemMount: String,
      stubDataMount: String,
      stubPrebootMount: String,
      stubRecoveryMount: String
    ) {
      self.sourceVGID = sourceVGID
      self.sourcePrebootMount = sourcePrebootMount
      self.targetPartitionUUID = targetPartitionUUID
      self.targetInitialMount = targetInitialMount
      self.targetSharesSourceContainer = targetSharesSourceContainer
      self.targetCapacityInUseBytes = targetCapacityInUseBytes
      self.targetEncrypted = targetEncrypted
      self.stubVGID = stubVGID
      self.stubSystemUUID = stubSystemUUID
      self.stubDataUUID = stubDataUUID
      self.stubPrebootUUID = stubPrebootUUID
      self.stubRecoveryUUID = stubRecoveryUUID
      self.stubSystemMount = stubSystemMount
      self.stubDataMount = stubDataMount
      self.stubPrebootMount = stubPrebootMount
      self.stubRecoveryMount = stubRecoveryMount

      self.targetVolumes = [
        [
          "DeviceIdentifier": "disk4s1",
          "APFSVolumeUUID": stubDataUUID,
          "Name": "Omarchy",
          "Roles": [String](),
          "CapacityInUse": NSNumber(value: targetCapacityInUseBytes),
          "MountPoint": targetInitialMount,
          "Encryption": targetEncrypted,
          "FileVault": false,
        ]
      ]
    }

    func runDiskutilPlist(_ arguments: [String]) throws -> Data {
      if arguments == ["list", "-plist"] {
        let plist: [String: Any] = [
          "WholeDisks": ["disk0", "disk3", "disk4"],
          "AllDisksAndPartitions": [
            [
              "DeviceIdentifier": "disk0",
              "Partitions": [
                ["DeviceIdentifier": "disk0s2", "Content": "Apple_APFS"],
                ["DeviceIdentifier": "disk0s4", "Content": "Apple_APFS"],
              ],
            ]
          ],
        ]
        return try encodePlist(plist)
      }

      if arguments == ["info", "-plist", "disk0s4"] {
        let plist: [String: Any] = [
          "DeviceIdentifier": "disk0s4",
          "Content": "Apple_APFS",
          "DiskUUID": targetPartitionUUID,
          "PartitionMapPartitionOffset": NSNumber(value: 200_000_000_000 as UInt64),
          "Size": NSNumber(value: 5_000_000_000 as UInt64),
        ]
        return try encodePlist(plist)
      }

      if arguments == ["apfs", "list", "-plist"] {
        let sourceContainer: [String: Any] = [
          "ContainerReference": "disk3",
          "APFSContainerUUID": "33333333-0000-4000-8000-000000000003",
          "DesignatedPhysicalStore": targetSharesSourceContainer ? "disk0s4" : "disk0s2",
          "Volumes": [
            [
              "DeviceIdentifier": "disk3s1",
              "APFSVolumeUUID": "33333333-1111-4111-8111-000000000001",
              "Name": "Macintosh HD",
              "Roles": ["System"],
              "CapacityInUse": NSNumber(value: 10_000_000_000 as UInt64),
            ],
            [
              "DeviceIdentifier": "disk3s2",
              "APFSVolumeUUID": "33333333-2222-4222-8222-000000000002",
              "Name": "Preboot",
              "Roles": ["Preboot"],
              "MountPoint": sourcePrebootMount,
              "CapacityInUse": NSNumber(value: 500_000_000 as UInt64),
            ],
          ],
        ]
        var containers: [[String: Any]] = [sourceContainer]
        if !targetSharesSourceContainer {
          containers.append([
            "ContainerReference": "disk4",
            "APFSContainerUUID": "44444444-0000-4000-8000-000000000004",
            "DesignatedPhysicalStore": "disk0s4",
            "Volumes": targetVolumes,
          ])
        }
        return try encodePlist(["Containers": containers])
      }

      if arguments == ["apfs", "list", "disk4", "-plist"] {
        return try encodePlist([
          "Containers": [
            [
              "ContainerReference": "disk4",
              "APFSContainerUUID": "44444444-0000-4000-8000-000000000004",
              "DesignatedPhysicalStore": "disk0s4",
              "Volumes": targetVolumes,
            ]
          ]
        ])
      }

      if arguments == ["apfs", "listVolumeGroups", "disk3", "-plist"] {
        return try encodePlist([
          "Containers": [
            [
              "ContainerReference": "disk3",
              "VolumeGroups": [
                [
                  "APFSVolumeGroupUUID": sourceVGID,
                  "Volumes": [
                    ["DeviceIdentifier": "disk3s1", "Role": "System"],
                    ["DeviceIdentifier": "disk3s5", "Role": "Data"],
                  ],
                ]
              ],
            ]
          ]
        ])
      }

      if arguments == ["apfs", "listVolumeGroups", "disk4", "-plist"] {
        return try encodePlist([
          "Containers": [
            [
              "ContainerReference": "disk4",
              "VolumeGroups": targetVolumeGroups,
            ]
          ]
        ])
      }

      if arguments.count == 3, arguments[0] == "info", arguments[1] == "-plist" {
        let mountByDev: [String: String] = [
          "disk4s1": stubDataMount,
          "disk4s2": stubSystemMount,
          "disk4s3": stubPrebootMount,
          "disk4s4": stubRecoveryMount,
          "disk3s2": sourcePrebootMount,
        ]
        if let mp = mountByDev[arguments[2]] {
          return try encodePlist([
            "DeviceIdentifier": arguments[2],
            "MountPoint": mp,
          ])
        }
      }

      throw AppleStubBuilderError.diskutilFailed(
        command: "diskutil \(arguments.joined(separator: " "))",
        detail: "unmocked plist command"
      )
    }

    @discardableResult
    func runDiskutilAction(_ arguments: [String]) throws -> String {
      recordedActions.append(arguments)
      if arguments == ["apfs", "changeVolumeRole", "disk4s1", "D"] {
        targetVolumes[0]["Roles"] = ["Data"]
      } else if arguments.prefix(2) == ["rename", "disk4s1"], arguments.count == 3 {
        targetVolumes[0]["Name"] = arguments[2]
      } else if arguments.prefix(3) == ["apfs", "addVolume", "disk4"] {
        if let roleIdx = arguments.firstIndex(of: "-role"), roleIdx + 1 < arguments.count {
          switch arguments[roleIdx + 1] {
          case "S":
            targetVolumes.append([
              "DeviceIdentifier": "disk4s2",
              "APFSVolumeUUID": stubSystemUUID,
              "Name": arguments[4],
              "Roles": ["System"],
              "CapacityInUse": NSNumber(value: 0 as UInt64),
            ])
            targetVolumeGroups = [
              [
                "APFSVolumeGroupUUID": stubVGID,
                "Volumes": [
                  ["DeviceIdentifier": "disk4s2", "Role": "System"],
                  ["DeviceIdentifier": "disk4s1", "Role": "Data"],
                ],
              ]
            ]
          case "B":
            targetVolumes.append([
              "DeviceIdentifier": "disk4s3",
              "APFSVolumeUUID": stubPrebootUUID,
              "Name": "Preboot",
              "Roles": ["Preboot"],
              "CapacityInUse": NSNumber(value: 0 as UInt64),
            ])
          case "R":
            targetVolumes.append([
              "DeviceIdentifier": "disk4s4",
              "APFSVolumeUUID": stubRecoveryUUID,
              "Name": "Recovery",
              "Roles": ["Recovery"],
              "CapacityInUse": NSNumber(value: 0 as UInt64),
            ])
          default:
            break
          }
        }
      }
      return ""
    }

    private func encodePlist(_ object: Any) throws -> Data {
      try PropertyListSerialization.data(fromPropertyList: object, format: .xml, options: 0)
    }
  }
#endif
