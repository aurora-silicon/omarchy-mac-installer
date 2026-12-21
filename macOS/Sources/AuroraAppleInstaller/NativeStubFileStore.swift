#if os(macOS)
  import AuroraFirmware
  import Compression
  import CryptoKit
  import Darwin
  import Foundation

  enum NativeStubFileError: Error, Equatable {
    case invalidPlan, changedFile, unsafeFile, writeFailed, invalidImage
    /// The restore-image cache already holds its cap. Free space on macOS is
    /// a separate check: `MacOSFreeSpaceShortfall` names its numbers.
    case cacheFull
    /// macOS could not report the free space of the installer's directory.
    case freeSpaceUnavailable
    /// The fixed startup container can't also hold the padded Stage 1's enrollment.
    case noRoomForStage1(requiredBytes: UInt64, stubBytes: UInt64)
  }

  struct NativeStubFileIdentity: Codable, Equatable, Sendable {
    let bytes: Int
    let sha256: String
  }

  /// No destination becomes visible until its complete stream is verified and
  /// flushed. Existing identical files are adopted; conflicting files survive.
  struct NativeStubFileStore: Sendable {
    let tree: NativeHandoffFileTree
    let owner: uid_t
    var namespace = "native-stub"

    func data(_ data: Data, at path: String, mode: mode_t = 0o644) async throws
      -> NativeStubFileIdentity
    {
      try await publish(path, bytes: data.count, mode: mode) { writer in
        try writer.append(data)
        return NativeStubFileIdentity(bytes: data.count, sha256: Self.hash(data))
      }
    }

    /// State held by `updateImage` while `streamPipelined` drives its single
    /// consumer queue. Nothing else touches it until `streamPipelined` returns.
    private final class UpdateImageStage: @unchecked Sendable {
      let decoder: UpdateArchiveFullImage.Decoder
      let writer: NativeStubStreamWriter
      var hash = SHA256()
      var tail = Data()

      init(header: UpdateArchiveFullImage.Header, writer: NativeStubStreamWriter) {
        decoder = UpdateArchiveFullImage.Decoder(header: header)
        self.writer = writer
      }

      func consume(_ bytes: Data) throws {
        try decoder.consume(bytes) { chunk in
          hash.update(data: chunk)
          tail = Data((chunk.count >= 512 ? chunk : tail + chunk).suffix(512))
          try writer.append(chunk)
        }
      }
    }

    func member(
      _ member: IPSWArchiveMember, archive: IPSWArchive, at path: String,
      compressed: Bool = false, mode: mode_t = 0o644
    ) async throws -> NativeStubFileIdentity {
      try await publish(path, bytes: member.sizeBytes, mode: mode, compressed: compressed) {
        writer in
        let hash: String
        if member.sizeBytes >= (1 << 20) {
          hash = try await archive.streamPipelined(
            member, maximumBytes: 8 << 30,
            maximumCompressedBytes: 8 << 30, consume: { try writer.append($0) })
        } else {
          hash = try await archive.stream(
            member, maximumBytes: 8 << 30,
            maximumCompressedBytes: 8 << 30, consume: { try writer.append($0) })
        }
        return NativeStubFileIdentity(bytes: member.sizeBytes, sha256: hash)
      }
    }

    /// An update archive's whole disk image, decoded from its patch stream as
    /// it arrives. Nothing is published until the member's CRC, the image's
    /// length and SHA-1, and its UDIF trailer have been checked.
    func updateImage(
      _ member: IPSWArchiveMember, image: UpdateArchiveFullImage.Header, archive: IPSWArchive,
      at path: String, compressed: Bool = false, mode: mode_t = 0o644
    ) async throws -> NativeStubFileIdentity {
      try await publish(path, bytes: image.outputBytes, mode: mode, compressed: compressed) {
        writer in
        let stage = UpdateImageStage(header: image, writer: writer)
        if member.sizeBytes >= (1 << 20) {
          try await archive.streamPipelined(
            member, maximumBytes: 8 << 30, maximumCompressedBytes: 8 << 30
          ) { bytes in
            try stage.consume(bytes)
          }
        } else {
          try await archive.stream(
            member, maximumBytes: 8 << 30, maximumCompressedBytes: 8 << 30
          ) { bytes in
            try stage.consume(bytes)
          }
        }
        try stage.decoder.finish()
        guard Self.isDiskImageTrailer(stage.tail) else { throw NativeStubFileError.invalidImage }
        return NativeStubFileIdentity(
          bytes: image.outputBytes, sha256: Self.hex(stage.hash.finalize()))
      }
    }

    /// Whether `tail`, a file's last 512 bytes, is a UDIF trailer.
    static func isDiskImageTrailer(_ tail: Data) -> Bool {
      tail.count == 512 && tail.prefix(4) == Data("koly".utf8)
    }

    func local(_ source: URL, at path: String, compressed: Bool) async throws
      -> NativeStubFileIdentity
    {
      let descriptor = open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard descriptor >= 0 else { throw NativeStubFileError.unsafeFile }
      defer { close(descriptor) }
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == owner, info.st_mode & 0o022 == 0, info.st_nlink == 1, info.st_size > 0,
        info.st_size <= 8 << 30
      else { throw NativeStubFileError.unsafeFile }
      return try await publish(path, bytes: Int(info.st_size), mode: 0o644, compressed: compressed)
      { writer in
        var hash = SHA256()
        let total = Int(info.st_size)
        let chunkSize = min(4 << 20, total)
        let scratch = UnsafeMutableRawPointer.allocate(
          byteCount: max(1, chunkSize), alignment: 4096)
        defer { scratch.deallocate() }
        var offset = 0
        while offset < total {
          try Task.checkCancellation()
          let requested = min(chunkSize, total - offset)
          let count = pread(descriptor, scratch, requested, off_t(offset))
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw NativeStubFileError.changedFile }
          let view = UnsafeRawBufferPointer(start: scratch, count: count)
          hash.update(bufferPointer: view)
          try writer.append(view)
          offset += count
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, after.st_size == info.st_size,
          after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
          after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
        else { throw NativeStubFileError.changedFile }
        return NativeStubFileIdentity(bytes: total, sha256: Self.hex(hash.finalize()))
      }
    }

    /// Copy a receipt-bound file from a verified source tree, including FAT.
    /// Source POSIX metadata is not used as a credential; its bytes must match.
    func file(
      _ source: NativeHandoffFileTree, path sourcePath: String,
      identity expected: NativeStubFileIdentity, at path: String
    ) async throws -> NativeStubFileIdentity {
      guard expected.bytes > 0, expected.bytes <= 256 << 20 else {
        throw NativeStubFileError.invalidPlan
      }
      let descriptor = try source.fileDescriptor(sourcePath)
      defer { close(descriptor) }
      var before = stat()
      guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
        before.st_size == expected.bytes
      else { throw NativeStubFileError.changedFile }
      return try await publish(path, bytes: expected.bytes, mode: 0o600) { writer in
        var digest = SHA256()
        let chunkSize = min(4 << 20, expected.bytes)
        let scratch = UnsafeMutableRawPointer.allocate(
          byteCount: max(1, chunkSize), alignment: 4096)
        defer { scratch.deallocate() }
        var offset = 0
        while offset < expected.bytes {
          try Task.checkCancellation()
          let requested = min(chunkSize, expected.bytes - offset)
          let count = pread(descriptor, scratch, requested, off_t(offset))
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw NativeStubFileError.changedFile }
          let view = UnsafeRawBufferPointer(start: scratch, count: count)
          digest.update(bufferPointer: view)
          try writer.append(view)
          offset += count
        }
        var after = stat()
        guard Self.hex(digest.finalize()) == expected.sha256,
          fstat(descriptor, &after) == 0, after.st_size == before.st_size,
          after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
          after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
        else { throw NativeStubFileError.changedFile }
        return expected
      }
    }

    func identity(_ path: String, maximum: Int = 8 << 30) throws -> NativeStubFileIdentity {
      let descriptor = try tree.fileDescriptor(path)
      defer { close(descriptor) }
      return try Self.identity(descriptor, owner: owner, maximum: maximum)
    }

    private func publish(
      _ path: String, bytes: Int, mode: mode_t, compressed: Bool = false,
      produce: (NativeStubStreamWriter) async throws -> NativeStubFileIdentity
    ) async throws -> NativeStubFileIdentity {
      let (parent, leaf) = try tree.writableParent(path)
      defer { close(parent) }
      let temporary = ".aurora-stub-" + Self.hash(Data((namespace + ":" + path).utf8))
      var stale = stat()
      if fstatat(parent, temporary, &stale, AT_SYMLINK_NOFOLLOW) == 0 {
        guard stale.st_mode & S_IFMT == S_IFREG, stale.st_uid == owner, stale.st_mode & 0o022 == 0,
          stale.st_nlink == 1, unlinkat(parent, temporary, 0) == 0
        else { throw NativeStubFileError.unsafeFile }
      } else if errno != ENOENT {
        throw NativeStubFileError.unsafeFile
      }
      let descriptor = openat(
        parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw NativeStubFileError.writeFailed }
      defer {
        close(descriptor)
        unlinkat(parent, temporary, 0)
      }
      let writer = try NativeStubStreamWriter(
        descriptor: descriptor, bytes: bytes, compressed: compressed)
      let expected = try await produce(writer)
      try writer.finish()
      guard expected.bytes == bytes, fchmod(descriptor, mode) == 0, fsync(descriptor) == 0,
        try Self.identity(descriptor, owner: owner, maximum: bytes) == expected
      else { throw NativeStubFileError.changedFile }
      try Task.checkCancellation()
      if renameatx_np(parent, temporary, parent, leaf, UInt32(RENAME_EXCL)) != 0 {
        guard errno == EEXIST else { throw NativeStubFileError.writeFailed }
        let existing = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard existing >= 0 else { throw NativeStubFileError.unsafeFile }
        defer { close(existing) }
        guard try Self.identity(existing, owner: owner, maximum: bytes) == expected else {
          throw NativeStubFileError.changedFile
        }
      }
      guard fsync(parent) == 0 else { throw NativeStubFileError.writeFailed }
      return expected
    }

    /// The size and SHA-256 of an opened regular file owned by `owner` that
    /// no one else can write. It must have exactly one name unless the caller
    /// proved, through its tree, that it sits on a read-only volume
    /// (`NativeHandoffFileTree.admitsHardLinks`).
    static func identity(
      _ descriptor: Int32, owner: uid_t, maximum: Int, admitsHardLinks: Bool = false
    ) throws -> NativeStubFileIdentity {
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == owner, info.st_mode & 0o022 == 0,
        info.st_nlink == 1 || (admitsHardLinks && info.st_nlink > 1),
        info.st_size >= 0, info.st_size <= maximum
      else { throw NativeStubFileError.unsafeFile }
      var hash = SHA256()
      var offset = 0
      if info.st_size > 0 {
        let total = Int(info.st_size)
        let chunkSize = min(4 << 20, total)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { scratch.deallocate() }
        while offset < total {
          try Task.checkCancellation()
          let count = min(chunkSize, total - offset)
          let got = pread(descriptor, scratch, count, off_t(offset))
          if got < 0 && errno == EINTR { continue }
          guard got > 0 else { throw NativeStubFileError.changedFile }
          hash.update(bufferPointer: UnsafeRawBufferPointer(start: scratch, count: got))
          offset += got
        }
      }
      var after = stat()
      guard fstat(descriptor, &after) == 0, after.st_size == info.st_size,
        after.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
        after.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec
      else { throw NativeStubFileError.changedFile }
      return NativeStubFileIdentity(bytes: offset, sha256: hex(hash.finalize()))
    }

    static func hash(_ data: Data) -> String { hex(SHA256.hash(data: data)) }
    private static func hex(_ digest: SHA256.Digest) -> String {
      digest.map { String(format: "%02x", $0) }.joined()
    }
  }

  /// Type-12 resource-fork compression, verified through the filesystem's own
  /// decompressed read path before publication. Both paths use bounded buffers;
  /// compressed writes batch 64 KiB blocks (up to 4 MiB) and encode them in
  /// parallel across CPU cores before coalescing each batch into one `pwrite`.
  final class NativeStubStreamWriter: @unchecked Sendable {
    private static let blockBytes = 65_536
    private static let maxEncodedBlockBytes = 2 * blockBytes
    private static let batchBlocks = 64
    private static let batchBytes = batchBlocks * blockBytes

    private struct RawInputSlice: @unchecked Sendable {
      let base: UnsafePointer<UInt8>
      let count: Int
    }

    private struct RawOutputSlots: @unchecked Sendable {
      let base: UnsafeMutablePointer<UInt8>
      let lengths: UnsafeMutablePointer<Int>
    }

    private let descriptor: Int32
    private let expected: Int
    private let compressed: Bool
    private var resource: Int32 = -1
    private var batchBuffer = Data()
    private var encodeBuffer: UnsafeMutablePointer<UInt8>?
    private var singleScratch: UnsafeMutableRawPointer?
    private var offsets = [UInt32]()
    private var position: Int
    private var received = 0

    init(descriptor: Int32, bytes: Int, compressed: Bool) throws {
      guard bytes >= 0, bytes <= 8 << 30 else { throw NativeStubFileError.invalidPlan }
      self.descriptor = descriptor
      expected = bytes
      self.compressed = compressed
      position = ((bytes + 65535) / 65536 + 1) * 4
      if compressed {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw NativeStubFileError.unsafeFile }
        resource = open(
          String(cString: path) + "/..namedfork/rsrc", O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW,
          0o600)
        var original = stat()
        var fork = stat()
        guard resource >= 0, fstat(descriptor, &original) == 0, fstat(resource, &fork) == 0,
          original.st_ino == fork.st_ino, original.st_dev == fork.st_dev,
          ftruncate(resource, off_t(position)) == 0
        else {
          if resource >= 0 {
            close(resource)
            resource = -1
          }
          throw NativeStubFileError.unsafeFile
        }
        let totalBlocks = (bytes + Self.blockBytes - 1) / Self.blockBytes
        let allocatedBlocks = min(Self.batchBlocks, max(1, totalBlocks))
        batchBuffer.reserveCapacity(min(bytes, Self.batchBytes))
        offsets.reserveCapacity(totalBlocks + 1)
        encodeBuffer = UnsafeMutablePointer<UInt8>.allocate(
          capacity: allocatedBlocks * Self.maxEncodedBlockBytes)
        singleScratch = UnsafeMutableRawPointer.allocate(
          byteCount: max(1, compression_encode_scratch_buffer_size(COMPRESSION_LZFSE)),
          alignment: 16)
      }
    }
    deinit {
      if resource >= 0 { close(resource) }
      encodeBuffer?.deallocate()
      singleScratch?.deallocate()
    }

    func append(_ bytes: Data) throws {
      try bytes.withUnsafeBytes { try append($0) }
    }

    func append(_ bytes: UnsafeRawBufferPointer) throws {
      try Task.checkCancellation()
      guard bytes.count <= expected - received else { throw NativeStubFileError.changedFile }
      guard bytes.count > 0, let base = bytes.baseAddress else { return }
      if !compressed {
        try Self.write(descriptor, base: base, count: bytes.count, offset: received)
      } else {
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        var cursor = 0
        while cursor < bytes.count {
          let take = min(Self.batchBytes - batchBuffer.count, bytes.count - cursor)
          batchBuffer.append(ptr.advanced(by: cursor), count: take)
          cursor += take
          if batchBuffer.count == Self.batchBytes { try flushBatch() }
        }
      }
      received += bytes.count
    }

    func finish() throws {
      guard received == expected else { throw NativeStubFileError.changedFile }
      if !compressed { return }
      if !batchBuffer.isEmpty { try flushBatch() }
      guard position <= UInt32.max else { throw NativeStubFileError.writeFailed }
      offsets.append(UInt32(position))
      var index = Data()
      index.reserveCapacity(offsets.count * 4)
      for value in offsets {
        var little = value.littleEndian
        withUnsafeBytes(of: &little) { index.append(contentsOf: $0) }
      }
      try index.withUnsafeBytes {
        guard let base = $0.baseAddress else { return }
        try Self.write(resource, base: base, count: index.count, offset: 0)
      }
      guard fsync(resource) == 0 else { throw NativeStubFileError.writeFailed }
      close(resource)
      resource = -1
      var attribute = Data([0x66, 0x70, 0x6d, 0x63, 12, 0, 0, 0])
      var size = UInt64(expected).littleEndian
      withUnsafeBytes(of: &size) { attribute.append(contentsOf: $0) }
      let status = attribute.withUnsafeBytes {
        fsetxattr(descriptor, "com.apple.decmpfs", $0.baseAddress, attribute.count, 0, XATTR_CREATE)
      }
      guard status == 0, fchflags(descriptor, UInt32(UF_COMPRESSED)) == 0 else {
        throw NativeStubFileError.writeFailed
      }
    }

    private func flushBatch() throws {
      guard let outBase = encodeBuffer, let fallbackScratch = singleScratch else {
        throw NativeStubFileError.writeFailed
      }
      let totalBytes = batchBuffer.count
      guard totalBytes > 0 else { return }
      let blockCount = (totalBytes + Self.blockBytes - 1) / Self.blockBytes
      if blockCount == 1 {
        let count = batchBuffer.withUnsafeBytes { source in
          compression_encode_buffer(
            outBase, Self.maxEncodedBlockBytes,
            source.bindMemory(to: UInt8.self).baseAddress!, totalBytes, fallbackScratch,
            COMPRESSION_LZFSE)
        }
        guard count > 0, count <= Self.maxEncodedBlockBytes,
          position <= Int(UInt32.max) - count
        else {
          throw NativeStubFileError.writeFailed
        }
        offsets.append(UInt32(position))
        try Self.write(resource, base: outBase, count: count, offset: position)
        position += count
        batchBuffer.removeAll(keepingCapacity: true)
        return
      }
      let lengths = UnsafeMutablePointer<Int>.allocate(capacity: blockCount)
      lengths.initialize(repeating: 0, count: blockCount)
      defer { lengths.deallocate() }
      let workers = min(blockCount, max(1, min(ProcessInfo.processInfo.activeProcessorCount, 8)))
      let scratchSize = max(1, compression_encode_scratch_buffer_size(COMPRESSION_LZFSE))
      let outSlots = RawOutputSlots(base: outBase, lengths: lengths)
      batchBuffer.withUnsafeBytes { rawSource in
        let inputSlice = RawInputSlice(
          base: rawSource.bindMemory(to: UInt8.self).baseAddress!, count: totalBytes)
        DispatchQueue.concurrentPerform(iterations: workers) { worker in
          let localScratch = UnsafeMutableRawPointer.allocate(
            byteCount: scratchSize, alignment: 16)
          defer { localScratch.deallocate() }
          let start = worker * blockCount / workers
          let end = (worker + 1) * blockCount / workers
          for blockIndex in start..<end {
            if Task.isCancelled { return }
            let srcOffset = blockIndex * Self.blockBytes
            let srcCount = min(Self.blockBytes, inputSlice.count - srcOffset)
            let dst = outSlots.base.advanced(by: blockIndex * Self.maxEncodedBlockBytes)
            outSlots.lengths[blockIndex] = compression_encode_buffer(
              dst, Self.maxEncodedBlockBytes, inputSlice.base.advanced(by: srcOffset), srcCount,
              localScratch, COMPRESSION_LZFSE)
          }
        }
      }
      try Task.checkCancellation()
      let batchStartPosition = position
      var packedOffset = 0
      for blockIndex in 0..<blockCount {
        let count = lengths[blockIndex]
        guard count > 0, count <= Self.maxEncodedBlockBytes,
          position <= Int(UInt32.max) - count
        else {
          throw NativeStubFileError.writeFailed
        }
        offsets.append(UInt32(position))
        let srcOffset = blockIndex * Self.maxEncodedBlockBytes
        if packedOffset != srcOffset {
          memmove(outBase.advanced(by: packedOffset), outBase.advanced(by: srcOffset), count)
        }
        packedOffset += count
        position += count
      }
      try Self.write(resource, base: outBase, count: packedOffset, offset: batchStartPosition)
      batchBuffer.removeAll(keepingCapacity: true)
    }

    private static func write(
      _ descriptor: Int32, base: UnsafeRawPointer, count total: Int, offset: Int
    ) throws {
      var cursor = 0
      while cursor < total {
        let count = pwrite(
          descriptor, base.advanced(by: cursor), total - cursor, off_t(offset + cursor))
        if count < 0 && errno == EINTR { continue }
        guard count > 0 else { throw NativeStubFileError.writeFailed }
        cursor += count
      }
    }
  }
#endif
