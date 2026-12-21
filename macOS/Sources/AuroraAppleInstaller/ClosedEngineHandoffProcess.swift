#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import RecoveryAccountCore

  public struct PreparedEngineHandoff: Sendable {
    public let packageURL: URL
    public let manifestURL: URL
    public let requestURL: URL
    public let identityURL: URL
    public let metadataURL: URL
    public let payloadURL: URL
    public let restoreImageURL: URL
  }

  public protocol EngineHandoffSubmitting: Sendable {
    func submit(
      _ handoff: PreparedEngineHandoff,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data
  }

  public enum ClosedEngineHandoffError: Error, Equatable, Sendable {
    case assetBindingMismatch
    case duplicateArtifactFileName
    case unsafeHandoffDirectory
    case unsafeArtifact(String)
    case artifactSizeMismatch(String)
    case artifactDigestMismatch(String)
    case restoreImageUnavailable
  }

  public struct ClosedEngineHandoffProcess: EngineProcessExecuting, Sendable {
    private let assets: PreparedInstallerAssets
    private let handoffDirectory: URL
    private let submitter: any EngineHandoffSubmitting
    private let authorization: MachineOwnerAuthorization
    private let operation: EngineHandoffOperation
    private let restoreImage: URL
    private let recoveryTemplate: URL?
    private let stubOverride: StubOverrideChoice?
    private let developerInstallMode: DeveloperInstallMode?
    private let developerStubName: String?
    private let developerStage1URL: URL?
    private let developerStage2URL: URL?
    private let stubRecoveryPrefetchURL: URL?
    private let deferredPayloadStagingDirectory: URL?

    /// `restoreImage` is the app's signed decoder in its sealed
    /// Contents/Helpers; the helper receives a copy with the package.
    /// `stubOverride` is a fresh installation's developer stub pick; the
    /// helper checks it against its own sealed policy again.
    public init(
      assets: PreparedInstallerAssets,
      handoffDirectory: URL,
      submitter: any EngineHandoffSubmitting,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation = .install,
      restoreImage: URL = RestoreImageHelper.bundledURL(),
      recoveryTemplate: URL? = Bundle.main.bundleURL.appendingPathComponent(
        "Contents/Resources/RecoveryTemplate/" + InstallerProductIdentity.recoveryAppBundleName),
      stubOverride: StubOverrideChoice? = nil,
      developerInstallMode: DeveloperInstallMode? = nil,
      developerStubName: String? = nil,
      developerStage1URL: URL? = nil,
      developerStage2URL: URL? = nil,
      stubRecoveryPrefetchURL: URL? = nil,
      deferredPayloadStagingDirectory: URL? = nil
    ) {
      self.stubOverride = stubOverride
      self.developerInstallMode = developerInstallMode
      self.developerStubName = DeveloperStubLayout.sanitizedStubName(developerStubName)
      self.developerStage1URL = developerStage1URL
      self.developerStage2URL = developerStage2URL
      self.stubRecoveryPrefetchURL = stubRecoveryPrefetchURL
      self.deferredPayloadStagingDirectory = deferredPayloadStagingDirectory
      self.assets = assets
      self.handoffDirectory = handoffDirectory
      self.submitter = submitter
      self.authorization = authorization
      self.operation = operation
      self.restoreImage = restoreImage
      self.recoveryTemplate = recoveryTemplate
    }

    public func execute(_ invocation: ClosedEngineInvocation) async throws -> Data {
      let handoff: PreparedEngineHandoff
      do {
        handoff = try InstallerPerformance.measure("app_handoff") {
          try ClosedEngineHandoffBuilder().prepare(
            invocation: invocation,
            assets: assets,
            restoreImage: restoreImage,
            recoveryTemplate: recoveryTemplate,
            stubOverride: stubOverride,
            developerInstallMode: developerInstallMode,
            developerStubName: developerStubName,
            developerStage1URL: developerStage1URL,
            developerStage2URL: developerStage2URL,
            stubRecoveryPrefetchURL: stubRecoveryPrefetchURL,
            deferredPayloadStagingDirectory: deferredPayloadStagingDirectory,
            in: handoffDirectory
          )
        }
      } catch {
        throw InstallerPreSubmissionFailure(error)
      }
      defer { try? FileManager.default.removeItem(at: handoff.packageURL) }
      return try await submitter.submit(
        handoff,
        authorization: authorization,
        operation: operation
      )
    }
  }

  private struct ClosedEngineHandoffBuilder {
    private static let reservedFileNames = [
      "manifest.json",
      "request.json",
      "identity.json",
      "parts",
      ImportedEngineHandoffPackage.deferredPayloadStagingDirectoryName,
      RestoreImageHelper.fileName,
      NativeRecoveryTemplate.archiveFileName,
      MachOBootObject.customStage1FileName,
      MachOBootObject.customStage2FileName,
      StubRecoveryPrefetch.fileName,
    ]

    func prepare(
      invocation: ClosedEngineInvocation,
      assets: PreparedInstallerAssets,
      restoreImage: URL,
      recoveryTemplate: URL?,
      stubOverride: StubOverrideChoice?,
      developerInstallMode: DeveloperInstallMode?,
      developerStubName: String?,
      developerStage1URL: URL?,
      developerStage2URL: URL?,
      stubRecoveryPrefetchURL: URL?,
      deferredPayloadStagingDirectory: URL?,
      in handoffDirectory: URL
    ) throws -> PreparedEngineHandoff {
      try validateBindings(invocation: invocation, assets: assets)
      try ensurePrivateDirectory(handoffDirectory)

      let artifactFileNames = [assets.metadata.artifact.fileName, assets.payload.artifact.fileName]
      guard Set(artifactFileNames).count == artifactFileNames.count,
        Set(artifactFileNames).isDisjoint(
          with: Self.reservedFileNames
        )
      else {
        throw ClosedEngineHandoffError.duplicateArtifactFileName
      }

      let identifier = UUID().uuidString.lowercased()
      let pending = handoffDirectory.appendingPathComponent(
        ".pending-handoff-\(identifier)",
        isDirectory: true
      )
      let package = handoffDirectory.appendingPathComponent(
        "handoff-\(identifier)",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: pending,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )
      var shouldRemovePending = true
      defer {
        if shouldRemovePending {
          try? FileManager.default.removeItem(at: pending)
        }
      }

      let metadataURL = pending.appendingPathComponent(
        assets.metadata.artifact.fileName
      )
      let payloadURL = pending.appendingPathComponent(
        assets.payload.artifact.fileName
      )
      let restoreImageURL = pending.appendingPathComponent(RestoreImageHelper.fileName)
      let restoreImageArtifact = try copyRestoreImage(restoreImage, to: restoreImageURL)
      let recoveryArtifact: EngineHandoffArtifact?
      if let recoveryTemplate {
        let bytes = try NativeRecoveryTemplate.archiveData(from: recoveryTemplate)
        let file = pending.appendingPathComponent(NativeRecoveryTemplate.archiveFileName)
        try bytes.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        recoveryArtifact = EngineHandoffArtifact(
          fileName: NativeRecoveryTemplate.archiveFileName,
          digest: "sha256:" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(),
          sizeBytes: UInt64(bytes.count))
      } else {
        recoveryArtifact = nil
      }
      let customStage1Artifact: EngineHandoffArtifact?
      if let developerStage1URL {
        let (machO, _) = try MachOBootObject.loadCustomStage1(at: developerStage1URL)
        let file = pending.appendingPathComponent(MachOBootObject.customStage1FileName)
        try machO.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        customStage1Artifact = EngineHandoffArtifact(
          fileName: MachOBootObject.customStage1FileName,
          digest: "sha256:" + SHA256.hash(data: machO).map { String(format: "%02x", $0) }.joined(),
          sizeBytes: UInt64(machO.count))
      } else {
        customStage1Artifact = nil
      }
      let customStage2Artifact: EngineHandoffArtifact?
      if let developerStage2URL {
        let stage2 = try MachOBootObject.loadCustomStage2(at: developerStage2URL)
        let file = pending.appendingPathComponent(MachOBootObject.customStage2FileName)
        try stage2.write(to: file, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: file.path)
        customStage2Artifact = EngineHandoffArtifact(
          fileName: MachOBootObject.customStage2FileName,
          digest: "sha256:" + SHA256.hash(data: stage2).map { String(format: "%02x", $0) }.joined(),
          sizeBytes: UInt64(stage2.count))
      } else {
        customStage2Artifact = nil
      }
      let stubRecoveryPrefetchArtifact: EngineHandoffArtifact?
      if stubOverride == nil, invocation.plan.candidateKind != "reinstall",
        let stubRecoveryPrefetchURL
      {
        stubRecoveryPrefetchArtifact = copyOptionalStubRecoveryPrefetch(
          stubRecoveryPrefetchURL,
          to: pending.appendingPathComponent(StubRecoveryPrefetch.fileName))
      } else {
        stubRecoveryPrefetchArtifact = nil
      }
      try copyVerified(assets.metadata, role: "metadata", to: metadataURL)
      let payloadSource: EngineHandoffPayloadSource?
      let canDeferPayload =
        deferredPayloadStagingDirectory != nil
        && invocation.pinnedInstaller.operation == "install"
        && ["free", "resize"].contains(invocation.plan.candidateKind)
        && !FileManager.default.fileExists(atPath: assets.payload.fileURL.path)
      if canDeferPayload, let stagingDirectory = deferredPayloadStagingDirectory {
        let stagedPartNames = try copyStagedPayloadParts(
          for: assets.payload.artifact,
          from: stagingDirectory,
          to: pending.appendingPathComponent("parts", isDirectory: true)
        )
        payloadSource = EngineHandoffPayloadSource(
          artifact: assets.payload.artifact,
          stagedParts: stagedPartNames
        )
      } else {
        try copyVerified(assets.payload, role: "payload", to: payloadURL)
        payloadSource = nil
      }

      let requestURL = pending.appendingPathComponent("request.json")
      let identityURL = pending.appendingPathComponent("identity.json")
      let manifestURL = pending.appendingPathComponent("manifest.json")
      try writePrivateJSON(
        EngineExecutionRequest(
          invocation: invocation, stubOverride: stubOverride,
          developerInstallMode: developerInstallMode, developerStubName: developerStubName),
        to: requestURL
      )
      try writePrivateJSON(
        EngineExecutionIdentity(invocation: invocation),
        to: identityURL
      )
      try writePrivateJSON(
        EngineHandoffManifest(
          invocation: invocation,
          assets: assets,
          restoreImage: restoreImageArtifact,
          recoveryTemplate: recoveryArtifact,
          customStage1: customStage1Artifact,
          customStage2: customStage2Artifact,
          stubRecoveryPrefetch: stubRecoveryPrefetchArtifact,
          payloadSource: payloadSource
        ),
        to: manifestURL
      )

      try FileManager.default.moveItem(at: pending, to: package)
      shouldRemovePending = false
      return PreparedEngineHandoff(
        packageURL: package,
        manifestURL: package.appendingPathComponent("manifest.json"),
        requestURL: package.appendingPathComponent("request.json"),
        identityURL: package.appendingPathComponent("identity.json"),
        metadataURL: package.appendingPathComponent(
          assets.metadata.artifact.fileName
        ),
        payloadURL: package.appendingPathComponent(
          assets.payload.artifact.fileName
        ),
        restoreImageURL: package.appendingPathComponent(RestoreImageHelper.fileName)
      )
    }

    /// A private, executable copy of the app's decoder and its record. The
    /// helper trusts it for its signature, not this digest, which only
    /// detects a change in transit.
    private func copyRestoreImage(
      _ source: URL,
      to destination: URL
    ) throws -> EngineHandoffArtifact {
      let sourceDescriptor = Darwin.open(
        source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard sourceDescriptor >= 0 else {
        throw ClosedEngineHandoffError.restoreImageUnavailable
      }
      defer { Darwin.close(sourceDescriptor) }
      var status = stat()
      guard fstat(sourceDescriptor, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_mode & 0o022 == 0,
        status.st_size > 0,
        UInt64(status.st_size) <= RestoreImageHelper.maximumBytes
      else {
        throw ClosedEngineHandoffError.unsafeArtifact("restore-image")
      }
      let destinationDescriptor = Darwin.open(
        destination.path,
        O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
        S_IRUSR | S_IXUSR
      )
      guard destinationDescriptor >= 0 else {
        throw ClosedEngineHandoffError.unsafeArtifact("restore-image")
      }
      defer { Darwin.close(destinationDescriptor) }
      let sourceHandle = FileHandle(fileDescriptor: sourceDescriptor, closeOnDealloc: false)
      let destinationHandle = FileHandle(
        fileDescriptor: destinationDescriptor,
        closeOnDealloc: false
      )
      var hasher = SHA256()
      var size: UInt64 = 0
      while let chunk = try sourceHandle.read(upToCount: 1_048_576), !chunk.isEmpty {
        size += UInt64(chunk.count)
        guard size <= RestoreImageHelper.maximumBytes else {
          throw ClosedEngineHandoffError.artifactSizeMismatch("restore-image")
        }
        try destinationHandle.write(contentsOf: chunk)
        hasher.update(data: chunk)
      }
      try destinationHandle.synchronize()
      guard size == UInt64(status.st_size) else {
        throw ClosedEngineHandoffError.artifactSizeMismatch("restore-image")
      }
      return EngineHandoffArtifact(
        fileName: RestoreImageHelper.fileName,
        digest: SHA256Digest.prefixedHex(hasher.finalize()),
        sizeBytes: size
      )
    }

    /// Clones or streams an optional app-prefetched recovery AEA into the
    /// handoff package. Because this is strictly an optimization (the helper
    /// re-anchors and cryptographically authenticates it or falls back to
    /// Apple's CDN), any I/O failure omits it instead of aborting handoff.
    private func copyOptionalStubRecoveryPrefetch(
      _ source: URL, to destination: URL
    ) -> EngineHandoffArtifact? {
      let fd = Darwin.open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { return nil }
      defer { Darwin.close(fd) }
      var status = stat()
      guard fstat(fd, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFREG,
        status.st_mode & 0o022 == 0,
        status.st_size > 0,
        UInt64(status.st_size) <= StubRecoveryPrefetch.maximumBytes
      else { return nil }
      let expectedSize = UInt64(status.st_size)
      if fclonefileat(fd, AT_FDCWD, destination.path, 0) == 0 {
        guard chmod(destination.path, S_IRUSR) == 0,
          let handle = try? FileHandle(forReadingFrom: destination)
        else {
          unlink(destination.path)
          return nil
        }
        defer { try? handle.close() }
        var hasher = SHA256()
        var size: UInt64 = 0
        while let chunk = try? handle.read(upToCount: 4 * 1_048_576), !chunk.isEmpty {
          size += UInt64(chunk.count)
          hasher.update(data: chunk)
        }
        guard size == expectedSize else {
          unlink(destination.path)
          return nil
        }
        return EngineHandoffArtifact(
          fileName: StubRecoveryPrefetch.fileName,
          digest: SHA256Digest.prefixedHex(hasher.finalize()),
          sizeBytes: size)
      }
      let out = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR)
      guard out >= 0 else { return nil }
      defer { Darwin.close(out) }
      let reader = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
      let writer = FileHandle(fileDescriptor: out, closeOnDealloc: false)
      var hasher = SHA256()
      var size: UInt64 = 0
      do {
        while let chunk = try reader.read(upToCount: 4 * 1_048_576), !chunk.isEmpty {
          size += UInt64(chunk.count)
          guard size <= expectedSize else {
            unlink(destination.path)
            return nil
          }
          try writer.write(contentsOf: chunk)
          hasher.update(data: chunk)
        }
        guard size == expectedSize else {
          unlink(destination.path)
          return nil
        }
        return EngineHandoffArtifact(
          fileName: StubRecoveryPrefetch.fileName,
          digest: SHA256Digest.prefixedHex(hasher.finalize()),
          sizeBytes: size)
      } catch {
        unlink(destination.path)
        return nil
      }
    }

    private func validateBindings(
      invocation: ClosedEngineInvocation,
      assets: PreparedInstallerAssets
    ) throws {
      guard invocation.catalogIdentity == assets.catalogIdentity,
        invocation.pinnedInstaller == assets.installer,
        invocation.plan.engineVersion == NativeExecutionIdentity.version,
        invocation.plan.engineDigest == NativeExecutionIdentity.digest,
        invocation.plan.engineDigest == assets.installer.engineDigest,
        invocation.plan.metadataDigest == assets.metadata.artifact.expectedDigest,
        invocation.plan.payloadDigest == assets.payload.artifact.expectedDigest,
        invocation.plan.repairManifestDigest == nil,
        let delivery = invocation.pinnedInstaller.delivery,
        delivery.metadata == assets.metadata.artifact,
        delivery.payload == assets.payload.artifact,
        invocation.pinnedInstaller.repairManifestDigest == nil,
        invocation.pinnedInstaller.operation == "install",
        ["free", "resize", "replace", "reinstall"].contains(invocation.plan.candidateKind)
      else {
        throw ClosedEngineHandoffError.assetBindingMismatch
      }
    }

    private func ensurePrivateDirectory(_ directory: URL) throws {
      var status = stat()
      guard lstat(directory.path, &status) == 0,
        (status.st_mode & S_IFMT) == S_IFDIR,
        status.st_mode & 0o077 == 0
      else {
        throw ClosedEngineHandoffError.unsafeHandoffDirectory
      }
    }

    private func copyVerified(
      _ staged: StagedInstallerArtifact,
      role: String,
      to destination: URL
    ) throws {
      let sourceDescriptor = Darwin.open(
        staged.fileURL.path,
        O_RDONLY | O_CLOEXEC | O_NOFOLLOW
      )
      guard sourceDescriptor >= 0 else {
        throw ClosedEngineHandoffError.unsafeArtifact(role)
      }
      defer { Darwin.close(sourceDescriptor) }

      var sourceStatus = stat()
      guard fstat(sourceDescriptor, &sourceStatus) == 0,
        (sourceStatus.st_mode & S_IFMT) == S_IFREG,
        sourceStatus.st_mode & 0o022 == 0,
        sourceStatus.st_size > 0,
        UInt64(sourceStatus.st_size) == staged.artifact.expectedSizeBytes
      else {
        throw ClosedEngineHandoffError.unsafeArtifact(role)
      }

      if fclonefileat(sourceDescriptor, AT_FDCWD, destination.path, 0) == 0 {
        guard chmod(destination.path, S_IRUSR) == 0 else {
          throw ClosedEngineHandoffError.unsafeArtifact(role)
        }
        let snapshot = try FileHandle(forReadingFrom: destination)
        defer { try? snapshot.close() }
        var hasher = SHA256()
        var size: UInt64 = 0
        while let chunk = try snapshot.read(upToCount: 4 * 1_048_576), !chunk.isEmpty {
          size += UInt64(chunk.count)
          hasher.update(data: chunk)
        }
        guard size == staged.artifact.expectedSizeBytes else {
          throw ClosedEngineHandoffError.artifactSizeMismatch(role)
        }
        guard SHA256Digest.prefixedHex(hasher.finalize()) == staged.artifact.expectedDigest else {
          throw ClosedEngineHandoffError.artifactDigestMismatch(role)
        }
        return
      }
      // Other filesystems retain the verified streaming-copy fallback.
      let destinationDescriptor = Darwin.open(
        destination.path,
        O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
        S_IRUSR
      )
      guard destinationDescriptor >= 0 else {
        throw ClosedEngineHandoffError.unsafeArtifact(role)
      }
      var destinationOpen = true
      defer {
        if destinationOpen {
          Darwin.close(destinationDescriptor)
        }
      }

      let sourceHandle = FileHandle(
        fileDescriptor: sourceDescriptor,
        closeOnDealloc: false
      )
      let destinationHandle = FileHandle(
        fileDescriptor: destinationDescriptor,
        closeOnDealloc: false
      )
      var hasher = SHA256()
      var size: UInt64 = 0
      while let chunk = try sourceHandle.read(upToCount: 1_048_576),
        !chunk.isEmpty
      {
        try destinationHandle.write(contentsOf: chunk)
        hasher.update(data: chunk)
        let (updatedSize, overflow) = size.addingReportingOverflow(
          UInt64(chunk.count)
        )
        guard !overflow else {
          throw ClosedEngineHandoffError.artifactSizeMismatch(role)
        }
        size = updatedSize
      }
      try destinationHandle.synchronize()
      try destinationHandle.close()
      destinationOpen = false

      guard size == staged.artifact.expectedSizeBytes else {
        throw ClosedEngineHandoffError.artifactSizeMismatch(role)
      }
      let digest = SHA256Digest.prefixedHex(hasher.finalize())
      guard digest == staged.artifact.expectedDigest else {
        throw ClosedEngineHandoffError.artifactDigestMismatch(role)
      }
    }

    private func copyStagedPayloadParts(
      for artifact: PinnedInstallerArtifact,
      from stagingDirectory: URL,
      to partsDirectory: URL
    ) throws -> [String] {
      guard !artifact.parts.isEmpty else { return [] }
      var stagedNames: [String] = []
      var createdDirectory = false
      for part in artifact.parts {
        let source = stagingDirectory.appendingPathComponent(part.fileName, isDirectory: false)
        let sourceFD = Darwin.open(source.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard sourceFD >= 0 else { continue }
        defer { Darwin.close(sourceFD) }
        var status = stat()
        guard fstat(sourceFD, &status) == 0,
          (status.st_mode & S_IFMT) == S_IFREG,
          status.st_mode & 0o022 == 0,
          status.st_size > 0,
          UInt64(status.st_size) == part.expectedSizeBytes
        else { continue }
        if !createdDirectory {
          try FileManager.default.createDirectory(
            at: partsDirectory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
          )
          createdDirectory = true
        }
        let destination = partsDirectory.appendingPathComponent(part.fileName, isDirectory: false)
        if fclonefileat(sourceFD, AT_FDCWD, destination.path, 0) == 0 {
          guard chmod(destination.path, S_IRUSR) == 0 else {
            unlink(destination.path)
            continue
          }
          stagedNames.append(part.fileName)
          continue
        }
        let destinationFD = Darwin.open(
          destination.path,
          O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC,
          S_IRUSR
        )
        guard destinationFD >= 0 else { continue }
        var destinationOpen = true
        defer {
          if destinationOpen { Darwin.close(destinationFD) }
        }
        let sourceHandle = FileHandle(fileDescriptor: sourceFD, closeOnDealloc: false)
        let destinationHandle = FileHandle(fileDescriptor: destinationFD, closeOnDealloc: false)
        var copied: UInt64 = 0
        var copyFailed = false
        while true {
          do {
            guard let chunk = try sourceHandle.read(upToCount: 4 * 1_048_576), !chunk.isEmpty
            else { break }
            try destinationHandle.write(contentsOf: chunk)
            copied &+= UInt64(chunk.count)
          } catch {
            copyFailed = true
            break
          }
        }
        if !copyFailed, copied == part.expectedSizeBytes,
          (try? destinationHandle.synchronize()) != nil
        {
          try? destinationHandle.close()
          destinationOpen = false
          stagedNames.append(part.fileName)
        } else {
          try? destinationHandle.close()
          destinationOpen = false
          unlink(destination.path)
        }
      }
      return stagedNames
    }

    private func writePrivateJSON<T: Encodable>(
      _ value: T,
      to destination: URL
    ) throws {
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      let data = try encoder.encode(value)
      try data.write(to: destination, options: .withoutOverwriting)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o400],
        ofItemAtPath: destination.path
      )
    }
  }

  private struct EngineExecutionRequest: Encodable {
    let format = 1
    let operation: String
    let planDigest: String
    let deviceIdentifier: String
    let storeIdentifier: String
    let layoutDigest: String
    let candidateKind: String
    let sourceIdentifier: String
    let offsetBytes: UInt64
    let lengthBytes: UInt64
    let engineVersion: String
    let requiredHumanSteps: [String]
    /// Present only for a fresh installation with a developer stub pick, so
    /// every other request keeps its exact keys.
    let stubOverride: StubOverrideChoice?
    let developerInstallMode: DeveloperInstallMode?
    let developerStubName: String?

    init(
      invocation: ClosedEngineInvocation, stubOverride: StubOverrideChoice?,
      developerInstallMode: DeveloperInstallMode? = nil, developerStubName: String? = nil
    ) {
      let plan = invocation.plan
      operation =
        plan.candidateKind == "reinstall"
        ? ImportedInstallationIntent.reinstallOperation : invocation.pinnedInstaller.operation
      planDigest = plan.planDigest
      deviceIdentifier = plan.deviceIdentifier
      storeIdentifier = plan.storeIdentifier
      layoutDigest = plan.layoutDigest
      candidateKind = plan.candidateKind
      sourceIdentifier = plan.sourceIdentifier
      offsetBytes = plan.offsetBytes
      lengthBytes = plan.lengthBytes
      engineVersion = plan.engineVersion
      requiredHumanSteps = plan.requiredHumanSteps
      self.stubOverride = operation == "install" ? stubOverride : nil
      self.developerInstallMode = operation == "install" ? developerInstallMode : nil
      self.developerStubName = operation == "install" ? developerStubName : nil
    }

    enum CodingKeys: String, CodingKey {
      case format
      case operation
      case planDigest = "plan_digest"
      case deviceIdentifier = "device_identifier"
      case storeIdentifier = "store_identifier"
      case layoutDigest = "layout_digest"
      case candidateKind = "candidate_kind"
      case sourceIdentifier = "source_identifier"
      case offsetBytes = "offset_bytes"
      case lengthBytes = "length_bytes"
      case engineVersion = "engine_version"
      case requiredHumanSteps = "required_human_steps"
      case stubOverride = "stub_override"
      case developerInstallMode = "developer_install_mode"
      case developerStubName = "developer_stub_name"
    }
  }

  private struct EngineExecutionIdentity: Encodable {
    let format = 1
    let bindingDigest: String
    let trustRootFingerprint: String
    let catalogSequence: UInt64
    let catalogPayloadDigest: String
    let planDigest: String
    let engineDigest: String
    let metadataDigest: String
    let payloadDigest: String
    let repairManifestDigest: String?

    init(invocation: ClosedEngineInvocation) {
      bindingDigest = invocation.candidateIdentity.bindingDigest
      trustRootFingerprint = invocation.candidateIdentity.trustRootFingerprint
      catalogSequence = invocation.catalogIdentity.sequence
      catalogPayloadDigest = invocation.catalogIdentity.payloadDigest
      planDigest = invocation.plan.planDigest
      engineDigest = invocation.plan.engineDigest
      metadataDigest = invocation.plan.metadataDigest
      payloadDigest = invocation.plan.payloadDigest
      repairManifestDigest = invocation.plan.repairManifestDigest
    }

    enum CodingKeys: String, CodingKey {
      case format
      case bindingDigest = "binding_digest"
      case trustRootFingerprint = "trust_root_fingerprint"
      case catalogSequence = "catalog_sequence"
      case catalogPayloadDigest = "catalog_payload_digest"
      case planDigest = "plan_digest"
      case engineDigest = "engine_digest"
      case metadataDigest = "metadata_digest"
      case payloadDigest = "payload_digest"
      case repairManifestDigest = "repair_manifest_digest"
    }
  }

  /// Format 2: the helper runs its built-in native engine, so the package
  /// carries no engine archive.
  private struct EngineHandoffManifest: Encodable {
    let format = 2
    let bindingDigest: String
    let requestFile = "request.json"
    let identityFile = "identity.json"
    let metadata: EngineHandoffArtifact
    let payload: EngineHandoffArtifact
    let restoreImage: EngineHandoffArtifact
    let recoveryTemplate: EngineHandoffArtifact?
    let customStage1: EngineHandoffArtifact?
    let customStage2: EngineHandoffArtifact?
    let stubRecoveryPrefetch: EngineHandoffArtifact?
    let payloadSource: EngineHandoffPayloadSource?

    init(
      invocation: ClosedEngineInvocation,
      assets: PreparedInstallerAssets,
      restoreImage: EngineHandoffArtifact,
      recoveryTemplate: EngineHandoffArtifact?,
      customStage1: EngineHandoffArtifact? = nil,
      customStage2: EngineHandoffArtifact? = nil,
      stubRecoveryPrefetch: EngineHandoffArtifact? = nil,
      payloadSource: EngineHandoffPayloadSource? = nil
    ) {
      bindingDigest = invocation.candidateIdentity.bindingDigest
      metadata = EngineHandoffArtifact(staged: assets.metadata)
      payload = EngineHandoffArtifact(staged: assets.payload)
      self.restoreImage = restoreImage
      self.recoveryTemplate = recoveryTemplate
      self.customStage1 = customStage1
      self.customStage2 = customStage2
      self.stubRecoveryPrefetch = stubRecoveryPrefetch
      self.payloadSource = payloadSource
    }

    enum CodingKeys: String, CodingKey {
      case format
      case bindingDigest = "binding_digest"
      case requestFile = "request_file"
      case identityFile = "identity_file"
      case metadata
      case payload
      case restoreImage = "restore_image"
      case recoveryTemplate = "recovery_template"
      case customStage1 = "custom_stage1"
      case customStage2 = "custom_stage2"
      case stubRecoveryPrefetch = "stub_recovery_prefetch"
      case payloadSource = "payload_source"
    }
  }

  private struct EngineHandoffPayloadSource: Encodable {
    let sourceURL: String
    let parts: [EngineHandoffPayloadPart]
    let stagedParts: [String]

    init(artifact: PinnedInstallerArtifact, stagedParts: [String]) {
      sourceURL = artifact.sourceURL.absoluteString
      parts = artifact.parts.map(EngineHandoffPayloadPart.init)
      self.stagedParts = stagedParts
    }

    enum CodingKeys: String, CodingKey {
      case sourceURL = "source_url"
      case parts
      case stagedParts = "staged_parts"
    }
  }

  private struct EngineHandoffPayloadPart: Encodable {
    let sourceURL: String
    let fileName: String
    let digest: String
    let sizeBytes: UInt64

    init(_ part: PinnedArtifactPart) {
      sourceURL = part.sourceURL.absoluteString
      fileName = part.fileName
      digest = part.expectedDigest
      sizeBytes = part.expectedSizeBytes
    }

    enum CodingKeys: String, CodingKey {
      case sourceURL = "source_url"
      case fileName = "file_name"
      case digest
      case sizeBytes = "size_bytes"
    }
  }

  private struct EngineHandoffArtifact: Encodable {
    let fileName: String
    let digest: String
    let sizeBytes: UInt64

    init(staged: StagedInstallerArtifact) {
      fileName = staged.artifact.fileName
      digest = staged.artifact.expectedDigest
      sizeBytes = staged.artifact.expectedSizeBytes
    }

    init(fileName: String, digest: String, sizeBytes: UInt64) {
      self.fileName = fileName
      self.digest = digest
      self.sizeBytes = sizeBytes
    }

    enum CodingKeys: String, CodingKey {
      case fileName = "file_name"
      case digest
      case sizeBytes = "size_bytes"
    }
  }
#endif
