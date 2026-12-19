#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import OmarchyInstallerSystem
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class NativeRawPartitionWriterTests: XCTestCase {
    private let validUUID = "180190F8-0000-4000-8000-000000000001"
    private let validPlanDigest = String(repeating: "a", count: 64)

    func testCShimSynchronizeRawDiskCompilesAndRejectsNonDiskDescriptor() throws {
      let tempURL = FileManager.default.temporaryDirectory
        .appendingPathComponent("sync-shim-\(UUID().uuidString).bin")
      try Data(repeating: 0x5A, count: 4096).write(to: tempURL)
      defer { try? FileManager.default.removeItem(at: tempURL) }

      let fd = Darwin.open(tempURL.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(fd, 0)
      defer { Darwin.close(fd) }

      // Calling DKIOCSYNCHRONIZE on a regular file (not a raw block device)
      // fails cleanly with ENOTTY/EINVAL/ENODEV, proving the real C ioctl wrapper ran.
      errno = 0
      let rc = omarchy_synchronize_raw_disk(fd)
      XCTAssertEqual(rc, -1)
      XCTAssertTrue([ENOTTY, EINVAL, ENODEV, EOPNOTSUPP].contains(errno), "errno=\(errno)")
    }

    func testPOSIXRawDevicePathValidationRejectsTraversalAndMalformedNames() throws {
      XCTAssertEqual(
        try POSIXRawPartitionDeviceOpener.rawDevicePath(for: "disk0s5"),
        "/dev/rdisk0s5"
      )
      XCTAssertEqual(
        try POSIXRawPartitionDeviceOpener.rawDevicePath(for: "disk12s34"),
        "/dev/rdisk12s34"
      )
      for bad in [
        "", "disk0", "/dev/rdisk0s5", "../disk0s5", "disk0s5/foo", "rdisk0s5", "disk0s5\n",
      ] {
        XCTAssertThrowsError(try POSIXRawPartitionDeviceOpener.rawDevicePath(for: bad), bad) {
          XCTAssertEqual($0 as? NativeRawPartitionWriterError, .invalidPartitionIdentifier(bad))
        }
      }
    }

    func testStreamingCRC32MatchesStandardIEEEVector() {
      XCTAssertEqual(StreamingCRC32.checksum(Data("123456789".utf8)), 0xCBF4_3926)
      var streamed = StreamingCRC32()
      streamed.update(Data("1234".utf8))
      streamed.update(Data("56789".utf8))
      XCTAssertEqual(streamed.value, 0xCBF4_3926)
    }

    func testWriteHandlesShortWritesSynchronizesAndVerifiesReadbackOnTempFile() throws {
      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("raw-writer-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let backingFile = tempDir.appendingPathComponent("disk0s6.img")
      let imageBytes = makePatternData(count: 32_768)  // 8 x 4 KiB blocks
      let expectedCRC = StreamingCRC32.checksum(imageBytes)
      let expectedSHA = SHA256Digest(hashing: imageBytes)

      let opener = MockRawPartitionOpener(
        backingFile: backingFile,
        maxBytesPerWrite: 137  // Force dozens of unaligned short writes
      )
      let writer = try NativeRawPartitionWriter(deviceOpener: opener, chunkBytes: 8_192)
      let source = DataRawImageSource(
        data: imageBytes,
        expectedCRC32: expectedCRC,
        expectedSHA256: expectedSHA
      )
      let target = RawPartitionTarget(
        partitionIdentifier: "disk0s6",
        partitionUUID: validUUID,
        partitionSizeBytes: 65_536
      )

      let receipt = try writer.writeImage(source: source, target: target, verifyReadback: true)
      XCTAssertEqual(receipt.partitionIdentifier, "disk0s6")
      XCTAssertEqual(receipt.partitionUUID, validUUID.lowercased())
      XCTAssertEqual(receipt.partitionSizeBytes, 65_536)
      XCTAssertEqual(receipt.installedBytes, UInt64(imageBytes.count))
      XCTAssertEqual(receipt.contentSHA256, expectedSHA.hexadecimal)
      XCTAssertEqual(receipt.verification, NativeRawPartitionWriter.rawPrefixReadbackVerification)
      XCTAssertEqual(receipt.readbackAttempts, 1)
      XCTAssertGreaterThan(opener.writeCalls, 200)
      XCTAssertEqual(opener.synchronizeCalls, 1)
      XCTAssertTrue(opener.synchronizedBeforeReadback)
      XCTAssertEqual(try Data(contentsOf: backingFile), imageBytes)
    }

    func testWriteWithoutReadbackUsesWriteFlushedVerification() throws {
      let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("raw-writer-noread-\(UUID().uuidString).img")
      defer { try? FileManager.default.removeItem(at: tempFile) }

      let imageBytes = makePatternData(count: 8_192)
      let opener = MockRawPartitionOpener(backingFile: tempFile)
      let writer = try NativeRawPartitionWriter(deviceOpener: opener, chunkBytes: 4_096)
      let receipt = try writer.writeImage(
        source: DataRawImageSource(data: imageBytes),
        target: RawPartitionTarget(
          partitionIdentifier: "disk0s7",
          partitionUUID: validUUID,
          partitionSizeBytes: 8_192
        ),
        verifyReadback: false
      )
      XCTAssertEqual(receipt.verification, NativeRawPartitionWriter.writeFlushedVerification)
      XCTAssertEqual(receipt.readbackAttempts, 0)
      XCTAssertEqual(opener.synchronizeCalls, 1)
      XCTAssertEqual(opener.readOpenCalls, 0)
    }

    func testWriteRejectsInvalidAlignmentSizeCRCAndEOFViolations() throws {
      let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("raw-writer-err-\(UUID().uuidString).img")
      defer { try? FileManager.default.removeItem(at: tempFile) }

      let opener = MockRawPartitionOpener(backingFile: tempFile)
      let writer = try NativeRawPartitionWriter(deviceOpener: opener, chunkBytes: 4_096)
      let target = RawPartitionTarget(
        partitionIdentifier: "disk0s6",
        partitionUUID: validUUID,
        partitionSizeBytes: 8_192
      )

      // Unaligned size (not multiple of 4 KiB)
      XCTAssertThrowsError(
        try writer.writeImage(
          source: DataRawImageSource(data: Data(repeating: 1, count: 4097)),
          target: target
        )
      ) {
        XCTAssertEqual(
          $0 as? NativeRawPartitionWriterError,
          .invalidImageSize(declared: 4097, partitionSize: 8_192)
        )
      }

      // Larger than partition
      XCTAssertThrowsError(
        try writer.writeImage(
          source: DataRawImageSource(data: Data(repeating: 1, count: 12_288)),
          target: target
        )
      ) {
        XCTAssertEqual(
          $0 as? NativeRawPartitionWriterError,
          .invalidImageSize(declared: 12_288, partitionSize: 8_192)
        )
      }

      // Truncated stream (EOF before declared size)
      XCTAssertThrowsError(
        try writer.writeImage(
          source: DataRawImageSource(
            data: Data(repeating: 2, count: 4_096),
            declaredSizeBytes: 8_192
          ),
          target: target
        )
      ) {
        XCTAssertEqual(
          $0 as? NativeRawPartitionWriterError,
          .sourceStreamLengthMismatch(expected: 8_192, actual: 4_096)
        )
      }

      // Extra trailing byte beyond declared length
      XCTAssertThrowsError(
        try writer.writeImage(
          source: DataRawImageSource(
            data: Data(repeating: 3, count: 4_097),
            declaredSizeBytes: 4_096
          ),
          target: target
        )
      ) {
        XCTAssertEqual(
          $0 as? NativeRawPartitionWriterError,
          .sourceStreamExceedsDeclaredLength(declared: 4_096)
        )
      }

      // CRC-32 mismatch
      let payload = makePatternData(count: 4_096)
      let realCRC = StreamingCRC32.checksum(payload)
      XCTAssertThrowsError(
        try writer.writeImage(
          source: DataRawImageSource(data: payload, expectedCRC32: realCRC ^ 0x1),
          target: target
        )
      ) {
        XCTAssertEqual(
          $0 as? NativeRawPartitionWriterError,
          .sourceCRCMismatch(expected: realCRC ^ 0x1, actual: realCRC)
        )
      }
      XCTAssertEqual(opener.synchronizeCalls, 0)
    }

    func testReadbackRetriesTransientCorruptionAndFailsClosedOnPersistentCorruption() throws {
      let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("raw-writer-retry-\(UUID().uuidString).img")
      defer { try? FileManager.default.removeItem(at: tempFile) }

      let imageBytes = makePatternData(count: 8_192)
      let opener = MockRawPartitionOpener(
        backingFile: tempFile,
        corruptReadAttemptsRemaining: 1
      )
      let retryRecorder = RetryAttemptRecorder()
      let writer = try NativeRawPartitionWriter(
        deviceOpener: opener,
        chunkBytes: 4_096,
        onReadbackRetry: { retryRecorder.record($0) }
      )
      let target = RawPartitionTarget(
        partitionIdentifier: "disk0s6",
        partitionUUID: validUUID,
        partitionSizeBytes: 8_192
      )

      let receipt = try writer.writeImage(
        source: DataRawImageSource(data: imageBytes),
        target: target,
        verifyReadback: true,
        readbackMaxAttempts: 3
      )
      XCTAssertEqual(receipt.readbackAttempts, 2)
      XCTAssertEqual(retryRecorder.attempts, [1])

      // Persistent corruption fails closed after maxAttempts
      let persistentOpener = MockRawPartitionOpener(
        backingFile: tempFile,
        corruptReadAttemptsRemaining: 5
      )
      let strictWriter = try NativeRawPartitionWriter(
        deviceOpener: persistentOpener,
        chunkBytes: 4_096
      )
      XCTAssertThrowsError(
        try strictWriter.writeImage(
          source: DataRawImageSource(data: imageBytes),
          target: target,
          verifyReadback: true,
          readbackMaxAttempts: 2
        )
      ) { error in
        guard
          case .readbackDigestMismatch(_, _, let attempts) = error
            as? NativeRawPartitionWriterError
        else {
          return XCTFail("Expected readbackDigestMismatch, got \(error)")
        }
        XCTAssertEqual(attempts, 2)
      }
    }

    func testWriteRejectsInvalidWriteProgressAndSynchronizeFailure() throws {
      let tempFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("raw-writer-fault-\(UUID().uuidString).img")
      defer { try? FileManager.default.removeItem(at: tempFile) }

      let target = RawPartitionTarget(
        partitionIdentifier: "disk0s6",
        partitionUUID: validUUID,
        partitionSizeBytes: 4_096
      )
      let image = Data(repeating: 0xAA, count: 4_096)

      let zeroProgressOpener = MockRawPartitionOpener(
        backingFile: tempFile,
        forcedWriteReturn: 0
      )
      let writer1 = try NativeRawPartitionWriter(
        deviceOpener: zeroProgressOpener, chunkBytes: 4_096)
      XCTAssertThrowsError(
        try writer1.writeImage(source: DataRawImageSource(data: image), target: target)
      ) {
        XCTAssertEqual(
          $0 as? NativeRawPartitionWriterError,
          .invalidWriteProgress(written: 0, remaining: 4_096)
        )
      }

      let syncFailOpener = MockRawPartitionOpener(
        backingFile: tempFile,
        synchronizeErrno: EIO
      )
      let writer2 = try NativeRawPartitionWriter(deviceOpener: syncFailOpener, chunkBytes: 4_096)
      XCTAssertThrowsError(
        try writer2.writeImage(source: DataRawImageSource(data: image), target: target)
      ) {
        XCTAssertEqual($0 as? NativeRawPartitionWriterError, .synchronizeFailed(EIO))
      }
    }

    func testPreWritePartitionReceiptAtomicRoundTripSymlinkGuardAndRemovalCompatibility() throws {
      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("receipts-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let bootDigest = SHA256Digest(hashing: Data("boot".utf8))
      let rootDigest = SHA256Digest(hashing: Data("root".utf8))
      let receipt = PreWritePartitionReceipt(
        planDigest: validPlanDigest,
        partitions: [
          .init(
            role: .stub,
            partitionIdentifier: "disk0s4",
            uuid: "11111111-1111-4111-8111-111111111111",
            offsetBytes: 100_000_000,
            sizeBytes: 2_500_000_000
          ),
          .init(
            role: .efi,
            partitionIdentifier: "disk0s5",
            uuid: "22222222-2222-4222-8222-222222222222",
            offsetBytes: 2_600_000_000,
            sizeBytes: 500_170_752
          ),
          .init(
            role: .boot,
            partitionIdentifier: "disk0s6",
            uuid: "33333333-3333-4333-8333-333333333333",
            offsetBytes: 3_100_170_752,
            sizeBytes: 1_000_341_504,
            expectedSHA256: bootDigest
          ),
          .init(
            role: .root,
            partitionIdentifier: "disk0s7",
            uuid: "44444444-4444-4444-8444-444444444444",
            offsetBytes: 4_100_512_256,
            sizeBytes: 50_000_000_000,
            expectedSHA256: rootDigest
          ),
        ]
      )
      try receipt.validate(planOffset: 100_000_000, planLength: 55_000_000_000)

      let extendedURL = tempDir.appendingPathComponent("prewrite.receipt.json")
      try receipt.writeAtomically(to: extendedURL, legacyRemovalFormat: false)
      XCTAssertEqual(try PreWritePartitionReceipt.read(from: extendedURL), receipt)

      let legacyURL = tempDir.appendingPathComponent("journal.partitions.receipt")
      try receipt.writeAtomically(to: legacyURL, legacyRemovalFormat: true)
      let legacyBytes = try Data(contentsOf: legacyURL)
      let parsedLegacy = try LegacyAsahiReceiptReader.readLegacyPartitionReceipt(at: legacyURL)
      XCTAssertEqual(parsedLegacy.planDigest, validPlanDigest)
      XCTAssertEqual(parsedLegacy.partitions.map(\.uuid), receipt.partitions.map(\.uuid))

      // Prove byte-level compatibility with OmarchyRemovalRecognition's RemovalInterruptedInstall.parse.
      let targetEvidence = try NativeTargetPartitioner.encodeTargetEvidence(
        planDigest: validPlanDigest,
        stub: StoragePartition(
          identifier: "disk0s4",
          uuid: "11111111-1111-4111-8111-111111111111",
          contentType: "Apple_APFS",
          offsetBytes: 100_000_000,
          sizeBytes: 2_500_000_000
        )
      )
      let targetDigest = SHA256Digest(hashing: targetEvidence).rawValue
      let transcriptLines = [
        #"{"schema_version":1,"sequence":1,"type":"inspection","payload":{"device_identifier":"apple,j314s","support":"supported"}}"#,
        #"{"schema_version":1,"sequence":2,"type":"inventory","payload":{}}"#,
        #"{"schema_version":1,"sequence":3,"type":"plan","payload":{"plan_digest":"\#(validPlanDigest)","offset_bytes":100000000,"length_bytes":55000000000,"engine_version":"0.7.15-omarchy.20261219.abcdef012345"}}"#,
        #"{"schema_version":1,"sequence":4,"type":"event","payload":{"plan_digest":"\#(validPlanDigest)","name":"apfs_preparation_started"}}"#,
        #"{"schema_version":1,"sequence":5,"type":"checkpoint","payload":{"plan_digest":"\#(validPlanDigest)","identifier":"apfs-target-prepared","phase":"apfs_preparation","evidence_digest":"\#(targetDigest)"}}"#,
        #"{"schema_version":1,"sequence":6,"type":"event","payload":{"plan_digest":"\#(validPlanDigest)","name":"stub_and_esp_started"}}"#,
      ]
      let transcriptData = Data((transcriptLines.joined(separator: "\n") + "\n").utf8)
      let interrupted = try XCTUnwrap(
        RemovalInterruptedInstall.parse(
          transcript: transcriptData,
          target: targetEvidence,
          receipt: legacyBytes
        )
      )
      XCTAssertEqual(interrupted.partitions?.map(\.uuid), receipt.partitions.map(\.uuid))
      XCTAssertEqual(interrupted.partitions?.map(\.offset), receipt.partitions.map(\.offsetBytes))
      XCTAssertEqual(interrupted.partitions?.map(\.size), receipt.partitions.map(\.sizeBytes))

      // Symlink target must be rejected fail-closed.
      let linkURL = tempDir.appendingPathComponent("symlink.receipt")
      try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: extendedURL)
      XCTAssertThrowsError(try receipt.writeAtomically(to: linkURL)) {
        XCTAssertEqual($0 as? NativeRawPartitionWriterError, .unsafeReceiptPath(linkURL.path))
      }
      XCTAssertThrowsError(try PreWritePartitionReceipt.read(from: linkURL)) {
        XCTAssertEqual($0 as? NativeRawPartitionWriterError, .unsafeReceiptPath(linkURL.path))
      }
    }

    func testLegacyAsahiReceiptReadersParseStubInfoAndInstallerLog() throws {
      let stubInfoJSON = Data(
        """
        {"vgid":"aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee","system_volume_uuid":"11111111-2222-4333-8444-555555555555","version":"14.8.3"}
        """.utf8
      )
      let stubInfo = try LegacyAsahiReceiptReader.parseStubInfo(stubInfoJSON)
      XCTAssertEqual(stubInfo.volumeGroupUUID, "AAAAAAAA-BBBB-4CCC-8DDD-EEEEEEEEEEEE")
      XCTAssertEqual(stubInfo.systemVolumeUUID, "11111111-2222-4333-8444-555555555555")
      XCTAssertEqual(stubInfo.version, "14.8.3")

      XCTAssertThrowsError(try LegacyAsahiReceiptReader.parseStubInfo(Data("{}".utf8)))

      let logText = """
        INFO: Starting install
        INFO: New partition: Partition(name='disk0s4', offset=1000, size=2500000000, free=False, type='Apple_APFS', uuid='11111111-1111-4111-8111-111111111111', info={})
        INFO: New partition: Partition(name='disk0s5', offset=2500001000, size=500000000, free=False, type='EFI', uuid='22222222-2222-4222-8222-222222222222', info={})
        """
      let entries = try LegacyAsahiReceiptReader.parseInstallerLog(Data(logText.utf8))
      XCTAssertEqual(entries.count, 2)
      XCTAssertEqual(entries[0].name, "disk0s4")
      XCTAssertEqual(entries[0].contentType, "Apple_APFS")
      XCTAssertEqual(entries[1].uuid, "22222222-2222-4222-8222-222222222222")

      // Duplicate UUID fails closed
      let duplicateLog =
        logText + "\n" + """
          INFO: New partition: Partition(name='disk0s6', offset=3000001000, size=500000000, free=False, type='Linux Filesystem', uuid='22222222-2222-4222-8222-222222222222')
          """
      XCTAssertThrowsError(try LegacyAsahiReceiptReader.parseInstallerLog(Data(duplicateLog.utf8)))

      // Malformed record fails closed
      let brokenLog = "INFO: New partition: Partition(name='disk0s4', corrupt)"
      XCTAssertThrowsError(try LegacyAsahiReceiptReader.parseInstallerLog(Data(brokenLog.utf8)))
    }

    private func makePatternData(count: Int) -> Data {
      var bytes = [UInt8](repeating: 0, count: count)
      for i in 0..<count {
        bytes[i] = UInt8((i &* 31 &+ 17) & 0xFF)
      }
      return Data(bytes)
    }
  }

  private final class RetryAttemptRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded = [Int]()

    func record(_ attempt: Int) {
      lock.withLock { recorded.append(attempt) }
    }

    var attempts: [Int] {
      lock.withLock { recorded }
    }
  }

  private final class MockRawPartitionOpener: RawPartitionDeviceOpening, @unchecked Sendable {
    let backingFile: URL
    let maxBytesPerWrite: Int?
    let forcedWriteReturn: Int?
    let synchronizeErrno: Int32?

    private let lock = NSLock()
    private var corruptReadsLeft: Int
    private(set) var writeCalls = 0
    private(set) var synchronizeCalls = 0
    private(set) var readOpenCalls = 0
    private(set) var synchronizedBeforeReadback = false

    init(
      backingFile: URL,
      maxBytesPerWrite: Int? = nil,
      forcedWriteReturn: Int? = nil,
      synchronizeErrno: Int32? = nil,
      corruptReadAttemptsRemaining: Int = 0
    ) {
      self.backingFile = backingFile
      self.maxBytesPerWrite = maxBytesPerWrite
      self.forcedWriteReturn = forcedWriteReturn
      self.synchronizeErrno = synchronizeErrno
      self.corruptReadsLeft = corruptReadAttemptsRemaining
    }

    func openRawDevice(
      partitionIdentifier: String,
      writable: Bool
    ) throws -> any RawPartitionDeviceHandle {
      guard NativeRawPartitionWriter.isValidPartitionIdentifier(partitionIdentifier) else {
        throw NativeRawPartitionWriterError.invalidPartitionIdentifier(partitionIdentifier)
      }
      let flags =
        writable
        ? (O_RDWR | O_CREAT | O_TRUNC | O_NOFOLLOW | O_CLOEXEC)
        : (O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      let fd = Darwin.open(backingFile.path, flags, 0o600)
      guard fd >= 0 else {
        throw NativeRawPartitionWriterError.openFailed(backingFile.path, errno)
      }
      let corruptThisRead: Bool = lock.withLock {
        if !writable {
          readOpenCalls += 1
          if synchronizeCalls > 0 {
            synchronizedBeforeReadback = true
          }
          if corruptReadsLeft > 0 {
            corruptReadsLeft -= 1
            return true
          }
        }
        return false
      }
      return MockRawPartitionHandle(
        descriptor: fd,
        opener: self,
        corruptFirstByteOnRead: corruptThisRead
      )
    }

    func recordWriteCall() {
      lock.withLock { writeCalls += 1 }
    }

    func recordSynchronizeCall() {
      lock.withLock { synchronizeCalls += 1 }
    }
  }

  private final class MockRawPartitionHandle: RawPartitionDeviceHandle {
    private var descriptor: Int32
    private let opener: MockRawPartitionOpener
    private var corruptFirstByte: Bool

    init(descriptor: Int32, opener: MockRawPartitionOpener, corruptFirstByteOnRead: Bool) {
      self.descriptor = descriptor
      self.opener = opener
      self.corruptFirstByte = corruptFirstByteOnRead
    }

    deinit {
      if descriptor >= 0 { Darwin.close(descriptor) }
    }

    func writeChunk(_ buffer: UnsafeRawBufferPointer) throws -> Int {
      opener.recordWriteCall()
      if let forced = opener.forcedWriteReturn {
        return forced
      }
      let limit = opener.maxBytesPerWrite.map { min($0, buffer.count) } ?? buffer.count
      let written = Darwin.write(descriptor, buffer.baseAddress!, limit)
      if written < 0 {
        throw NativeRawPartitionWriterError.writeFailed(errno)
      }
      return written
    }

    func readChunk(into buffer: UnsafeMutableRawBufferPointer) throws -> Int {
      let count = Darwin.read(descriptor, buffer.baseAddress!, buffer.count)
      if count < 0 {
        throw NativeRawPartitionWriterError.readFailed(errno)
      }
      if count > 0, corruptFirstByte {
        corruptFirstByte = false
        buffer.storeBytes(of: buffer.load(as: UInt8.self) ^ 0xFF, as: UInt8.self)
      }
      return count
    }

    func synchronize() throws {
      opener.recordSynchronizeCall()
      if let code = opener.synchronizeErrno {
        throw NativeRawPartitionWriterError.synchronizeFailed(code)
      }
      guard Darwin.fsync(descriptor) == 0 else {
        throw NativeRawPartitionWriterError.synchronizeFailed(errno)
      }
    }

    func close() throws {
      guard descriptor >= 0 else { return }
      let fd = descriptor
      descriptor = -1
      guard Darwin.close(fd) == 0 else {
        throw NativeRawPartitionWriterError.closeFailed(errno)
      }
    }
  }
#endif
