#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeAPFSStartJournalRetirementTests: XCTestCase, @unchecked Sendable {
    func testUnmutatedResizeAndFreeAPFSStartJournalsAreRetiredWhenDiskMatchesPreMutationPlan()
      throws
    {
      for kind in ["resize", "free"] {
        let fixture = try Fixture(kind: kind)
        defer { fixture.remove() }
        let prior = try fixture.writeAPFSStartOnlyJournal()
        let retirement = UUID()

        let retired = NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: fixture.identity, in: fixture.root, retirement: retirement, owner: geteuid(),
          collect: { fixture.liveFacts })

        XCTAssertTrue(retired, kind)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path), kind)
        XCTAssertFalse(
          FileManager.default.fileExists(
            atPath: fixture.journal.path + ".native-source-owner.evidence"),
          kind)
        let retiredDir = fixture.root.appendingPathComponent(
          "retired-execution-journals/\(retirement.uuidString)", isDirectory: true)
        let retiredJournal = retiredDir.appendingPathComponent(fixture.journal.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: retiredJournal), prior, kind)
        XCTAssertTrue(
          FileManager.default.fileExists(
            atPath: retiredJournal.path + ".native-source-owner.evidence"),
          kind)
      }
    }

    func testPartiallyMutatedDiskOrCollectionFailureNeverRetiresJournal() throws {
      // Resize shrunk container by 4096 bytes (e.g. rounding/partial resize).
      let rounded = try Fixture(kind: "resize")
      defer { rounded.remove() }
      _ = try rounded.writeAPFSStartOnlyJournal()
      rounded.snapshot.partitions[1].size -= 4096
      rounded.containers[0] = NativeContainerFacts(
        storeUUID: rounded.containers[0].storeUUID,
        capacity: rounded.snapshot.partitions[1].size,
        free: rounded.containers[0].free,
        preferredMinimum: rounded.containers[0].preferredMinimum,
        systems: rounded.containers[0].systems)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: rounded.identity, in: rounded.root, owner: geteuid(),
          collect: { rounded.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: rounded.journal.path))

      // Free plan where addPartition already created a stub inside the planned extent.
      let stubCreated = try Fixture(kind: "free")
      defer { stubCreated.remove() }
      _ = try stubCreated.writeAPFSStartOnlyJournal()
      stubCreated.snapshot.partitions.append(
        RemovalPartition(
          identifier: "disk0s9", uuid: "00000000-0000-0000-0000-000000000009",
          type: "Apple_APFS", offset: stubCreated.approved.offsetBytes,
          size: stubCreated.firmware.stubBytes, name: ""))
      stubCreated.snapshot.partitions.sort { $0.offset < $1.offset }
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: stubCreated.identity, in: stubCreated.root, owner: geteuid(),
          collect: { stubCreated.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: stubCreated.journal.path))

      // Container capacity disagrees with partition size.
      let mismatch = try Fixture(kind: "resize")
      defer { mismatch.remove() }
      _ = try mismatch.writeAPFSStartOnlyJournal()
      mismatch.containers[0] = NativeContainerFacts(
        storeUUID: mismatch.containers[0].storeUUID,
        capacity: mismatch.containers[0].capacity - 4096,
        free: mismatch.containers[0].free,
        preferredMinimum: mismatch.containers[0].preferredMinimum,
        systems: mismatch.containers[0].systems)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: mismatch.identity, in: mismatch.root, owner: geteuid(),
          collect: { mismatch.liveFacts }))

      // Device identifier changed or live collection throws.
      let wrongDevice = try Fixture(kind: "resize")
      defer { wrongDevice.remove() }
      _ = try wrongDevice.writeAPFSStartOnlyJournal()
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: wrongDevice.identity, in: wrongDevice.root, owner: geteuid(),
          collect: {
            NativeAPFSStartJournalRetirement.LiveDiskFacts(
              deviceIdentifier: "apple,j999", disk: wrongDevice.liveFacts.disk)
          }))
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: wrongDevice.identity, in: wrongDevice.root, owner: geteuid(),
          collect: { throw NativeAPFSError.changedLayout }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: wrongDevice.journal.path))
    }

    func testCheckpointEvidenceActiveLockOrMismatchedIdentityPreventsRetirement() throws {
      // 5-record journal with apfs-target-prepared checkpoint stays for Removal.
      let checkpointed = try Fixture(kind: "resize")
      defer { checkpointed.remove() }
      _ = try checkpointed.writeAPFSStartOnlyJournal(includeCheckpoint: true)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: checkpointed.identity, in: checkpointed.root, owner: geteuid(),
          collect: { checkpointed.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: checkpointed.journal.path))

      // 4-record journal with any non-source-owner sidecar fails closed.
      for evidenceName in [
        "apfs-target-prepared", NativeStubVolumes.evidenceIdentifier,
        "stub-and-esp-installed", "recovery-handoff-prepared", "unexpected-stage",
      ] {
        let withEvidence = try Fixture(kind: "resize")
        defer { withEvidence.remove() }
        _ = try withEvidence.writeAPFSStartOnlyJournal()
        let evidenceURL = URL(
          fileURLWithPath: withEvidence.journal.path + ".\(evidenceName).evidence")
        try Data("evidence".utf8).write(to: evidenceURL)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o600], ofItemAtPath: evidenceURL.path)
        XCTAssertFalse(
          NativeAPFSStartJournalRetirement.retireIfUnmutated(
            identity: withEvidence.identity, in: withEvidence.root, owner: geteuid(),
            collect: { withEvidence.liveFacts }),
          evidenceName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: withEvidence.journal.path))
      }

      // Active exclusive flock prevents retirement.
      let locked = try Fixture(kind: "resize")
      defer { locked.remove() }
      _ = try locked.writeAPFSStartOnlyJournal()
      let fd = Darwin.open(locked.journal.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(fd, 0)
      defer { Darwin.close(fd) }
      XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: locked.identity, in: locked.root, owner: geteuid(),
          collect: { locked.liveFacts }))
      XCTAssertEqual(flock(fd, LOCK_UN), 0)

      // Plan digest mismatch fails closed.
      let wrongIdentity = InstallerJobPlanIdentity(
        bindingDigest: locked.identity.bindingDigest,
        planDigest: "sha256:" + String(repeating: "f", count: 64),
        deviceIdentifier: locked.identity.deviceIdentifier,
        storeIdentifier: locked.identity.storeIdentifier)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: wrongIdentity, in: locked.root, owner: geteuid(),
          collect: { locked.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: locked.journal.path))
    }

    func testAbandonedAPFSStartJournalRetiresOnlyWithMatchingAbandonedFailureAndNoInterruptedJob()
      throws
    {
      let fixture = try Fixture(kind: "resize")
      defer { fixture.remove() }
      _ = try fixture.writeAPFSStartOnlyJournal()

      // Without an abandoned job record, an un-abandoned 4-record journal is never retired.
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: fixture.package, in: fixture.root, owner: geteuid(),
          collect: { fixture.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))

      // Write a matching abandoned failed job record, plus an interrupted active job -> refused.
      try fixture.writeJobRecord(
        in: "abandoned-installation-jobs", phase: .failed, abandonedAt: Date())
      let interruptedName = try fixture.writeJobRecord(
        in: "installation-jobs", phase: .interrupted, abandonedAt: nil)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: fixture.package, in: fixture.root, owner: geteuid(),
          collect: { fixture.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))

      // Remove the interrupted job, but add a newer un-abandoned .failed job for the same
      // binding (diskUnchanged=false and nil) -> stale abandoned record must NOT authorize
      // retiring it.
      try FileManager.default.removeItem(
        at: fixture.root.appendingPathComponent("installation-jobs/\(interruptedName)"))
      let activeFailedNil = try fixture.writeJobRecord(
        in: "installation-jobs", phase: .failed, abandonedAt: nil, diskUnchanged: nil)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: fixture.package, in: fixture.root, owner: geteuid(),
          collect: { fixture.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))
      try FileManager.default.removeItem(
        at: fixture.root.appendingPathComponent("installation-jobs/\(activeFailedNil)"))

      let activeFailedMut = try fixture.writeJobRecord(
        in: "installation-jobs", phase: .failed, abandonedAt: nil, diskUnchanged: false)
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: fixture.package, in: fixture.root, owner: geteuid(),
          collect: { fixture.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))
      try FileManager.default.removeItem(
        at: fixture.root.appendingPathComponent("installation-jobs/\(activeFailedMut)"))

      // A lingering pre-disk non-mutating failure (diskUnchanged == true, e.g. mistyped
      // password) must NOT block retiring the abandoned APFS-start journal.
      let preDiskFailed = try fixture.writeJobRecord(
        in: "installation-jobs", phase: .failed, abandonedAt: nil, diskUnchanged: true)
      fixture.snapshot.partitions[1].size -= 4096
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: fixture.package, in: fixture.root, owner: geteuid(),
          collect: { fixture.liveFacts }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))

      // Restore the exact pre-mutation layout -> retires cleanly despite pre-disk failure.
      fixture.snapshot = fixture.originalDisk.snapshot
      XCTAssertTrue(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: fixture.package, in: fixture.root, owner: geteuid(),
          collect: { fixture.liveFacts }))
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
      try FileManager.default.removeItem(
        at: fixture.root.appendingPathComponent("installation-jobs/\(preDiskFailed)"))
    }

    func testRetirementMovesSidecarsBeforeJournalAndRecoversForNewSourceOwner() throws {
      let fixture = try Fixture(kind: "resize")
      defer { fixture.remove() }
      let prior = try fixture.writeAPFSStartOnlyJournal()
      let ownerSuffix = ".native-source-owner.evidence"
      let activeOwnerURL = URL(fileURLWithPath: fixture.journal.path + ownerSuffix)
      XCTAssertTrue(FileManager.default.fileExists(atPath: activeOwnerURL.path))

      // Interrupt right after moving sidecars and fsyncing, before moving .jsonl.
      let firstRetirement = UUID()
      let firstRetiredDir = fixture.root.appendingPathComponent(
        "retired-execution-journals/\(firstRetirement.uuidString)", isDirectory: true)
      var verifiedOrderInsideHook = false
      let firstResult = NativeAPFSStartJournalRetirement.retireIfUnmutated(
        identity: fixture.identity, in: fixture.root, retirement: firstRetirement, owner: geteuid(),
        collect: { fixture.liveFacts },
        beforeJournalMove: {
          XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))
          XCTAssertEqual(try? Data(contentsOf: fixture.journal), prior)
          XCTAssertFalse(
            FileManager.default.fileExists(
              atPath: firstRetiredDir.appendingPathComponent(
                fixture.journal.lastPathComponent
              ).path))
          XCTAssertFalse(FileManager.default.fileExists(atPath: activeOwnerURL.path))
          XCTAssertTrue(
            FileManager.default.fileExists(
              atPath: firstRetiredDir.appendingPathComponent(
                fixture.journal.lastPathComponent + ownerSuffix
              ).path))
          verifiedOrderInsideHook = true
          return false
        })
      XCTAssertFalse(firstResult)
      XCTAssertTrue(verifiedOrderInsideHook)

      // Interrupted retirement leaves the 4-record .jsonl active so fresh
      // admission cannot treat the binding as empty until retirement finishes.
      let remaining = try Data(contentsOf: fixture.journal)
      XCTAssertEqual(remaining, prior)
      XCTAssertFalse(NativeInstallAdmission.provesNoMutation(remaining))
      XCTAssertFalse(FileManager.default.fileExists(atPath: activeOwnerURL.path))

      // Retrying sees the active 4-record .jsonl with 0 remaining sidecars and
      // cleanly moves .jsonl aside.
      let secondRetirement = UUID()
      XCTAssertTrue(
        NativeAPFSStartJournalRetirement.retireIfUnmutated(
          identity: fixture.identity, in: fixture.root, retirement: secondRetirement,
          owner: geteuid(), collect: { fixture.liveFacts }))
      XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: activeOwnerURL.path))
      let secondRetiredDir = fixture.root.appendingPathComponent(
        "retired-execution-journals/\(secondRetirement.uuidString)", isDirectory: true)
      let secondRetiredJournal = secondRetiredDir.appendingPathComponent(
        fixture.journal.lastPathComponent)
      XCTAssertEqual(try Data(contentsOf: secondRetiredJournal), prior)

      // A fresh run at the same binding with a different valid source owner
      // publishes its new native-source-owner evidence without evidenceChanged.
      try Data().write(to: fixture.journal)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: fixture.journal.path)
      let newOwnerBytes = try JSONSerialization.data(
        withJSONObject: [
          "plan_digest": fixture.approved.planDigest,
          "owner": "00000000-0000-0000-0000-000000000202",
        ], options: [.sortedKeys, .withoutEscapingSlashes])
      do {
        let freshFile = try NativeInstallJournalFile(
          url: fixture.journal, package: fixture.package, owner: geteuid())
        try freshFile.transaction {
          try freshFile.initialize(fixture.transcript)
          try freshFile.publishEvidence(newOwnerBytes, identifier: "native-source-owner")
          XCTAssertEqual(try freshFile.readEvidence("native-source-owner"), newOwnerBytes)
        }
      }

      // Verify the same interrupted-retirement recovery through
      // retireIfAbandonedAndUnmutated.
      let abandoned = try Fixture(kind: "resize")
      defer { abandoned.remove() }
      _ = try abandoned.writeAPFSStartOnlyJournal()
      try abandoned.writeJobRecord(
        in: "abandoned-installation-jobs", phase: .failed, abandonedAt: Date())
      XCTAssertFalse(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: abandoned.package, in: abandoned.root, owner: geteuid(),
          collect: { abandoned.liveFacts }, beforeJournalMove: { false }))
      XCTAssertTrue(FileManager.default.fileExists(atPath: abandoned.journal.path))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: abandoned.journal.path + ownerSuffix))
      XCTAssertTrue(
        NativeAPFSStartJournalRetirement.retireIfAbandonedAndUnmutated(
          for: abandoned.package, in: abandoned.root, owner: geteuid(),
          collect: { abandoned.liveFacts }))
      XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.journal.path))
    }

    func testAbandonJobEndpointRetiresOnlyFailedJobsUnderHelperWorkLock() async throws {
      struct UnusedExecutor: ImportedEngineHandoffExecuting {
        func execute(
          _ package: ImportedEngineHandoffPackage,
          authorization: MachineOwnerAuthorization,
          operation: EngineHandoffOperation
        ) async throws -> Data { Data() }
      }
      struct AcceptingValidator: MachineOwnerCredentialValidating {
        func validate(_ authorization: MachineOwnerAuthorization) throws {}
      }
      final class Counter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        private var observedBusy = false
        func record(workIsIdle: Bool) {
          lock.withLock {
            count += 1
            if !workIsIdle { observedBusy = true }
          }
        }
        var calls: Int { lock.withLock { count } }
        var sawBusy: Bool { lock.withLock { observedBusy } }
      }

      // 1. Same-boot .interrupted job abandoned via XPC must NEVER retire the journal.
      do {
        let fixture = try Fixture(kind: "resize")
        defer { fixture.remove() }
        _ = try fixture.writeAPFSStartOnlyJournal()
        let firstWork = HelperWorkState()
        let firstServer = ClosedEngineHelperServer(
          workingDirectory: fixture.root, executor: UnusedExecutor(),
          credentialValidator: AcceptingValidator(),
          removalDisks: MacRemovalDiskOperator(), removalAdminValidator: { _ in },
          work: firstWork, currentBootSessionUUID: { "boot-1" })
        let ticket = try InstallerJobTicket(
          bindingDigest: fixture.package.bindingDigest, selection: AuroraInstallationSelection())
        let startRequest = InstallerJobStartRequest(
          ticket: ticket, operation: "install",
          installConf: try InstallConf(encrypt: true, lane: "stable").serializedData)
        XCTAssertTrue(try firstServer.jobs.begin(startRequest, initiatingUID: 501))
        try firstServer.jobs.admitted(ticket.identifier, package: fixture.package)

        let counter = Counter()
        let restartedWork = HelperWorkState()
        let restartedServer = ClosedEngineHelperServer(
          workingDirectory: fixture.root, executor: UnusedExecutor(),
          credentialValidator: AcceptingValidator(),
          removalDisks: MacRemovalDiskOperator(), removalAdminValidator: { _ in },
          work: restartedWork, currentBootSessionUUID: { "boot-1" },
          retirementCollect: {
            counter.record(workIsIdle: restartedWork.isIdle)
            return fixture.liveFacts
          })
        let endpoint = ClosedEngineXPCServiceEndpoint(server: restartedServer, initiatingUID: 501)
        let abandonData = try JSONEncoder().encode(InstallerJobAbandonRequest(ticket: ticket))
        let error: NSError? = await withCheckedContinuation { continuation in
          endpoint.abandonJob(request: abandonData) { _, err in continuation.resume(returning: err)
          }
        }
        XCTAssertNil(error)
        XCTAssertEqual(counter.calls, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))
      }

      // 2. .failed job abandoned while helper work is busy skips retirement cleanly.
      do {
        let fixture = try Fixture(kind: "resize")
        defer { fixture.remove() }
        _ = try fixture.writeAPFSStartOnlyJournal()
        let work = HelperWorkState()
        let counter = Counter()
        let server = ClosedEngineHelperServer(
          workingDirectory: fixture.root, executor: UnusedExecutor(),
          credentialValidator: AcceptingValidator(),
          removalDisks: MacRemovalDiskOperator(), removalAdminValidator: { _ in },
          work: work,
          retirementCollect: {
            counter.record(workIsIdle: work.isIdle)
            return fixture.liveFacts
          })
        let ticket = try InstallerJobTicket(
          bindingDigest: fixture.package.bindingDigest, selection: AuroraInstallationSelection())
        let startRequest = InstallerJobStartRequest(
          ticket: ticket, operation: "install",
          installConf: try InstallConf(encrypt: true, lane: "stable").serializedData)
        XCTAssertTrue(try server.jobs.begin(startRequest, initiatingUID: 501))
        try server.jobs.admitted(ticket.identifier, package: fixture.package)
        let failure = NativeInstallerExecutionError.engineFailed(
          EngineFailureReport(
            notice: EngineFailureNotice(
              reason: .unclassified, exitStatus: 1, diskUnchanged: false,
              summary: "APFS resize failed."),
            redactedStandardErrorTail: ""))
        _ = server.jobs.finish(ticket.identifier, result: .failure(failure))
        try work.beginJob()
        defer { work.endJob() }

        let endpoint = ClosedEngineXPCServiceEndpoint(server: server, initiatingUID: 501)
        let abandonData = try JSONEncoder().encode(InstallerJobAbandonRequest(ticket: ticket))
        let error: NSError? = await withCheckedContinuation { continuation in
          endpoint.abandonJob(request: abandonData) { _, err in continuation.resume(returning: err)
          }
        }
        XCTAssertNil(error)
        XCTAssertEqual(counter.calls, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.journal.path))
      }

      // 3. .failed job abandoned while idle acquires helper work across retirement and retires.
      do {
        let fixture = try Fixture(kind: "resize")
        defer { fixture.remove() }
        _ = try fixture.writeAPFSStartOnlyJournal()
        let work = HelperWorkState()
        let counter = Counter()
        let server = ClosedEngineHelperServer(
          workingDirectory: fixture.root, executor: UnusedExecutor(),
          credentialValidator: AcceptingValidator(),
          removalDisks: MacRemovalDiskOperator(), removalAdminValidator: { _ in },
          work: work,
          retirementCollect: {
            counter.record(workIsIdle: work.isIdle)
            return fixture.liveFacts
          })
        let ticket = try InstallerJobTicket(
          bindingDigest: fixture.package.bindingDigest, selection: AuroraInstallationSelection())
        let startRequest = InstallerJobStartRequest(
          ticket: ticket, operation: "install",
          installConf: try InstallConf(encrypt: true, lane: "stable").serializedData)
        XCTAssertTrue(try server.jobs.begin(startRequest, initiatingUID: 501))
        try server.jobs.admitted(ticket.identifier, package: fixture.package)
        let failure = NativeInstallerExecutionError.engineFailed(
          EngineFailureReport(
            notice: EngineFailureNotice(
              reason: .unclassified, exitStatus: 1, diskUnchanged: false,
              summary: "APFS resize failed."),
            redactedStandardErrorTail: ""))
        _ = server.jobs.finish(ticket.identifier, result: .failure(failure))

        let endpoint = ClosedEngineXPCServiceEndpoint(server: server, initiatingUID: 501)
        let abandonData = try JSONEncoder().encode(InstallerJobAbandonRequest(ticket: ticket))
        let error: NSError? = await withCheckedContinuation { continuation in
          endpoint.abandonJob(request: abandonData) { _, err in continuation.resume(returning: err)
          }
        }
        XCTAssertNil(error)
        XCTAssertEqual(counter.calls, 1)
        XCTAssertTrue(counter.sawBusy)
        XCTAssertTrue(work.isIdle)
        XCTAssertFalse(FileManager.default.fileExists(atPath: fixture.journal.path))
      }
    }

    private final class Fixture: @unchecked Sendable {
      let root: URL
      let journal: URL
      let package: ImportedEngineHandoffPackage
      let identity: InstallerJobPlanIdentity
      let deviceIdentifier: String
      let originalDisk: NativeCollectedDisk
      let firmware: NativeFirmwareSelection
      let approved: ValidatedEnginePlan
      let transcript: Data
      var snapshot: RemovalSnapshot
      var containers: [NativeContainerFacts]

      init(kind: String) throws {
        let file = try XCTUnwrap(
          Bundle.module.url(
            forResource: "native-inspection-vectors", withExtension: "json",
            subdirectory: "Fixtures"))
        let document =
          try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let vector = (document["vectors"] as! [[String: Any]])[0]
        func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
          try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
        }
        deviceIdentifier = vector["device"] as! String
        let hardware = try decode(NativeInspectionHardware.self, vector["hardware"]!)
        let disk = NativeCollectedDisk(
          snapshot: try decode(RemovalSnapshot.self, vector["snapshot"]!),
          containers: try decode([NativeContainerFacts].self, vector["containers"]!))
        originalDisk = disk
        snapshot = disk.snapshot
        containers = disk.containers
        let metadataBytes = try JSONSerialization.data(
          withJSONObject: vector["metadata"]!, options: [.sortedKeys])
        let metadata = try NativeInstallationMetadata(data: metadataBytes)
        firmware = try NativeFirmwareSelection.choose(
          deviceIdentifier: deviceIdentifier,
          facts: .init(deviceIdentifier: deviceIdentifier, hardware: hardware),
          metadata: metadata, policy: NativeInspectionPolicy.sealed())
        let inspection = try AppleInstallerTrustCore().validateEngineTranscript(
          NativeDiskInventory.transcript(
            device: deviceIdentifier, snapshot: disk.snapshot,
            containers: disk.containers, metadata: metadata, stubBytes: firmware.stubBytes))
        let inventory = try XCTUnwrap(inspection.inventory)
        let candidate = try XCTUnwrap(inventory.candidates.first { $0.kind == kind })
        let planIdentity = try NativePlanIdentity(
          engineVersion: "native-test",
          engineDigest: SHA256Digest(hashing: Data("engine".utf8)).rawValue,
          metadataDigest: SHA256Digest(hashing: metadataBytes).rawValue,
          payloadDigest: SHA256Digest(hashing: Data("payload".utf8)).rawValue)
        transcript = try NativeInstallerPlanner.transcript(
          inspection: inspection,
          request: NativePlanRequest(
            inventory: inventory, candidate: candidate,
            requestedLengthBytes: UInt64(kind == "resize" ? 40 : 80) << 30),
          identity: planIdentity)
        approved = try XCTUnwrap(
          AppleInstallerTrustCore().validateEngineTranscript(transcript).plan)
        root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let imported = root.appendingPathComponent("imported")
        let journals = root.appendingPathComponent("execution-journals")
        for path in [root, imported, journals] {
          try FileManager.default.createDirectory(
            at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let binding = "sha256:" + String(repeating: "c", count: 64)
        journal = journals.appendingPathComponent(String(binding.dropFirst(7)) + ".jsonl")
        package = ImportedEngineHandoffPackage(
          packageURL: imported, manifestURL: imported.appendingPathComponent("manifest.json"),
          requestURL: imported.appendingPathComponent("request.json"),
          identityURL: imported.appendingPathComponent("identity.json"),
          metadataURL: imported.appendingPathComponent("metadata.json"),
          payloadURL: imported.appendingPathComponent("payload.zip"),
          restoreImageURL: imported.appendingPathComponent(RestoreImageHelper.fileName),
          bindingDigest: binding, planDigest: approved.planDigest,
          deviceIdentifier: approved.deviceIdentifier,
          storeIdentifier: approved.storeIdentifier)
        identity = InstallerJobPlanIdentity(package: package)
        try Data().write(to: journal)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o600], ofItemAtPath: journal.path)
      }

      var liveFacts: NativeAPFSStartJournalRetirement.LiveDiskFacts {
        NativeAPFSStartJournalRetirement.LiveDiskFacts(
          deviceIdentifier: deviceIdentifier,
          disk: NativeCollectedDisk(snapshot: snapshot, containers: containers))
      }

      func writeAPFSStartOnlyJournal(includeCheckpoint: Bool = false) throws -> Data {
        let file = try NativeInstallJournalFile(
          url: journal, package: package, owner: geteuid())
        return try file.transaction {
          try file.initialize(transcript)
          let ownerBytes = try JSONSerialization.data(
            withJSONObject: ["plan_digest": approved.planDigest],
            options: [.sortedKeys, .withoutEscapingSlashes])
          try file.publishEvidence(ownerBytes, identifier: "native-source-owner")
          try file.append(
            type: "event",
            payload: ["plan_digest": approved.planDigest, "name": "apfs_preparation_started"],
            before: try file.readJournal())
          if includeCheckpoint {
            let evidence = try JSONSerialization.data(
              withJSONObject: ["plan_digest": approved.planDigest],
              options: [.sortedKeys, .withoutEscapingSlashes])
            try file.publishEvidence(evidence, identifier: "apfs-target-prepared")
            try file.append(
              type: "checkpoint",
              payload: [
                "plan_digest": approved.planDigest, "identifier": "apfs-target-prepared",
                "phase": "apfs_preparation",
                "evidence_digest": SHA256Digest(hashing: evidence).rawValue,
              ], before: try file.readJournal())
          }
          return try file.readJournal()
        }
      }

      @discardableResult
      func writeJobRecord(
        in subdir: String, phase: InstallerJobPhase, abandonedAt: Date?,
        diskUnchanged: Bool? = nil
      ) throws -> String {
        struct SyntheticFailure: Encodable {
          let diskUnchanged: Bool
        }
        struct SyntheticRecord: Encodable {
          let format: Int
          let identifier: UUID
          let bindingDigest: String
          let phase: InstallerJobPhase
          let plan: InstallerJobPlanIdentity
          let failure: SyntheticFailure?
          let abandonedAt: Date?
        }
        let dir = root.appendingPathComponent(subdir, isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
          try FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let id = UUID()
        let name = id.uuidString.lowercased() + ".json"
        let url = dir.appendingPathComponent(name)
        let record = SyntheticRecord(
          format: 1, identifier: id, bindingDigest: package.bindingDigest, phase: phase,
          plan: identity, failure: diskUnchanged.map(SyntheticFailure.init),
          abandonedAt: abandonedAt)
        try JSONEncoder().encode(record).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        return name
      }

      func remove() { try? FileManager.default.removeItem(at: root) }
    }
  }
#endif
