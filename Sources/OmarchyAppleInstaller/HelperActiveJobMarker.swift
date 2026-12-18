#if os(macOS)
  import Darwin
  import Foundation

  /// Durable root-owned marker written while the privileged helper holds an
  /// active job (`HelperWorkState.beginJob()` -> `endJob()`).
  ///
  /// The authoritative `0600` marker lives inside the helper's private
  /// `workingDirectory` (`<workingDirectory>/active-job.json`). Because
  /// `workingDirectory` is `0700` root-only in production, a non-secret `0644`
  /// root-owned status mirror is also maintained beside it
  /// (`<parent>/<workingDirectoryName>.active-job.json`) so unprivileged
  /// callers (`SystemInstallerHelperProbe.observeWork()`) can distinguish an
  /// unreachable helper performing in-process mutations (with zero child
  /// processes) from an idle helper.
  struct HelperActiveJobMarker: Codable, Equatable, Sendable {
    static let currentFormat = 1
    static let fileName = "active-job.json"
    static let mirrorSuffix = ".active-job.json"
    static let maximumMarkerBytes = 4096

    let format: Int
    let pid: Int32
    let bootSessionUUID: String
    let startedAtUnixSeconds: Double

    enum CodingKeys: String, CodingKey {
      case format
      case pid
      case bootSessionUUID = "boot_session_uuid"
      case startedAtUnixSeconds = "started_at_unix_seconds"
    }

    init(
      format: Int = Self.currentFormat,
      pid: Int32,
      bootSessionUUID: String,
      startedAtUnixSeconds: Double
    ) {
      self.format = format
      self.pid = pid
      self.bootSessionUUID = bootSessionUUID
      self.startedAtUnixSeconds = startedAtUnixSeconds
    }

    enum ReadResult: Equatable, Sendable {
      case present(HelperActiveJobMarker)
      case absent
      case unreadable
    }

    enum WriteError: Error, Equatable {
      case invalidMarker
      case unsafeDirectory
      case writeFailed(Int32)
    }

    static func markerURL(in workingDirectory: URL) -> URL {
      workingDirectory.appendingPathComponent(fileName, isDirectory: false)
    }

    static func readableMirrorURL(for workingDirectory: URL) -> URL? {
      let standardized = workingDirectory.standardizedFileURL
      let name = standardized.lastPathComponent
      guard standardized.path != "/", !name.isEmpty, name != ".", name != ".." else {
        return nil
      }
      return standardized.deletingLastPathComponent().appendingPathComponent(
        name + mirrorSuffix,
        isDirectory: false
      )
    }

    /// Durably writes the active-job marker inside `workingDirectory` (`0600`)
    /// and its unprivileged-readable root-owned status mirror (`0644`).
    static func write(
      _ marker: HelperActiveJobMarker,
      in workingDirectory: URL,
      writeReadableMirror: Bool = true
    ) throws {
      guard let canonical = canonicalized(marker) else {
        throw WriteError.invalidMarker
      }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys]
      let data = try encoder.encode(canonical)

      try writeAtomically(
        data,
        named: fileName,
        in: workingDirectory,
        mode: S_IRUSR | S_IWUSR,
        requireOwner: geteuid()
      )

      if writeReadableMirror, let mirrorURL = readableMirrorURL(for: workingDirectory) {
        let euid = geteuid()
        do {
          try writeAtomically(
            data,
            named: mirrorURL.lastPathComponent,
            in: mirrorURL.deletingLastPathComponent(),
            mode: S_IRUSR | S_IWUSR | S_IRGRP | S_IROTH,
            requireOwner: euid == 0 ? 0 : nil,
            requireSafeMirrorParent: true
          )
        } catch {
          clear(in: workingDirectory, clearReadableMirror: false)
          throw error
        }
      }
    }

    /// Removes the status mirror first and then the authoritative primary
    /// marker under `workingDirectory`, synchronizing each modified directory.
    static func clear(
      in workingDirectory: URL,
      clearReadableMirror: Bool = true
    ) {
      if clearReadableMirror, let mirrorURL = readableMirrorURL(for: workingDirectory) {
        unlinkAtomically(
          named: mirrorURL.lastPathComponent,
          in: mirrorURL.deletingLastPathComponent()
        )
      }
      unlinkAtomically(named: fileName, in: workingDirectory)
    }

    /// Reads and validates the active-job marker without following symlinks.
    /// When `workingDirectory` is inaccessible (`EACCES`/`EPERM`, as when an
    /// unprivileged app inspects root-owned `0700` `/var/db/...`), falls back
    /// to the root-owned non-writable status mirror.
    static func read(
      in workingDirectory: URL,
      expectedOwner: uid_t = 0,
      requirePrivateDirectory: Bool = true
    ) -> ReadResult {
      let dirFD = Darwin.open(
        workingDirectory.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      if dirFD >= 0 {
        defer { Darwin.close(dirFD) }
        var dirStat = stat()
        guard fstat(dirFD, &dirStat) == 0,
          (dirStat.st_mode & S_IFMT) == S_IFDIR,
          dirStat.st_uid == expectedOwner,
          !requirePrivateDirectory || dirStat.st_mode & 0o077 == 0
        else {
          return .unreadable
        }
        switch readFromOpenDirectory(
          dirFD: dirFD,
          name: fileName,
          expectedOwner: expectedOwner,
          forbiddenModeMask: 0o077
        ) {
        case .present(let marker):
          return .present(marker)
        case .unreadable:
          return .unreadable
        case .absent:
          break
        }
      } else {
        let code = errno
        guard code == ENOENT || code == EACCES || code == EPERM else {
          return .unreadable
        }
      }

      guard let mirrorURL = readableMirrorURL(for: workingDirectory) else {
        return .absent
      }
      let parentFD = Darwin.open(
        mirrorURL.deletingLastPathComponent().path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard parentFD >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(parentFD) }
      var parentStat = stat()
      guard fstat(parentFD, &parentStat) == 0,
        (parentStat.st_mode & S_IFMT) == S_IFDIR,
        isSafeMirrorParentStat(parentStat, expectedOwner: expectedOwner)
      else {
        return .unreadable
      }
      return readFromOpenDirectory(
        dirFD: parentFD,
        name: mirrorURL.lastPathComponent,
        expectedOwner: expectedOwner,
        forbiddenModeMask: 0o022
      )
    }

    private static func isSafeMirrorParentStat(
      _ parentStat: stat,
      expectedOwner: uid_t
    ) -> Bool {
      parentStat.st_uid == expectedOwner
        && parentStat.st_mode & (S_IWGRP | S_IWOTH) == 0
    }

    /// Classifies durable active-job state against the current boot session and
    /// live helper process.
    ///
    /// - Absent marker -> `.idle` (including legacy `v2.4.2` helpers that never
    ///   wrote a marker).
    /// - Unreadable, symlinked, wrong-owner, writable, or corrupt marker, or
    ///   unavailable boot session UUID -> `.unknown` (fail closed).
    /// - Marker from an earlier boot session -> `.idle` (stale after reboot).
    /// - Marker from this boot session matching `helperPID` or a still-alive
    ///   helper process -> `.working`.
    /// - Marker from this boot session whose PID is dead or reused by an
    ///   unrelated process -> `.idle` (stale after crash).
    static func observeWork(
      in workingDirectory: URL,
      helperPID: pid_t?,
      expectedOwner: uid_t = 0,
      currentBootSessionUUID: () -> String? = {
        try? InstallBootSessionMarker.currentBootSessionUUID()
      },
      isHelperProcessAlive: ((pid_t, pid_t?) -> Bool?)? = nil
    ) -> InstallerHelperWorkObservation {
      switch read(in: workingDirectory, expectedOwner: expectedOwner) {
      case .absent:
        return .idle
      case .unreadable:
        return .unknown
      case .present(let marker):
        guard
          let currentBoot = currentBootSessionUUID().flatMap(InstallBootSessionMarker.normalizeUUID)
        else {
          return .unknown
        }
        guard marker.bootSessionUUID == currentBoot else {
          return .idle
        }
        if let helperPID, marker.pid == helperPID {
          return .working
        }
        let aliveCheck =
          isHelperProcessAlive
          ?? { Self.isHelperProcessAlive($0, liveHelperPID: $1, expectedOwner: expectedOwner) }
        switch aliveCheck(marker.pid, helperPID) {
        case true?:
          return .working
        case false?:
          return .idle
        case nil:
          return .unknown
        }
      }
    }

    static func isHelperProcessAlive(
      _ pid: pid_t,
      liveHelperPID: pid_t?,
      expectedOwner: uid_t = 0
    ) -> Bool? {
      guard pid > 0 else { return false }
      if let liveHelperPID, pid == liveHelperPID {
        return true
      }
      if Darwin.kill(pid, 0) != 0 {
        if errno == ESRCH {
          return false
        }
        if errno != EPERM {
          return nil
        }
      }
      let data: Data
      do {
        data = try BoundedProcessRunner.run(
          executable: "/bin/ps",
          arguments: ["-p", String(pid), "-o", "uid=,comm="],
          timeout: 5,
          outputLimit: 65_536
        )
      } catch BoundedProcessError.nonZeroExit {
        if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
          return false
        }
        return nil
      } catch {
        return nil
      }
      let line = String(decoding: data, as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
      if line.isEmpty {
        if Darwin.kill(pid, 0) != 0 && errno == ESRCH {
          return false
        }
        return nil
      }
      let parts = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
      guard parts.count == 2, let processUID = uid_t(parts[0]) else {
        return nil
      }
      guard processUID == expectedOwner else {
        return false
      }
      let executableName = URL(
        fileURLWithPath: String(parts[1]).trimmingCharacters(in: .whitespaces)
      ).lastPathComponent
      return executableName == InstallerProductIdentity.helperIdentifier
        || executableName == "OmarchyAppleInstallerHelper"
    }

    private static func canonicalized(_ marker: HelperActiveJobMarker) -> HelperActiveJobMarker? {
      guard marker.format == currentFormat,
        marker.pid > 0,
        let normalizedUUID = InstallBootSessionMarker.normalizeUUID(marker.bootSessionUUID),
        marker.startedAtUnixSeconds.isFinite,
        marker.startedAtUnixSeconds > 0
      else {
        return nil
      }
      return HelperActiveJobMarker(
        format: currentFormat,
        pid: marker.pid,
        bootSessionUUID: normalizedUUID,
        startedAtUnixSeconds: marker.startedAtUnixSeconds
      )
    }

    private static func writeAtomically(
      _ data: Data,
      named name: String,
      in directory: URL,
      mode: mode_t,
      requireOwner: uid_t?,
      requireSafeMirrorParent: Bool = false
    ) throws {
      let dirFD = Darwin.open(
        directory.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard dirFD >= 0 else {
        throw WriteError.unsafeDirectory
      }
      defer { Darwin.close(dirFD) }

      var dirStat = stat()
      guard fstat(dirFD, &dirStat) == 0,
        (dirStat.st_mode & S_IFMT) == S_IFDIR,
        requireOwner == nil || dirStat.st_uid == requireOwner,
        !requireSafeMirrorParent || isSafeMirrorParentStat(dirStat, expectedOwner: geteuid())
      else {
        throw WriteError.unsafeDirectory
      }

      let tempName = ".\(name).\(getpid()).\(UUID().uuidString).tmp"
      let fileFD = openat(
        dirFD,
        tempName,
        O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
        mode
      )
      guard fileFD >= 0 else {
        throw WriteError.writeFailed(errno)
      }

      var tempLinked = true
      var fdOpen = true
      defer {
        if fdOpen {
          _ = Darwin.close(fileFD)
        }
        if tempLinked {
          _ = unlinkat(dirFD, tempName, 0)
        }
      }

      guard fchmod(fileFD, mode) == 0 else {
        throw WriteError.writeFailed(errno)
      }
      try data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var written = 0
        while written < raw.count {
          let count = Darwin.write(fileFD, base.advanced(by: written), raw.count - written)
          if count < 0 {
            if errno == EINTR { continue }
            throw WriteError.writeFailed(errno)
          }
          if count == 0 {
            throw WriteError.writeFailed(EIO)
          }
          written += count
        }
      }
      guard fsync(fileFD) == 0 else {
        throw WriteError.writeFailed(errno)
      }
      fdOpen = false
      guard Darwin.close(fileFD) == 0 else {
        throw WriteError.writeFailed(errno)
      }

      guard renameat(dirFD, tempName, dirFD, name) == 0 else {
        throw WriteError.writeFailed(errno)
      }
      tempLinked = false

      guard fsync(dirFD) == 0 else {
        throw WriteError.writeFailed(errno)
      }
    }

    private static func unlinkAtomically(named name: String, in directory: URL) {
      let dirFD = Darwin.open(
        directory.path,
        O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
      )
      guard dirFD >= 0 else { return }
      defer { Darwin.close(dirFD) }
      if unlinkat(dirFD, name, 0) == 0 {
        _ = fsync(dirFD)
      }
    }

    private static func readFromOpenDirectory(
      dirFD: Int32,
      name: String,
      expectedOwner: uid_t,
      forbiddenModeMask: mode_t
    ) -> ReadResult {
      let fileFD = openat(dirFD, name, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
      guard fileFD >= 0 else {
        return errno == ENOENT ? .absent : .unreadable
      }
      defer { Darwin.close(fileFD) }

      var fileStat = stat()
      guard fstat(fileFD, &fileStat) == 0,
        (fileStat.st_mode & S_IFMT) == S_IFREG,
        fileStat.st_uid == expectedOwner,
        fileStat.st_mode & forbiddenModeMask == 0,
        fileStat.st_size > 0,
        fileStat.st_size <= maximumMarkerBytes
      else {
        return .unreadable
      }

      let expected = Int(fileStat.st_size)
      var buffer = [UInt8](repeating: 0, count: expected)
      var offset = 0
      while offset < expected {
        let count = buffer.withUnsafeMutableBytes { raw -> Int in
          guard let base = raw.baseAddress else { return -1 }
          return Darwin.read(fileFD, base.advanced(by: offset), expected - offset)
        }
        if count <= 0 {
          if count < 0 && errno == EINTR { continue }
          return .unreadable
        }
        offset += count
      }

      guard let decoded = try? JSONDecoder().decode(HelperActiveJobMarker.self, from: Data(buffer)),
        let canonical = canonicalized(decoded)
      else {
        return .unreadable
      }
      return .present(canonical)
    }
  }
#endif
