#if os(macOS)
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest
  import RecoveryAccountCore

  @testable import AuroraAppleInstallerTrustCore

  final class ClosedEngineHelperServerTests: XCTestCase {
    func testAccountRequestsCannotRefreshWithoutAValidBoundTargetOrUseAnUnexpectedTemplate()
      async throws
    {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination, executor: executor,
        credentialValidator: AcceptingMachineOwnerCredentialValidator())
      let before = try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path)
      for (action, template) in [
        ("handoff", Data()), ("prepare", Data()), ("inspect", Data("template".utf8)),
        ("finalize", Data("template".utf8)), ("handoff", Data("untrusted template".utf8)),
      ] {
        do {
          _ = try await server.recoveryAccount(
            action: action, ticket: "unknown", username: "", password: Data(),
            recoveryTemplate: template)
          XCTFail("Unexpected account request accepted: \(action)")
        } catch {
          XCTAssertTrue(error is NativeRecoveryTemplateError || error is AccountSetupFailure)
        }
      }
      XCTAssertEqual(
        try FileManager.default.contentsOfDirectory(atPath: fixture.destination.path), before)
    }

    func testEndpointReportsItsHelperVersionAndEmptyWhenItHasNone() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )
      for (endpoint, expected) in [
        (ClosedEngineXPCServiceEndpoint(server: server, version: "28"), "28"),
        (ClosedEngineXPCServiceEndpoint(server: server), ""),
      ] {
        let reported = await withCheckedContinuation { continuation in
          endpoint.helperVersion { continuation.resume(returning: $0) }
        }
        XCTAssertEqual(reported, expected)
      }
    }

    func testPingAndVersionAnswerWithoutWaitingOnTheServer() throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )
      let endpoint = ClosedEngineXPCServiceEndpoint(server: server, version: "28")
      // Both reply before returning: no hop onto the actor, which a long job
      // keeps busy.
      final class Replies: @unchecked Sendable {
        let lock = NSLock()
        var pinged: Bool?
        var version: String?
      }
      let replies = Replies()
      endpoint.ping { value in replies.lock.withLock { replies.pinged = value } }
      endpoint.helperVersion { value in replies.lock.withLock { replies.version = value } }
      replies.lock.withLock {
        XCTAssertEqual(replies.pinged, true)
        XCTAssertEqual(replies.version, "28")
      }
    }

    func testAHelperOutsidePrivilegedHelperToolsLeavesThePackageAppAlone() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )
      // The test runner is not in PrivilegedHelperTools, so the default holds.
      XCTAssertFalse(ClosedEngineXPCServiceEndpoint.runsFromPrivilegedHelperTools())
      let endpoint = ClosedEngineXPCServiceEndpoint(server: server)
      let summary = await withCheckedContinuation { continuation in
        endpoint.retirePackageInstalledApps { continuation.resume(returning: $0) }
      }
      XCTAssertEqual(summary, "not started by the app; nothing changed")
    }

    func testOnlyAnSMJobBlessInstallRetiresThePackageApp() {
      let helper = "/Library/PrivilegedHelperTools/" + InstallerProductIdentity.helperIdentifier
      let marker = [
        InstallerProductIdentity.helperInstallKindEnvironmentVariable:
          InstallerProductIdentity.smJobBlessInstallKind
      ]
      // SMJobBless registers the job linked into the helper, which carries
      // the marker.
      XCTAssertTrue(
        ClosedEngineXPCServiceEndpoint.installedBySMJobBless(
          environment: marker, executablePath: helper))
      // A package installs the same helper at the same path, with a job of
      // its own that carries no marker.
      XCTAssertTrue(
        ClosedEngineXPCServiceEndpoint.runsFromPrivilegedHelperTools(executablePath: helper))
      XCTAssertFalse(
        ClosedEngineXPCServiceEndpoint.installedBySMJobBless(
          environment: [:], executablePath: helper))
      XCTAssertFalse(
        ClosedEngineXPCServiceEndpoint.installedBySMJobBless(
          environment: [InstallerProductIdentity.helperInstallKindEnvironmentVariable: "package"],
          executablePath: helper))
      // A helper run from anywhere else never retires, marker or not.
      XCTAssertFalse(
        ClosedEngineXPCServiceEndpoint.installedBySMJobBless(
          environment: marker,
          executablePath: "/Applications/Aurora Installer.app/Contents/Library/LaunchServices/"
            + InstallerProductIdentity.helperIdentifier))
    }

    func testWorkAndReplacementNeverBothGoAhead() throws {
      let work = HelperWorkState()
      try work.beginJob()
      XCTAssertFalse(work.beginReplacement(token: "A"), "a running job is never cut short")
      XCTAssertThrowsError(try work.beginJob()) {
        XCTAssertEqual($0 as? ClosedEngineHelperError, .busy)
      }
      work.endJob()
      XCTAssertTrue(work.beginReplacement(token: "A"))
      XCTAssertThrowsError(try work.beginJob(), "no job starts once replacement is agreed") {
        XCTAssertEqual($0 as? ClosedEngineHelperError, .beingReplaced)
      }
      work.cancelReplacement(token: "A")
      XCTAssertNoThrow(try work.beginJob())
    }

    func testOnlyOneAppHoldsTheReplacementAtATime() throws {
      // Third review: A waits in a password dialog; B must not get the helper
      // meanwhile, replace it and start work for A to cut short later.
      let work = HelperWorkState()
      XCTAssertTrue(work.beginReplacement(token: "A"))
      XCTAssertFalse(work.beginReplacement(token: "B"))
      XCTAssertTrue(work.beginReplacement(token: "A"), "the holder renews")
      work.cancelReplacement(token: "B")
      XCTAssertThrowsError(try work.beginJob(), "only the holder releases it")
      work.cancelReplacement(token: "A")
      XCTAssertTrue(work.beginReplacement(token: "B"))
    }

    func testAHeldReplacementDoesNotLapseEarly() throws {
      let work = HelperWorkState(replacementLapse: 60)
      XCTAssertTrue(work.beginReplacement(token: "A"))
      XCTAssertFalse(work.beginReplacement(token: "B"), "still held on the monotonic clock")
    }

    func testAnUnrenewedHoldLapsesForOthers() throws {
      let work = HelperWorkState(replacementLapse: 0)
      XCTAssertTrue(work.beginReplacement(token: "A"))
      Thread.sleep(forTimeInterval: 0.01)
      XCTAssertTrue(work.beginReplacement(token: "B"))
    }

    func testAReplacementThatNeverHappensLapses() throws {
      let work = HelperWorkState(replacementLapse: 0)
      XCTAssertTrue(work.beginReplacement(token: "A"))
      Thread.sleep(forTimeInterval: 0.01)
      XCTAssertNoThrow(try work.beginJob())
    }

    func testTheEndpointAgreesToReplacementOnlyWhenIdle() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let work = HelperWorkState()
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator(),
        removalDisks: UnusedRemovalDisks(), removalAdminValidator: { _ in },
        work: work)
      let endpoint = ClosedEngineXPCServiceEndpoint(server: server)
      func prepare() async -> Bool {
        await withCheckedContinuation { c in
          endpoint.prepareForReplacement(token: "A") { c.resume(returning: $0) }
        }
      }
      try work.beginJob()
      let whileWorking = await prepare()
      XCTAssertFalse(whileWorking)
      work.endJob()
      let whenIdle = await prepare()
      XCTAssertTrue(whenIdle)
      do {
        _ = try await server.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("a helper being replaced takes no new work")
      } catch let error as ClosedEngineHelperError {
        XCTAssertEqual(error, .beingReplaced)
      }
      await withCheckedContinuation { c in endpoint.cancelReplacement(token: "A") { c.resume() } }
      XCTAssertNoThrow(try work.beginJob())
    }

    func testStartupRemovesOrphanedNativeRecoveryStagingOnlyWhenWorkIsIdle() throws {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      defer { try? FileManager.default.removeItem(at: root) }

      let orphan = root.appendingPathComponent(
        "native-recovery-\(UUID().uuidString.lowercased())", isDirectory: true)
      try FileManager.default.createDirectory(
        at: orphan, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try Data("staged".utf8).write(to: orphan.appendingPathComponent("manifest.json"))

      let request = InstallerJobStartRequest(
        ticket: try InstallerJobTicket(
          bindingDigest: "sha256:" + String(repeating: "a", count: 64),
          selection: AuroraInstallationSelection(distribution: .fedora, desktop: .gnome)),
        operation: "install",
        installConf: try InstallConf(encrypt: true, lane: "stable").serializedData)
      let priorJobs = InstallerJobRegistry(
        workingDirectory: root, work: HelperWorkState(),
        currentBootSessionUUID: { "boot-session-1" })
      XCTAssertTrue(try priorJobs.begin(request, initiatingUID: 501))

      // Same-boot interrupted job holds work: orphaned staging stays untouched.
      let sameBootServer = ClosedEngineHelperServer(
        workingDirectory: root, executor: NativeInstallerExecutor(),
        credentialValidator: AcceptingMachineOwnerCredentialValidator(),
        removalDisks: UnusedRemovalDisks(), removalAdminValidator: { _ in },
        currentBootSessionUUID: { "boot-session-1" })
      sameBootServer.removeOrphanedRecoveryStaging()
      XCTAssertTrue(FileManager.default.fileExists(atPath: orphan.path))

      // After a reboot, work is idle and orphaned native-recovery-* staging is removed.
      let nextBootServer = ClosedEngineHelperServer(
        workingDirectory: root, executor: NativeInstallerExecutor(),
        credentialValidator: AcceptingMachineOwnerCredentialValidator(),
        removalDisks: UnusedRemovalDisks(), removalAdminValidator: { _ in },
        currentBootSessionUUID: { "boot-session-2" })
      nextBootServer.removeOrphanedRecoveryStaging()
      XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
    }

    func testEndpointRetiresPackageInstalledAppsAndSummarizes() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let applications = fixture.root.appendingPathComponent("Applications", isDirectory: true)
      let contents = applications.appendingPathComponent("Current.app/Contents", isDirectory: true)
      try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
      try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleIdentifier": "com.example.installer"], format: .xml, options: 0
      ).write(to: contents.appendingPathComponent("Info.plist"))
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )
      let endpoint = ClosedEngineXPCServiceEndpoint(
        server: server,
        retirement: PackageInstalledAppRetirement(
          applicationsDirectory: applications,
          privateDirectory: fixture.root.appendingPathComponent("aside", isDirectory: true),
          appNames: ["Current", "Legacy"],
          bundleIdentifier: "com.example.installer", packageOwner: getuid(),
          runningExecutablePaths: { [] }),
        mayRetirePackageApps: true)

      let summary = await withCheckedContinuation { continuation in
        endpoint.retirePackageInstalledApps { continuation.resume(returning: $0) }
      }

      XCTAssertEqual(summary, "Current.app: removed; Legacy.app: absent")
      XCTAssertFalse(FileManager.default.fileExists(atPath: contents.path))
    }

    func testValidPackageExecutesAndImportedCopyIsRemoved() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: executor,
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )

      let result = try await server.submit(
        packageDirectory: source,
        authorization: try machineOwnerAuthorization()
      )
      let executionCount = await executor.executionCount

      XCTAssertEqual(result, fixture.transcript)
      XCTAssertEqual(executionCount, 1)
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testEveryAttemptThatReachesItsJournalReportsWhereItsTimeWent() async throws {
      for fails in [false, true] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = try openDirectory(fixture.source)
        defer { try? source.close() }
        let server = ClosedEngineHelperServer(
          workingDirectory: fixture.destination,
          executor: TimedHandoffExecutor(result: fixture.transcript, fails: fails),
          credentialValidator: AcceptingMachineOwnerCredentialValidator())
        do {
          _ = try await server.submit(
            packageDirectory: source, authorization: try machineOwnerAuthorization())
          XCTAssertFalse(fails)
        } catch {
          XCTAssertTrue(fails)
        }
        let diagnostics = fixture.destination.appendingPathComponent("diagnostics")
        let reports = try FileManager.default.contentsOfDirectory(atPath: diagnostics.path)
          .filter { $0.hasPrefix("installation-timing-") }
        XCTAssertEqual(reports.count, 1)
        let body = try String(
          contentsOf: diagnostics.appendingPathComponent(try XCTUnwrap(reports.first)),
          encoding: .utf8)
        XCTAssertTrue(body.contains(fails ? "outcome: stopped" : "outcome: finished"), body)
        for step in ["credential_validation", "helper_import", "stub_files"] {
          XCTAssertTrue(body.contains(step), body)
        }
        XCTAssertFalse(body.contains("owner-password"))
        let journals = fixture.destination.appendingPathComponent("execution-journals")
        XCTAssertEqual(
          try FileManager.default.contentsOfDirectory(atPath: journals.path)
            .filter { $0.hasSuffix(InstallerTimingRecorder.fileSuffix) }.count, 1)
      }
    }

    func testEngineFailureIsKeptInRootDiagnosticsAndRethrown() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let report = EngineFailureReport(
        notice: EngineFailureNotice(
          reason: .approvedSpaceChanged, exitStatus: 1, diskUnchanged: true,
          summary: "aurora_execution.ExecutionAdmissionError: approved extent changed"),
        redactedStandardErrorTail: "redacted tail\n"
      )
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: FailingHandoffExecutor(error: .engineFailed(report)),
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )

      do {
        _ = try await server.submit(
          packageDirectory: source,
          authorization: try machineOwnerAuthorization()
        )
        XCTFail("Expected the engine failure")
      } catch {
        XCTAssertEqual(
          error as? NativeInstallerExecutionError, .engineFailed(report))
      }
      let diagnostics = fixture.destination.appendingPathComponent("diagnostics")
      let reports = try FileManager.default.contentsOfDirectory(atPath: diagnostics.path)
      XCTAssertEqual(reports.count, 1)
      let body = try String(
        contentsOf: diagnostics.appendingPathComponent(try XCTUnwrap(reports.first)),
        encoding: .utf8)
      XCTAssertTrue(body.contains("redacted tail"))
      XCTAssertFalse(body.contains("owner-password"))
      XCTAssertEqual(
        try importedEntries(in: fixture.destination).map(\.lastPathComponent), ["diagnostics"])
    }

    func testSupportedPackageExecutesWithoutBoardSpecificRefusal() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: executor,
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )

      _ = try await server.submit(
        packageDirectory: source,
        authorization: try machineOwnerAuthorization()
      )
      let executions = await executor.executionCount
      XCTAssertEqual(executions, 1)
    }

    func testTranscriptForSubstitutedPlanIsRejected() async throws {
      let fixture = try makeFixture(
        transcriptPlanMismatch: true
      )
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: executor,
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )

      await assertThrowsErrorAsync(
        try await server.submit(
          packageDirectory: source,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual(
          $0 as? ClosedEngineHelperError,
          .transcriptPlanMismatch
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testTranscriptWithoutCompletionIsRejected() async throws {
      let fixture = try makeFixture(includeCompletion: false)
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: executor,
        credentialValidator: AcceptingMachineOwnerCredentialValidator()
      )

      await assertThrowsErrorAsync(
        try await server.submit(
          packageDirectory: source,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual(
          $0 as? ClosedEngineHelperError,
          .transcriptIncomplete
        )
      }
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testRejectedCredentialCannotReachEngineOrImportedState() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: executor,
        credentialValidator: RejectingMachineOwnerCredentialValidator()
      )

      await assertThrowsErrorAsync(
        try await server.submit(
          packageDirectory: source,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual(
          $0 as? ClosedEngineHelperError,
          .invalidMachineOwnerCredentials
        )
      }
      let executionCount = await executor.executionCount
      XCTAssertEqual(executionCount, 0)
      XCTAssertTrue(try importedEntries(in: fixture.destination).isEmpty)
    }

    func testWriteInstallConfRejectsRequestsBeforeACompletedPlan() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let disks = RecordingESPDisks()
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator(),
        removalDisks: UnusedRemovalDisks(),
        removalAdminValidator: { _ in },
        espDisks: disks
      )
      await assertThrowsErrorAsync(
        try await server.writeInstallConf(
          document: try InstallConf(encrypt: true, lane: "stable").serializedData,
          storeIdentifier: "disk0",
          offsetBytes: 447_750_000_000,
          lengthBytes: 107_374_182_400,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual($0 as? ClosedEngineHelperError, .installConfPlanIncomplete)
      }
      XCTAssertEqual(disks.mountCalls, 0)
    }

    func testWriteInstallConfUsesHelperOwnedPlanAndRejectsMismatchAndReplay() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let disks = RecordingESPDisks(partitions: [
        .init(
          identifier: "disk0s5", storeIdentifier: "disk0", type: "EFI",
          name: "EFI - OMARC", offsetBytes: 447_750_000_000, lengthBytes: 500_000_000)
      ])
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator(),
        removalDisks: UnusedRemovalDisks(),
        removalAdminValidator: { _ in },
        espDisks: disks
      )
      _ = try await server.submit(
        packageDirectory: source,
        authorization: try machineOwnerAuthorization()
      )
      await assertThrowsErrorAsync(
        try await server.writeInstallConf(
          document: try InstallConf(encrypt: false, lane: "rc").serializedData,
          storeIdentifier: "disk1",
          offsetBytes: 447_750_000_000,
          lengthBytes: 107_374_182_400,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual($0 as? ClosedEngineHelperError, .installConfTargetMismatch)
      }
      XCTAssertEqual(disks.mountCalls, 0)
      try await server.writeInstallConf(
        document: try InstallConf(encrypt: false, lane: "rc").serializedData,
        storeIdentifier: "disk0",
        offsetBytes: 447_750_000_000,
        lengthBytes: 107_374_182_400,
        authorization: try machineOwnerAuthorization()
      )
      XCTAssertEqual(disks.mountCalls, 1)
      await assertThrowsErrorAsync(
        try await server.writeInstallConf(
          document: try InstallConf(encrypt: false, lane: "rc").serializedData,
          storeIdentifier: "disk0",
          offsetBytes: 447_750_000_000,
          lengthBytes: 107_374_182_400,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual($0 as? ClosedEngineHelperError, .installConfReplay)
      }
      XCTAssertEqual(disks.mountCalls, 1)
    }

    func testWriteInstallConfMarksConsumedWhenUnmountFailsAfterAConfirmedWrite() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let disks = RecordingESPDisks(
        partitions: [
          .init(
            identifier: "disk0s5", storeIdentifier: "disk0", type: "EFI",
            name: "EFI - OMARC", offsetBytes: 447_750_000_000, lengthBytes: 500_000_000)
        ],
        unmountFailuresRemaining: 1
      )
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination,
        executor: RecordingHandoffExecutor(result: fixture.transcript),
        credentialValidator: AcceptingMachineOwnerCredentialValidator(),
        removalDisks: UnusedRemovalDisks(),
        removalAdminValidator: { _ in },
        espDisks: disks
      )
      _ = try await server.submit(
        packageDirectory: source,
        authorization: try machineOwnerAuthorization()
      )
      await assertThrowsErrorAsync(
        try await server.writeInstallConf(
          document: try InstallConf(encrypt: false, lane: "rc").serializedData,
          storeIdentifier: "disk0",
          offsetBytes: 447_750_000_000,
          lengthBytes: 107_374_182_400,
          authorization: try machineOwnerAuthorization()
        )
      ) { XCTAssertEqual($0 as? InstallConfESPError, .unmountFailed) }
      XCTAssertEqual(disks.mountCalls, 1)
      await assertThrowsErrorAsync(
        try await server.writeInstallConf(
          document: try InstallConf(encrypt: false, lane: "rc").serializedData,
          storeIdentifier: "disk0",
          offsetBytes: 447_750_000_000,
          lengthBytes: 107_374_182_400,
          authorization: try machineOwnerAuthorization()
        )
      ) {
        XCTAssertEqual($0 as? ClosedEngineHelperError, .installConfReplay)
      }
      XCTAssertEqual(disks.mountCalls, 1)
    }

    func testRegisteredJobCompletesInstallConfAfterTheFirstClientGoesAway() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let disks = RecordingESPDisks(partitions: [
        .init(
          identifier: "disk0s5", storeIdentifier: "disk0", type: "EFI",
          name: "EFI - OMARC", offsetBytes: 447_750_000_000, lengthBytes: 500_000_000)
      ])
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination, executor: executor,
        credentialValidator: AcceptingMachineOwnerCredentialValidator(),
        removalDisks: UnusedRemovalDisks(), removalAdminValidator: { _ in }, espDisks: disks)
      let endpoint = ClosedEngineXPCServiceEndpoint(server: server, initiatingUID: 501)
      let binding = digest(Data("binding".utf8))
      let ticket = try InstallerJobTicket(
        bindingDigest: binding, selection: AuroraInstallationSelection())
      let request = try JSONEncoder().encode(
        InstallerJobStartRequest(
          ticket: ticket, operation: "install",
          installConf: try InstallConf(encrypt: true, lane: "stable").serializedData))
      // No reply continuation or progress client survives the initial submission.
      let authorization = try machineOwnerAuthorization()
      endpoint.startJob(
        request: request, packageDirectory: source, machineOwner: authorization.username,
        password: authorization.password, reply: { _, _ in })
      var snapshot: InstallerJobSnapshot?
      for _ in 0..<500 {
        snapshot = try server.jobs.status(
          InstallerJobStatusRequest(ticket: ticket, journalOffset: 0), initiatingUID: 501)
        if snapshot?.phase == .succeeded || snapshot?.phase == .failed { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      let finished = try XCTUnwrap(snapshot)
      let (transcript, handoff) = try finished.requireResult()
      XCTAssertEqual(transcript, fixture.transcript)
      XCTAssertEqual(handoff, .recorded)
      XCTAssertEqual(disks.mountCalls, 1)
      let executed = await executor.executionCount
      XCTAssertEqual(executed, 1)
      let duplicate = try JSONDecoder().decode(InstallerJobStartRequest.self, from: request)
      XCTAssertFalse(try server.jobs.begin(duplicate, initiatingUID: 501))
      XCTAssertThrowsError(
        try server.jobs.status(
          InstallerJobStatusRequest(ticket: ticket, journalOffset: 0), initiatingUID: 502))
    }

    func testBusyStartExplicitlyReportsNotAdmittedAndRunsNoExecutor() async throws {
      let fixture = try makeFixture()
      defer { try? FileManager.default.removeItem(at: fixture.root) }
      let source = try openDirectory(fixture.source)
      defer { try? source.close() }
      let executor = RecordingHandoffExecutor(result: fixture.transcript)
      let server = ClosedEngineHelperServer(
        workingDirectory: fixture.destination, executor: executor,
        credentialValidator: AcceptingMachineOwnerCredentialValidator())
      try server.work.beginJob()
      defer { server.work.endJob() }
      let endpoint = ClosedEngineXPCServiceEndpoint(server: server, initiatingUID: 501)
      let ticket = try InstallerJobTicket(
        bindingDigest: digest(Data("binding".utf8)), selection: AuroraInstallationSelection())
      let request = try JSONEncoder().encode(
        InstallerJobStartRequest(
          ticket: ticket, operation: "install",
          installConf: try InstallConf(encrypt: true, lane: "stable").serializedData))
      let reply: NSError? = await withCheckedContinuation { continuation in
        endpoint.startJob(
          request: request, packageDirectory: source, machineOwner: "owner",
          password: Data("not retained".utf8)
        ) { _, error in continuation.resume(returning: error) }
      }
      XCTAssertEqual(
        InstallerJobXPCCodec.decodedError(try XCTUnwrap(reply)) as? InstallerJobError, .notAdmitted)
      let executed = await executor.executionCount
      XCTAssertEqual(executed, 0)
      XCTAssertThrowsError(
        try server.jobs.status(
          InstallerJobStatusRequest(ticket: ticket, journalOffset: 0), initiatingUID: 501))
    }

    func testRecoveryRetryAfterRelaunchUsesOnlyTheRetainedPackageAndHardCodedOperation()
      async throws
    {
      for tampered in [false, true] {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.root) }
        let source = try openDirectory(fixture.source)
        defer { try? source.close() }
        let first = ClosedEngineHelperServer(
          workingDirectory: fixture.destination,
          executor: FailingHandoffExecutor(error: .recoveryAuthorizationFailed),
          credentialValidator: AcceptingMachineOwnerCredentialValidator(),
          removalDisks: UnusedRemovalDisks(), removalAdminValidator: { _ in },
          retryEligibility: { _ in true })
        let ticket = try InstallerJobTicket(
          bindingDigest: digest(Data("binding".utf8)), selection: AuroraInstallationSelection())
        let request = InstallerJobStartRequest(
          ticket: ticket, operation: "install",
          installConf: try InstallConf(encrypt: false, lane: "rc").serializedData)
        XCTAssertTrue(try first.jobs.begin(request, initiatingUID: 501))
        do {
          _ = try await first.executeRegisteredJob(
            packageDirectory: source,
            authorization: try machineOwnerAuthorization(), operation: .install,
            identifier: ticket.identifier, installConf: try InstallConf.parse(request.installConf))
          XCTFail("Expected a Recovery handoff failure")
        } catch { first.jobs.finish(ticket.identifier, result: .failure(error)) }
        let directories = try FileManager.default.contentsOfDirectory(
          at: fixture.destination, includingPropertiesForKeys: nil
        )
        .filter { $0.lastPathComponent.hasPrefix("imported-handoff-") }
        let retained = try XCTUnwrap(directories.first)
        XCTAssertEqual(directories.count, 1)
        if tampered {
          let payload = retained.appendingPathComponent("aurora.img.zst")
          XCTAssertEqual(chmod(payload.path, 0o600), 0)
          try Data("corrupt".utf8).write(to: payload)
        }
        let disks = RecordingESPDisks(partitions: [
          .init(
            identifier: "disk0s5", storeIdentifier: "disk0", type: "EFI", name: "EFI - OMARC",
            offsetBytes: 447_750_000_000, lengthBytes: 500_000_000)
        ])
        let executor = RecoveryOnlyHandoffExecutor(result: fixture.transcript)
        let restarted = ClosedEngineHelperServer(
          workingDirectory: fixture.destination, executor: executor,
          credentialValidator: AcceptingMachineOwnerCredentialValidator(),
          removalDisks: UnusedRemovalDisks(), removalAdminValidator: { _ in }, espDisks: disks,
          retryEligibility: { _ in true })
        let attempt = InstallerJobRecoveryRequest(ticket: ticket, attempt: UUID())
        XCTAssertTrue(try restarted.jobs.beginRecoveryRetry(attempt, initiatingUID: 501))
        XCTAssertFalse(try restarted.jobs.beginRecoveryRetry(attempt, initiatingUID: 501))
        do {
          let result = try await restarted.retryRegisteredJob(
            identifier: ticket.identifier,
            authorization: try machineOwnerAuthorization())
          restarted.finishRegisteredJob(ticket.identifier, result: .success(result))
        } catch { restarted.finishRegisteredJob(ticket.identifier, result: .failure(error)) }
        let snapshot = try restarted.jobs.status(
          InstallerJobStatusRequest(ticket: ticket, journalOffset: 0), initiatingUID: 501)
        let operations = await executor.operations
        if tampered {
          XCTAssertTrue(operations.isEmpty)
          XCTAssertEqual(snapshot.phase, .interrupted)
          XCTAssertTrue(FileManager.default.fileExists(atPath: retained.path))
          XCTAssertFalse(restarted.work.beginReplacement(token: "replacement"))
        } else {
          XCTAssertEqual(operations, [.retryRecoveryAuthorization])
          XCTAssertEqual(try snapshot.requireResult().1, .recorded)
          XCTAssertFalse(snapshot.recoveryRetryAvailable)
          XCTAssertEqual(disks.mountCalls, 1)
          XCTAssertFalse(FileManager.default.fileExists(atPath: retained.path))
          XCTAssertFalse(try restarted.jobs.beginRecoveryRetry(attempt, initiatingUID: 501))
        }
      }
    }

    private func makeFixture(
      deviceIdentifier: String = "apple,j314s",
      transcriptPlanMismatch: Bool = false,
      includeCompletion: Bool = true
    ) throws -> HelperServerFixture {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "aurora-helper-server-\(UUID().uuidString.lowercased())",
        isDirectory: true
      )
      let source = root.appendingPathComponent("source", isDirectory: true)
      let destination = root.appendingPathComponent(
        "destination",
        isDirectory: true
      )
      try FileManager.default.createDirectory(
        at: source,
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700]
      )
      try FileManager.default.createDirectory(
        at: destination,
        withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700]
      )

      let metadata = Data("metadata".utf8)
      let payload = Data("payload-a".utf8)
      // Packages name the built-in native engine; none carries an archive.
      let engineDigest = NativeExecutionIdentity.digest
      let metadataDigest = digest(metadata)
      let payloadDigest = digest(payload)
      try writePrivate(
        metadata,
        to: source.appendingPathComponent("installer-data.json")
      )
      try writePrivate(
        payload,
        to: source.appendingPathComponent("aurora.img.zst")
      )

      let layoutDigest = lengthPrefixedDigest(
        [
          "disk0", "free", "disk0s3", "447750000000", "107374182400",
        ],
        prefix: "sha256:"
      )
      let requiredHumanSteps = [
        "enterOneTrueRecovery",
        "authenticateMachineOwner",
      ]
      let engineVersion = NativeExecutionIdentity.version
      let requestPlanDigest = lengthPrefixedDigest(
        [
          deviceIdentifier, "disk0", layoutDigest, "free", "disk0s3",
          "447750000000", "107374182400", engineVersion,
          engineDigest, metadataDigest, payloadDigest,
          requiredHumanSteps.joined(separator: ","),
        ],
        prefix: ""
      )
      let transcriptEngineDigest =
        transcriptPlanMismatch
        ? "sha256:" + String(repeating: "d", count: 64)
        : engineDigest
      let transcriptMetadataDigest =
        transcriptPlanMismatch
        ? "sha256:" + String(repeating: "e", count: 64)
        : metadataDigest
      let transcriptPayloadDigest =
        transcriptPlanMismatch
        ? "sha256:" + String(repeating: "f", count: 64)
        : payloadDigest
      let transcriptPlanDigest = lengthPrefixedDigest(
        [
          deviceIdentifier, "disk0", layoutDigest, "free", "disk0s3",
          "447750000000", "107374182400", engineVersion,
          transcriptEngineDigest, transcriptMetadataDigest,
          transcriptPayloadDigest,
          requiredHumanSteps.joined(separator: ","),
        ],
        prefix: ""
      )
      let bindingDigest = digest(Data("binding".utf8))
      let decoder = Data("decoder".utf8)
      try writePrivate(decoder, to: source.appendingPathComponent(RestoreImageHelper.fileName))
      let manifest = Data(
        """
        {"format":2,"binding_digest":"\(bindingDigest)","request_file":"request.json","identity_file":"identity.json","metadata":{"file_name":"installer-data.json","digest":"\(metadataDigest)","size_bytes":\(metadata.count)},"payload":{"file_name":"aurora.img.zst","digest":"\(payloadDigest)","size_bytes":\(payload.count)},"restore_image":{"file_name":"\(RestoreImageHelper.fileName)","digest":"\(digest(decoder))","size_bytes":\(decoder.count)}}
        """.utf8
      )
      let request = Data(
        """
        {"format":1,"operation":"install","plan_digest":"\(requestPlanDigest)","device_identifier":"\(deviceIdentifier)","store_identifier":"disk0","layout_digest":"\(layoutDigest)","candidate_kind":"free","source_identifier":"disk0s3","offset_bytes":447750000000,"length_bytes":107374182400,"engine_version":"\(engineVersion)","required_human_steps":["enterOneTrueRecovery","authenticateMachineOwner"]}
        """.utf8
      )
      let identity = Data(
        """
        {"format":1,"binding_digest":"\(bindingDigest)","trust_root_fingerprint":"\(digest(Data("root".utf8)))","catalog_sequence":40,"catalog_payload_digest":"\(digest(Data("catalog".utf8)))","plan_digest":"\(requestPlanDigest)","engine_digest":"\(engineDigest)","metadata_digest":"\(metadataDigest)","payload_digest":"\(payloadDigest)"}
        """.utf8
      )
      try writePrivate(
        manifest,
        to: source.appendingPathComponent("manifest.json")
      )
      try writePrivate(
        request,
        to: source.appendingPathComponent("request.json")
      )
      try writePrivate(
        identity,
        to: source.appendingPathComponent("identity.json")
      )

      var lines = [
        #"{"schema_version":1,"sequence":1,"type":"inspection","payload":{"device_identifier":"apple,j314s","support":"supported"}}"#,
        #"{"schema_version":1,"sequence":2,"type":"inventory","payload":{"layout_digest":"\#(layoutDigest)","system_store_identifier":"disk0","candidates":[{"kind":"free","source_identifier":"disk0s3","offset_bytes":447750000000,"length_bytes":107374182400,"minimum_install_bytes":67501226240,"minimum_container_bytes":0}]}}"#,
        #"{"schema_version":1,"sequence":3,"type":"plan","payload":{"plan_digest":"\#(transcriptPlanDigest)","device_identifier":"apple,j314s","store_identifier":"disk0","layout_digest":"\#(layoutDigest)","candidate_kind":"free","source_identifier":"disk0s3","offset_bytes":447750000000,"length_bytes":107374182400,"engine_version":"\#(engineVersion)","engine_digest":"\#(transcriptEngineDigest)","metadata_digest":"\#(transcriptMetadataDigest)","payload_digest":"\#(transcriptPayloadDigest)","required_human_steps":["enterOneTrueRecovery","authenticateMachineOwner"]}}"#,
      ]
      if includeCompletion {
        lines.append(
          #"{"schema_version":1,"sequence":4,"type":"completion","payload":{"plan_digest":"\#(transcriptPlanDigest)","outcome":"awaiting_recovery"}}"#
        )
      }
      let transcript = Data((lines.joined(separator: "\n") + "\n").utf8)
      return HelperServerFixture(
        root: root,
        source: source,
        destination: destination,
        transcript: transcript
      )
    }

    private func openDirectory(_ url: URL) throws -> FileHandle {
      let descriptor = Darwin.open(
        url.path,
        O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
      )
      guard descriptor >= 0 else {
        throw CocoaError(.fileReadUnknown)
      }
      return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private func writePrivate(_ data: Data, to url: URL) throws {
      try data.write(to: url, options: .withoutOverwriting)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o400],
        ofItemAtPath: url.path
      )
    }

    private func importedEntries(in directory: URL) throws -> [URL] {
      try FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil
      )
    }

    private func digest(_ data: Data) -> String {
      "sha256:"
        + SHA256.hash(data: data)
        .map { String(format: "%02x", $0) }
        .joined()
    }

    private func machineOwnerAuthorization() throws
      -> MachineOwnerAuthorization
    {
      try MachineOwnerAuthorization(
        username: "mina",
        password: Data("owner-password".utf8)
      )
    }

    private func lengthPrefixedDigest(
      _ fields: [String],
      prefix: String
    ) -> String {
      let canonical =
        fields
        .map { "\($0.utf8.count):\($0)" }
        .joined(separator: "|")
      let value = SHA256.hash(data: Data(canonical.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
      return prefix + value
    }
  }

  private actor RecordingHandoffExecutor: ImportedEngineHandoffExecuting {
    private(set) var executionCount = 0
    private let result: Data

    init(result: Data) {
      self.result = result
    }

    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      executionCount += 1
      return result
    }
  }

  private actor RecoveryOnlyHandoffExecutor: ImportedEngineHandoffExecuting {
    let result: Data
    private(set) var operations: [EngineHandoffOperation] = []
    init(result: Data) { self.result = result }
    func execute(
      _ package: ImportedEngineHandoffPackage, authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      operations.append(operation)
      return result
    }
  }

  /// Reaches its journal's directory and measures one step, as the real
  /// executor does.
  private struct TimedHandoffExecutor: ImportedEngineHandoffExecuting {
    let result: Data
    let fails: Bool

    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      try FileManager.default.createDirectory(
        at: package.packageURL.deletingLastPathComponent()
          .appendingPathComponent("execution-journals", isDirectory: true),
        withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try InstallerPerformance.measure("stub_files") {
        if fails { throw NativeInstallerExecutionError.restoreImageUnavailable }
      }
      return result
    }
  }

  private struct FailingHandoffExecutor: ImportedEngineHandoffExecuting {
    let error: NativeInstallerExecutionError

    func execute(
      _ package: ImportedEngineHandoffPackage,
      authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      throw error
    }
  }

  private struct AcceptingMachineOwnerCredentialValidator:
    MachineOwnerCredentialValidating
  {
    func validate(_ authorization: MachineOwnerAuthorization) throws {}
  }

  private struct RejectingMachineOwnerCredentialValidator:
    MachineOwnerCredentialValidating
  {
    func validate(_ authorization: MachineOwnerAuthorization) throws {
      throw MachineOwnerCredentialValidationError.rejected
    }
  }

  private struct HelperServerFixture {
    let root: URL
    let source: URL
    let destination: URL
    let transcript: Data
  }

  private struct UnusedRemovalDisks: RemovalDiskOperating {
    func snapshot() throws -> RemovalSnapshot {
      RemovalSnapshot(
        disk: "disk0",
        devicePath: "/dev/disk0",
        diskSize: 1,
        macOSStoreUUID: "store",
        macOSContainerUUID: "container",
        partitions: [],
        containers: []
      )
    }
    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence {
      throw RemovalFailure(message: "unused")
    }
    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup { .unknown }
    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization
    ) throws {}
    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64 { 0 }
    func deleteContainer(_ stub: RemovalPartition, disk: String) throws {}
    func erasePartition(_ partition: RemovalPartition, disk: String) throws {}
    func growContainer(_ macOS: RemovalPartition, disk: String) throws {}
  }

  private final class RecordingESPDisks: InstallConfESPDiskOperating, @unchecked Sendable {
    let partitionsToReturn: [InstallConfESPPartition]
    var unmountFailuresRemaining: Int
    private(set) var mountCalls = 0

    init(
      partitions: [InstallConfESPPartition] = [],
      unmountFailuresRemaining: Int = 0
    ) {
      partitionsToReturn = partitions
      self.unmountFailuresRemaining = unmountFailuresRemaining
    }

    func partitions(on storeIdentifier: String) throws -> [InstallConfESPPartition] {
      partitionsToReturn.filter { $0.storeIdentifier == storeIdentifier }
    }

    func mount(_ identifier: String, at mountPoint: URL) throws {
      mountCalls += 1
      try FileManager.default.createDirectory(
        at: mountPoint, withIntermediateDirectories: true)
    }

    func unmount(_ identifier: String) throws {
      _ = identifier
      if unmountFailuresRemaining > 0 {
        unmountFailuresRemaining -= 1
        throw InstallConfESPError.unmountFailed
      }
    }
  }

  private func assertThrowsErrorAsync<T>(
    _ expression: @autoclosure () async throws -> T,
    _ errorHandler: (any Error) -> Void = { _ in }
  ) async {
    do {
      _ = try await expression()
      XCTFail("Expected expression to throw")
    } catch {
      errorHandler(error)
    }
  }
#endif
