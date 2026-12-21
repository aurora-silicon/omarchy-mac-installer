#if os(macOS)
  import Darwin
  import Foundation

  /// Retires a failed fresh-install journal that recorded only
  /// `apfs_preparation_started` (no checkpoints) once the person chose Start
  /// over and live disk inspection confirms the disk layout still matches the
  /// pre-mutation plan.
  enum NativeAPFSStartJournalRetirement {
    struct LiveDiskFacts: Sendable {
      let deviceIdentifier: String
      let disk: NativeCollectedDisk

      static func live() throws -> Self {
        let host = try AppleSiliconHostInspector().inspect()
        let disk = try NativeDiskCollector().collect(host: host)
        return Self(deviceIdentifier: host.identity.deviceIdentifier, disk: disk)
      }
    }

    private struct FailureSummary: Decodable {
      let diskUnchanged: Bool
    }

    private struct JobRecordSummary: Decodable {
      let format: Int
      let identifier: UUID
      let bindingDigest: String
      let phase: InstallerJobPhase
      let plan: InstallerJobPlanIdentity?
      let failure: FailureSummary?
      let abandonedAt: Date?
    }

    private static let maximumRecordBytes = 12 * 1_048_576
    private static let maximumJobFiles = 256

    /// Verifies that the journal for `identity` holds only the 3-record header
    /// plus `apfs_preparation_started` (with no checkpoint or stub evidence and
    /// no live writer holding the flock) and that the live disk still matches
    /// the pre-mutation layout, then retires its sidecars and journal.
    ///
    /// Sidecars are moved to `retired-execution-journals/<retirement>/` and
    /// fsynced strictly before the active `.jsonl` journal is moved so an
    /// interruption can never leave stale sidecars without their journal.
    @discardableResult
    static func retireIfUnmutated(
      identity: InstallerJobPlanIdentity,
      in workingDirectory: URL,
      retirement: UUID = UUID(),
      owner: uid_t = geteuid(),
      collect: @Sendable () throws -> LiveDiskFacts = { try LiveDiskFacts.live() },
      beforeJournalMove: () -> Bool = { true }
    ) -> Bool {
      guard
        let journalURL = EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory, bindingDigest: identity.bindingDigest)
      else { return false }
      let journalsDir = journalURL.deletingLastPathComponent()
      let name = journalURL.lastPathComponent
      let dirFD = Darwin.open(
        journalsDir.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard dirFD >= 0 else { return false }
      defer { Darwin.close(dirFD) }
      var dirInfo = stat()
      guard fstat(dirFD, &dirInfo) == 0, dirInfo.st_mode & S_IFMT == S_IFDIR,
        dirInfo.st_uid == owner, dirInfo.st_mode & 0o077 == 0
      else { return false }

      let journalFD = openat(dirFD, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard journalFD >= 0 else { return false }
      defer { Darwin.close(journalFD) }
      var opened = stat()
      var named = stat()
      guard fstat(journalFD, &opened) == 0,
        fstatat(dirFD, name, &named, AT_SYMLINK_NOFOLLOW) == 0,
        opened.st_mode & S_IFMT == S_IFREG, opened.st_uid == owner,
        opened.st_mode & 0o077 == 0, opened.st_nlink == 1,
        opened.st_dev == named.st_dev, opened.st_ino == named.st_ino,
        opened.st_size > 0, opened.st_size <= NativeInstallerExecutor.maximumTranscriptBytes,
        flock(journalFD, LOCK_EX | LOCK_NB) == 0
      else { return false }
      defer { _ = flock(journalFD, LOCK_UN) }

      // Re-verify after acquiring flock to close any cross-process inode-swap TOCTOU.
      var lockedOpened = stat()
      var lockedNamed = stat()
      guard fstat(journalFD, &lockedOpened) == 0,
        fstatat(dirFD, name, &lockedNamed, AT_SYMLINK_NOFOLLOW) == 0,
        lockedOpened.st_mode & S_IFMT == S_IFREG, lockedOpened.st_uid == owner,
        lockedOpened.st_mode & 0o077 == 0, lockedOpened.st_nlink == 1,
        lockedOpened.st_dev == lockedNamed.st_dev, lockedOpened.st_ino == lockedNamed.st_ino,
        lockedOpened.st_dev == opened.st_dev, lockedOpened.st_ino == opened.st_ino,
        lockedOpened.st_size > 0,
        lockedOpened.st_size <= NativeInstallerExecutor.maximumTranscriptBytes
      else { return false }

      guard let bytes = readAll(journalFD, size: Int(lockedOpened.st_size)), bytes.last == 0x0A,
        let (inventory, plan) = validatedAPFSStartOnly(bytes, identity: identity),
        hasNoDiskStageEvidence(in: journalsDir, journalName: name),
        let live = try? collect(),
        liveDiskMatchesPreMutationPlan(live: live, inventory: inventory, plan: plan)
      else { return false }

      guard
        moveJournalToRetired(
          dirFD: dirFD, journalsDir: journalsDir, name: name,
          workingDirectory: workingDirectory, retirement: retirement, owner: owner,
          beforeJournalMove: beforeJournalMove)
      else { return false }

      InstallerLog.record(
        .progress,
        "Retired unmutated APFS-start journal for \(identity.planDigest.prefix(12)) after "
          + "confirming live disk layout matches the pre-mutation plan")
      return true
    }

    /// Retires an abandoned failed job's unmutated APFS-start journal only when
    /// no active `.interrupted` job or un-abandoned `.failed` job for the same
    /// binding remains in `installation-jobs/`.
    @discardableResult
    static func retireAfterAbandonIfUnmutated(
      identity: InstallerJobPlanIdentity,
      in workingDirectory: URL,
      retirement: UUID = UUID(),
      owner: uid_t = geteuid(),
      collect: @Sendable () throws -> LiveDiskFacts = { try LiveDiskFacts.live() },
      beforeJournalMove: () -> Bool = { true }
    ) -> Bool {
      guard hasNoBlockingActiveJobs(for: identity, in: workingDirectory, owner: owner) else {
        return false
      }
      return retireIfUnmutated(
        identity: identity, in: workingDirectory, retirement: retirement, owner: owner,
        collect: collect, beforeJournalMove: beforeJournalMove)
    }

    /// Handles a failed APFS-start job that was already moved to
    /// `abandoned-installation-jobs/` (for example after Start over on an
    /// earlier build) before a fresh `.install` attempt opens the journal.
    @discardableResult
    static func retireIfAbandonedAndUnmutated(
      for package: ImportedEngineHandoffPackage,
      in workingDirectory: URL,
      owner: uid_t = geteuid(),
      collect: @Sendable () throws -> LiveDiskFacts = { try LiveDiskFacts.live() },
      beforeJournalMove: () -> Bool = { true }
    ) -> Bool {
      guard package.installationIntent == .fresh else { return false }
      let identity = InstallerJobPlanIdentity(package: package)
      guard isCandidateAPFSStartOnlyJournal(identity: identity, in: workingDirectory, owner: owner),
        hasAbandonedFailedJob(for: identity, in: workingDirectory, owner: owner),
        hasNoBlockingActiveJobs(for: identity, in: workingDirectory, owner: owner)
      else { return false }
      return retireIfUnmutated(
        identity: identity, in: workingDirectory, retirement: UUID(), owner: owner,
        collect: collect, beforeJournalMove: beforeJournalMove)
    }

    static func liveDiskMatchesPreMutationPlan(
      live: LiveDiskFacts, inventory: ValidatedEngineInventory, plan: ValidatedEnginePlan
    ) -> Bool {
      guard live.deviceIdentifier == plan.deviceIdentifier,
        live.disk.snapshot.disk == plan.storeIdentifier,
        let planEnd = try? NativeInspectionMath.add(plan.offsetBytes, plan.lengthBytes),
        let extents = try? NativeDiskInventory.extents(live.disk.snapshot),
        let known = try? NativeKnownInstallations.recognize(live.disk),
        !known.contains(where: {
          $0.overlaps(offsetBytes: plan.offsetBytes, lengthBytes: plan.lengthBytes)
        })
      else { return false }

      for candidate in inventory.candidates {
        switch candidate.kind {
        case "resize":
          let matching = live.disk.snapshot.partitions.filter {
            $0.identifier == candidate.sourceIdentifier
          }
          guard matching.count == 1, let part = matching.first,
            part.type == "Apple_APFS",
            part.offset == candidate.offsetBytes,
            part.size == candidate.lengthBytes,
            let container = live.disk.containers.first(where: { $0.storeUUID == part.uuid }),
            container.capacity == part.size
          else { return false }
        case "free":
          let matching = extents.filter {
            $0.partition == nil && $0.source == candidate.sourceIdentifier
              && $0.offset == candidate.offsetBytes
              && NativeInspectionMath.alignDown($0.length) == candidate.lengthBytes
          }
          guard matching.count == 1 else { return false }
        default:
          break
        }
      }

      if plan.candidateKind == "resize" {
        guard
          let candidate = inventory.candidates.first(where: {
            $0.kind == "resize" && $0.sourceIdentifier == plan.sourceIdentifier
          }),
          let source = live.disk.snapshot.partitions.first(where: {
            $0.identifier == plan.sourceIdentifier
          }),
          source.type == "Apple_APFS",
          source.offset == candidate.offsetBytes,
          source.size == candidate.lengthBytes,
          source.size > plan.lengthBytes,
          source.end == planEnd,
          !live.disk.snapshot.partitions.contains(where: {
            $0.uuid != source.uuid && $0.offset < planEnd && $0.end > plan.offsetBytes
          })
        else { return false }
        return true
      }

      if plan.candidateKind == "free" {
        guard
          let candidate = inventory.candidates.first(where: {
            $0.kind == "free" && $0.sourceIdentifier == plan.sourceIdentifier
          }),
          let extent = extents.first(where: {
            $0.partition == nil && $0.source == candidate.sourceIdentifier
              && $0.offset == plan.offsetBytes && $0.length >= plan.lengthBytes
          }),
          NativeInspectionMath.alignDown(extent.length) == candidate.lengthBytes,
          !live.disk.snapshot.partitions.contains(where: {
            $0.offset < planEnd && $0.end > plan.offsetBytes
          })
        else { return false }
        return true
      }

      return false
    }

    private static func isCandidateAPFSStartOnlyJournal(
      identity: InstallerJobPlanIdentity, in workingDirectory: URL, owner: uid_t
    ) -> Bool {
      guard
        let journalURL = EngineJournalLocator.journalURL(
          workingDirectory: workingDirectory, bindingDigest: identity.bindingDigest)
      else { return false }
      let fd = Darwin.open(journalURL.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
      guard fd >= 0 else { return false }
      defer { Darwin.close(fd) }
      var info = stat()
      guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
        info.st_uid == owner, info.st_mode & 0o077 == 0, info.st_nlink == 1,
        info.st_size > 0, info.st_size <= NativeInstallerExecutor.maximumTranscriptBytes,
        let bytes = readAll(fd, size: Int(info.st_size)), bytes.last == 0x0A
      else { return false }
      return validatedAPFSStartOnly(bytes, identity: identity) != nil
    }

    private static func validatedAPFSStartOnly(
      _ bytes: Data, identity: InstallerJobPlanIdentity
    ) -> (ValidatedEngineInventory, ValidatedEnginePlan)? {
      guard let records = try? EngineTranscriptDecoder().decode(bytes),
        records.count == 4,
        let validated = try? AppleInstallerTrustCore().validateEngineTranscript(bytes),
        validated.support == .supported,
        validated.deviceIdentifier == identity.deviceIdentifier,
        let inventory = validated.inventory,
        inventory.systemStoreIdentifier == identity.storeIdentifier,
        let plan = validated.plan,
        plan.planDigest == identity.planDigest,
        plan.deviceIdentifier == identity.deviceIdentifier,
        plan.storeIdentifier == identity.storeIdentifier,
        ["free", "resize"].contains(plan.candidateKind),
        validated.checkpoints.isEmpty,
        validated.completion == nil,
        case .event(let event) = records[3].message,
        event.name == "apfs_preparation_started",
        event.planDigest == plan.planDigest
      else { return nil }
      return (inventory, plan)
    }

    private static func hasNoDiskStageEvidence(in journalsDir: URL, journalName: String) -> Bool {
      guard
        let entries = try? FileManager.default.contentsOfDirectory(atPath: journalsDir.path)
      else { return false }
      let prefix = journalName + "."
      let allowedOwnerEvidence = prefix + "native-source-owner.evidence"
      return !entries.contains { $0.hasPrefix(prefix) && $0 != allowedOwnerEvidence }
    }

    private static func hasAbandonedFailedJob(
      for identity: InstallerJobPlanIdentity, in workingDirectory: URL, owner: uid_t
    ) -> Bool {
      let directory = workingDirectory.appendingPathComponent(
        "abandoned-installation-jobs", isDirectory: true)
      guard let records = readJobRecords(in: directory, owner: owner, allowMissing: false) else {
        return false
      }
      return records.contains { record in
        record.format == 1 && record.phase == .failed && record.abandonedAt != nil
          && record.bindingDigest == identity.bindingDigest && record.plan == identity
      }
    }

    static func hasNoBlockingActiveJobs(
      for identity: InstallerJobPlanIdentity, in workingDirectory: URL, owner: uid_t = geteuid()
    ) -> Bool {
      let directory = workingDirectory.appendingPathComponent(
        "installation-jobs", isDirectory: true)
      guard let records = readJobRecords(in: directory, owner: owner, allowMissing: true) else {
        return false
      }
      return !records.contains {
        $0.phase == .interrupted
          || ($0.phase == .failed && $0.bindingDigest == identity.bindingDigest
            && $0.failure?.diskUnchanged != true)
      }
    }

    private static func readJobRecords(
      in directory: URL, owner: uid_t, allowMissing: Bool
    ) -> [JobRecordSummary]? {
      let dirFD = Darwin.open(directory.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard dirFD >= 0 else { return allowMissing && errno == ENOENT ? [] : nil }
      defer { Darwin.close(dirFD) }
      var dirInfo = stat()
      guard fstat(dirFD, &dirInfo) == 0, dirInfo.st_mode & S_IFMT == S_IFDIR,
        dirInfo.st_uid == owner, dirInfo.st_mode & 0o077 == 0,
        let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path)
      else { return nil }
      let jsonNames = names.filter { $0.hasSuffix(".json") && !$0.hasPrefix(".pending-") }
      guard jsonNames.count <= maximumJobFiles else { return nil }
      var result = [JobRecordSummary]()
      for name in jsonNames {
        let fd = openat(dirFD, name, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { Darwin.close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
          info.st_uid == owner, info.st_mode & 0o077 == 0, info.st_nlink == 1,
          info.st_size > 0, info.st_size <= Int64(maximumRecordBytes),
          let bytes = readAll(fd, size: Int(info.st_size)),
          let record = try? JSONDecoder().decode(JobRecordSummary.self, from: bytes),
          name == record.identifier.uuidString.lowercased() + ".json"
        else { return nil }
        result.append(record)
      }
      return result
    }

    private static func moveJournalToRetired(
      dirFD: Int32, journalsDir: URL, name: String, workingDirectory: URL,
      retirement: UUID, owner: uid_t,
      beforeJournalMove: () -> Bool = { true }
    ) -> Bool {
      let retiredRoot = workingDirectory.appendingPathComponent(
        "retired-execution-journals", isDirectory: true)
      if mkdir(retiredRoot.path, 0o700) != 0 && errno != EEXIST { return false }
      let rootFD = Darwin.open(retiredRoot.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard rootFD >= 0 else { return false }
      defer { Darwin.close(rootFD) }
      var rootInfo = stat()
      guard fstat(rootFD, &rootInfo) == 0, rootInfo.st_mode & S_IFMT == S_IFDIR,
        rootInfo.st_uid == owner, rootInfo.st_mode & 0o077 == 0
      else { return false }

      var subName = retirement.uuidString
      if mkdirat(rootFD, subName, 0o700) != 0 {
        guard errno == EEXIST else { return false }
        subName = UUID().uuidString
        guard mkdirat(rootFD, subName, 0o700) == 0 else { return false }
      }
      let retiredFD = openat(rootFD, subName, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
      guard retiredFD >= 0 else { return false }
      defer { Darwin.close(retiredFD) }
      var retiredInfo = stat()
      guard fstat(retiredFD, &retiredInfo) == 0, retiredInfo.st_mode & S_IFMT == S_IFDIR,
        retiredInfo.st_uid == owner, retiredInfo.st_mode & 0o077 == 0
      else { return false }

      guard
        let entries = try? FileManager.default.contentsOfDirectory(atPath: journalsDir.path)
      else { return false }
      let sidecars = entries.filter { $0.hasPrefix(name + ".") }.sorted()
      for sidecar in sidecars {
        guard renameat(dirFD, sidecar, retiredFD, sidecar) == 0 || errno == ENOENT else {
          return false
        }
      }
      guard fsync(dirFD) == 0, fsync(retiredFD) == 0, fsync(rootFD) == 0 else { return false }
      guard beforeJournalMove() else { return false }
      guard renameat(dirFD, name, retiredFD, name) == 0 else { return false }
      return fsync(dirFD) == 0 && fsync(retiredFD) == 0 && fsync(rootFD) == 0
    }

    private static func readAll(_ fd: Int32, size: Int) -> Data? {
      var bytes = Data(count: size)
      let ok: Bool = bytes.withUnsafeMutableBytes { buffer in
        guard let base = buffer.baseAddress else { return size == 0 }
        var offset = 0
        while offset < size {
          let got = pread(fd, base.advanced(by: offset), size - offset, off_t(offset))
          if got < 0 && errno == EINTR { continue }
          guard got > 0 else { return false }
          offset += got
        }
        return true
      }
      guard ok else { return nil }
      var after = stat()
      guard fstat(fd, &after) == 0, after.st_size == size else { return nil }
      return bytes
    }
  }
#endif
