#if os(macOS)
  import Darwin
  import Foundation
  import XCTest

  @testable import AuroraAppleInstallerTrustCore

  final class SessionHelperLauncherTests: XCTestCase {
    // MARK: The helper's job

    func testTheJobIsTheEmbeddedOneRunFromTheCopy() throws {
      let job = try SessionHelperLauncher.job(
        embedded: try embeddedJob(), label: "helper.label",
        program: "/Library/PrivilegedHelperTools/helper.label")
      XCTAssertEqual(job["Label"] as? String, "helper.label")
      XCTAssertEqual(job["Program"] as? String, "/Library/PrivilegedHelperTools/helper.label")
      XCTAssertEqual(job["MachServices"] as? [String: Bool], ["helper.label": true])
      XCTAssertEqual(job["UserName"] as? String, "root")
      XCTAssertEqual(
        job["EnvironmentVariables"] as? [String: String],
        [InstallerProductIdentity.clientRequirementEnvironmentVariable: #"identifier "app""#])
      // Nothing that would start it at load or keep it running: launchd starts
      // it when the app connects, as it did the job SMJobBless wrote.
      XCTAssertNil(job["RunAtLoad"])
      XCTAssertNil(job["KeepAlive"])
    }

    func testAJobForAnotherServiceOrWithoutItsClientIsRefused() throws {
      let cases: [(String, (inout [String: Any]) -> Void)] = [
        ("another label", { $0["Label"] = "other.label" }),
        ("no service", { $0["MachServices"] = [:] as [String: Bool] }),
        ("no client", { $0["EnvironmentVariables"] = [:] as [String: String] }),
        ("its own program", { $0["Program"] = "/tmp/elsewhere" }),
        ("its own arguments", { $0["ProgramArguments"] = ["/tmp/elsewhere"] }),
      ]
      for (name, change) in cases {
        XCTAssertThrowsError(
          try SessionHelperLauncher.job(
            embedded: try embeddedJob(change), label: "helper.label", program: "/p"), name
        ) {
          XCTAssertEqual($0 as? SessionHelperLaunchError, .noJob, name)
        }
      }
      XCTAssertThrowsError(
        try SessionHelperLauncher.job(
          embedded: Data("junk".utf8), label: "helper.label", program: "/p"))
    }

    func testASectionIsReadFromTheArm64SliceOfASystemTool() throws {
      // A macOS tool with an Info.plist linked into __TEXT,__info_plist, as the
      // helper carries one and its launchd job.
      let donor = URL(fileURLWithPath: "/usr/bin/automator")
      guard
        let expected = CFBundleCopyInfoDictionaryForURL(donor as CFURL) as? [String: Any],
        let identifier = expected["CFBundleIdentifier"] as? String
      else {
        throw XCTSkip("no system tool with an embedded Info.plist")
      }
      let section = try XCTUnwrap(
        MachOSection.contents(
          segment: "__TEXT", section: "__info_plist", of: try Data(contentsOf: donor)))
      let read = try XCTUnwrap(
        PropertyListSerialization.propertyList(from: section, format: nil) as? [String: Any])
      XCTAssertEqual(read["CFBundleIdentifier"] as? String, identifier)
      XCTAssertNil(
        MachOSection.contents(
          segment: "__TEXT", section: "__launchd_plist", of: try Data(contentsOf: donor)))
      XCTAssertNil(MachOSection.contents(segment: "__TEXT", section: "__info_plist", of: Data()))
      XCTAssertNil(
        MachOSection.contents(
          segment: "__TEXT", section: "__info_plist", of: Data(repeating: 0xff, count: 64)))
    }

    func testTheSessionHelperLeavesTheLaunchDaemonsFoldersAlone() {
      XCTAssertEqual(
        InstallerProductIdentity.installedHelperPath,
        "/Library/PrivilegedHelperTools/\(InstallerProductIdentity.helperIdentifier)")
      XCTAssertEqual(
        SessionHelperLauncher.setupLabel(InstallerProductIdentity.helperIdentifier),
        InstallerProductIdentity.helperIdentifier + ".setup")
    }

    // MARK: Root steps

    func testExitStatusWaitsUntilTheStepHasStopped() {
      let running =
        "system/x = {\n\tstate = running\n\tpid = 42\n\tlast exit code = (never exited)\n}"
      let notYet = "system/x = {\n\tstate = not running\n\tlast exit code = (never exited)\n}"
      XCTAssertNil(SessionHelperLauncher.exitStatus(launchctlPrint: running))
      XCTAssertNil(SessionHelperLauncher.exitStatus(launchctlPrint: notYet))
    }

    func testExitStatusReadsTheCodeAndItsName() {
      let cases: [(String, Int32)] = [
        ("\tstate = not running\n\truns = 1\n\tlast exit code = 0\n", 0),
        ("\tstate = not running\n\tlast exit code = 1\n", 1),
        ("\tstate = not running\n\tlast exit code = 78: EX_CONFIG\n", 78),
        ("\tstate = not running\n\tlast terminating signal = Killed: 9\n", -1),
      ]
      for (output, expected) in cases {
        XCTAssertEqual(SessionHelperLauncher.exitStatus(launchctlPrint: output), expected, output)
      }
    }

    // MARK: The checked copy

    func testAnAppleSignedCopyMeetingTheRequirementIsAccepted() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let copy = try copyOfTrue(in: root)
      XCTAssertNoThrow(
        try SessionHelperLauncher.verifyInstalledCopy(
          copy.path, requirement: Self.trueRequirement, owner: geteuid()))
    }

    func testACopyOfAnotherProgramIsRejected() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let copy = try copyOfTrue(in: root)
      XCTAssertThrowsError(
        try SessionHelperLauncher.verifyInstalledCopy(
          copy.path, requirement: #"anchor apple and identifier "com.apple.false""#,
          owner: geteuid())
      ) { error in
        XCTAssertEqual(error as? SessionHelperLaunchError, .signatureRejected)
      }
    }

    func testACopyAnotherAccountCouldChangeIsRejected() throws {
      let fileManager = FileManager.default
      let cases: [(String, (URL, URL) throws -> Void)] = [
        (
          "group-writable copy",
          { copy, _ in
            try fileManager.setAttributes([.posixPermissions: 0o775], ofItemAtPath: copy.path)
          }
        ),
        (
          "group-writable folder",
          { _, root in
            try fileManager.setAttributes([.posixPermissions: 0o775], ofItemAtPath: root.path)
          }
        ),
        (
          "second link",
          { copy, root in
            try fileManager.linkItem(at: copy, to: root.appendingPathComponent("other"))
          }
        ),
        (
          "symbolic link",
          { copy, root in
            let target = root.appendingPathComponent("target")
            try fileManager.moveItem(at: copy, to: target)
            try fileManager.createSymbolicLink(at: copy, withDestinationURL: target)
          }
        ),
      ]
      for (name, damage) in cases {
        let root = try temporaryDirectory()
        defer { try? fileManager.removeItem(at: root) }
        let copy = try copyOfTrue(in: root)
        try damage(copy, root)
        XCTAssertThrowsError(
          try SessionHelperLauncher.verifyInstalledCopy(
            copy.path, requirement: Self.trueRequirement, owner: geteuid()), name
        ) { error in
          guard case .unsafeCopy? = error as? SessionHelperLaunchError else {
            return XCTFail("\(name): \(error)")
          }
        }
      }
    }

    func testACopyOwnedByAnotherAccountIsRejected() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let copy = try copyOfTrue(in: root)
      XCTAssertThrowsError(
        try SessionHelperLauncher.verifyInstalledCopy(
          copy.path, requirement: Self.trueRequirement, owner: geteuid() + 1))
    }

    // MARK: Replacement

    func testInvalidReplacementLeavesWorkingHelperAndStartupJobUntouched() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      let installed = try copyOfFalse(in: tools, named: "helper.label")
      let previous = try copyOfFalse(in: root, named: "previous-reference")
      let startupJob = root.appendingPathComponent("helper.label.plist")
      try Data("<plist/>".utf8).write(to: startupJob)
      let launchd = FakeLaunchd(loaded: ["helper.label"])

      // /usr/bin/true carries no launchd job, so validation rejects the staged
      // copy before unloading the running helper or removing its startup plist.
      XCTAssertThrowsError(
        try SessionHelperLauncher.replace(
          label: "helper.label", bundledHelper: bundled,
          helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
          installed: installed.path, persistentJob: startupJob.path, owner: geteuid())
      ) { error in
        XCTAssertEqual(error as? SessionHelperLaunchError, .noJob)
      }

      let steps = launchd.calls.map { $0.split(separator: " ").first.map(String.init) ?? "" }
      XCTAssertEqual(steps, ["root:/bin/cp", "root:/bin/chmod", "root:/bin/rm"])
      XCTAssertTrue(launchd.isLoaded("helper.label"))
      XCTAssertTrue(fileManager.fileExists(atPath: startupJob.path))
      XCTAssertTrue(fileManager.contentsEqual(atPath: previous.path, andPath: installed.path))
      XCTAssertEqual(launchd.submitted, [])
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
      let staged = launchd.calls.first?.split(separator: " ").dropFirst(2).first.map(String.init)
      XCTAssertNotNil(staged)
      XCTAssertFalse(fileManager.fileExists(atPath: staged ?? "/"))
    }

    func testReplacementSwapsValidatedCopySubmitsAndRemovesStartupJob() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      let installed = try copyOfFalse(in: tools, named: "helper.label")
      let startupJob = root.appendingPathComponent("helper.label.plist")
      try Data("<plist/>".utf8).write(to: startupJob)
      let launchd = FakeLaunchd(loaded: ["helper.label"])
      let jobData = try embeddedJob()

      try SessionHelperLauncher.replace(
        label: "helper.label", bundledHelper: bundled,
        helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
        installed: installed.path, persistentJob: startupJob.path, owner: geteuid(),
        readEmbeddedJob: { _ in jobData })

      XCTAssertTrue(fileManager.contentsEqual(atPath: bundled.path, andPath: installed.path))
      XCTAssertFalse(fileManager.fileExists(atPath: startupJob.path))
      XCTAssertTrue(launchd.isLoaded("helper.label"))
      XCTAssertEqual(launchd.submitted, ["helper.label"])
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
      let submitIndex = launchd.calls.firstIndex(of: "submit helper.label")
      let removeBackupPlistIndex = launchd.calls.firstIndex {
        $0.hasPrefix("root:/bin/rm -f ") && $0.contains(".plist-previous-")
      }
      XCTAssertNotNil(submitIndex)
      XCTAssertNotNil(removeBackupPlistIndex)
      XCTAssertLessThan(submitIndex ?? .max, removeBackupPlistIndex ?? .min)
    }

    func testSubmitFailureRestoresPreviousSessionHelperBinaryAndJob() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      let installed = try copyOfFalse(in: tools, named: "helper.label")
      let previous = try copyOfFalse(in: root, named: "previous-reference")
      let launchd = FakeLaunchd(loaded: ["helper.label"], failFirstSubmit: true)
      let jobData = try embeddedJob()

      XCTAssertThrowsError(
        try SessionHelperLauncher.replace(
          label: "helper.label", bundledHelper: bundled,
          helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
          installed: installed.path,
          persistentJob: root.appendingPathComponent("absent.plist").path, owner: geteuid(),
          readEmbeddedJob: { _ in jobData })
      ) { error in
        XCTAssertEqual(error as? SessionHelperLaunchError, .submitFailed("simulated"))
      }

      XCTAssertTrue(fileManager.contentsEqual(atPath: previous.path, andPath: installed.path))
      XCTAssertTrue(launchd.isLoaded("helper.label"))
      XCTAssertEqual(launchd.submitted, ["helper.label"])
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
    }

    func testSubmitFailureRestoresPreviousPrivateSessionHelperBinaryAndJob() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      let installed = try copyOfFalse(in: tools, named: "helper.label")
      try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installed.path)
      let previous = try copyOfFalse(in: root, named: "previous-reference")
      let launchd = FakeLaunchd(loaded: ["helper.label"], failFirstSubmit: true)
      let jobData = try embeddedJob()

      XCTAssertThrowsError(
        try SessionHelperLauncher.replace(
          label: "helper.label", bundledHelper: bundled,
          helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
          installed: installed.path,
          persistentJob: root.appendingPathComponent("absent.plist").path, owner: geteuid(),
          readEmbeddedJob: { _ in jobData })
      ) { error in
        XCTAssertEqual(error as? SessionHelperLaunchError, .submitFailed("simulated"))
      }

      XCTAssertTrue(fileManager.contentsEqual(atPath: previous.path, andPath: installed.path))
      XCTAssertTrue(launchd.isLoaded("helper.label"))
      XCTAssertEqual(launchd.submitted, ["helper.label"])
      XCTAssertEqual(launchd.submittedPrograms, [installed.path])
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
      let probeCopyIndex = launchd.calls.firstIndex {
        $0.hasPrefix("root:/bin/cp -X \(installed.path) ") && $0.contains(".rollback-")
      }
      let removeIndex = launchd.calls.firstIndex(of: "remove helper.label")
      XCTAssertNotNil(probeCopyIndex)
      XCTAssertNotNil(removeIndex)
      XCTAssertLessThan(probeCopyIndex ?? .max, removeIndex ?? .min)
    }

    func testFailedRollbackProbeForLoadedSessionHelperStopsBeforeUnload() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      let installed = try copyOfFalse(in: tools, named: "helper.label")
      try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: installed.path)
      let previous = try copyOfFalse(in: root, named: "previous-reference")
      let launchd = FakeLaunchd(
        loaded: ["helper.label"], failRootCommandContaining: ".rollback-")
      let jobData = try embeddedJob()

      XCTAssertThrowsError(
        try SessionHelperLauncher.replace(
          label: "helper.label", bundledHelper: bundled,
          helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
          installed: installed.path,
          persistentJob: root.appendingPathComponent("absent.plist").path, owner: geteuid(),
          readEmbeddedJob: { _ in jobData })
      ) { error in
        XCTAssertEqual(error as? SessionHelperLaunchError, .rollbackUnavailable)
      }

      XCTAssertTrue(launchd.isLoaded("helper.label"))
      XCTAssertFalse(launchd.calls.contains { $0.hasPrefix("remove ") })
      XCTAssertFalse(launchd.calls.contains { $0.contains("bootout") })
      XCTAssertEqual(launchd.submitted, [])
      XCTAssertTrue(fileManager.contentsEqual(atPath: previous.path, andPath: installed.path))
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
    }

    func testSubmitFailureRestoresPreviousPersistentHelperAndStartupJob() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      let installed = try copyOfFalse(in: tools, named: "helper.label")
      let previous = try copyOfFalse(in: root, named: "previous-reference")
      let startupJob = root.appendingPathComponent("helper.label.plist")
      try Data("<plist/>".utf8).write(to: startupJob)
      let launchd = FakeLaunchd(loaded: ["helper.label"], failFirstSubmit: true)
      let jobData = try embeddedJob()

      XCTAssertThrowsError(
        try SessionHelperLauncher.replace(
          label: "helper.label", bundledHelper: bundled,
          helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
          installed: installed.path, persistentJob: startupJob.path, owner: geteuid(),
          readEmbeddedJob: { _ in jobData })
      ) { error in
        XCTAssertEqual(error as? SessionHelperLaunchError, .submitFailed("simulated"))
      }

      XCTAssertTrue(fileManager.contentsEqual(atPath: previous.path, andPath: installed.path))
      XCTAssertTrue(fileManager.fileExists(atPath: startupJob.path))
      XCTAssertTrue(launchd.isLoaded("helper.label"))
      XCTAssertTrue(
        launchd.calls.contains("root:/bin/launchctl bootstrap system \(startupJob.path)"))
      XCTAssertEqual(launchd.submitted, [])
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
    }

    func testAJobThatWillNotUnloadStopsTheReplacement() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      let installed = try copyOfFalse(in: tools, named: "helper.label")
      let previous = try copyOfFalse(in: root, named: "previous-reference")
      let launchd = FakeLaunchd(loaded: ["helper.label"], unloads: false)
      let jobData = try embeddedJob()

      XCTAssertThrowsError(
        try SessionHelperLauncher.replace(
          label: "helper.label", bundledHelper: bundled,
          helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
          installed: installed.path,
          persistentJob: root.appendingPathComponent("absent.plist").path, owner: geteuid(),
          readEmbeddedJob: { _ in jobData })
      ) { error in
        XCTAssertEqual(error as? SessionHelperLaunchError, .stillLoaded)
      }
      XCTAssertTrue(fileManager.contentsEqual(atPath: previous.path, andPath: installed.path))
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
      XCTAssertTrue(launchd.calls.contains("remove helper.label"))
      XCTAssertTrue(launchd.calls.contains("root:/bin/launchctl bootout system/helper.label"))
    }

    func testAnUnreadableCopyIsRejected() throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let copy = try copyOfTrue(in: root)
      try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: copy.path)
      XCTAssertThrowsError(
        try SessionHelperLauncher.verifyInstalledCopy(
          copy.path, requirement: Self.trueRequirement, owner: geteuid())
      ) { error in
        guard case .unsafeCopy? = error as? SessionHelperLaunchError else {
          return XCTFail("expected unsafeCopy, got \(error)")
        }
      }
    }

    func testReplacementMakesPrivateBundledHelperWorldReadable() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: bundled.path)
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      let installed = tools.appendingPathComponent("helper.label").path
      let launchd = FakeLaunchd()
      let jobData = try embeddedJob()

      try SessionHelperLauncher.replace(
        label: "helper.label", bundledHelper: bundled,
        helperRequirement: Self.trueRequirement, launchd: launchd,
        installed: installed,
        persistentJob: root.appendingPathComponent("absent.plist").path, owner: geteuid(),
        readEmbeddedJob: { _ in jobData })

      var status = stat()
      XCTAssertEqual(lstat(installed, &status), 0)
      XCTAssertEqual(status.st_mode & 0o777, 0o755)
      let chmodIndex = launchd.calls.firstIndex { $0.hasPrefix("root:/bin/chmod 0755 ") }
      let submitIndex = launchd.calls.firstIndex(of: "submit helper.label")
      XCTAssertNotNil(chmodIndex)
      XCTAssertNotNil(submitIndex)
      XCTAssertLessThan(chmodIndex ?? .max, submitIndex ?? .min)
    }

    // MARK: Fixtures

    private static let trueRequirement = #"anchor apple and identifier "com.apple.true""#
    private static let trueOrFalseRequirement =
      #"anchor apple and (identifier "com.apple.true" or identifier "com.apple.false")"#

    /// The job helper-plists links into a named-identity helper.
    private func embeddedJob(_ change: (inout [String: Any]) -> Void = { _ in }) throws -> Data {
      var job: [String: Any] = [
        "Label": "helper.label",
        "MachServices": ["helper.label": true],
        "UserName": "root",
        "EnvironmentVariables": [
          InstallerProductIdentity.clientRequirementEnvironmentVariable: #"identifier "app""#
        ],
      ]
      change(&job)
      return try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0)
    }

    func testReplacementRepairsPrivateHelperToolsDirectoryAndLeavesNoStagedFiles() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      try fileManager.createDirectory(
        at: tools, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      let installed = tools.appendingPathComponent("helper.label")
      let startupJob = root.appendingPathComponent("helper.label.plist")
      let launchd = FakeLaunchd()
      let jobData = try embeddedJob()

      XCTAssertTrue(
        SessionHelperLauncher.needsDirectoryTraversalFix(tools.path, owner: geteuid()))

      try SessionHelperLauncher.replace(
        label: "helper.label", bundledHelper: bundled,
        helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
        installed: installed.path, persistentJob: startupJob.path, owner: geteuid(),
        readEmbeddedJob: { _ in jobData })

      XCTAssertTrue(launchd.calls.contains("root:/bin/chmod 1755 \(tools.path)"))
      var status = stat()
      XCTAssertEqual(lstat(tools.path, &status), 0)
      XCTAssertEqual(status.st_mode & 0o7777, 0o1755)
      XCTAssertFalse(
        SessionHelperLauncher.needsDirectoryTraversalFix(tools.path, owner: geteuid()))
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
    }

    func testCreatingHelperToolsDirectorySetsStandardMode() throws {
      let fileManager = FileManager.default
      let root = try temporaryDirectory()
      defer { try? fileManager.removeItem(at: root) }
      let bundled = try copyOfTrue(in: root, named: "bundled")
      let tools = root.appendingPathComponent("PrivilegedHelperTools", isDirectory: true)
      let installed = tools.appendingPathComponent("helper.label")
      let startupJob = root.appendingPathComponent("helper.label.plist")
      let launchd = FakeLaunchd()
      let jobData = try embeddedJob()

      try SessionHelperLauncher.replace(
        label: "helper.label", bundledHelper: bundled,
        helperRequirement: Self.trueOrFalseRequirement, launchd: launchd,
        installed: installed.path, persistentJob: startupJob.path, owner: geteuid(),
        readEmbeddedJob: { _ in jobData })

      XCTAssertTrue(launchd.calls.contains("root:/bin/mkdir -p \(tools.path)"))
      XCTAssertTrue(launchd.calls.contains("root:/bin/chmod 1755 \(tools.path)"))
      var status = stat()
      XCTAssertEqual(lstat(tools.path, &status), 0)
      XCTAssertEqual(status.st_mode & 0o7777, 0o1755)
      XCTAssertEqual(try fileManager.contentsOfDirectory(atPath: tools.path), ["helper.label"])
    }

    private func temporaryDirectory() throws -> URL {
      let root = FileManager.default.temporaryDirectory
        .appendingPathComponent(UUID().uuidString, isDirectory: true)
        .resolvingSymlinksInPath()
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
      return root
    }

    private func copyOfTrue(in root: URL, named name: String = "helper") throws -> URL {
      let copy = root.appendingPathComponent(name, isDirectory: false)
      try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/true"), to: copy)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
      return copy
    }

    private func copyOfFalse(in root: URL, named name: String = "previous") throws -> URL {
      let copy = root.appendingPathComponent(name, isDirectory: false)
      try FileManager.default.copyItem(at: URL(fileURLWithPath: "/usr/bin/false"), to: copy)
      try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: copy.path)
      return copy
    }
  }

  /// Records what the launcher asks of launchd and runs the root steps as
  /// the test's own account.
  private final class FakeLaunchd: SessionLaunchd, @unchecked Sendable {
    private let lock = NSLock()
    private var loaded: Set<String>
    private let unloads: Bool
    private var failNextSubmit: Bool
    private let failRootCommandContaining: String?
    private var recorded: [String] = []
    private var jobs: [String] = []
    private var programs: [String] = []

    init(
      loaded: Set<String> = [], unloads: Bool = true, failFirstSubmit: Bool = false,
      failRootCommandContaining: String? = nil
    ) {
      self.loaded = loaded
      self.unloads = unloads
      self.failNextSubmit = failFirstSubmit
      self.failRootCommandContaining = failRootCommandContaining
    }

    var calls: [String] { lock.withLock { recorded } }
    var submitted: [String] { lock.withLock { jobs } }
    var submittedPrograms: [String] { lock.withLock { programs } }

    func remove(_ label: String) {
      lock.withLock {
        recorded.append("remove \(label)")
        if unloads { loaded.remove(label) }
      }
    }

    func isLoaded(_ label: String) -> Bool {
      lock.withLock { loaded.contains(label) }
    }

    func submit(_ job: [String: Any]) throws {
      try lock.withLock {
        let label = job["Label"] as? String ?? ""
        recorded.append("submit \(label)")
        if failNextSubmit {
          failNextSubmit = false
          throw SessionHelperLaunchError.submitFailed("simulated")
        }
        loaded.insert(label)
        jobs.append(label)
        programs.append(job["Program"] as? String ?? "")
      }
    }

    func runAsRoot(_ arguments: [String], label: String) throws {
      let command = arguments.joined(separator: " ")
      lock.withLock { recorded.append("root:" + command) }
      if let match = failRootCommandContaining, command.contains(match) {
        throw SessionHelperLaunchError.stepFailed(arguments[0], 1)
      }
      if arguments.first == "/bin/launchctl" {
        if arguments.dropFirst().first == "bootstrap" {
          lock.withLock { _ = loaded.insert(label.replacingOccurrences(of: ".setup", with: "")) }
        }
        return
      }
      let process = Process()
      process.executableURL = URL(fileURLWithPath: arguments[0])
      process.arguments = Array(arguments.dropFirst())
      try process.run()
      process.waitUntilExit()
      guard process.terminationStatus == 0 else {
        throw SessionHelperLaunchError.stepFailed(arguments[0], process.terminationStatus)
      }
    }
  }
#endif
