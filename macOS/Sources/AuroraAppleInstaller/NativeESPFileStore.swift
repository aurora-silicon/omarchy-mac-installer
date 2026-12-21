#if os(macOS)
  import AuroraFirmware
  import CryptoKit
  import Darwin
  import Foundation

  /// FAT authenticates files by their mounted volume, relative descriptor and
  /// content. Its synthesized POSIX metadata is not an ownership credential.
  /// The caller holds the protected installation journal lease throughout use.
  struct NativeESPFileStore: Sendable {
    struct ReplacementReceipt: Codable, Equatable, Sendable {
      let path: String
      let backupPath: String
      let previous: NativeStubFileIdentity
      let installed: NativeStubFileIdentity
    }

    let tree: NativeHandoffFileTree
    private let device: dev_t
    private let namespace: String

    init(
      root: URL, volumeDevice: String, namespace: String,
      verifyMount: @Sendable (Int32, URL, String) throws -> Void = NativeHandoffFileTree
        .verifyVolumeRoot,
      admitFilesystem: @Sendable (Int32) throws -> Void = NativeESPFileStore.requireFAT
    ) throws {
      let tree = try NativeHandoffFileTree(
        root, protected: false, volumeRoot: true,
        volumeDevice: volumeDevice, verifyMount: verifyMount)
      let (descriptor, _) = try tree.writableParent(".volume-admission")
      defer { close(descriptor) }
      try admitFilesystem(descriptor)
      var info = stat()
      guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFDIR else {
        throw NativeHandoffValidationError.unsafePath
      }
      self.tree = tree
      device = info.st_dev
      self.namespace = namespace
    }

    static func requireFAT(_ descriptor: Int32) throws {
      var filesystem = statfs()
      guard fstatfs(descriptor, &filesystem) == 0 else {
        throw NativeHandoffValidationError.invalidTarget
      }
      let kind = withUnsafeBytes(of: filesystem.f_fstypename) {
        String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
      }
      guard kind == "msdos" else { throw NativeHandoffValidationError.invalidTarget }
    }

    /// An exclusive rename within one FAT volume. FSKit's msdos (macOS 27)
    /// refuses RENAME_EXCL with ENOTSUP when the target is absent; the caller's
    /// journal lease keeps out other writers, so a checked plain rename is
    /// equivalent there. Sets errno like renameatx_np on failure.
    static func renameExclusive(
      _ parent: Int32, _ from: String, _ to: String,
      exclusive: (Int32, String, Int32, String) -> Int32 = {
        renameatx_np($0, $1, $2, $3, UInt32(RENAME_EXCL))
      }
    ) -> Int32 {
      if exclusive(parent, from, parent, to) == 0 { return 0 }
      guard errno == ENOTSUP else { return -1 }
      var target = stat()
      if fstatat(parent, to, &target, AT_SYMLINK_NOFOLLOW) == 0 {
        errno = EEXIST
        return -1
      }
      guard errno == ENOENT else { return -1 }
      return renameat(parent, from, parent, to)
    }

    /// Single-consumer write offset cursor for `publish`, shared with
    /// `streamPipelined`'s consumer queue under Swift 6 strict concurrency.
    private final class WriteCursor: @unchecked Sendable {
      let descriptor: Int32
      let expected: Int
      var copied = 0

      init(descriptor: Int32, expected: Int) {
        self.descriptor = descriptor
        self.expected = expected
      }

      func append(_ chunk: Data) throws {
        guard chunk.count <= 4 << 20, chunk.count <= expected - copied else {
          throw NativeStubFileError.changedFile
        }
        try NativeRawImagePlatform.write(descriptor, chunk, UInt64(copied))
        copied += chunk.count
      }
    }

    func data(_ bytes: Data, at path: String, maximum: Int = 64 << 20) async throws
      -> NativeStubFileIdentity
    {
      try await publish(path, bytes: bytes.count, maximum: maximum) { consume in
        if bytes.count <= 4 << 20 {
          if !bytes.isEmpty { try consume(bytes) }
        } else {
          var offset = 0
          while offset < bytes.count {
            let end = min(offset + (4 << 20), bytes.count)
            try consume(bytes.subdata(in: offset..<end))
            offset = end
          }
        }
        return NativeStubFileStore.hash(bytes)
      }
    }

    func member(_ member: IPSWArchiveMember, archive: IPSWArchive, at path: String) async throws
      -> NativeStubFileIdentity
    {
      try await publish(path, bytes: member.sizeBytes) { consume in
        if member.sizeBytes >= (1 << 20) {
          return try await archive.streamPipelined(
            member, maximumBytes: 64 << 20,
            maximumCompressedBytes: 64 << 20, consume: consume)
        }
        return try await archive.stream(
          member, maximumBytes: 64 << 20,
          maximumCompressedBytes: 64 << 20, consume: consume)
      }
    }

    /// Replace one admitted file while retaining its exact previous bytes for
    /// rollback. The caller holds the journal lease and records this receipt.
    func replaceData(
      _ bytes: Data, replacing previous: NativeStubFileIdentity, at path: String
    ) async throws -> ReplacementReceipt {
      guard NativeESPPayloadPlan.safeFATPath(path),
        !path.split(separator: "/").contains(where: {
          $0.hasPrefix(".aurora-next-") || $0.hasPrefix(".aurora-old-")
        }),
        previous.bytes > 0, previous.bytes <= 64 << 20,
        SHA256Digest(hexadecimal: previous.sha256) != nil,
        bytes.count > 0, bytes.count <= 64 << 20
      else { throw NativeHandoffValidationError.unsafePath }
      let installed = NativeStubFileIdentity(
        bytes: bytes.count, sha256: NativeStubFileStore.hash(bytes))
      guard installed != previous else { throw NativeHandoffValidationError.invalidTarget }
      let names = replacementPaths(path)
      guard try await data(bytes, at: names.staged) == installed else {
        throw NativeStubFileError.changedFile
      }
      let (parent, leaf) = try tree.writableParent(path)
      defer { close(parent) }
      var directory = stat()
      guard fstat(parent, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
        directory.st_dev == device
      else { throw NativeHandoffValidationError.unsafePath }
      let old = try identityIfPresent(
        parent, leaf: leaf, maximum: max(previous.bytes, bytes.count))
      let backup = try identityIfPresent(parent, leaf: names.backupLeaf, maximum: previous.bytes)
      if backup == nil {
        guard old == previous,
          Self.renameExclusive(parent, leaf, names.backupLeaf) == 0,
          fsync(parent) == 0
        else { throw NativeStubFileError.changedFile }
      } else {
        guard backup == previous, old == nil || old == installed else {
          throw NativeStubFileError.changedFile
        }
      }
      if try identityIfPresent(parent, leaf: leaf, maximum: bytes.count) == nil {
        guard Self.renameExclusive(parent, names.stagedLeaf, leaf) == 0,
          fsync(parent) == 0
        else { throw NativeStubFileError.writeFailed }
      }
      guard try identityIfPresent(parent, leaf: leaf, maximum: bytes.count) == installed,
        try identityIfPresent(
          parent, leaf: names.backupLeaf, maximum: previous.bytes) == previous
      else { throw NativeStubFileError.changedFile }
      if let staged = try identityIfPresent(
        parent, leaf: names.stagedLeaf, maximum: bytes.count)
      {
        guard staged == installed else { throw NativeStubFileError.changedFile }
        guard unlinkat(parent, names.stagedLeaf, 0) == 0, fsync(parent) == 0 else {
          throw NativeStubFileError.writeFailed
        }
      }
      return ReplacementReceipt(
        path: path, backupPath: names.backup, previous: previous, installed: installed)
    }

    func replacementPaths(_ path: String) -> (
      staged: String, backup: String, stagedLeaf: String, backupLeaf: String
    ) {
      let hash = NativeStubFileStore.hash(Data((namespace + ":" + path).utf8))
      let parts = path.split(separator: "/").map(String.init)
      let parent = parts.dropLast().joined(separator: "/")
      let prefix = parent.isEmpty ? "" : parent + "/"
      let stagedLeaf = ".aurora-next-" + hash
      let backupLeaf = ".aurora-old-" + hash
      return (prefix + stagedLeaf, prefix + backupLeaf, stagedLeaf, backupLeaf)
    }

    private func identityIfPresent(_ parent: Int32, leaf: String, maximum: Int)
      throws -> NativeStubFileIdentity?
    {
      var named = stat()
      if fstatat(parent, leaf, &named, AT_SYMLINK_NOFOLLOW) != 0 {
        guard errno == ENOENT else { throw NativeHandoffValidationError.unsafePath }
        return nil
      }
      guard named.st_mode & S_IFMT == S_IFREG, named.st_dev == device else {
        throw NativeHandoffValidationError.unsafePath
      }
      let descriptor = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard descriptor >= 0 else { throw NativeHandoffValidationError.unsafePath }
      defer { close(descriptor) }
      var opened = stat()
      guard fstat(descriptor, &opened) == 0, opened.st_dev == named.st_dev,
        opened.st_ino == named.st_ino, opened.st_mode & S_IFMT == S_IFREG
      else { throw NativeHandoffValidationError.unsafePath }
      let value = try identity(descriptor, maximum: maximum)
      var after = stat()
      guard fstatat(parent, leaf, &after, AT_SYMLINK_NOFOLLOW) == 0,
        after.st_dev == opened.st_dev, after.st_ino == opened.st_ino
      else { throw NativeHandoffValidationError.unsafePath }
      return value
    }

    /// Archive publication has a separate budget; boot-file callers retain 64 MiB.
    /// The protected source is opened once and copied in a single verified pass
    /// with a reusable 4 MiB aligned buffer.
    func file(
      _ source: NativeHandoffFileTree, path sourcePath: String,
      identity expected: NativeStubFileIdentity, owner: uid_t, at path: String
    ) async throws -> NativeStubFileIdentity {
      guard expected.bytes > 0, expected.bytes <= 256 << 20 else {
        throw NativeHandoffValidationError.unsafePath
      }
      let descriptor = try source.fileDescriptor(sourcePath)
      defer { close(descriptor) }
      var before = stat()
      guard fstat(descriptor, &before) == 0, before.st_mode & S_IFMT == S_IFREG,
        before.st_uid == owner, before.st_mode & 0o022 == 0, before.st_nlink == 1,
        before.st_size == expected.bytes
      else { throw NativeStubFileError.changedFile }
      return try await publish(path, bytes: expected.bytes, maximum: 256 << 20) { consume in
        var digest = SHA256()
        let chunkSize = min(4 << 20, expected.bytes)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { scratch.deallocate() }
        var offset = 0
        while offset < expected.bytes {
          try Task.checkCancellation()
          let requested = min(chunkSize, expected.bytes - offset)
          let count = pread(descriptor, scratch, requested, off_t(offset))
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw NativeStubFileError.changedFile }
          digest.update(bufferPointer: UnsafeRawBufferPointer(start: scratch, count: count))
          try consume(Data(bytes: scratch, count: count))
          offset += count
        }
        let actual = digest.finalize().map { String(format: "%02x", $0) }.joined()
        var after = stat()
        guard actual == expected.sha256,
          fstat(descriptor, &after) == 0, after.st_mode & S_IFMT == S_IFREG,
          after.st_uid == owner, after.st_mode & 0o022 == 0, after.st_nlink == 1,
          after.st_size == before.st_size,
          after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
          after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
        else { throw NativeStubFileError.changedFile }
        return actual
      }
    }

    func identity(_ path: String, maximum: Int = 64 << 20) throws -> NativeStubFileIdentity {
      let descriptor = try tree.fileDescriptor(path)
      defer { close(descriptor) }
      return try identity(descriptor, maximum: maximum)
    }

    private func publish(
      _ path: String, bytes: Int, maximum: Int = 64 << 20,
      produce: (@escaping @Sendable (Data) throws -> Void) async throws -> String
    ) async throws -> NativeStubFileIdentity {
      guard NativeESPPayloadPlan.safeFATPath(path), maximum <= 256 << 20,
        (0...maximum).contains(bytes)
      else {
        throw NativeHandoffValidationError.unsafePath
      }
      try Task.checkCancellation()
      let (parent, leaf) = try tree.writableParent(path)
      defer { close(parent) }
      var directory = stat()
      guard fstat(parent, &directory) == 0, directory.st_mode & S_IFMT == S_IFDIR,
        directory.st_dev == device
      else { throw NativeHandoffValidationError.unsafePath }
      let temporary = ".aurora-esp-" + NativeStubFileStore.hash(Data((namespace + ":" + path).utf8))
      var stale = stat()
      if fstatat(parent, temporary, &stale, AT_SYMLINK_NOFOLLOW) == 0 {
        guard stale.st_mode & S_IFMT == S_IFREG, stale.st_dev == device,
          unlinkat(parent, temporary, 0) == 0
        else { throw NativeHandoffValidationError.unsafePath }
      } else if errno != ENOENT {
        throw NativeHandoffValidationError.unsafePath
      }
      let descriptor = openat(
        parent, temporary, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
      guard descriptor >= 0 else { throw NativeStubFileError.writeFailed }
      defer {
        close(descriptor)
        unlinkat(parent, temporary, 0)
      }
      var opened = stat()
      guard fstat(descriptor, &opened) == 0, opened.st_mode & S_IFMT == S_IFREG,
        opened.st_dev == device
      else { throw NativeHandoffValidationError.unsafePath }
      let cursor = WriteCursor(descriptor: descriptor, expected: bytes)
      let digest = try await produce { chunk in
        try cursor.append(chunk)
      }
      let expected = NativeStubFileIdentity(bytes: bytes, sha256: digest)
      guard cursor.copied == bytes, fsync(descriptor) == 0,
        try identity(descriptor, maximum: bytes) == expected
      else { throw NativeStubFileError.changedFile }
      try Task.checkCancellation()
      if Self.renameExclusive(parent, temporary, leaf) != 0 {
        guard errno == EEXIST else { throw NativeStubFileError.writeFailed }
        let existing = openat(parent, leaf, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard existing >= 0 else { throw NativeHandoffValidationError.unsafePath }
        defer { close(existing) }
        guard try identity(existing, maximum: bytes) == expected else {
          throw NativeStubFileError.changedFile
        }
      }
      guard fsync(parent) == 0 else { throw NativeStubFileError.writeFailed }
      return expected
    }

    private func identity(_ descriptor: Int32, maximum: Int) throws -> NativeStubFileIdentity {
      var before = stat()
      guard (0...(256 << 20)).contains(maximum), fstat(descriptor, &before) == 0,
        before.st_mode & S_IFMT == S_IFREG, before.st_dev == device,
        before.st_size >= 0, before.st_size <= maximum
      else { throw NativeHandoffValidationError.unsafePath }
      var digest = SHA256()
      var offset = 0
      if before.st_size > 0 {
        let total = Int(before.st_size)
        let chunkSize = min(4 << 20, total)
        let scratch = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: 4096)
        defer { scratch.deallocate() }
        while offset < total {
          try Task.checkCancellation()
          let requested = min(chunkSize, total - offset)
          let count = pread(descriptor, scratch, requested, off_t(offset))
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw NativeStubFileError.changedFile }
          digest.update(bufferPointer: UnsafeRawBufferPointer(start: scratch, count: count))
          offset += count
        }
      }
      var after = stat()
      guard fstat(descriptor, &after) == 0, after.st_dev == before.st_dev,
        after.st_ino == before.st_ino, after.st_size == before.st_size,
        after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
        after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec
      else { throw NativeStubFileError.changedFile }
      return NativeStubFileIdentity(
        bytes: offset, sha256: digest.finalize().map { String(format: "%02x", $0) }.joined())
    }
  }
#endif
