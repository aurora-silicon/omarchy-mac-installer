#if os(macOS)
  import Darwin
  import Foundation

  /// Protected descriptor I/O shared by the native disk and Recovery stages.
  final class NativeInstallJournalFile: @unchecked Sendable {
    private final class Descriptor {
      let value: Int32
      init(_ value: Int32) throws {
        guard value >= 0 else { throw NativeRecoveryJournalError.unsafeJournal }
        self.value = value
      }
      deinit { close(value) }
    }
    private let directoryHandle: Descriptor
    private let directoryURL: URL
    private var fileHandle: Descriptor
    private var directory: Int32 { directoryHandle.value }
    private var file: Int32 { fileHandle.value }
    private let name: String
    private let owner: uid_t
    private let lock = NSLock()

    init(url: URL, package: ImportedEngineHandoffPackage, owner: uid_t = 0) throws {
      guard let binding = SHA256Digest(rawValue: package.bindingDigest),
        url.lastPathComponent == binding.hexadecimal + ".jsonl"
      else {
        throw NativeRecoveryJournalError.unsafeJournal
      }
      self.name = url.lastPathComponent
      self.owner = owner
      directoryURL = url.deletingLastPathComponent()
      let parentFD = try Descriptor(
        open(
          directoryURL.path,
          O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW))
      directoryHandle = parentFD
      var parent = stat()
      guard fstat(parentFD.value, &parent) == 0, parent.st_uid == owner, parent.st_mode & 0o077 == 0
      else {
        throw NativeRecoveryJournalError.unsafeJournal
      }
      fileHandle = try Descriptor(
        openat(
          parentFD.value, url.lastPathComponent,
          O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK))
      guard flock(file, LOCK_EX | LOCK_NB) == 0 else {
        throw NativeRecoveryJournalError.busy
      }
      _ = try readJournal()
    }

    func transaction<T>(_ body: () throws -> T) rethrows -> T {
      try lock.withLock(body)
    }

    /// A decoder inherits this open description as stdin. Its lifetime then
    /// retains the mutation lease even if the supervising helper is killed.
    func leaseForChild() throws -> FileHandle {
      let descriptor = dup(file)
      guard descriptor >= 0 else { throw NativeRecoveryJournalError.busy }
      _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
      return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    /// An interrupted initial header may be completed only when every saved
    /// byte is a prefix of the freshly reconstructed, approved plan. A disk
    /// intent or checkpoint can never enter this path.
    func initialize(_ transcript: Data) throws {
      let records = try EngineTranscriptDecoder().decode(transcript)
      let validated = try AppleInstallerTrustCore().validateEngineTranscript(transcript)
      guard records.count == 3, validated.plan != nil else {
        throw NativeRecoveryJournalError.invalidState
      }
      let before = try readJournal()
      guard transcript.starts(with: before) else { throw NativeRecoveryJournalError.changed }
      if before == transcript { return }
      try write(file, bytes: transcript, offset: 0)
      guard fsync(file) == 0, try readJournal() == transcript else {
        throw NativeRecoveryJournalError.writeFailed
      }
      for (index, record) in records.enumerated()
      where index >= before.split(separator: 10).count {
        InstallerTimingRecorder.current?.record(
          sequence: index + 1, type: record.message.timingType, name: "")
        InstallerJournalLog.record(sequence: index + 1, type: record.message.timingType, name: "")
      }
    }

    func readJournal() throws -> Data {
      var info = stat()
      var entry = stat()
      guard fstat(file, &info) == 0, fstatat(directory, name, &entry, AT_SYMLINK_NOFOLLOW) == 0,
        safe(info, maximum: NativeInstallerExecutor.maximumTranscriptBytes, allowEmpty: true),
        info.st_ino == entry.st_ino, info.st_dev == entry.st_dev
      else {
        throw NativeRecoveryJournalError.unsafeJournal
      }
      return try read(file, bytes: Int(info.st_size))
    }

    private func safe(_ info: stat, maximum: Int64, allowEmpty: Bool = false) -> Bool {
      info.st_uid == owner && info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o077 == 0
        && info.st_nlink == 1 && info.st_size >= 0 && (allowEmpty || info.st_size > 0)
        && info.st_size <= maximum
    }

    func readEvidence(_ identifier: String) throws -> Data {
      let fd = openat(
        directory, name + "." + identifier + ".evidence",
        O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { throw NativeRecoveryJournalError.evidenceChanged }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, safe(info, maximum: 1 << 20) else {
        throw NativeRecoveryJournalError.evidenceChanged
      }
      return try read(fd, bytes: Int(info.st_size))
    }

    func containsEvidence(_ identifier: String) throws -> Bool {
      var info = stat()
      if fstatat(directory, name + "." + identifier + ".evidence", &info, AT_SYMLINK_NOFOLLOW) == 0
      {
        guard safe(info, maximum: 1 << 20) else { throw NativeRecoveryJournalError.evidenceChanged }
        return true
      }
      guard errno == ENOENT else { throw NativeRecoveryJournalError.evidenceChanged }
      return false
    }

    private func read(_ fd: Int32, bytes count: Int) throws -> Data {
      var bytes = Data(count: count)
      try bytes.withUnsafeMutableBytes { buffer in
        var offset = 0
        while offset < count {
          let got = pread(
            fd, buffer.baseAddress!.advanced(by: offset), count - offset, off_t(offset))
          if got < 0 && errno == EINTR { continue }
          guard got > 0 else { throw NativeRecoveryJournalError.changed }
          offset += got
        }
      }
      var after = stat()
      guard fstat(fd, &after) == 0, after.st_size == count else {
        throw NativeRecoveryJournalError.changed
      }
      return bytes
    }

    /// An interrupted native finishing checkpoint may leave only its start event.
    func diskPreparationCanResume() throws -> Bool {
      let records = try EngineTranscriptDecoder().decode(readJournal())
      if records.count == 5 { return true }
      guard records.count == 6, case .event(let event) = records[5].message else { return false }
      return event.name == "stub_and_esp_started"
    }

    func append(type: String, payload: [String: Any], before: Data) throws {
      guard try readJournal() == before else { throw NativeRecoveryJournalError.changed }
      var line = try JSONSerialization.data(
        withJSONObject: [
          "schema_version": 1,
          "sequence": before.split(separator: 10).count + 1, "type": type, "payload": payload,
        ],
        options: [.sortedKeys, .withoutEscapingSlashes])
      line.append(10)
      guard line.count <= EngineTranscriptDecoder.maximumLineBytes,
        before.count + line.count <= NativeInstallerExecutor.maximumTranscriptBytes
      else {
        throw NativeRecoveryJournalError.writeFailed
      }
      _ = try EngineTranscriptDecoder().decode(before + line)
      try write(file, bytes: line, offset: off_t(before.count))
      guard fsync(file) == 0 else { throw NativeRecoveryJournalError.writeFailed }
      guard try readJournal() == before + line else { throw NativeRecoveryJournalError.changed }
      let recordName =
        payload["name"] as? String ?? payload["identifier"] as? String
        ?? payload["outcome"] as? String ?? ""
      let sequence = before.split(separator: 10).count + 1
      InstallerTimingRecorder.current?.record(sequence: sequence, type: type, name: recordName)
      InstallerJournalLog.record(sequence: sequence, type: type, name: recordName)
    }

    func publishEvidence(_ bytes: Data, identifier: String) throws {
      let final = name + "." + identifier + ".evidence"
      var existing = stat()
      if fstatat(directory, final, &existing, AT_SYMLINK_NOFOLLOW) == 0 {
        guard try readEvidence(identifier) == bytes else {
          throw NativeRecoveryJournalError.evidenceChanged
        }
        return
      }
      guard errno == ENOENT else { throw NativeRecoveryJournalError.evidenceChanged }
      let temporary = ".handoff-evidence-" + UUID().uuidString
      let fd = openat(
        directory, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
      guard fd >= 0 else { throw NativeRecoveryJournalError.writeFailed }
      defer {
        close(fd)
        unlinkat(directory, temporary, 0)
      }
      try write(fd, bytes: bytes, offset: 0)
      guard fsync(fd) == 0,
        renameatx_np(directory, temporary, directory, final, UInt32(RENAME_EXCL)) == 0,
        fsync(directory) == 0
      else {
        throw NativeRecoveryJournalError.writeFailed
      }
    }

    /// Reads checkpoint evidence for retiring a completed journal, falling back
    /// to an incomplete retirement directory (one that holds moved sidecars
    /// without the retired journal itself) only when the file matches
    /// `expectedDigest`.
    ///
    /// This lets a retirement interrupted between moving sidecars and moving
    /// the active `.jsonl` recover on retry without weakening active-journal
    /// verification.
    func readEvidenceForRetirement(_ identifier: String, expectedDigest: String) throws -> Data {
      let fileName = name + "." + identifier + ".evidence"
      var active = stat()
      if fstatat(directory, fileName, &active, AT_SYMLINK_NOFOLLOW) == 0 {
        let bytes = try readEvidence(identifier)
        guard SHA256Digest(hashing: bytes).rawValue == expectedDigest else {
          throw NativeRecoveryJournalError.evidenceChanged
        }
        return bytes
      }
      guard errno == ENOENT else { throw NativeRecoveryJournalError.evidenceChanged }
      let retiredRoot = directoryURL.deletingLastPathComponent()
        .appendingPathComponent("retired-execution-journals", isDirectory: true)
      let rootFD = open(retiredRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard rootFD >= 0 else { throw NativeRecoveryJournalError.evidenceChanged }
      defer { close(rootFD) }
      var rootInfo = stat()
      guard fstat(rootFD, &rootInfo) == 0, rootInfo.st_uid == owner,
        rootInfo.st_mode & 0o077 == 0,
        let children = try? FileManager.default.contentsOfDirectory(atPath: retiredRoot.path)
      else {
        throw NativeRecoveryJournalError.evidenceChanged
      }
      for child in children.sorted() {
        let subFD = openat(rootFD, child, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard subFD >= 0 else { continue }
        defer { close(subFD) }
        var subInfo = stat()
        guard fstat(subFD, &subInfo) == 0, subInfo.st_uid == owner,
          subInfo.st_mode & 0o077 == 0
        else { continue }
        var retiredJournal = stat()
        if fstatat(subFD, name, &retiredJournal, AT_SYMLINK_NOFOLLOW) == 0 || errno != ENOENT {
          continue
        }
        let fd = openat(subFD, fileName, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { continue }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, safe(info, maximum: 1 << 20),
          let bytes = try? read(fd, bytes: Int(info.st_size)),
          SHA256Digest(hashing: bytes).rawValue == expectedDigest
        else { continue }
        return bytes
      }
      throw NativeRecoveryJournalError.evidenceChanged
    }

    /// Moves all sidecars (`<name>.*`) and then this journal into
    /// `<workingDirectory>/retired-execution-journals/<reason>/`, then puts a
    /// freshly created, exclusively locked empty journal at `<name>`.
    ///
    /// Must be called inside `transaction`. Sidecars are moved and fsynced
    /// strictly before the active `.jsonl` is moved or replaced so an
    /// interrupted retirement can never leave a zero-byte active journal
    /// beside stale sidecars.
    func retire(
      reason: String = UUID().uuidString,
      beforeJournalMove: () throws -> Void = {}
    ) throws {
      _ = try readJournal()
      guard !reason.isEmpty,
        reason.utf8.allSatisfy({
          (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45
        })
      else {
        throw NativeRecoveryJournalError.invalidState
      }
      let retiredRoot = directoryURL.deletingLastPathComponent()
        .appendingPathComponent("retired-execution-journals", isDirectory: true)
      if mkdir(retiredRoot.path, 0o700) != 0 && errno != EEXIST {
        throw NativeRecoveryJournalError.writeFailed
      }
      let rootFD = try Descriptor(
        open(retiredRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW))
      var rootInfo = stat()
      guard fstat(rootFD.value, &rootInfo) == 0, rootInfo.st_uid == owner,
        rootInfo.st_mode & 0o077 == 0
      else {
        throw NativeRecoveryJournalError.unsafeJournal
      }
      guard mkdirat(rootFD.value, reason, 0o700) == 0 else {
        throw NativeRecoveryJournalError.writeFailed
      }
      let retiredFD = try Descriptor(
        openat(rootFD.value, reason, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW))
      var retiredInfo = stat()
      guard fstat(retiredFD.value, &retiredInfo) == 0, retiredInfo.st_uid == owner,
        retiredInfo.st_mode & 0o077 == 0
      else {
        throw NativeRecoveryJournalError.unsafeJournal
      }
      let entries: [String]
      do {
        entries = try FileManager.default.contentsOfDirectory(atPath: directoryURL.path)
      } catch {
        throw NativeRecoveryJournalError.writeFailed
      }
      let sidecars = entries.filter { $0.hasPrefix(name + ".") }.sorted()
      let temporary = ".fresh-journal-" + UUID().uuidString
      let fresh = try Descriptor(
        openat(
          directory, temporary, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600))
      var installedFresh = false
      defer {
        if !installedFresh { _ = unlinkat(directory, temporary, 0) }
      }
      guard flock(fresh.value, LOCK_EX | LOCK_NB) == 0, fsync(fresh.value) == 0 else {
        throw NativeRecoveryJournalError.writeFailed
      }
      for sidecar in sidecars {
        guard
          renameat(directory, sidecar, retiredFD.value, sidecar) == 0 || errno == ENOENT
        else {
          throw NativeRecoveryJournalError.writeFailed
        }
      }
      guard fsync(directory) == 0, fsync(retiredFD.value) == 0, fsync(rootFD.value) == 0 else {
        throw NativeRecoveryJournalError.writeFailed
      }
      try beforeJournalMove()
      guard renameat(directory, name, retiredFD.value, name) == 0 else {
        throw NativeRecoveryJournalError.writeFailed
      }
      guard renameatx_np(directory, temporary, directory, name, UInt32(RENAME_EXCL)) == 0 else {
        _ = renameat(retiredFD.value, name, directory, name)
        throw NativeRecoveryJournalError.writeFailed
      }
      installedFresh = true
      guard fsync(directory) == 0, fsync(retiredFD.value) == 0, fsync(rootFD.value) == 0 else {
        throw NativeRecoveryJournalError.writeFailed
      }
      fileHandle = fresh
    }

    private func write(_ fd: Int32, bytes: Data, offset: off_t) throws {
      try bytes.withUnsafeBytes { buffer in
        var written = 0
        while written < bytes.count {
          let count = pwrite(
            fd, buffer.baseAddress!.advanced(by: written), bytes.count - written,
            offset + off_t(written))
          if count < 0 && errno == EINTR { continue }
          guard count > 0 else { throw NativeRecoveryJournalError.writeFailed }
          written += count
        }
      }
    }
  }
#endif
