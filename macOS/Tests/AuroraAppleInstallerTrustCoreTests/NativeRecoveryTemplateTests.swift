#if os(macOS)
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeRecoveryTemplateTests: XCTestCase {
    private func fixture() throws -> (URL, URL) {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      let app = root.appendingPathComponent("Source.app")
      try FileManager.default.createDirectory(
        at: app.appendingPathComponent("Contents/MacOS"), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let info: [String: Any] = [
        "CFBundleExecutable": "OmarchyRecovery",
        "CFBundleIdentifier": "org.example.native-recovery.fixture",
        "CFBundlePackageType": "APPL",
        "CFBundleDisplayName": InstallerProductIdentity.recoveryAppName,
        "OmarchyRecoveryBuildMode": "recovery",
        "OmarchyRecoveryDataLayout": "external-install-data-v1",
      ]
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
      let executable = app.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
      try Data("synthetic executable".utf8).write(to: executable)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o700], ofItemAtPath: executable.path)
      return (root, app)
    }

    func testAppPublicationPreservesSystemRootAndRejectsChangedSignedBytes() throws {
      let (root, app) = try fixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let prepared = try NativeRecoveryTemplate.prepare(
        source: app, in: root, owner: geteuid(), requirement: "fixture", verify: { _ in })
      defer { prepared.remove() }
      let system = root.appendingPathComponent("System")
      try FileManager.default.createDirectory(
        at: system, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let retained = system.appendingPathComponent("retain")
      try Data("retained system content".utf8).write(to: retained)
      XCTAssertThrowsError(
        try NativeRecoveryTemplate.publishApp(
          prepared, to: system, owner: geteuid(), verify: { _ in }))
      let destination = system.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName)
      try NativeRecoveryTemplate.publishApp(
        prepared, to: destination, owner: geteuid(), verify: { _ in })
      try NativeRecoveryTemplate.publishApp(
        prepared, to: destination, owner: geteuid(), verify: { _ in })
      XCTAssertEqual(try Data(contentsOf: retained), Data("retained system content".utf8))
      let executable = destination.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
      try Data("changed signature bytes".utf8).write(to: executable)
      XCTAssertThrowsError(
        try NativeRecoveryTemplate.publishApp(
          prepared, to: destination, owner: geteuid(), verify: { _ in }))
      XCTAssertEqual(try Data(contentsOf: executable), Data("changed signature bytes".utf8))
    }

    func testAVolumeRootMayBeGroupWritableButNotWorldWritable() throws {
      let (root, app) = try fixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let prepared = try NativeRecoveryTemplate.prepare(
        source: app, in: root, owner: geteuid(), requirement: "fixture", verify: { _ in })
      defer { prepared.remove() }
      // macOS creates a volume root root:admin 0775.
      let system = root.appendingPathComponent("System")
      try FileManager.default.createDirectory(
        at: system, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o775])
      try FileManager.default.setAttributes([.posixPermissions: 0o775], ofItemAtPath: system.path)
      let destination = system.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName)
      XCTAssertThrowsError(
        try NativeRecoveryTemplate.publishApp(
          prepared, to: destination, owner: geteuid(), verify: { _ in }))
      try NativeRecoveryTemplate.publishApp(
        prepared, to: destination, owner: geteuid(), parentIsVolumeRoot: true, verify: { _ in })
      XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
      try FileManager.default.removeItem(at: destination)
      try FileManager.default.setAttributes([.posixPermissions: 0o777], ofItemAtPath: system.path)
      XCTAssertThrowsError(
        try NativeRecoveryTemplate.publishApp(
          prepared, to: destination, owner: geteuid(), parentIsVolumeRoot: true, verify: { _ in }))
    }

    func testSnapshotBindsCompleteInventoryAndDoesNotChangeSource() throws {
      let (root, app) = try fixture()
      defer { try? FileManager.default.removeItem(at: root) }
      var verified = [URL]()
      let prepared = try NativeRecoveryTemplate.prepare(
        source: app, in: root, owner: geteuid(), requirement: "expected identity"
      ) { verified.append($0) }
      defer { prepared.remove() }
      XCTAssertEqual(verified, [app, prepared.app])
      let manifest = try XCTUnwrap(
        JSONSerialization.jsonObject(
          with: Data(contentsOf: prepared.manifest)) as? [String: Any])
      XCTAssertEqual(manifest["schema"] as? Int, 1)
      XCTAssertEqual(manifest["buildMode"] as? String, "recovery")
      let files = try XCTUnwrap(manifest["files"] as? [String: [String: Any]])
      XCTAssertEqual(Set(files.keys), ["Contents/Info.plist", "Contents/MacOS/OmarchyRecovery"])
      XCTAssertEqual(files["Contents/MacOS/OmarchyRecovery"]?["bytes"] as? Int, 20)
      XCTAssertEqual(prepared.requirement, "expected identity")
      prepared.remove()
      XCTAssertTrue(FileManager.default.fileExists(atPath: app.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: prepared.directory.path))
    }

    func testWritableSymlinkPreviewAndNonExecutableInputsAreRejected() throws {
      for variation in ["writable", "symlink", "preview", "non-executable", "owner"] {
        let (root, app) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = app.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
        switch variation {
        case "writable":
          try FileManager.default.setAttributes(
            [.posixPermissions: 0o722], ofItemAtPath: executable.path)
        case "symlink":
          try FileManager.default.createSymbolicLink(
            at: app.appendingPathComponent("linked"), withDestinationURL: executable)
        case "preview":
          let info = app.appendingPathComponent("Contents/Info.plist")
          var values = try XCTUnwrap(
            PropertyListSerialization.propertyList(
              from: Data(contentsOf: info), format: nil) as? [String: Any])
          values["OmarchyRecoveryBuildMode"] = "preview"
          try PropertyListSerialization.data(fromPropertyList: values, format: .xml, options: 0)
            .write(to: info)
        case "non-executable":
          try FileManager.default.setAttributes(
            [.posixPermissions: 0o600], ofItemAtPath: executable.path)
        default: break
        }
        XCTAssertThrowsError(
          try NativeRecoveryTemplate.prepare(
            source: app, in: root, owner: variation == "owner" ? geteuid() + 1 : geteuid(),
            requirement: "identity", verify: { _ in }))
        XCTAssertEqual(
          try FileManager.default.contentsOfDirectory(atPath: root.path), ["Source.app"])
      }
    }

    func testSignatureFailureAndMutationDuringSnapshotLeaveNoJobCopy() throws {
      for mutate in [false, true] {
        let (root, app) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        XCTAssertThrowsError(
          try NativeRecoveryTemplate.prepare(
            source: app, in: root, owner: geteuid(), requirement: "identity"
          ) { _ in
            if mutate {
              try Data("changed".utf8).write(
                to: app.appendingPathComponent("Contents/MacOS/OmarchyRecovery"))
            } else {
              throw NativeRecoveryTemplateError.invalidIdentity
            }
          })
        XCTAssertEqual(
          try FileManager.default.contentsOfDirectory(atPath: root.path), ["Source.app"])
      }
    }

    func testFlatContainerReconstructsVerifiedPrivateAppWithoutApplications() throws {
      let (root, app) = try fixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let archive = root.appendingPathComponent(NativeRecoveryTemplate.archiveFileName)
      try NativeRecoveryTemplate.archiveData(from: app).write(to: archive)
      try FileManager.default.removeItem(at: app)
      var checks = 0
      let prepared = try NativeRecoveryTemplate.prepare(
        archive: archive, in: root, owner: geteuid(), requirement: "pinned"
      ) { _ in checks += 1 }
      defer { prepared.remove() }
      XCTAssertEqual(checks, 1)
      XCTAssertEqual(
        try Data(contentsOf: prepared.app.appendingPathComponent("Contents/MacOS/OmarchyRecovery")),
        Data("synthetic executable".utf8))
      XCTAssertTrue(FileManager.default.fileExists(atPath: prepared.manifest.path))
    }

    func testFlatContainerRejectsTraversalMalformedDataAndUnsignedApp() throws {
      for mode in [
        "traversal", "absolute", "empty-component", "collision", "combining-traversal",
        "malformed", "signature",
      ] {
        let (root, app) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let archive = root.appendingPathComponent(NativeRecoveryTemplate.archiveFileName)
        var bytes = try NativeRecoveryTemplate.archiveData(from: app)
        if mode == "malformed" {
          bytes = Data("not JSON".utf8)
        } else if mode != "signature" {
          var files = try JSONDecoder().decode([String: Data].self, from: bytes)
          let name = [
            "traversal": "Contents/../outside", "absolute": "/outside",
            "empty-component": "Contents//bad", "collision": "Contents/MacOS",
            "combining-traversal": "Contents/../\u{301}x",
          ][mode]!
          files[name] = Data("invalid".utf8)
          bytes = try JSONEncoder().encode(files)
        }
        try bytes.write(to: archive)
        XCTAssertThrowsError(
          try NativeRecoveryTemplate.prepare(
            archive: archive, in: root, owner: geteuid(), requirement: "pinned",
            verify: { _ in
              if mode == "signature" { throw NativeRecoveryTemplateError.invalidIdentity }
            }))
        XCTAssertFalse(
          try FileManager.default.contentsOfDirectory(atPath: root.path).contains {
            $0.hasPrefix("native-recovery-")
          })
      }
    }

    func testMemberNamesAreJudgedOnBytesNotCharacters() {
      // A combining mark after "/", or a prepended mark before it, makes one
      // Character with it, so a Character split misses that "/".
      let climb = "Contents/" + String(repeating: "\u{600}/../../\u{301}", count: 3) + "x"
      for name in [
        "Contents/../\u{301}x", "Contents/..\u{0}\u{301}", "Contents/a\u{0}\u{301}",
        "Contents/./\u{301}", "Contents/a//\u{301}", "Contents/\u{301}/../../x",
        "Contents/\u{600}/../x", climb, "/\u{301}Contents/x", "Contents\u{301}/x", "Contents",
        "Contents/", "contents/x", "Contents/..", "Contents/.", "",
        "Contents/" + String(repeating: "a", count: 1016),
      ] {
        XCTAssertFalse(NativeRecoveryTemplate.isSafeMemberName(name), name.debugDescription)
      }
      for name in [
        "Contents/Info.plist", "Contents/MacOS/OmarchyRecovery", "Contents/\u{301}x",
        "Contents/..\u{301}/x", "Contents/a/.\u{301}", "Contents/..a", "Contents/\u{E9}",
        "Contents/\u{600}x", "Contents/" + String(repeating: "a", count: 1015),
      ] {
        XCTAssertTrue(NativeRecoveryTemplate.isSafeMemberName(name), name.debugDescription)
      }
    }

    private func codesign(_ arguments: [String]) throws -> String {
      let task = Process()
      task.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
      task.arguments = arguments
      let output = Pipe()
      task.standardOutput = output
      task.standardError = output
      try task.run()
      let bytes = output.fileHandleForReading.readDataToEndOfFile()
      task.waitUntilExit()
      XCTAssertEqual(task.terminationStatus, 0)
      return String(decoding: bytes, as: UTF8.self)
    }

    private func signedFixture() throws -> (URL, URL, String) {
      let (root, app) = try fixture()
      let binary = app.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
      try FileManager.default.removeItem(at: binary)
      let source = root.appendingPathComponent("entry.c")
      try Data("int main(void) { return 0; }\n".utf8).write(to: source)
      let compiler = Process()
      compiler.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
      compiler.arguments = ["clang", source.path, "-o", binary.path]
      try compiler.run()
      compiler.waitUntilExit()
      XCTAssertEqual(compiler.terminationStatus, 0)
      _ = try codesign(["--force", "--sign", "-", app.path])
      let description = try codesign(["--display", "--verbose=4", app.path])
      let hash = try XCTUnwrap(description.split(separator: "\n").first { $0.hasPrefix("CDHash=") })
      let requirement = "cdhash H\"" + hash.dropFirst(7) + "\""
      return (root, app, requirement)
    }

    func testReconstructedAppMustSatisfyTheActualPinnedCodeSignature() throws {
      let (root, app, requirement) = try signedFixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let archive = root.appendingPathComponent(NativeRecoveryTemplate.archiveFileName)
      try NativeRecoveryTemplate.archiveData(from: app).write(to: archive)
      let prepared = try NativeRecoveryTemplate.prepare(
        archive: archive, in: root, owner: geteuid(), requirement: requirement
      ) { try NativeRecoveryTemplate.verify($0, requirement: requirement) }
      defer { prepared.remove() }
      let wrong = "cdhash H\"" + String(repeating: "0", count: 40) + "\""
      XCTAssertThrowsError(
        try NativeRecoveryTemplate.prepare(
          archive: archive, in: root, owner: geteuid(), requirement: wrong
        ) { try NativeRecoveryTemplate.verify($0, requirement: wrong) })
    }

    func testHandoffRefreshRotatesTheTemplateAndRejectsThePreviousPin() throws {
      let (root, app, originalPin) = try signedFixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let destination = root.appendingPathComponent("Helpers/RecoveryTemplate")
      let original = try NativeRecoveryTemplate.archiveData(from: app)
      try NativeRecoveryTemplate.refresh(
        data: original, in: root, destination: destination, owner: geteuid(),
        requirement: originalPin)
      let retained = destination.appendingPathComponent(
        InstallerProductIdentity.recoveryAppBundleName)
      try NativeRecoveryTemplate.verify(retained, requirement: originalPin)

      let resource = app.appendingPathComponent("Contents/Resources/updated.txt")
      try FileManager.default.createDirectory(
        at: resource.deletingLastPathComponent(), withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      try Data("current Recovery resources".utf8).write(to: resource)
      _ = try codesign(["--force", "--sign", "-", app.path])
      let description = try codesign(["--display", "--verbose=4", app.path])
      let hash = try XCTUnwrap(description.split(separator: "\n").first { $0.hasPrefix("CDHash=") })
      let currentPin = "cdhash H\"" + hash.dropFirst(7) + "\""
      XCTAssertNotEqual(originalPin, currentPin)
      let current = try NativeRecoveryTemplate.archiveData(from: app)
      try NativeRecoveryTemplate.refresh(
        data: current, in: root, destination: destination, owner: geteuid(),
        requirement: currentPin)
      try NativeRecoveryTemplate.verify(retained, requirement: currentPin)
      XCTAssertEqual(
        try Data(contentsOf: retained.appendingPathComponent("Contents/Resources/updated.txt")),
        Data("current Recovery resources".utf8))
      XCTAssertThrowsError(
        try NativeRecoveryTemplate.refresh(
          data: original, in: root, destination: destination, owner: geteuid(),
          requirement: currentPin))
      try NativeRecoveryTemplate.verify(retained, requirement: currentPin)
      XCTAssertFalse(
        try FileManager.default.contentsOfDirectory(atPath: root.path).contains {
          $0.hasPrefix("native-recovery-")
        })
    }

    func testFirstPublicationCreatesItsMissingValidatedParent() throws {
      let (root, app) = try fixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let prepared = try NativeRecoveryTemplate.prepare(
        source: app, in: root, owner: geteuid(), requirement: "identity", verify: { _ in })
      defer { prepared.remove() }
      let destination = root.appendingPathComponent("Helpers/RecoveryTemplate")
      var flushed = [URL]()
      try NativeRecoveryTemplate.publish(
        prepared, to: destination, owner: geteuid(), verify: { _ in },
        flushDirectory: { flushed.append($0) })
      XCTAssertEqual(
        flushed.map(\.path), [root.path, destination.deletingLastPathComponent().path])
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath:
            destination.appendingPathComponent(InstallerProductIdentity.recoveryAppBundleName).path)
      )
    }

    func testPublicationRetainsOldTreeUntilTheNewEntryIsDurable() throws {
      let (root, app) = try fixture()
      defer { try? FileManager.default.removeItem(at: root) }
      let prepared = try NativeRecoveryTemplate.prepare(
        source: app, in: root, owner: geteuid(), requirement: "identity", verify: { _ in })
      defer { prepared.remove() }
      let destination = root.appendingPathComponent("retained")
      try FileManager.default.createDirectory(
        at: destination, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try Data("previous".utf8).write(to: destination.appendingPathComponent("previous.txt"))
      var flushed = false
      XCTAssertThrowsError(
        try NativeRecoveryTemplate.publish(
          prepared, to: destination, owner: geteuid(), verify: { _ in },
          flushTree: { _ in flushed = true },
          flushDirectory: { _ in
            XCTAssertTrue(flushed)
            throw NativeRecoveryTemplateError.unsafeTemplate
          }))
      XCTAssertTrue(
        FileManager.default.fileExists(
          atPath: destination.appendingPathComponent(InstallerProductIdentity.recoveryAppBundleName)
            .path))
      let previous = try FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil
      ).filter {
        $0.lastPathComponent.hasPrefix(".native-recovery-")
      }
      XCTAssertEqual(previous.count, 1)
      XCTAssertEqual(
        try Data(contentsOf: previous[0].appendingPathComponent("previous.txt")),
        Data("previous".utf8))
    }

    func testHelperRequirementDoesNotAcceptUnpinnedAdHocCode() {
      XCTAssertNil(NativeRecoveryTemplate.requirement(environment: [:]))
      XCTAssertNil(
        NativeRecoveryTemplate.requirement(environment: [
          "OMARCHY_RECOVERY_TEMPLATE_REQUIREMENT": "anchor trusted"
        ]))
      let pin = "cdhash H\"" + String(repeating: "a", count: 40) + "\""
      XCTAssertEqual(
        NativeRecoveryTemplate.requirement(environment: [
          "OMARCHY_RECOVERY_TEMPLATE_REQUIREMENT": pin
        ]), pin)
      let client =
        "anchor apple generic and identifier \"\(InstallerProductIdentity.appIdentifier)\" and certificate leaf[subject.OU] = \"ABCDE12345\""
      let requirement = NativeRecoveryTemplate.requirement(environment: [
        InstallerProductIdentity.clientRequirementEnvironmentVariable: client
      ])
      XCTAssertTrue(
        requirement?.contains("identifier \"org.aurorasilicon.recovery.recovery\"") == true)
      XCTAssertTrue(requirement?.contains("ABCDE12345") == true)
    }

    func testRemoveOrphanedStagingDirectoriesDeletesOnlyStagingDirs() throws {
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

      let unrelated = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(
        at: unrelated, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let regularFile = root.appendingPathComponent("native-recovery-file")
      try Data("keep".utf8).write(to: regularFile)
      let symlink = root.appendingPathComponent("native-recovery-link")
      try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: unrelated)

      NativeRecoveryTemplate.removeOrphanedStagingDirectories(in: root)
      XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: regularFile.path))
      XCTAssertTrue(FileManager.default.fileExists(atPath: symlink.path))
    }
  }
#endif
