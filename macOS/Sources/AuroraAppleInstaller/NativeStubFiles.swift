#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation
  import IOKit

  protocol NativeStubFilesExecuting: Sendable {
    var firmwarePlan: NativeStubFilePlan? { get }
    /// Refuses, before the first disk change, a stage macOS lacks the free
    /// space for. Throws `MacOSFreeSpaceShortfall` with the stage's needs.
    func requireStagingSpace(journal: URL) throws
    /// Same pre-disk-change check plus additional headroom required on the
    /// staging volume (for example, a deferred payload downloading in parallel).
    func requireStagingSpace(journal: URL, additionalBytes: UInt64) throws
    /// Refuses, before the first disk change, a stub too small for the padded
    /// Stage 1 Recovery enrolls there.
    func requireRoom(forExpandedStage1 bytes: UInt64) throws
    /// Best-effort warming of restore-image ranges into `NativeStubRestoreCache`
    /// while post-resize APFS volume creation runs. Never writes to target volumes.
    func warmCache(journal: URL) async
    func prepare(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap) async throws
  }
  extension NativeStubFilesExecuting {
    var firmwarePlan: NativeStubFilePlan? { nil }
    func requireStagingSpace(journal: URL) throws {}
    func requireStagingSpace(journal: URL, additionalBytes: UInt64) throws {
      try requireStagingSpace(journal: journal)
    }
    func requireRoom(forExpandedStage1 bytes: UInt64) throws {}
    func warmCache(journal _: URL) async {}
  }

  /// Cryptographically anchors an app-prefetched Apple Encrypted Archive
  /// (`AEA1`) against Apple's HTTPS CDN before the root helper passes it to
  /// `aurora-stub-decoder`.
  ///
  /// The AEA1 prefix (`"AEA1"`, profile 1, auth-data length, auth-data
  /// carrying Apple's FCS key URL & wrapped key, 32-byte salt, and 112-byte
  /// root header carrying `cluster_0`'s expected HMAC) commits via HMAC-SHA256
  /// to every cluster and segment in the archive. Fetching that small prefix
  /// directly from Apple's CDN inside the root helper and requiring an exact
  /// byte-for-byte match ensures no unprivileged process can forge, downgrade,
  /// or tamper with a single bit of the prefetched recovery image.
  enum NativeStubAEAAnchor {
    static let fixedPrefixOverhead = 12 + 32 + 112
    static let maximumAuthDataBytes = (1 << 20) - fixedPrefixOverhead

    static func readAuthenticatedPrefix(
      of member: IPSWArchiveMember, from archive: IPSWArchive
    ) async throws -> Data? {
      guard member.sizeBytes >= fixedPrefixOverhead else { return nil }
      let header = try await archive.readPrefix(member, maximumBytes: 12)
      guard header.count == 12,
        header.prefix(4) == Data("AEA1".utf8),
        littleUInt32(header, at: 4) == 1
      else { return nil }
      let authLength = Int(littleUInt32(header, at: 8))
      guard authLength > 0, authLength <= maximumAuthDataBytes,
        fixedPrefixOverhead + authLength <= member.sizeBytes
      else { return nil }
      let prefixLength = fixedPrefixOverhead + authLength
      let prefix = try await archive.readPrefix(member, maximumBytes: prefixLength)
      guard prefix.count == prefixLength else { return nil }
      return prefix
    }

    static func matches(
      prefetchedURL: URL, owner: uid_t, expectedSize: Int, authenticatedPrefix: Data
    ) -> Bool {
      let fd = open(prefetchedURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard fd >= 0 else { return false }
      defer { close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0,
        (info.st_mode & S_IFMT) == S_IFREG,
        info.st_uid == owner,
        (info.st_mode & 0o022) == 0,
        info.st_nlink == 1,
        info.st_size == expectedSize,
        expectedSize >= authenticatedPrefix.count
      else { return false }
      var buffer = Data(count: authenticatedPrefix.count)
      var cursor = 0
      let ok = buffer.withUnsafeMutableBytes { raw -> Bool in
        guard let base = raw.baseAddress else { return false }
        while cursor < authenticatedPrefix.count {
          let n = pread(
            fd, base.advanced(by: cursor), authenticatedPrefix.count - cursor, off_t(cursor))
          if n < 0 && errno == EINTR { continue }
          guard n > 0 else { return false }
          cursor += n
        }
        return true
      }
      return ok && buffer == authenticatedPrefix
    }

    static func cloneForDecode(
      from prefetchedURL: URL, to inputURL: URL, owner: uid_t, expectedSize: Int
    ) throws -> NativeStubFileIdentity? {
      let source = open(prefetchedURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
      guard source >= 0 else { return nil }
      defer { close(source) }
      var info = stat()
      guard fstat(source, &info) == 0,
        (info.st_mode & S_IFMT) == S_IFREG,
        info.st_uid == owner,
        (info.st_mode & 0o022) == 0,
        info.st_nlink == 1,
        info.st_size == expectedSize
      else { return nil }
      _ = unlink(inputURL.path)
      if fclonefileat(
        source, AT_FDCWD, inputURL.path, UInt32(CLONE_NOFOLLOW | CLONE_NOOWNERCOPY)) == 0
      {
        let fd = open(inputURL.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard fd >= 0 else {
          _ = unlink(inputURL.path)
          return nil
        }
        defer { close(fd) }
        guard fchflags(fd, 0) == 0, fchmod(fd, 0o600) == 0 else {
          _ = unlink(inputURL.path)
          return nil
        }
        let identity = try NativeStubFileStore.identity(
          fd, owner: owner, maximum: expectedSize)
        guard identity.bytes == expectedSize else {
          _ = unlink(inputURL.path)
          return nil
        }
        return identity
      }
      return nil
    }

    private static func littleUInt32(_ data: Data, at offset: Int) -> UInt32 {
      UInt32(data[offset])
        | (UInt32(data[offset + 1]) << 8)
        | (UInt32(data[offset + 2]) << 16)
        | (UInt32(data[offset + 3]) << 24)
    }
  }

  /// Room on the stub for what Recovery adds after the restore. The padded file is
  /// sparse, but kmutil reads and compresses all of it, so its whole size counts.
  enum NativeEnrollmentSpace {
    /// The Recovery app and the installation data kept beside it.
    static let recoveryDataBytes: UInt64 = 512 << 20

    static func require(stubBytes: UInt64, restoredBytes: UInt64, expandedStage1: UInt64) throws {
      let (kept, overflowed) = restoredBytes.addingReportingOverflow(recoveryDataBytes)
      let (needed, overflow) = kept.addingReportingOverflow(expandedStage1)
      guard !overflowed, !overflow, needed <= stubBytes else {
        throw NativeStubFileError.noRoomForStage1(
          requiredBytes: overflowed || overflow ? .max : needed, stubBytes: stubBytes)
      }
    }
  }

  protocol NativeStubFilesPreparing: Sendable {
    func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
      any NativeStubFilesExecuting
    )?
  }

  struct NativeStubFilePlatform: Sendable {
    var environment: NativeHandoffEnvironment
    var boardID: @Sendable () throws -> UInt64
    var configureSystem: @Sendable (URL) throws -> Void
    var protectAdmin: @Sendable (URL) throws -> Void
    var decode: @Sendable (URL, String, URL, URL, FileHandle) async throws -> Void

    static var live: Self {
      Self(
        environment: .live,
        boardID: {
          let entry = IORegistryEntryFromPath(kIOMainPortDefault, "IODeviceTree:/chosen")
          guard entry != 0 else { throw NativeStubFileError.invalidPlan }
          defer { IOObjectRelease(entry) }
          guard
            let bytes = IORegistryEntryCreateCFProperty(
              entry, "board-id" as CFString,
              kCFAllocatorDefault, 0)?.takeRetainedValue() as? Data, [4, 8].contains(bytes.count)
          else { throw NativeStubFileError.invalidPlan }
          return bytes.enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * $1.offset) }
        },
        configureSystem: { root in
          var flags = Data(repeating: 0, count: 32)
          flags[8] = 4
          let descriptor = open(root.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard descriptor >= 0 else { throw NativeStubFileError.unsafeFile }
          defer { close(descriptor) }
          guard
            flags.withUnsafeBytes({
              fsetxattr(descriptor, "com.apple.FinderInfo", $0.baseAddress, flags.count, 0, 0)
            }) == 0
          else { throw NativeStubFileError.writeFailed }
          var command: Int32 = 1
          guard fsctl(root.path, 0xc004_4a57, &command, 0) == 0 else {
            throw NativeStubFileError.writeFailed
          }
        },
        protectAdmin: { url in
          let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
          guard descriptor >= 0 else { throw NativeStubFileError.unsafeFile }
          defer { close(descriptor) }
          guard fchflags(descriptor, UInt32(SF_IMMUTABLE)) == 0 else {
            throw NativeStubFileError.writeFailed
          }
        },
        decode: { input, digest, output, executable, lease in
          let task = Task.detached {
            try NativeStubDecoder.run(
              executable: executable, input: input, digest: digest, output: output, lease: lease)
          }
          try await withTaskCancellationHandler {
            try await task.value
          } onCancel: {
            task.cancel()
          }
        })
    }
  }

  struct NativeStubFilesPreparer: NativeStubFilesPreparing {
    let owner: uid_t
    let platform: NativeStubFilePlatform
    let facts: @Sendable () throws -> NativeFirmwareSelection.Facts

    init(
      owner: uid_t = 0, platform: NativeStubFilePlatform = .live,
      facts: @escaping @Sendable () throws -> NativeFirmwareSelection.Facts = { try .live() }
    ) {
      self.owner = owner
      self.platform = platform
      self.facts = facts
    }

    func preflight(_ package: ImportedEngineHandoffPackage) async throws -> (
      any NativeStubFilesExecuting
    )? {
      guard package.installationIntent == .fresh else { return nil }
      let approved = try EngineHandoffPackageImporter().executionPlan(package, owner: owner)
      let files = try NativeHandoffFileTree(package.packageURL, protected: true, owner: owner)
      let metadata = try files.read(package.metadataURL.lastPathComponent, maximum: 65536)
      guard SHA256Digest(hashing: metadata).rawValue == approved.metadataDigest else {
        throw NativeStubFileError.invalidPlan
      }
      let facts = try facts()
      let firmware = try NativeFirmwareSelection.choose(
        deviceIdentifier: package.deviceIdentifier,
        facts: facts, metadata: NativeInstallationMetadata(data: metadata),
        policy: NativeInspectionPolicy.sealed(), stubOverride: package.stubOverride)
      // A restore image or a full update archive. The plan also requires the
      // archive to have the layout its URL names.
      guard NativeRestoreSourceLayout(sourceURL: firmware.sourceURL) != nil else {
        throw NativeFirmwareSelectionError.invalidSource
      }
      let source = try await FullInstallerArchive.stubSource(firmware.sourceURL)
      let identity = try NativeStubRestoreCache.identity(
        url: firmware.sourceURL, bytes: source.sizeBytes)
      let directory = package.packageURL.deletingLastPathComponent()
      let cache = NativeStubRestoreCache.root(in: directory, identity: identity)
      NativeStubRestoreCache.prune(
        in: directory, current: cache, selectable: NativeStubRestoreCache.selectableSources(),
        owner: owner)
      let reader = try NativeStubRestoreCache(
        source: source, root: cache, owner: owner, identity: identity)
      let boardID = try platform.boardID()
      let plan: NativeStubFilePlan
      do {
        let archive = try await IPSWArchive.open(reader)
        plan = try await NativeStubFilePlan(
          archive: archive, source: firmware,
          deviceClass: String(package.deviceIdentifier.dropFirst(6)) + "ap",
          boardID: boardID, chipID: facts.hardware.chipID)
      } catch let shortfall as MacOSFreeSpaceShortfall {
        // The cache refused a planning read. Name what the whole stage needs,
        // worked out from the image without caching, not that read's floor.
        guard
          let whole = try? await NativeStubStagingRequirement.estimate(
            source: source, firmware: firmware, deviceIdentifier: package.deviceIdentifier,
            boardID: boardID, chipID: facts.hardware.chipID)
        else { throw shortfall }
        throw MacOSFreeSpaceShortfall(
          requiredBytes: max(whole.requiredFreeBytes, shortfall.requiredBytes),
          availableBytes: shortfall.availableBytes)
      }
      // What earlier attempts already cached for this image is on disk.
      let cached = try await reader.cachedBytes(
        overlapping: NativeStubStagingRequirement.spans(plan.readMembers))
      let staging = NativeStubStagingRequirement(
        plan: plan, decoded: try await NativeStubStagingRequirement.decodedMembers(of: plan),
        includingPlanningReads: false
      ).remaining(cachedBytes: cached)
      return NativeStubFilesExecution(
        package: package, approved: approved,
        plan: plan, owner: owner, platform: platform, cache: reader, staging: staging,
        stagingCachedBytes: cached)
    }
  }

  struct NativeStubFilesExecution: NativeStubFilesExecuting {
    struct Installed: Codable, Equatable, Sendable {
      let role: String
      let path: String
      let installerDataName: String?
      let identity: NativeStubFileIdentity
    }
    let package: ImportedEngineHandoffPackage
    let approved: ValidatedEnginePlan
    let plan: NativeStubFilePlan
    let owner: uid_t
    let platform: NativeStubFilePlatform
    let cache: NativeStubRestoreCache?
    /// What the stage still needs free on macOS, from this plan's members.
    var staging: NativeStubStagingRequirement? = nil
    /// What the cache held for those members when `staging` was counted.
    var stagingCachedBytes: UInt64 = 0
    var freeBytes: @Sendable (URL) -> UInt64? = { NativeStubRestoreCache.freeBytes($0) }
    var firmwarePlan: NativeStubFilePlan? { plan }

    /// The free bytes the stage needs now, or nil once it completed.
    static func stagingFreeBytes(_ stage: UInt64, checkpoints: [String], pendingShrink: UInt64)
      -> UInt64?
    {
      if checkpoints.contains("stub-and-esp-installed") { return nil }
      let (sum, overflow) = stage.addingReportingOverflow(pendingShrink)
      return overflow ? .max : sum
    }

    /// The part of a macOS resize not yet done, read from the partition map:
    /// the macOS container still covering the new partition's extent.
    static func pendingShrinkBytes(
      kind: String, source: RemovalPartition?, macOSStoreUUID: String, offsetBytes: UInt64,
      lengthBytes: UInt64
    ) -> UInt64 {
      guard kind == "resize", let source, source.uuid == macOSStoreUUID,
        source.end > offsetBytes
      else { return 0 }
      return min(lengthBytes, source.end - offsetBytes)
    }

    func requireRoom(forExpandedStage1 bytes: UInt64) throws {
      try NativeEnrollmentSpace.require(
        stubBytes: plan.source.stubBytes, restoredBytes: plan.estimatedStubBytes,
        expandedStage1: bytes)
    }

    func requireStagingSpace(journal: URL) throws {
      try requireStagingSpace(journal: journal, additionalBytes: 0)
    }

    func requireStagingSpace(journal: URL, additionalBytes: UInt64) throws {
      var baseRequired: UInt64 = 0
      if let staging {
        let file = try NativeInstallJournalFile(url: journal, package: package, owner: owner)
        let saved = try file.readJournal()
        let checkpoints =
          saved.isEmpty
          ? []
          : try AppleInstallerTrustCore().validateEngineTranscript(saved).checkpoints.map(
            \.identifier)
        var pending: UInt64 = 0
        if approved.candidateKind == "resize" {
          let snapshot = try platform.environment.snapshot()
          pending = Self.pendingShrinkBytes(
            kind: approved.candidateKind,
            source: snapshot.partitions.first { $0.identifier == approved.sourceIdentifier },
            macOSStoreUUID: snapshot.macOSStoreUUID, offsetBytes: approved.offsetBytes,
            lengthBytes: approved.lengthBytes)
        }
        baseRequired =
          Self.stagingFreeBytes(
            staging.requiredFreeBytes, checkpoints: checkpoints, pendingShrink: pending) ?? 0
      }
      let (required, overflow) = baseRequired.addingReportingOverflow(additionalBytes)
      let totalRequired = overflow ? UInt64.max : required
      guard totalRequired > 0 else { return }
      guard let free = freeBytes(package.packageURL.deletingLastPathComponent()) else {
        throw NativeStubFileError.freeSpaceUnavailable
      }
      guard free >= totalRequired else {
        throw MacOSFreeSpaceShortfall(requiredBytes: totalRequired, availableBytes: free)
      }
    }

    func warmCache(journal: URL) async {
      guard cache != nil else { return }
      if let file = try? NativeInstallJournalFile(url: journal, package: package, owner: owner),
        let saved = try? file.readJournal(), !saved.isEmpty,
        let transcript = try? AppleInstallerTrustCore().validateEngineTranscript(saved),
        transcript.checkpoints.contains(where: { $0.identifier == "stub-and-esp-installed" })
      {
        return
      }
      let members = plan.readMembers
      guard !members.isEmpty else { return }
      let archive = plan.archive
      let maxConcurrency = 4
      await InstallerPerformance.measuring("stub_cache_warm") {
        await withTaskGroup(of: Bool.self) { group in
          var next = 0
          func submit(_ member: IPSWArchiveMember) {
            group.addTask {
              do {
                try Task.checkCancellation()
                try await archive.prefetch(member)
                return true
              } catch is MacOSFreeSpaceShortfall {
                return false
              } catch {
                return !Task.isCancelled
              }
            }
          }
          while next < min(maxConcurrency, members.count) {
            submit(members[next])
            next += 1
          }
          while let keepGoing = await group.next() {
            guard keepGoing, !Task.isCancelled else {
              group.cancelAll()
              break
            }
            if next < members.count {
              submit(members[next])
              next += 1
            }
          }
        }
      }
    }

    func prepare(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap
    ) async throws {
      do {
        try await populate(
          journal: journal, authorization: authorization, sourceBootstrap: sourceBootstrap)
      } catch let shortfall as MacOSFreeSpaceShortfall {
        throw try await stillNeeded(after: shortfall)
      }
    }

    /// A floor reached mid-stage names one read's need; report what the
    /// rest of the stage needs, decode included, when that is more.
    private func stillNeeded(after shortfall: MacOSFreeSpaceShortfall) async throws
      -> MacOSFreeSpaceShortfall
    {
      guard let staging else { return shortfall }
      let spans = NativeStubStagingRequirement.spans(plan.readMembers)
      let cached = try await cache?.cachedBytes(overlapping: spans) ?? 0
      let rest = staging.remaining(
        cachedBytes: cached - min(cached, stagingCachedBytes)
      ).requiredFreeBytes
      return MacOSFreeSpaceShortfall(
        requiredBytes: max(rest, shortfall.requiredBytes), availableBytes: shortfall.availableBytes)
    }

    private func populate(
      journal: URL, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap
    ) async throws {
      let file = try NativeInstallJournalFile(url: journal, package: package, owner: owner)
      let transcript = try AppleInstallerTrustCore().validateEngineTranscript(file.readJournal())
      guard transcript.plan == approved else { throw NativeStubFileError.invalidPlan }
      // Later stages legitimately rename the version marker and finalize the
      // Recovery launch files. Their existing checkpoint validator owns retry.
      if transcript.checkpoints.contains(where: { $0.identifier == "stub-and-esp-installed" }) {
        return
      }
      guard transcript.checkpoints.map(\.identifier) == ["apfs-target-prepared"],
        try file.diskPreparationCanResume()
      else { throw NativeStubFileError.invalidPlan }
      let targetBytes = try file.readEvidence("apfs-target-prepared")
      guard transcript.checkpoints[0].evidenceDigest == SHA256Digest(hashing: targetBytes).rawValue
      else {
        throw NativeStubFileError.invalidPlan
      }
      let target = try NativeAPFSTargetEvidence.read(targetBytes)
      let snapshot = try platform.environment.snapshot()
      guard target.planDigest == approved.planDigest, target.offsetBytes == approved.offsetBytes,
        target.sizeBytes <= approved.lengthBytes, snapshot.disk == approved.storeIdentifier,
        let partition = snapshot.partitions.first(where: {
          $0.uuid == target.uuid && $0.identifier == target.partitionIdentifier
            && $0.offset == target.offsetBytes
            && $0.size == target.sizeBytes && $0.type == "Apple_APFS"
        })
      else { throw NativeStubFileError.invalidPlan }
      let volumes = try NativeStubVolumes.read(
        file.readEvidence(NativeStubVolumes.evidenceIdentifier))
      try volumes.validate(plan: approved.planDigest, target: partition, snapshot: snapshot)
      // The owner is resolved from this pass's layout, which is read again
      // right after.
      guard
        try NativeSourceOwnerAdmission(environment: platform.environment).check(
          package: package, authorization: authorization, layout: snapshot) == sourceBootstrap,
        // Read from diskutil: the stub's files are written next.
        NativeUpdateVolumeAdmission.matches(
          try DiskLayoutCache.fresh { try platform.environment.snapshot() }, recorded: snapshot,
          stubStoreUUID: target.uuid)
      else { throw NativeHandoffValidationError.invalidOwner }
      let mounts = NativeHandoffMounts(platform.environment)
      let liveVolumes = snapshot.containers.first(where: { $0.storeUUID == target.uuid })!.volumes
      let group = liveVolumes.first(where: { $0.roles == ["System"] })!.group!
      var roots = [String: URL]()
      var stores = [String: NativeStubFileStore]()
      for role in ["System", "Data", "Preboot", "Recovery"] {
        let volume = liveVolumes.first { $0.roles == [role] }!
        let browsable = role == "System" || role == "Data"
        let root = try mounts.mounted(
          volume.identifier, uuid: volume.uuid, writable: true, browsable: browsable)
        let tree = try NativeHandoffFileTree(
          root, protected: true, owner: owner,
          volumeRoot: true, volumeDevice: volume.identifier,
          verifyMount: platform.environment.verifyMount)
        roots[role] = root
        stores[role] = NativeStubFileStore(tree: tree, owner: owner, namespace: approved.planDigest)
      }
      let sourceNames = Set(plan.copies.map(\.member) + [plan.recoveryMember.name])
      let sourceMembers = plan.archive.members.filter { sourceNames.contains($0.name) }.sorted {
        $0.name < $1.name
      }
      .map {
        [
          "name": $0.name, "bytes": $0.sizeBytes, "compressed": $0.compressedSize,
          "crc32": $0.crc32,
        ] as [String: Any]
      }
      let binding = try JSONSerialization.data(
        withJSONObject: [
          "plan": approved.planDigest, "partition": target.uuid, "container": volumes.containerUUID,
          "group": group, "source": plan.source.sourceURL.absoluteString,
          "manifest": NativeStubFileStore.hash(plan.manifest), "firmware": plan.source.version,
          "members": sourceMembers,
          "bootstrap": sourceBootstrap.configuration,
        ], options: [.sortedKeys, .withoutEscapingSlashes])
      try file.publishEvidence(binding, identifier: "native-stub-file-binding")
      let members = Dictionary(uniqueKeysWithValues: plan.archive.members.map { ($0.name, $0) })
      var installed = [Installed]()

      func fullPath(_ role: String, _ path: String) -> String {
        Self.fullPath(role, path, group: group)
      }
      func copy(
        _ role: String, _ path: String, dataName: String? = nil, linkTarget: String? = nil,
        produce: (NativeStubFileStore, String) async throws -> NativeStubFileIdentity
      ) async throws {
        let saved = try await installEntry(
          index: installed.count, role: role, path: path, group: group, stores: stores, file: file,
          dataName: dataName, linkTarget: linkTarget, produce: produce)
        installed.append(saved)
      }

      try stores["Data"]!.tree.createDirectory("private/var/db/dslocal")
      try stores["System"]!.tree.createDirectory("Finish Installation.app/Contents/Resources")
      let immutableStores = stores
      let immutableRoots = roots
      let recoveryIndex = plan.copies.count + 2
      enum StubParallelStage: Sendable {
        case copies([Installed], Data)
        case recovery(Installed)
      }
      var copiedRecords: [Installed]?
      var adminBytes: Data?
      var recoveryRecord: Installed?
      try await withThrowingTaskGroup(of: StubParallelStage.self) { taskGroup in
        taskGroup.addTask {
          let (records, ownerMetadata) = try await self.populateSmallStubEntries(
            members: members, group: group, stores: immutableStores, roots: immutableRoots,
            file: file, snapshot: snapshot, mounts: mounts, authorization: authorization,
            sourceBootstrap: sourceBootstrap)
          return .copies(records, ownerMetadata)
        }
        taskGroup.addTask {
          let record = try await self.restoreEntry(
            self.plan.recoveryMember, index: recoveryIndex, role: "Recovery",
            path: "usr/standalone/firmware/arm64eBaseSystem.dmg", compressed: true, group: group,
            stores: immutableStores, file: file)
          return .recovery(record)
        }
        do {
          while let part = try await taskGroup.next() {
            switch part {
            case .copies(let records, let ownerMetadata):
              copiedRecords = records
              adminBytes = ownerMetadata
            case .recovery(let record):
              recoveryRecord = record
            }
          }
        } catch {
          taskGroup.cancelAll()
          throw error
        }
      }
      guard let copiedRecords, copiedRecords.count == recoveryIndex, let adminBytes,
        let recoveryRecord
      else { throw NativeStubFileError.writeFailed }
      installed = copiedRecords
      installed.append(recoveryRecord)
      let admin = adminBytes
      guard
        let users = try PropertyListSerialization.propertyList(from: admin, format: nil)
          as? [String: [String: Any]]
      else { throw NativeHandoffValidationError.invalidOwner }
      try await copy(
        "System", "System/Library/CoreServices/SystemVersion.plist", dataName: "SystemVersion.plist"
      ) {
        try await $0.data(plan.systemVersion, at: $1)
      }
      let launcher =
        "#!/bin/sh\nset -eu\nresources=$(CDPATH= cd -- \"$(dirname -- \"$0\")\" && pwd)\n"
        + "exec \"$resources/../../../\(InstallerProductIdentity.recoveryAppBundleName)/\(PublishedContractNames.recoveryExecutablePath)\" \"$@\"\n"
      try await copy("System", "Finish Installation.app/Contents/Resources/step2.sh") {
        try await $0.data(Data(launcher.utf8), at: $1, mode: 0o755)
      }
      let marker = try PropertyListSerialization.data(
        fromPropertyList: [
          "AppName": InstallerProductIdentity.recoveryAppBundleName,
          "ProductBuildVersion": "00A191", "ProductVersion": "12.1",
        ],
        format: .xml, options: 0)
      try await copy("System", ".IAPhysicalMedia") { try await $0.data(marker, at: $1) }
      try platform.configureSystem(roots["System"]!)
      guard let metadata = try JSONSerialization.jsonObject(with: plan.stubInfo) as? [String: Any]
      else { throw NativeStubFileError.invalidPlan }
      var info = metadata
      info["vgid"] = group
      info["admin_users"] = try users.mapValues { value -> [String: Any] in
        guard let uid = value["GeneratedUID"], let name = value["RealName"] else {
          throw NativeHandoffValidationError.invalidOwner
        }
        return ["uid": uid, "real_name": name]
      }
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      let linkPaths = Set(
        plan.copies.filter { plan.linkTargets[$0.member] != nil }.map {
          fullPath($0.role, $0.path)
        })
      let links = installed.filter { linkPaths.contains($0.path) }
      // The compatibility consumer's file list is deliberately regular-only.
      // Native-owned links retain separate protected evidence and are checked
      // through the same per-entry receipts before each continuation.
      if !links.isEmpty {
        let targets = Dictionary(
          uniqueKeysWithValues: plan.copies.compactMap { operation -> (String, String)? in
            guard let target = plan.linkTargets[operation.member] else { return nil }
            return (fullPath(operation.role, operation.path), target)
          })
        try file.publishEvidence(
          JSONSerialization.data(
            withJSONObject: [
              "plan_digest": approved.planDigest, "group_uuid": group,
              "binding_sha256": NativeStubFileStore.hash(binding), "targets": targets,
              "links": try JSONSerialization.jsonObject(with: encoder.encode(links)),
            ], options: [.sortedKeys, .withoutEscapingSlashes]), identifier: "native-stub-links")
      }
      let receipt: [String: Any] = [
        "schema": 1, "plan_digest": approved.planDigest,
        "binding_sha256": NativeStubFileStore.hash(binding), "group_uuid": group,
        "source_url": plan.source.sourceURL.absoluteString, "firmware_version": plan.source.version,
        "files": try JSONSerialization.jsonObject(
          with: encoder.encode(installed.filter { !linkPaths.contains($0.path) })),
        "stub_info": info,
      ]
      try file.publishEvidence(
        JSONSerialization.data(
          withJSONObject: receipt, options: [.sortedKeys, .withoutEscapingSlashes]),
        identifier: "native-stub-files")
    }

    private static func fullPath(_ role: String, _ path: String, group: String) -> String {
      ["Preboot", "Recovery"].contains(role) ? group + "/" + path : path
    }

    private func installEntry(
      index: Int, role: String, path: String, group: String,
      stores: [String: NativeStubFileStore], file: NativeInstallJournalFile,
      dataName: String? = nil, linkTarget: String? = nil,
      produce: (NativeStubFileStore, String) async throws -> NativeStubFileIdentity
    ) async throws -> Installed {
      try Task.checkCancellation()
      let relative = Self.fullPath(role, path, group: group)
      let store = stores[role]!
      let identifier = "native-stub-file-" + String(index)
      if try file.containsEvidence(identifier) {
        let saved = try JSONDecoder().decode(
          Installed.self, from: file.readEvidence(identifier))
        guard saved.role == role, saved.path == relative, saved.installerDataName == dataName,
          try
            (linkTarget.map { target in
              guard try store.tree.relativeLinkTarget(relative) == target else {
                throw NativeStubFileError.changedFile
              }
              let bytes = Data(target.utf8)
              return NativeStubFileIdentity(
                bytes: bytes.count, sha256: NativeStubFileStore.hash(bytes))
            } ?? store.identity(relative)) == saved.identity
        else { throw NativeStubFileError.changedFile }
        return saved
      }
      let identity = try await produce(store, relative)
      let saved = Installed(
        role: role, path: relative, installerDataName: dataName, identity: identity)
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      try file.publishEvidence(encoder.encode(saved), identifier: identifier)
      return saved
    }

    private func populateSmallStubEntries(
      members: [String: IPSWArchiveMember], group: String, stores: [String: NativeStubFileStore],
      roots: [String: URL], file: NativeInstallJournalFile, snapshot: RemovalSnapshot,
      mounts: NativeHandoffMounts, authorization: MachineOwnerAuthorization,
      sourceBootstrap: NativeSourceBootstrap
    ) async throws -> ([Installed], Data) {
      var installed = [Installed]()
      let copyArchive = plan.archive
      var copyCursor = 0
      while copyCursor < plan.copies.count {
        let operation = plan.copies[copyCursor]
        let topLevelRestore = plan.isTopLevelRestore(operation)
        if let target = plan.linkTargets[operation.member] {
          let saved = try await installEntry(
            index: installed.count, role: operation.role, path: operation.path, group: group,
            stores: stores, file: file, linkTarget: target
          ) { store, path in
            try store.tree.relativeLink(path, target: target)
            let bytes = Data(target.utf8)
            return NativeStubFileIdentity(
              bytes: bytes.count, sha256: NativeStubFileStore.hash(bytes))
          }
          installed.append(saved)
          copyCursor += 1
        } else if topLevelRestore {
          let saved = try await restoreEntry(
            members[operation.member]!, index: installed.count, role: operation.role,
            path: operation.path, compressed: false, group: group, stores: stores, file: file,
            dataName: operation.installerDataName)
          installed.append(saved)
          copyCursor += 1
        } else {
          var runEnd = copyCursor + 1
          while runEnd < plan.copies.count {
            let nextOp = plan.copies[runEnd]
            if plan.linkTargets[nextOp.member] != nil || plan.isTopLevelRestore(nextOp) { break }
            runEnd += 1
          }
          let run = Array(plan.copies[copyCursor..<runEnd])
          if run.count == 1 {
            let saved = try await installEntry(
              index: installed.count, role: operation.role, path: operation.path, group: group,
              stores: stores, file: file, dataName: operation.installerDataName
            ) { store, path in
              try await store.member(members[operation.member]!, archive: copyArchive, at: path)
            }
            installed.append(saved)
          } else {
            let baseIndex = installed.count
            let tasks:
              [(
                offset: Int, index: Int, operation: NativeStubFilePlan.Copy,
                member: IPSWArchiveMember, relative: String, store: NativeStubFileStore
              )] =
                run.enumerated().map { offset, op in
                  (
                    offset: offset, index: baseIndex + offset, operation: op,
                    member: members[op.member]!,
                    relative: Self.fullPath(op.role, op.path, group: group),
                    store: stores[op.role]!
                  )
                }
            let maxConcurrency = 6
            let batchResults = try await withThrowingTaskGroup(of: (Int, Installed).self) {
              batchGroup in
              var next = 0
              func submit(
                _ item: (
                  offset: Int, index: Int, operation: NativeStubFilePlan.Copy,
                  member: IPSWArchiveMember, relative: String, store: NativeStubFileStore
                )
              ) {
                batchGroup.addTask {
                  try Task.checkCancellation()
                  let identifier = "native-stub-file-" + String(item.index)
                  let saved: Installed
                  if try file.containsEvidence(identifier) {
                    saved = try JSONDecoder().decode(
                      Installed.self, from: file.readEvidence(identifier))
                    guard saved.role == item.operation.role, saved.path == item.relative,
                      saved.installerDataName == item.operation.installerDataName,
                      try item.store.identity(item.relative) == saved.identity
                    else { throw NativeStubFileError.changedFile }
                  } else {
                    let identity = try await item.store.member(
                      item.member, archive: copyArchive, at: item.relative)
                    saved = Installed(
                      role: item.operation.role, path: item.relative,
                      installerDataName: item.operation.installerDataName, identity: identity)
                    let encoder = JSONEncoder()
                    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                    try file.publishEvidence(encoder.encode(saved), identifier: identifier)
                  }
                  return (item.offset, saved)
                }
              }
              while next < min(maxConcurrency, tasks.count) {
                submit(tasks[next])
                next += 1
              }
              var ordered = [Installed?](repeating: nil, count: tasks.count)
              while let (offset, saved) = try await batchGroup.next() {
                ordered[offset] = saved
                if next < tasks.count {
                  submit(tasks[next])
                  next += 1
                }
              }
              return ordered
            }
            for item in batchResults {
              guard let saved = item else { throw NativeStubFileError.writeFailed }
              installed.append(saved)
            }
          }
          copyCursor = runEnd
        }
      }
      let manifestRecord = try await installEntry(
        index: installed.count, role: "Preboot", path: plan.restorePath + "/BuildManifest.plist",
        group: group, stores: stores, file: file, dataName: "BuildManifest.plist"
      ) {
        try await $0.data(plan.manifest, at: $1)
      }
      installed.append(manifestRecord)
      guard
        let sourceContainer = snapshot.containers.first(where: {
          $0.uuid == snapshot.macOSContainerUUID
        }),
        sourceContainer.volumes.contains(where: {
          $0.uuid == sourceBootstrap.systemUUID && $0.group == sourceBootstrap.groupUUID
        }),
        sourceContainer.volumes.filter({ $0.roles == ["Preboot"] }).count == 1,
        let sourcePreboot = sourceContainer.volumes.first(where: { $0.roles == ["Preboot"] })
      else { throw NativeHandoffValidationError.invalidOwner }
      let source = try mounts.mounted(
        sourcePreboot.identifier,
        uuid: sourcePreboot.uuid, sourcePreboot: true)
      let sourceTree = try NativeHandoffFileTree(
        source, protected: true, owner: owner,
        volumeRoot: true, volumeDevice: sourcePreboot.identifier,
        verifyMount: platform.environment.verifyMount)
      let admin = try sourceTree.sourceOwnerMetadata(groupUUID: sourceBootstrap.groupUUID)
      // The owner proof looks the account up under its own short name, which
      // a name typed in another case or as an alias resolves to.
      guard
        let account = try? platform.environment.ownerName(authorization.username),
        let users = try PropertyListSerialization.propertyList(from: admin, format: nil)
          as? [String: [String: Any]],
        (users[account]?["GeneratedUID"] as? String).flatMap(UUID.init(uuidString:))?
          .uuidString
          == sourceBootstrap.ownerUUID
      else { throw NativeHandoffValidationError.invalidOwner }
      let adminRecord = try await installEntry(
        index: installed.count, role: "Preboot", path: "var/db/AdminUserRecoveryInfo.plist",
        group: group, stores: stores, file: file, dataName: "AdminUserRecoveryInfo.plist"
      ) {
        try await $0.data(admin, at: $1, mode: 0o600)
      }
      installed.append(adminRecord)
      try platform.protectAdmin(
        roots["Preboot"]!.appendingPathComponent(group + "/var/db/AdminUserRecoveryInfo.plist"))
      try stores["System"]!.tree.link(
        plan.restorePath,
        destination: roots["Preboot"]!.appendingPathComponent(group + "/" + plan.restorePath).path,
        admittedRoot: roots["Preboot"]!)
      return (installed, admin)
    }

    private func restoreEntry(
      _ member: IPSWArchiveMember, index: Int, role: String, path: String, compressed: Bool,
      group: String, stores: [String: NativeStubFileStore], file: NativeInstallJournalFile,
      dataName: String? = nil
    ) async throws -> Installed {
      // A completed entry has a protected per-file receipt. Recheck its
      // on-volume identity before considering another archive download or
      // decode; the copy helper rejects a changed path or content.
      if try file.containsEvidence("native-stub-file-" + String(index)) {
        return try await installEntry(
          index: index, role: role, path: path, group: group, stores: stores, file: file,
          dataName: dataName
        ) { _, _ in
          throw NativeStubFileError.invalidPlan
        }
      }
      // An update archive's Recovery image decodes as it streams, with no
      // copy staged on macOS.
      if member == plan.recoveryMember, let image = plan.recoveryImage {
        return try await installEntry(
          index: index, role: role, path: path, group: group, stores: stores, file: file,
          dataName: dataName
        ) {
          try await $0.updateImage(
            member, image: image, archive: plan.archive, at: $1, compressed: compressed)
        }
      }
      let prefix = try await plan.archive.readPrefix(member, maximumBytes: 4)
      if prefix != Data("AEA1".utf8) {
        return try await installEntry(
          index: index, role: role, path: path, group: group, stores: stores, file: file,
          dataName: dataName
        ) {
          try await $0.member(member, archive: plan.archive, at: $1, compressed: compressed)
        }
      }
      let workspaceName =
        member == plan.recoveryMember
        ? "native-stub-decode-" + approved.planDigest
        : "native-stub-decode-" + approved.planDigest + "-" + String(index)
      let directory = package.packageURL.deletingLastPathComponent()
        .appendingPathComponent(workspaceName)
      if mkdir(directory.path, 0o700) != 0 && errno != EEXIST {
        throw NativeStubFileError.unsafeFile
      }
      let tree = try NativeHandoffFileTree(directory, protected: true, owner: owner)
      var directoryInfo = stat()
      guard lstat(directory.path, &directoryInfo) == 0, directoryInfo.st_mode & 0o077 == 0 else {
        throw NativeStubFileError.unsafeFile
      }
      try NativeStubDecoder.requireInactiveWorkspaces(directory, owner: owner)
      let staging = NativeStubFileStore(tree: tree, owner: owner, namespace: approved.planDigest)
      let input = directory.appendingPathComponent("input.aea")
      let output = directory.appendingPathComponent("output.dmg")
      defer {
        do {
          try NativeStubDecoder.requireInactiveWorkspaces(directory, owner: owner)
          try FileManager.default.removeItem(at: directory)
        } catch {
          // Keep a live decoder's private workspace and inputs.
        }
      }
      if try !tree.isAbsent("output.dmg") {
        let descriptor = try tree.fileDescriptor("output.dmg")
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == owner, info.st_mode & 0o022 == 0, info.st_nlink == 1
        else { throw NativeStubFileError.unsafeFile }
        try FileManager.default.removeItem(at: output)
      }
      guard let executable = package.restoreImageURL else {
        throw NativeStubFileError.invalidImage
      }
      func requireDecodeSpace() throws {
        guard let free = freeBytes(directory) else {
          throw NativeStubFileError.freeSpaceUnavailable
        }
        let needed = NativeStubStagingRequirement.decodeFreeBytes(
          memberBytes: UInt64(member.sizeBytes))
        guard free >= needed else {
          throw MacOSFreeSpaceShortfall(requiredBytes: needed, availableBytes: free)
        }
      }
      func verifyDecodedTrailer() throws {
        guard compressed else { return }
        let descriptor = open(output.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw NativeStubFileError.invalidImage }
        defer { close(descriptor) }
        var info = stat()
        var trailer = [UInt8](repeating: 0, count: 4)
        guard fstat(descriptor, &info) == 0, info.st_size >= 512,
          pread(descriptor, &trailer, 4, info.st_size - 512) == 4, trailer == Array("koly".utf8)
        else { throw NativeStubFileError.invalidImage }
      }

      let lease = try file.leaseForChild()
      defer { try? lease.close() }

      var decodedFromPrefetch = false
      if member == plan.recoveryMember, package.stubOverride == nil,
        let prefetchedURL = package.stubRecoveryPrefetchURL
      {
        if let authenticatedPrefix = try? await NativeStubAEAAnchor.readAuthenticatedPrefix(
          of: member, from: plan.archive),
          NativeStubAEAAnchor.matches(
            prefetchedURL: prefetchedURL, owner: owner, expectedSize: member.sizeBytes,
            authenticatedPrefix: authenticatedPrefix)
        {
          let stagedIdentity: NativeStubFileIdentity?
          if let cloned = try? NativeStubAEAAnchor.cloneForDecode(
            from: prefetchedURL, to: input, owner: owner, expectedSize: member.sizeBytes)
          {
            stagedIdentity = cloned
          } else {
            stagedIdentity = try? await staging.local(
              prefetchedURL, at: "input.aea", compressed: false)
          }
          if let stagedIdentity, stagedIdentity.bytes == member.sizeBytes {
            try requireDecodeSpace()
            do {
              try await platform.decode(
                input, stagedIdentity.sha256, output, executable, lease)
              try verifyDecodedTrailer()
              decodedFromPrefetch = true
            } catch is CancellationError {
              throw CancellationError()
            } catch let shortfall as MacOSFreeSpaceShortfall {
              throw shortfall
            } catch {
              InstallerLog.progress(
                "Prefetched recovery image failed verification; downloading fresh copy",
                source: "stub")
              try NativeStubDecoder.requireInactiveWorkspaces(directory, owner: owner)
              _ = unlink(input.path)
              _ = unlink(output.path)
            }
          }
        }
      }
      if !decodedFromPrefetch {
        let identity = try await staging.member(
          member, archive: plan.archive, at: "input.aea", mode: 0o600)
        try requireDecodeSpace()
        try await platform.decode(input, identity.sha256, output, executable, lease)
        try verifyDecodedTrailer()
      }
      return try await installEntry(
        index: index, role: role, path: path, group: group, stores: stores, file: file,
        dataName: dataName
      ) {
        try await $0.local(output, at: $1, compressed: compressed)
      }
    }
  }
#endif
