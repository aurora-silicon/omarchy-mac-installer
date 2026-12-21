#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation

  /// Stages a deferred OS payload inside the root-owned imported handoff
  /// directory while disk preparation and firmware staging run in parallel.
  protocol NativeDeferredPayloadStaging: Sendable {
    func stage(
      _ artifact: PinnedInstallerArtifact,
      in package: ImportedEngineHandoffPackage,
      owner: uid_t,
      onProgress: (@Sendable (ArtifactStagingProgress) -> Void)?
    ) async throws
  }

  /// Helper-side stager for deferred OS payloads. Any verified parts already
  /// imported into `payload-staging/` are reused automatically; remaining parts
  /// download, verify, and assemble into a root-owned `0o400` file at
  /// `package.payloadURL`.
  struct NativeDeferredPayloadStager: NativeDeferredPayloadStaging, Sendable {
    private let stager: VerifiedArtifactStager
    private let retryDelays: [Duration]
    private let sleep: @Sendable (Duration) async throws -> Void

    init(
      stager: VerifiedArtifactStager = VerifiedArtifactStager(),
      retryDelays: [Duration] = PayloadPrefetchController.defaultRetryDelays,
      sleep: @escaping @Sendable (Duration) async throws -> Void = {
        try await Task.sleep(for: $0)
      }
    ) {
      self.stager = stager
      self.retryDelays = retryDelays
      self.sleep = sleep
    }

    func stage(
      _ artifact: PinnedInstallerArtifact,
      in package: ImportedEngineHandoffPackage,
      owner: uid_t,
      onProgress: (@Sendable (ArtifactStagingProgress) -> Void)?
    ) async throws {
      let stagingDirectory = package.packageURL.appendingPathComponent(
        ImportedEngineHandoffPackage.deferredPayloadStagingDirectoryName,
        isDirectory: true
      )

      if FileManager.default.fileExists(atPath: package.payloadURL.path) {
        try verifyPromotedPayload(artifact, at: package.payloadURL, owner: owner)
        Self.removePrivateDirectoryIfPresent(stagingDirectory, owner: owner)
        return
      }

      try ensurePrivateStagingDirectory(stagingDirectory, owner: owner)

      let progressTracker = DeferredBytesTracker()
      var transientFailures = 0
      var furthestFailure: UInt64 = 0

      while true {
        try Task.checkCancellation()
        do {
          let staged = try await stager.stage(artifact, in: stagingDirectory) { event in
            progressTracker.record(event.bytesCompleted)
            onProgress?(event)
          }
          try Task.checkCancellation()
          try promoteVerifiedPayload(
            staged.fileURL, to: package.payloadURL, artifact: artifact, owner: owner)
          Self.removePrivateDirectoryIfPresent(stagingDirectory, owner: owner)
          return
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          if Self.failsIntegrity(error) {
            Self.removePrivateDirectoryIfPresent(stagingDirectory, owner: owner)
            throw error
          }
          if PayloadPrefetchFailure.isTransient(error) {
            let completed = progressTracker.latest
            if completed > furthestFailure {
              transientFailures = 0
              furthestFailure = completed
            }
            if transientFailures < retryDelays.count {
              let delay = retryDelays[transientFailures]
              transientFailures += 1
              InstallerLog.progress(
                "\(PayloadPrefetchFailure.reason(for: error)) Trying again in \(delay) "
                  + "(retry \(transientFailures) of \(retryDelays.count))",
                source: "download"
              )
              try await sleep(delay)
              continue
            }
          }
          throw error
        }
      }
    }

    /// Bytes already present in the package for this deferred payload (the
    /// promoted file if finished, otherwise verified parts/resume data in
    /// `payload-staging/`).
    static func stagedBytesOnDisk(in package: ImportedEngineHandoffPackage) -> UInt64 {
      if let attrs = try? FileManager.default.attributesOfItem(atPath: package.payloadURL.path),
        attrs[.type] as? FileAttributeType == .typeRegular,
        let size = (attrs[.size] as? NSNumber)?.uint64Value
      {
        return size
      }
      let stagingDirectory = package.packageURL.appendingPathComponent(
        ImportedEngineHandoffPackage.deferredPayloadStagingDirectoryName,
        isDirectory: true
      )
      return PayloadPrefetchOrchestrator.regularFileBytes(in: stagingDirectory)
    }

    /// Plain-language status detail while waiting for the parallel payload
    /// download to finish after disk preparation completes.
    static func statusDetail(for progress: ArtifactStagingProgress) -> String {
      switch progress.phase {
      case .downloading:
        let amounts = ProgressBytes.text(
          completed: progress.bytesCompleted, total: progress.totalBytes)
        return "Downloading OS image (\(amounts))…"
      case .assembling:
        return "Assembling OS image…"
      case .verified:
        return "Verifying OS image…"
      }
    }

    private func ensurePrivateStagingDirectory(_ directory: URL, owner: uid_t) throws {
      let fileManager = FileManager.default
      if !fileManager.fileExists(atPath: directory.path) {
        try fileManager.createDirectory(
          at: directory,
          withIntermediateDirectories: false,
          attributes: [.posixPermissions: 0o700]
        )
      }
      let fd = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard fd >= 0 else {
        throw ArtifactStageError.unsafeStagingDirectory
      }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFDIR,
        status.st_uid == owner,
        status.st_mode & 0o077 == 0
      else {
        throw ArtifactStageError.unsafeStagingDirectory
      }
    }

    private func promoteVerifiedPayload(
      _ stagedURL: URL,
      to destinationURL: URL,
      artifact: PinnedInstallerArtifact,
      owner: uid_t
    ) throws {
      let fd = Darwin.open(stagedURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
      guard fd >= 0 else {
        throw ArtifactStageError.unsafeStagedFile(artifact.fileName)
      }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_uid == owner,
        status.st_nlink == 1,
        UInt64(status.st_size) == artifact.expectedSizeBytes,
        fchmod(fd, S_IRUSR) == 0,
        fsync(fd) == 0
      else {
        throw ArtifactStageError.unsafeStagedFile(artifact.fileName)
      }
      guard rename(stagedURL.path, destinationURL.path) == 0 else {
        if FileManager.default.fileExists(atPath: destinationURL.path) {
          try verifyPromotedPayload(artifact, at: destinationURL, owner: owner)
          return
        }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
      }
    }

    private func verifyPromotedPayload(
      _ artifact: PinnedInstallerArtifact, at url: URL, owner: uid_t
    ) throws {
      let fd = Darwin.open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else {
        throw ArtifactStageError.destinationConflict(artifact.fileName)
      }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_uid == owner,
        status.st_nlink == 1,
        status.st_mode & 0o077 == 0,
        UInt64(status.st_size) == artifact.expectedSizeBytes
      else {
        throw ArtifactStageError.destinationConflict(artifact.fileName)
      }
      let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      var hasher = SHA256()
      var total: UInt64 = 0
      while let chunk = try handle.read(upToCount: 4 * 1_048_576), !chunk.isEmpty {
        total += UInt64(chunk.count)
        guard total <= artifact.expectedSizeBytes else {
          throw ArtifactStageError.destinationConflict(artifact.fileName)
        }
        hasher.update(data: chunk)
      }
      guard total == artifact.expectedSizeBytes,
        SHA256Digest.prefixedHex(hasher.finalize()) == artifact.expectedDigest
      else {
        throw ArtifactStageError.destinationConflict(artifact.fileName)
      }
    }

    static func removePrivateDirectoryIfPresent(_ directory: URL, owner: uid_t) {
      var status = stat()
      guard lstat(directory.path, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFDIR,
        status.st_uid == owner,
        status.st_mode & 0o077 == 0
      else {
        return
      }
      try? FileManager.default.removeItem(at: directory)
    }

    private static func failsIntegrity(_ error: any Error) -> Bool {
      switch error as? ArtifactStageError {
      case .digestMismatch, .sizeMismatch, .destinationConflict, .unsafeStagedFile,
        .unsafeStagingDirectory:
        true
      default:
        false
      }
    }
  }

  private final class DeferredBytesTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: UInt64 = 0

    func record(_ completed: UInt64) {
      lock.withLock {
        if completed > bytes { bytes = completed }
      }
    }

    var latest: UInt64 {
      lock.withLock { bytes }
    }
  }
#endif
