#if os(macOS)
  import AuroraFirmware
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class NativeStubFileTests: XCTestCase, @unchecked Sendable {
    final class ReadGate: @unchecked Sendable {
      private let lock = NSLock()
      private var blocked = false
      func close() { lock.withLock { blocked = true } }
      func check() throws {
        guard !lock.withLock({ blocked }) else { throw NativeStubFileError.invalidImage }
      }
    }
    struct Vectors: Decodable {
      struct Vector: Decodable {
        let name: String
        let archive: Data
        let success: Bool
      }
      let vectors: [Vector]
      let expectedManifest: Data
      let expectedVersion: [String: String]
      let recoveryBytes: Int
      let recoverySHA256: String
    }
    struct Source: FirmwareRangeReading {
      let bytes: Data
      var gate: ReadGate? = nil
      var sizeBytes: Int { bytes.count }
      func read(offset: Int, count: Int) async throws -> Data {
        try Task.checkCancellation()
        try gate?.check()
        return bytes.subdata(in: offset..<(offset + count))
      }
    }
    func vectors() throws -> Vectors {
      try JSONDecoder().decode(
        Vectors.self,
        from: Data(
          contentsOf: XCTUnwrap(
            Bundle.module.url(
              forResource: "native-stub-files", withExtension: "json", subdirectory: "Fixtures"))))
    }
    func root() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(
        at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      return root
    }
    func plan(_ vector: Vectors.Vector) async throws -> NativeStubFilePlan {
      let archive = try await IPSWArchive.open(Source(bytes: vector.archive))
      return try await NativeStubFilePlan(
        archive: archive,
        source: NativeFirmwareSelection(
          version: "26.6.2", sourceURL: URL(string: "https://updates.cdn-apple.com/test.ipsw")!,
          stubBytes: 6_000_000_000),
        deviceClass: "j700ap", boardID: 1, chipID: 2)
    }
    func testRestorePlanMatchesTheLockedSourceOracleAndNormalizesItsFallback() async throws {
      let fixture = try vectors()
      for vector in fixture.vectors {
        if !vector.success {
          do {
            _ = try await plan(vector)
            XCTFail("Unsafe restore path admitted")
          } catch {}
          continue
        }
        let result = try await plan(vector)
        XCTAssertEqual(result.restorePath, "Restore")
        let native =
          try PropertyListSerialization.propertyList(from: result.manifest, format: nil)
          as! NSDictionary
        let expected =
          try PropertyListSerialization.propertyList(from: fixture.expectedManifest, format: nil)
          as! NSDictionary
        XCTAssertEqual(native, expected)
        XCTAssertEqual(
          try PropertyListSerialization.propertyList(from: result.systemVersion, format: nil)
            as? [String: String], fixture.expectedVersion)
        XCTAssertFalse(
          result.copies.contains { $0.member == "excluded.img" || $0.member == "recovery.dmg" })
        XCTAssertTrue(
          result.copies.contains {
            $0.member == "kernelcache.fixture" && $0.installerDataName == "kernelcache.fixture"
          })
      }
    }
    func testFrameworkLinksAreAdmittedBeforeWritesAndResumeWithoutFollowingThem() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let vector = try XCTUnwrap(vectors().vectors.first { $0.name == "links" })
      let source = try await plan(vector)
      XCTAssertEqual(source.linkTargets.count, 3)
      for member in source.archive.members where member.isSymbolicLink {
        do {
          _ = try await source.archive.read(member, maximumBytes: 4096)
          XCTFail("Generic extraction followed a link")
        } catch {}
      }
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved,
        plan: source, owner: geteuid(), platform: fixture.platform, cache: nil)
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
      let receipt =
        try JSONSerialization.jsonObject(
          with: Data(
            contentsOf: URL(
              fileURLWithPath:
                fixture.journal.path + ".native-stub-files.evidence"))) as! [String: Any]
      let entries = receipt["files"] as! [[String: Any]]
      XCTAssertFalse(entries.contains { ($0["path"] as! String).hasSuffix("Demo.framework/Demo") })
      let linkReceipt =
        try JSONSerialization.jsonObject(
          with: Data(
            contentsOf: URL(
              fileURLWithPath:
                fixture.journal.path + ".native-stub-links.evidence"))) as! [String: Any]
      XCTAssertEqual((linkReceipt["targets"] as! [String: String]).count, 3)
      XCTAssertEqual(linkReceipt["plan_digest"] as? String, fixture.approved.planDigest)
      let link = fixture.mounts.appendingPathComponent(
        "disk8s3/"
          + (fixture.snapshot.containers.first {
            $0.volumes.contains { $0.identifier == "disk8s3" }
          }!.volumes.first { $0.roles == ["System"] }!.group!)
          + "/Restore/Bootability/Demo.framework/Demo")
      XCTAssertEqual(
        try FileManager.default.destinationOfSymbolicLink(atPath: link.path),
        "Versions/Current/Demo")
      XCTAssertEqual(try Data(contentsOf: link), Data("synthetic framework executable".utf8))
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
      try FileManager.default.removeItem(at: link)
      try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/tmp")
      do {
        try await execution.prepare(
          journal: fixture.journal, authorization: fixture.authorization,
          sourceBootstrap: fixture.bootstrap)
        XCTFail("Changed link was adopted")
      } catch {}
    }

    func testOptInLiveRestorePlanAdmitsEverySelectedRecordWithoutDiskWrites() async throws {
      guard ProcessInfo.processInfo.environment["AURORA_LIVE_STUB_PLAN"] == "1" else {
        throw XCTSkip("Explicit live restore-plan probe only")
      }
      let raw = try XCTUnwrap(ProcessInfo.processInfo.environment["AURORA_LIVE_STUB_URL"])
      let url = try XCTUnwrap(URL(string: raw))
      let reader = try await IPSWHTTPRangeReader.discover(url: url)
      let archive = try await IPSWArchive.open(reader)
      let facts = try NativeFirmwareSelection.Facts.live()
      let result = try await NativeStubFilePlan(
        archive: archive,
        source: NativeFirmwareSelection(
          version: "26.6.2", sourceURL: url, stubBytes: 6_000_000_000),
        deviceClass: "j700ap", boardID: NativeStubFilePlatform.live.boardID(),
        chipID: facts.hardware.chipID)
      XCTAssertGreaterThan(result.copies.count, 5)
      XCTAssertEqual(result.linkTargets.count, 3)
      print(
        "Live restore plan admitted: \(result.copies.count) files, \(result.linkTargets.count) links"
      )
    }

    func testNativePreparationRetryRequiresExactCompletedAPFSCheckpointAndOwnerEvidence() throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let source = try JSONSerialization.data(
        withJSONObject: [
          "plan_digest": fixture.approved.planDigest,
          "bootstrap": fixture.bootstrap.configuration,
        ], options: [.sortedKeys])
      try fixture.writeEvidence(source, name: "native-source-owner")
      let bytes = try Data(contentsOf: fixture.journal)
      func eligible(_ data: Data, changed: String? = nil) -> Bool {
        NativeInstallerExecutor.nativeDiskPreparationRetryEligible(
          transcript: data,
          planDigest: fixture.approved.planDigest,
          deviceIdentifier: fixture.package.deviceIdentifier,
          storeIdentifier: fixture.package.storeIdentifier,
          evidence: { identifier in
            if changed == identifier { return Data("changed".utf8) }
            return try Data(
              contentsOf: URL(
                fileURLWithPath: fixture.journal.path + "." + identifier + ".evidence"))
          })
      }
      XCTAssertTrue(eligible(bytes))
      for identifier in ["apfs-target-prepared", "native-stub-volumes", "native-source-owner"] {
        XCTAssertFalse(eligible(bytes, changed: identifier))
      }
      let ambiguous = Data(bytes.split(separator: 10).prefix(4).flatMap { Array($0) + [10] })
      XCTAssertFalse(eligible(ambiguous))
      XCTAssertFalse(
        NativeInstallerExecutor.nativeDiskPreparationRetryEligible(
          transcript: bytes,
          planDigest: String(repeating: "0", count: 64),
          deviceIdentifier: fixture.package.deviceIdentifier,
          storeIdentifier: fixture.package.storeIdentifier, evidence: { _ in source }))
    }

    func testOnlyTheJournalThatCreatedAPartialStartupContainerProvesIt() throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let container = fixture.snapshot.containers[1]
      let stub = try XCTUnwrap(
        fixture.snapshot.partitions.first { $0.uuid == container.storeUUID })
      let original = try Data(contentsOf: fixture.journal)
      func created(
        _ part: RemovalPartition, snapshot: RemovalSnapshot? = nil, transcript: Data? = nil,
        changed: String? = nil
      ) -> Bool {
        NativeRemovalInstallJournals.created(
          part, transcript: transcript ?? original,
          snapshot: snapshot ?? fixture.snapshot,
          evidence: { identifier in
            if identifier == changed { return Data("changed".utf8) }
            return try Data(
              contentsOf: URL(
                fileURLWithPath: fixture.journal.path + "." + identifier + ".evidence"))
          })
      }
      XCTAssertTrue(created(stub))
      // A single ungrouped Update volume added later by macOS 27 is accepted;
      // duplicate, grouped, or unrelated additions still prove nothing.
      let lateUpdate = RemovalVolume(
        uuid: "00000000-0000-0000-0000-000000000470", name: "Update",
        roles: ["Update"], identifier: "disk8s5")
      var withLateUpdate = fixture.snapshot
      withLateUpdate.containers[1] = RemovalContainer(
        uuid: container.uuid, storeUUID: container.storeUUID,
        volumes: container.volumes + [lateUpdate])
      XCTAssertTrue(created(stub, snapshot: withLateUpdate))
      for extra in [
        [
          lateUpdate,
          RemovalVolume(
            uuid: "00000000-0000-0000-0000-000000000471", name: "Update",
            roles: ["Update"], identifier: "disk8s6"),
        ],
        [
          RemovalVolume(
            uuid: "00000000-0000-0000-0000-000000000472", name: "Update",
            roles: ["Update"], group: container.volumes.first(where: { $0.group != nil })?.group,
            identifier: "disk8s5")
        ],
        [
          RemovalVolume(
            uuid: "00000000-0000-0000-0000-000000000473", name: "VM",
            roles: ["VM"], identifier: "disk8s5")
        ],
      ] {
        var changed = fixture.snapshot
        changed.containers[1] = RemovalContainer(
          uuid: container.uuid, storeUUID: container.storeUUID,
          volumes: container.volumes + extra)
        XCTAssertFalse(created(stub, snapshot: changed))
      }
      // Another partition, changed evidence, changed volumes or a journal that
      // went further prove nothing.
      let macOS = try XCTUnwrap(
        fixture.snapshot.partitions.first { $0.uuid == fixture.snapshot.macOSStoreUUID })
      XCTAssertFalse(created(macOS))
      for identifier in ["apfs-target-prepared", NativeStubVolumes.evidenceIdentifier] {
        XCTAssertFalse(created(stub, changed: identifier), identifier)
      }
      var renamed = fixture.snapshot
      renamed.containers[1] = RemovalContainer(
        uuid: container.uuid, storeUUID: container.storeUUID,
        volumes: container.volumes.map {
          RemovalVolume(
            uuid: $0.uuid, name: $0.name + " 2", roles: $0.roles, group: $0.group,
            identifier: $0.identifier)
        })
      XCTAssertFalse(created(stub, snapshot: renamed))
      let started = try JSONSerialization.data(
        withJSONObject: [
          "schema_version": 1, "sequence": 6, "type": "event",
          "payload": ["plan_digest": fixture.approved.planDigest, "name": "stub_and_esp_started"],
        ], options: [.sortedKeys])
      XCTAssertTrue(created(stub, transcript: original + started + Data([10])))
      let unfinished = Data(original.split(separator: 10).prefix(4).flatMap { Array($0) + [10] })
      XCTAssertFalse(created(stub, transcript: unfinished))

      // The installer's working directory holds the journal; one held by a
      // running process proves nothing.
      let working = fixture.directory.appendingPathComponent("working")
      let journals = working.appendingPathComponent("execution-journals")
      for path in [working, journals] {
        try FileManager.default.createDirectory(
          at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
      let name = fixture.journal.lastPathComponent
      for suffix in ["", ".apfs-target-prepared.evidence", ".native-stub-volumes.evidence"] {
        let copy = journals.appendingPathComponent(name + suffix)
        try FileManager.default.copyItem(
          at: URL(fileURLWithPath: fixture.journal.path + suffix), to: copy)
      }
      let source = NativeRemovalInstallJournals(workingDirectory: working, owner: geteuid())
      XCTAssertEqual(
        try source.creator(of: stub, in: fixture.snapshot), String(name.dropLast(6)))
      XCTAssertNil(try source.creator(of: macOS, in: fixture.snapshot))
      let held = open(journals.appendingPathComponent(name).path, O_RDONLY | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(held, 0)
      defer { close(held) }
      XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
      XCTAssertNil(try source.creator(of: stub, in: fixture.snapshot))
    }

    func testOnlyTheJournalThatInstalledAnInstallationProvesIt() throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let container = fixture.snapshot.containers[1]
      let stub = try XCTUnwrap(
        fixture.snapshot.partitions.first { $0.uuid == container.storeUUID })
      let system = try XCTUnwrap(container.volumes.first { $0.roles == ["System"] })
      func part(_ index: Int, _ type: String, _ offset: UInt64, _ size: UInt64) -> RemovalPartition
      {
        RemovalPartition(
          identifier: "disk0s\(index)", uuid: UUID().uuidString, type: type, offset: offset,
          size: size, name: "")
      }
      let esp = part(4, "EFI", stub.end, 524_288_000)
      let boot = part(5, "Linux Filesystem", esp.end, 1_073_741_824)
      let root = part(6, "Linux Filesystem", boot.end, 27_268_218_880)
      let installation = RemovalInstallation(
        name: system.name, stub: stub, system: system, esp: esp, linux: [boot, root])
      // The receipt the native installer publishes before its checkpoint.
      func receipt(_ parts: [RemovalPartition], group: String? = nil) throws -> Data {
        try JSONSerialization.data(
          withJSONObject: [
            "plan_digest": fixture.approved.planDigest, "apfs_vgid": group ?? system.group!,
            "system_volume": system.identifier, "efi_partition": esp.uuid.lowercased(),
            "populated_partitions": zip(["EFI", "Boot", "Root"], parts).map { name, part in
              [
                "name": name, "partition_identifier": part.identifier,
                "partition_uuid": part.uuid.lowercased(), "partition_size_bytes": part.size,
              ] as [String: Any]
            },
          ], options: [.sortedKeys])
      }
      let installed = try receipt([esp, boot, root])
      try fixture.writeEvidence(installed, name: "stub-and-esp-installed")
      func record(_ sequence: Int, _ type: String, _ payload: [String: Any]) throws -> Data {
        var payload = payload
        payload["plan_digest"] = fixture.approved.planDigest
        return try JSONSerialization.data(
          withJSONObject: [
            "schema_version": 1, "sequence": sequence, "type": type, "payload": payload,
          ], options: [.sortedKeys]) + Data([10])
      }
      let prepared = try Data(contentsOf: fixture.journal)
      let complete =
        try prepared + record(6, "event", ["name": "stub_and_esp_started"])
        + record(
          7, "checkpoint",
          [
            "identifier": "stub-and-esp-installed", "phase": "stub_and_esp",
            "evidence_digest": SHA256Digest(hashing: installed).rawValue,
          ])
      try complete.write(to: fixture.journal)
      func proves(
        _ installation: RemovalInstallation, transcript: Data? = nil,
        replaced: (String, Data)? = nil
      ) -> Bool {
        NativeRemovalInstallJournals.installed(
          installation, transcript: transcript ?? complete, snapshot: fixture.snapshot,
          evidence: { identifier in
            if let replaced, replaced.0 == identifier { return replaced.1 }
            return try Data(
              contentsOf: URL(
                fileURLWithPath: fixture.journal.path + "." + identifier + ".evidence"))
          })
      }
      XCTAssertTrue(proves(installation))
      // Stopping before the ESP and images were installed proves nothing.
      XCTAssertFalse(proves(installation, transcript: prepared))
      // Changed evidence, even a well-formed receipt for other partitions, fails its digest.
      let other = part(6, "Linux Filesystem", boot.end, 27_268_218_880)
      for replaced in [
        ("apfs-target-prepared", Data("changed".utf8)),
        ("stub-and-esp-installed", try receipt([esp, boot, other])),
        ("stub-and-esp-installed", try receipt([esp, boot, root], group: UUID().uuidString)),
      ] {
        XCTAssertFalse(proves(installation, replaced: replaced), replaced.0)
      }
      // Any member that isn't the one installed is refused.
      func changing(
        stub changedStub: RemovalPartition? = nil, esp changedESP: RemovalPartition? = nil,
        linux: [RemovalPartition]? = nil, group: String? = nil
      ) -> RemovalInstallation {
        RemovalInstallation(
          name: system.name, stub: changedStub ?? stub,
          system: RemovalVolume(
            uuid: system.uuid, name: system.name, roles: system.roles,
            group: group ?? system.group, identifier: system.identifier),
          esp: changedESP ?? esp, linux: linux ?? [boot, root])
      }
      var resized = root
      resized.size += 4096
      let macOS = try XCTUnwrap(
        fixture.snapshot.partitions.first { $0.uuid == fixture.snapshot.macOSStoreUUID })
      for changed in [
        changing(stub: macOS), changing(esp: part(4, "EFI", stub.end, 524_288_000)),
        changing(linux: [boot, other]), changing(linux: [boot, resized]),
        changing(linux: [boot]), changing(group: UUID().uuidString),
      ] {
        XCTAssertFalse(proves(changed))
      }

      // Read from the installer's working directory; a held journal proves nothing.
      let working = fixture.directory.appendingPathComponent("working")
      let journals = working.appendingPathComponent("execution-journals")
      for path in [working, journals] {
        try FileManager.default.createDirectory(
          at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      }
      let name = fixture.journal.lastPathComponent
      for suffix in [
        "", ".apfs-target-prepared.evidence", ".native-stub-volumes.evidence",
        ".stub-and-esp-installed.evidence",
      ] {
        try FileManager.default.copyItem(
          at: URL(fileURLWithPath: fixture.journal.path + suffix),
          to: journals.appendingPathComponent(name + suffix))
      }
      let source = NativeRemovalInstallJournals(workingDirectory: working, owner: geteuid())
      XCTAssertEqual(
        try source.installer(of: installation, in: fixture.snapshot), String(name.dropLast(6)))
      // The same journal is not mistaken for a partial installation's.
      XCTAssertNil(try source.creator(of: stub, in: fixture.snapshot))
      let held = open(journals.appendingPathComponent(name).path, O_RDONLY | O_CLOEXEC)
      XCTAssertGreaterThanOrEqual(held, 0)
      defer { close(held) }
      XCTAssertEqual(flock(held, LOCK_EX | LOCK_NB), 0)
      XCTAssertNil(try source.installer(of: installation, in: fixture.snapshot))
    }

    func testSavedRestoreImageIsVerifiedWithoutDownloadingItAgain() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let vector = try XCTUnwrap(vectors().vectors.first { $0.name == "aea" })
      let gate = ReadGate()
      let archive = try await IPSWArchive.open(Source(bytes: vector.archive, gate: gate))
      let source = try await NativeStubFilePlan(
        archive: archive,
        source: NativeFirmwareSelection(
          version: "26.6.2", sourceURL: URL(string: "https://updates.cdn-apple.com/test.ipsw")!,
          stubBytes: 6_000_000_000),
        deviceClass: "j700ap", boardID: 1, chipID: 2)
      var platform = fixture.platform
      platform.decode = { _, _, output, _, _ in
        var bytes = Data(repeating: 0x69, count: 131072 + 13)
        bytes.append(Data("koly".utf8))
        bytes.append(Data(repeating: 0, count: 508))
        try bytes.write(to: output)
      }
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved,
        plan: source, owner: geteuid(), platform: platform, cache: nil)
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
      gate.close()
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
    }

    func testNativeResourceForkCompressionRoundTripsThroughTheFilesystem() async throws {
      let fixture = try vectors()
      let source = try await plan(XCTUnwrap(fixture.vectors.first))
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let store = try NativeStubFileStore(
        tree: NativeHandoffFileTree(directory, protected: true, owner: geteuid()), owner: geteuid())
      let result = try await store.member(
        source.recoveryMember, archive: source.archive, at: "Recovery/image.dmg", compressed: true)
      XCTAssertEqual(result.bytes, fixture.recoveryBytes)
      XCTAssertEqual(result.sha256, fixture.recoverySHA256)
      let path = directory.appendingPathComponent("Recovery/image.dmg")
      let bytes = try Data(contentsOf: path)
      XCTAssertEqual(bytes.count, fixture.recoveryBytes)
      XCTAssertEqual(
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined(), fixture.recoverySHA256
      )
      var info = stat()
      XCTAssertEqual(lstat(path.path, &info), 0)
      XCTAssertNotEqual(info.st_flags & UInt32(UF_COMPRESSED), 0)
      let repeated = try await store.member(
        source.recoveryMember, archive: source.archive, at: "Recovery/image.dmg", compressed: true)
      XCTAssertEqual(repeated, result)
    }
    func testCompleteNativeStubFilesResumeWithoutReplayingDiskWorkAndRetainOriginalOwner()
      async throws
    {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      // Neo's source Preboot group is root-owned mode 0777.
      XCTAssertEqual(
        chmod(
          fixture.mounts.appendingPathComponent("disk4s3/" + fixture.bootstrap.groupUUID).path,
          0o777), 0)
      let vector = try XCTUnwrap(vectors().vectors.first)
      let source = try await plan(vector)
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved,
        plan: source, owner: geteuid(), platform: fixture.platform, cache: nil)
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
      let path = URL(fileURLWithPath: fixture.journal.path + ".native-stub-files.evidence")
      let receipt = try Data(contentsOf: path)
      let before = try Data(contentsOf: fixture.journal)
      XCTAssertEqual(before.split(separator: 10).count, 5)
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
      XCTAssertEqual(try Data(contentsOf: path), receipt)
      XCTAssertEqual(try Data(contentsOf: fixture.journal), before)
      let version = fixture.mounts.appendingPathComponent(
        "disk8s1/System/Library/CoreServices/SystemVersion.plist")
      try Data("corrupt".utf8).write(to: version)
      do {
        try await execution.prepare(
          journal: fixture.journal, authorization: fixture.authorization,
          sourceBootstrap: fixture.bootstrap)
        XCTFail("Changed completed file was adopted")
      } catch {}
    }

    func testInterruptedDecodePublicationIsRetiredBeforeTheSameOperationRetries() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let vector = try XCTUnwrap(vectors().vectors.first { $0.name == "aea" })
      let source = try await plan(vector)
      let stale = fixture.directory.appendingPathComponent(
        "native-stub-decode-" + fixture.approved.planDigest)
      try FileManager.default.createDirectory(
        at: stale, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      try Data("interrupted output".utf8).write(to: stale.appendingPathComponent("output.dmg"))
      var platform = fixture.platform
      platform.decode = { _, _, output, _, _ in
        guard !FileManager.default.fileExists(atPath: output.path) else {
          throw NativeStubFileError.changedFile
        }
        var bytes = Data(repeating: 0x69, count: 131072 + 13)
        bytes.append(Data("koly".utf8))
        bytes.append(Data(repeating: 0, count: 508))
        try bytes.write(to: output)
      }
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved,
        plan: source, owner: geteuid(), platform: platform, cache: nil)
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
      XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    actor CountingSource: FirmwareRangeReading {
      nonisolated let sizeBytes: Int
      var calls = 0
      var reads: [(offset: Int, count: Int)] = []
      init(sizeBytes: Int = 65536) { self.sizeBytes = sizeBytes }
      func read(offset: Int, count: Int) async throws -> Data {
        calls += 1
        reads.append((offset, count))
        return Data((offset..<(offset + count)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 0x31) })
      }
      func count() -> Int { calls }
    }

    func testRangeCacheDeduplicatesConcurrentReadsAndNeverUsesChangedRetainedBytes()
      async throws
    {
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let source = CountingSource()
      let location = directory.appendingPathComponent("cache")
      let cache = try NativeStubRestoreCache(
        source: source, root: location, owner: geteuid(), identity: Data("source-identity".utf8))
      async let first = cache.read(offset: 0, count: 65536)
      async let second = cache.read(offset: 0, count: 65536)
      let results = try await [first, second]
      XCTAssertEqual(results[0], results[1])
      let count = await source.count()
      XCTAssertEqual(count, 1)
      try Data(repeating: 0x32, count: 65536).write(
        to: location.appendingPathComponent("0-65536.bin"))
      let next = try NativeStubRestoreCache(
        source: source, root: location, owner: geteuid(), identity: Data("source-identity".utf8))
      // The changed range is dropped and read again, never returned.
      let reread = try await next.read(offset: 0, count: 65536)
      XCTAssertEqual(reread, results[0])
      let again = await source.count()
      XCTAssertEqual(again, 2)
      try await next.retire()
      XCTAssertFalse(FileManager.default.fileExists(atPath: location.path))
    }

    func testSmallReadsShareWindowsThatTheNextAttemptReuses() async throws {
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let window = NativeStubRestoreCache.windowBytes
      let image = try XCTUnwrap(URL(string: "https://updates.cdn-apple.com/fixture.ipsw"))
      let identity = try NativeStubRestoreCache.identity(url: image, bytes: 3 * window)
      let location = NativeStubRestoreCache.root(in: directory, identity: identity)
      let source = CountingSource(sizeBytes: 3 * window)
      let cache = try NativeStubRestoreCache(
        source: source, root: location, owner: geteuid(), identity: identity)
      // ZIP local headers of small neighbouring members, and one across a window edge.
      let reads = [(30, 76), (4096, 120), (70_000, 46), (900_000, 30), (window - 10, 40)]
      var answers = [Data]()
      for (offset, count) in reads {
        answers.append(try await cache.read(offset: offset, count: count))
      }
      let expected = reads.map { offset, count in
        Data((offset..<(offset + count)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ 0x31) })
      }
      XCTAssertEqual(answers, expected)
      let windows = await source.reads
      XCTAssertEqual(windows.map(\.offset), [0, window])
      XCTAssertTrue(windows.allSatisfy { $0.count == window })

      // The next attempt has another plan but the same image.
      let second = CountingSource(sizeBytes: 3 * window)
      let next = try NativeStubRestoreCache(
        source: second, root: location, owner: geteuid(), identity: identity)
      for (offset, count) in reads {
        _ = try await next.read(offset: offset, count: count)
      }
      let downloads = await second.count()
      XCTAssertEqual(downloads, 0)
    }

    func testPlanKeyedCachesAreAdoptedUnderTheirImage() async throws {
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let image = try XCTUnwrap(URL(string: "https://updates.cdn-apple.com/fixture.ipsw"))
      func legacy(_ plan: String) throws -> URL {
        let url = directory.appendingPathComponent(NativeStubRestoreCache.planPrefix + plan)
        try FileManager.default.createDirectory(
          at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let marker = url.appendingPathComponent("identity.json")
        try JSONSerialization.data(
          withJSONObject: ["plan": plan, "url": image.absoluteString, "bytes": 65536],
          options: [.sortedKeys]
        ).write(to: marker)
        chmod(marker.path, 0o600)
        return url
      }
      // An earlier installer's attempt kept a range under its plan.
      let first = try legacy(String(repeating: "9", count: 64))
      let source = CountingSource()
      let kept = try NativeStubRestoreCache(
        source: source, root: first, owner: geteuid(),
        identity: try Data(contentsOf: first.appendingPathComponent("identity.json")))
      let bytes = try await kept.read(offset: 0, count: 65536)
      let second = try legacy(String(repeating: "b", count: 64))

      NativeStubRestoreCache.prune(
        in: directory, selectable: [image.absoluteString], owner: geteuid())
      XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
      let identity = try NativeStubRestoreCache.identity(url: image, bytes: 65536)
      let adopted = NativeStubRestoreCache.root(in: directory, identity: identity)
      XCTAssertEqual(
        try Data(contentsOf: adopted.appendingPathComponent("identity.json")), identity)
      let fresh = CountingSource()
      let cache = try NativeStubRestoreCache(
        source: fresh, root: adopted, owner: geteuid(), identity: identity)
      let reused = try await cache.read(offset: 0, count: 65536)
      XCTAssertEqual(reused, bytes)
      let downloads = await fresh.count()
      XCTAssertEqual(downloads, 0)
    }

    func testCachesLeaveOnlyWhenTheirImageIsGoneOrTheCapIsExceeded() throws {
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      func cache(_ name: String, bytes: Int, daysAgo: Double) throws -> URL {
        let image = try XCTUnwrap(URL(string: "https://updates.cdn-apple.com/\(name).ipsw"))
        let identity = try NativeStubRestoreCache.identity(url: image, bytes: 1 << 30)
        let url = NativeStubRestoreCache.root(in: directory, identity: identity)
        try FileManager.default.createDirectory(
          at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let marker = url.appendingPathComponent("identity.json")
        try identity.write(to: marker)
        chmod(marker.path, 0o600)
        try Data(count: bytes).write(to: url.appendingPathComponent("0-\(bytes).bin"))
        try FileManager.default.setAttributes(
          [.modificationDate: Date().addingTimeInterval(-daysAgo * 86400)], ofItemAtPath: url.path)
        return url
      }
      func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
      let current = try cache("current", bytes: 4000, daysAgo: 90)
      let old = try cache("old", bytes: 3000, daysAgo: 30)
      let recent = try cache("recent", bytes: 3000, daysAgo: 1)
      let retired = try cache("retired", bytes: 10, daysAgo: 0)
      let forged = directory.appendingPathComponent(
        NativeStubRestoreCache.prefix + String(repeating: "f", count: 64))
      try FileManager.default.createDirectory(
        at: forged, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let selectable = Set(
        ["current", "old", "recent"].map {
          "https://updates.cdn-apple.com/\($0).ipsw"
        })

      // Age alone removes nothing: a cache outlives jobs.
      NativeStubRestoreCache.prune(
        in: directory, current: current, selectable: selectable, owner: geteuid(),
        capacity: 10_000)
      XCTAssertTrue(exists(current) && exists(old) && exists(recent))
      XCTAssertFalse(exists(retired), "Its image can no longer be selected")
      XCTAssertFalse(exists(forged), "Its identity doesn't match its name")

      // Over the cap, the least recently used other cache goes first.
      NativeStubRestoreCache.prune(
        in: directory, current: current, selectable: selectable, owner: geteuid(),
        capacity: 7500)
      XCTAssertTrue(exists(current), "The cache in use is never removed for size")
      XCTAssertFalse(exists(old))
      XCTAssertTrue(exists(recent))

      // Without knowing what is selectable, only the cap applies.
      NativeStubRestoreCache.prune(in: directory, selectable: nil, owner: geteuid(), capacity: 0)
      XCTAssertFalse(exists(current) || exists(recent))
    }

    func testLiveNestedDecoderWorkspaceIsNeverRetired() throws {
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let workspace = directory.appendingPathComponent(".omarchy-restore-Ab12Cd")
      try FileManager.default.createDirectory(
        at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
      let descriptor = open(
        workspace.appendingPathComponent(".lease").path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC,
        0o600)
      XCTAssertGreaterThanOrEqual(descriptor, 0)
      defer { close(descriptor) }
      XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
      XCTAssertThrowsError(
        try NativeStubDecoder.requireInactiveWorkspaces(directory, owner: geteuid())
      ) {
        XCTAssertEqual($0 as? NativeRecoveryJournalError, .busy)
      }
      XCTAssertTrue(FileManager.default.fileExists(atPath: workspace.path))
      XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
      try NativeStubDecoder.requireInactiveWorkspaces(directory, owner: geteuid())
    }

    func testDecoderLeaseKeepsTheJournalLockedAfterTheSupervisorCloses() throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      var journal: NativeInstallJournalFile? = try NativeInstallJournalFile(
        url: fixture.journal,
        package: fixture.package, owner: geteuid())
      let lease = try journal!.leaseForChild()
      let child = Process()
      child.executableURL = URL(fileURLWithPath: "/bin/sleep")
      child.arguments = ["0.3"]
      child.standardInput = lease
      try child.run()
      journal = nil
      try lease.close()
      XCTAssertThrowsError(
        try NativeInstallJournalFile(
          url: fixture.journal, package: fixture.package, owner: geteuid())
      ) {
        XCTAssertEqual($0 as? NativeRecoveryJournalError, .busy)
      }
      child.waitUntilExit()
      _ = try NativeInstallJournalFile(
        url: fixture.journal, package: fixture.package, owner: geteuid())
    }

    final class ExecutionFixture: @unchecked Sendable {
      let directory: URL, mounts: URL, journal: URL
      let package: ImportedEngineHandoffPackage
      let approved: ValidatedEnginePlan
      let snapshot: RemovalSnapshot
      let bootstrap: NativeSourceBootstrap
      let authorization: MachineOwnerAuthorization
      init(deviceIdentifier: String = "apple,j700") throws {
        let file = try XCTUnwrap(
          Bundle.module.url(
            forResource: "native-handoff-vectors", withExtension: "json", subdirectory: "Fixtures"))
        let doc = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        let vector = (doc["vectors"] as! [[String: Any]])[0]
        var snapshot = try JSONDecoder().decode(
          RemovalSnapshot.self, from: JSONSerialization.data(withJSONObject: vector["snapshot"]!))
        let old = snapshot.containers[1]
        snapshot.containers[1] = RemovalContainer(
          uuid: old.uuid, storeUUID: old.storeUUID,
          volumes: old.volumes.map {
            RemovalVolume(
              uuid: $0.uuid, name: $0.roles == ["Data"] ? "System - Data" : $0.name,
              roles: $0.roles, group: $0.group, identifier: $0.identifier)
          })
        self.snapshot = snapshot
        let lines = (vector["transcript"] as! String).split(separator: "\n").prefix(5)
        var transcript = Data((lines.joined(separator: "\n") + "\n").utf8)
        if deviceIdentifier != "apple,j700" {
          var messages = try transcript.split(separator: 10).map {
            try JSONSerialization.jsonObject(with: Data($0)) as! [String: Any]
          }
          var plan = messages[2]["payload"] as! [String: Any]
          plan["device_identifier"] = deviceIdentifier
          let decoder = JSONDecoder()
          decoder.keyDecodingStrategy = .convertFromSnakeCase
          let admitted = try decoder.decode(
            EnginePlanMessage.self, from: JSONSerialization.data(withJSONObject: plan))
          for index in messages.indices {
            var payload = messages[index]["payload"] as! [String: Any]
            if payload["device_identifier"] != nil {
              payload["device_identifier"] = deviceIdentifier
            }
            if payload["plan_digest"] != nil {
              payload["plan_digest"] = admitted.computedPlanDigest
            }
            messages[index]["payload"] = payload
          }
          transcript = try messages.reduce(into: Data()) {
            $0.append(try JSONSerialization.data(withJSONObject: $1, options: [.sortedKeys]))
            $0.append(10)
          }
        }
        approved = try XCTUnwrap(
          AppleInstallerTrustCore().validateEngineTranscript(transcript).plan)
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        mounts = directory.appendingPathComponent("mounts")
        for path in [directory, mounts] {
          try FileManager.default.createDirectory(
            at: path, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        for container in snapshot.containers {
          for volume in container.volumes {
            try FileManager.default.createDirectory(
              at: mounts.appendingPathComponent(volume.identifier),
              withIntermediateDirectories: false,
              attributes: [.posixPermissions: 0o755])
          }
        }
        let journals = directory.appendingPathComponent("journals")
        try FileManager.default.createDirectory(
          at: journals, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let binding = "sha256:" + String(repeating: "b", count: 64)
        journal = journals.appendingPathComponent(String(repeating: "b", count: 64) + ".jsonl")
        try transcript.write(to: journal)
        try FileManager.default.setAttributes(
          [.posixPermissions: 0o600], ofItemAtPath: journal.path)
        let imported = directory.appendingPathComponent("imported")
        try FileManager.default.createDirectory(
          at: imported, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        package = ImportedEngineHandoffPackage(
          packageURL: imported, manifestURL: imported.appendingPathComponent("manifest.json"),
          requestURL: imported.appendingPathComponent("request.json"),
          identityURL: imported.appendingPathComponent("identity.json"),
          metadataURL: imported.appendingPathComponent("metadata.json"),
          payloadURL: imported.appendingPathComponent("payload.zip"),
          restoreImageURL: imported.appendingPathComponent("decoder"),
          bindingDigest: binding, planDigest: approved.planDigest,
          deviceIdentifier: approved.deviceIdentifier, storeIdentifier: approved.storeIdentifier)
        let source = snapshot.containers[0].volumes.first { $0.roles == ["System"] }!
        bootstrap = try NativeSourceBootstrap(
          systemUUID: source.uuid, groupUUID: source.group!,
          ownerUUID: vector["ownerUUID"] as! String)
        authorization = try MachineOwnerAuthorization(
          username: "mina", password: Data("synthetic".utf8))
        let admin = mounts.appendingPathComponent("disk4s3/" + bootstrap.groupUUID + "/var/db")
        try FileManager.default.createDirectory(
          at: admin, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
        try PropertyListSerialization.data(
          fromPropertyList: ["mina": ["GeneratedUID": bootstrap.ownerUUID, "RealName": "Mina"]],
          format: .xml, options: 0
        )
        .write(to: admin.appendingPathComponent("AdminUserRecoveryInfo.plist"))
        let target = snapshot.partitions.first { $0.uuid == old.storeUUID }!
        let evidence = try NativeAPFSTargetEvidence(plan: approved.planDigest, partition: target)
          .bytes
        try writeEvidence(evidence, name: "apfs-target-prepared")
        if deviceIdentifier != "apple,j700" {
          var messages = try transcript.split(separator: 10).map {
            try JSONSerialization.jsonObject(with: Data($0)) as! [String: Any]
          }
          var checkpoint = messages[4]["payload"] as! [String: Any]
          checkpoint["evidence_digest"] = SHA256Digest(hashing: evidence).rawValue
          messages[4]["payload"] = checkpoint
          transcript = try messages.reduce(into: Data()) {
            $0.append(try JSONSerialization.data(withJSONObject: $1, options: [.sortedKeys]))
            $0.append(10)
          }
          try transcript.write(to: journal)
        }
        let volumes = NativeStubVolumes(
          planDigest: approved.planDigest, partitionUUID: target.uuid,
          containerUUID: old.uuid, label: "System", volumes: snapshot.containers[1].volumes)
        try writeEvidence(volumes.bytes, name: NativeStubVolumes.evidenceIdentifier)
      }
      func writeEvidence(_ bytes: Data, name: String) throws {
        let path = URL(fileURLWithPath: journal.path + "." + name + ".evidence")
        try bytes.write(to: path)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path.path)
      }
      var platform: NativeStubFilePlatform {
        let environment = NativeHandoffEnvironment(
          snapshot: { self.snapshot }, device: { self.package.deviceIdentifier },
          command: { executable, arguments in
            XCTAssertEqual(executable, "/usr/sbin/diskutil")
            var result = [String: Any]()
            if arguments[0] == "apfs" {
              XCTAssertEqual(arguments[1], "listUsers")
              result = [
                "Users": [["APFSCryptoUserUUID": self.bootstrap.ownerUUID, "VolumeOwner": true]]
              ]
            } else {
              XCTAssertEqual(arguments.prefix(2), ["info", "-plist"])
              let name = arguments[2]
              if name == "/" {
                result = [
                  "APFSVolumeGroupID": self.bootstrap.groupUUID, "APFSContainerReference": "disk4",
                ]
              } else {
                let containers = self.snapshot.containers
                let volume = try XCTUnwrap(
                  containers.flatMap(\.volumes).first { $0.identifier == name || $0.uuid == name })
                result = [
                  "VolumeUUID": volume.uuid,
                  "MountPoint": self.mounts.appendingPathComponent(volume.identifier).path,
                  "WritableVolume": true,
                  "APFSContainerReference": volume.identifier.hasPrefix("disk4")
                    ? "disk4" : "disk8",
                ]
                if let group = volume.group { result["APFSVolumeGroupID"] = group }
              }
            }
            return try PropertyListSerialization.data(
              fromPropertyList: result, format: .xml, options: 0)
          }, ownerUUID: { _ in self.bootstrap.ownerUUID },
          rawDigest: { _, _ in throw NativeStubFileError.invalidPlan },
          verifyRecovery: { _, _ in }, owner: geteuid(), mountRoot: mounts,
          sourcePrebootMount: mounts.appendingPathComponent("disk4s3"), verifyMount: { _, _, _ in })
        return NativeStubFilePlatform(
          environment: environment, boardID: { 1 }, configureSystem: { _ in },
          protectAdmin: { _ in },
          decode: { _, _, _, _, _ in throw NativeStubFileError.invalidImage })
      }
    }

    func testStubStageRefusesBeforeDiskWorkWhenMacOSLacksItsStagingSpace() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let plan = try await plan(XCTUnwrap(vectors().vectors.first { $0.success }))
      let staging = NativeStubStagingRequirement(
        plan: plan, decoded: [plan.recoveryMember], includingPlanningReads: false)
      XCTAssertEqual(staging.largestDecodeBytes, UInt64(plan.recoveryMember.sizeBytes))
      var execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved, plan: plan, owner: geteuid(),
        platform: fixture.platform, cache: nil, staging: staging)
      let free: UInt64 = 3_944_269_393
      execution.freeBytes = { _ in free }
      // A resumed journal (APFS prepared) and a first attempt's empty one.
      let resumed = try Data(contentsOf: fixture.journal)
      for journal in [resumed, Data()] {
        try journal.write(to: fixture.journal)
        XCTAssertThrowsError(try execution.requireStagingSpace(journal: fixture.journal)) {
          XCTAssertEqual(
            $0 as? MacOSFreeSpaceShortfall,
            MacOSFreeSpaceShortfall(requiredBytes: staging.requiredFreeBytes, availableBytes: free))
        }
      }
      execution.freeBytes = { _ in staging.requiredFreeBytes }
      XCTAssertNoThrow(try execution.requireStagingSpace(journal: fixture.journal))
      execution.freeBytes = { _ in nil }
      XCTAssertThrowsError(try execution.requireStagingSpace(journal: fixture.journal)) {
        XCTAssertEqual($0 as? NativeStubFileError, .freeSpaceUnavailable)
      }
    }

    func testStagingSpaceCountsAPendingMacOSShrinkAndNothingOnceTheStageIsDone() {
      func required(_ checkpoints: [String], shrink: UInt64 = 40 << 30) -> UInt64? {
        NativeStubFilesExecution.stagingFreeBytes(
          12 << 30, checkpoints: checkpoints, pendingShrink: shrink)
      }
      XCTAssertEqual(required([]), 52 << 30)
      XCTAssertEqual(required([], shrink: 0), 12 << 30)
      XCTAssertEqual(required(["apfs-target-prepared"], shrink: 0), 12 << 30)
      XCTAssertNil(required(["apfs-target-prepared", "stub-and-esp-installed"]))
      XCTAssertEqual(required([], shrink: .max), .max)
    }

    func testARetryCountsOnlyWhatTheCacheDoesntHoldYet() async throws {
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let window = NativeStubRestoreCache.windowBytes
      let image = try XCTUnwrap(URL(string: "https://updates.cdn-apple.com/fixture.ipsw"))
      let identity = try NativeStubRestoreCache.identity(url: image, bytes: 8 * window)
      let cache = try NativeStubRestoreCache(
        source: CountingSource(sizeBytes: 8 * window),
        root: NativeStubRestoreCache.root(in: directory, identity: identity), owner: geteuid(),
        identity: identity)
      // One body range kept as read, and one short read's window.
      _ = try await cache.read(offset: 2 * window, count: 256 << 10)
      _ = try await cache.read(offset: 5 * window + 10, count: 30)
      let overlapping = try await cache.cachedBytes(overlapping: [
        (2 * window)..<(2 * window + 100), (5 * window)..<(5 * window + 64),
      ])
      XCTAssertEqual(overlapping, UInt64(256 << 10) + UInt64(window))
      let elsewhere = try await cache.cachedBytes(overlapping: [0..<window])
      XCTAssertEqual(elsewhere, 0)
      let stage = NativeStubStagingRequirement(cacheBytes: 10 << 30, largestDecodeBytes: 0)
      XCTAssertEqual(stage.remaining(cachedBytes: overlapping).cacheBytes, (10 << 30) - overlapping)
      XCTAssertEqual(stage.remaining(cachedBytes: 20 << 30).cacheBytes, 0)
    }

    func testAPendingMacOSShrinkCountsOnlyUntilItHappened() {
      let macOS = RemovalPartition(
        identifier: "disk0s2", uuid: "M", type: "Apple_APFS", offset: 1 << 30, size: 400 << 30,
        name: "")
      let offset = (1 << 30) + (300 << 30) as UInt64
      func pending(_ source: RemovalPartition, kind: String = "resize") -> UInt64 {
        NativeStubFilesExecution.pendingShrinkBytes(
          kind: kind, source: source, macOSStoreUUID: "M", offsetBytes: offset,
          lengthBytes: 100 << 30)
      }
      XCTAssertEqual(pending(macOS), 100 << 30)
      var shrunk = macOS
      shrunk.size = 300 << 30
      XCTAssertEqual(pending(shrunk), 0)
      XCTAssertEqual(pending(macOS, kind: "free"), 0)
      let other = RemovalPartition(
        identifier: "disk0s4", uuid: "O", type: "Apple_APFS", offset: 1 << 30, size: 400 << 30,
        name: "")
      XCTAssertEqual(pending(other), 0)
    }

    func testRunningOutOfSpaceMidStageReportsWhatTheStageStillNeeds() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let vector = try XCTUnwrap(vectors().vectors.first { $0.success })
      let gate = SpaceGate()
      let archive = try await IPSWArchive.open(SpaceSource(bytes: vector.archive, gate: gate))
      let plan = try await NativeStubFilePlan(
        archive: archive,
        source: NativeFirmwareSelection(
          version: "26.6.2", sourceURL: URL(string: "https://updates.cdn-apple.com/test.ipsw")!,
          stubBytes: 6_000_000_000),
        deviceClass: "j700ap", boardID: 1, chipID: 2)
      let staging = NativeStubStagingRequirement(
        plan: plan, decoded: [], includingPlanningReads: false)
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved, plan: plan, owner: geteuid(),
        platform: fixture.platform, cache: nil, staging: staging)
      gate.arm()
      do {
        try await execution.prepare(
          journal: fixture.journal, authorization: fixture.authorization,
          sourceBootstrap: fixture.bootstrap)
        XCTFail("the stage ran without its space")
      } catch let shortfall as MacOSFreeSpaceShortfall {
        // Not the one read's floor: everything the stage still has to fetch.
        XCTAssertEqual(
          shortfall.requiredBytes,
          NativeStubStagingRequirement.floorBytes + staging.cacheBytes
            + NativeStubStagingRequirement.largestRangeBytes)
        XCTAssertEqual(shortfall.availableBytes, SpaceSource.free)
      }
    }

    func testRunningOutOfSpaceMidStageCountsAPendingDecode() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let vector = try XCTUnwrap(vectors().vectors.first { $0.success })
      let gate = SpaceGate()
      let archive = try await IPSWArchive.open(SpaceSource(bytes: vector.archive, gate: gate))
      let plan = try await NativeStubFilePlan(
        archive: archive,
        source: NativeFirmwareSelection(
          version: "26.6.2", sourceURL: URL(string: "https://updates.cdn-apple.com/test.ipsw")!,
          stubBytes: 6_000_000_000),
        deviceClass: "j700ap", boardID: 1, chipID: 2)
      let staging = NativeStubStagingRequirement(
        plan: plan, decoded: [plan.recoveryMember], includingPlanningReads: false)
      XCTAssertGreaterThan(staging.requiredFreeBytes, staging.fetchingFreeBytes)
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved, plan: plan, owner: geteuid(),
        platform: fixture.platform, cache: nil, staging: staging)
      gate.arm()
      do {
        try await execution.prepare(
          journal: fixture.journal, authorization: fixture.authorization,
          sourceBootstrap: fixture.bootstrap)
        XCTFail("the stage ran without its space")
      } catch let shortfall as MacOSFreeSpaceShortfall {
        XCTAssertEqual(shortfall.requiredBytes, staging.requiredFreeBytes)
      }
    }

    final class SpaceGate: @unchecked Sendable {
      private let lock = NSLock()
      private var armed = false
      func arm() { lock.withLock { armed = true } }
      var isArmed: Bool { lock.withLock { armed } }
    }

    /// Refuses every read once armed, as the cache does below its floor.
    struct SpaceSource: FirmwareRangeReading {
      static let free: UInt64 = 9 << 30
      let bytes: Data
      let gate: SpaceGate
      var sizeBytes: Int { bytes.count }
      func read(offset: Int, count: Int) async throws -> Data {
        if gate.isArmed {
          throw MacOSFreeSpaceShortfall(
            requiredBytes: NativeStubStagingRequirement.floorBytes + UInt64(2 * count),
            availableBytes: Self.free)
        }
        return bytes.subdata(in: offset..<(offset + count))
      }
    }

    func testAtomicPublicationPreservesConflictsAndRejectsLinksAndResumesOwnedTemps() async throws {
      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let store = try NativeStubFileStore(
        tree: NativeHandoffFileTree(directory, protected: true, owner: geteuid()), owner: geteuid())
      let bytes = Data("approved".utf8)
      _ = try await store.data(bytes, at: "System/file")
      do {
        _ = try await store.data(Data("conflict".utf8), at: "System/file")
        XCTFail("Existing contents overwritten")
      } catch {}
      XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("System/file")), bytes)
      try FileManager.default.createSymbolicLink(
        atPath: directory.appendingPathComponent("unsafe").path, withDestinationPath: "/tmp")
      do {
        _ = try await store.data(bytes, at: "unsafe/file")
        XCTFail("Linked parent admitted")
      } catch {}
      do {
        _ = try await store.data(bytes, at: "../escape")
        XCTFail("Traversal admitted")
      } catch {}
      let temporary = ".aurora-stub-" + NativeStubFileStore.hash(Data("native-stub:resumed".utf8))
      try Data("interrupted".utf8).write(to: directory.appendingPathComponent(temporary))
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o600], ofItemAtPath: directory.appendingPathComponent(temporary).path)
      _ = try await store.data(bytes, at: "resumed")
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: directory.appendingPathComponent(temporary).path))
      XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("resumed")), bytes)
    }

    func testSharedPendingFetchSurvivesCancellingOneWaiter() async throws {
      actor ControlledSource: FirmwareRangeReading {
        nonisolated let sizeBytes: Int = 262_144
        let payload = Data(repeating: 0x5a, count: 65_536)
        private var reads = 0
        private var startedWaiter: CheckedContinuation<Void, Never>?
        private var releaseWaiter: CheckedContinuation<Void, Error>?
        private var hasStarted = false
        private var isReleased = false

        func read(offset _: Int, count _: Int) async throws -> Data {
          reads += 1
          hasStarted = true
          startedWaiter?.resume()
          startedWaiter = nil
          if !isReleased {
            try await withTaskCancellationHandler {
              try await withCheckedThrowingContinuation { continuation in
                releaseWaiter = continuation
              }
            } onCancel: {
              Task { await self.cancelPending() }
            }
          }
          try Task.checkCancellation()
          return payload
        }

        private func cancelPending() {
          releaseWaiter?.resume(throwing: CancellationError())
          releaseWaiter = nil
        }

        func waitUntilStarted() async {
          if hasStarted { return }
          await withCheckedContinuation { continuation in
            startedWaiter = continuation
          }
        }

        func release() {
          isReleased = true
          releaseWaiter?.resume()
          releaseWaiter = nil
        }

        func readCount() -> Int { reads }
      }

      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let source = ControlledSource()
      let location = directory.appendingPathComponent("cache")
      let cache = try NativeStubRestoreCache(
        source: source, root: location, owner: geteuid(), identity: Data("shared-waiter".utf8))
      let waiter1 = Task { try await cache.read(offset: 0, count: 65_536) }
      await source.waitUntilStarted()
      let waiter2 = Task { try await cache.read(offset: 0, count: 65_536) }
      try await Task.sleep(for: .milliseconds(50))
      waiter1.cancel()
      try await Task.sleep(for: .milliseconds(20))
      await source.release()
      let result = try await waiter2.value
      _ = try? await waiter1.value
      XCTAssertEqual(result, Data(repeating: 0x5a, count: 65_536))
      let reads = await source.readCount()
      XCTAssertEqual(reads, 1)
    }

    func testSecondWaiterJoiningCancelledFetchStartsFreshAndSucceeds() async throws {
      actor ControlledCancelSource: FirmwareRangeReading {
        nonisolated let sizeBytes: Int = 262_144
        let payload = Data(repeating: 0x6b, count: 65_536)
        private var reads = 0
        private var firstStarted = false
        private var firstCancelled = false
        private var firstFinished = false
        private var startedWaiter: CheckedContinuation<Void, Never>?
        private var cancelledWaiter: CheckedContinuation<Void, Never>?
        private var finishWaiter: CheckedContinuation<Void, Never>?

        func read(offset _: Int, count _: Int) async throws -> Data {
          reads += 1
          if reads == 1 {
            firstStarted = true
            startedWaiter?.resume()
            startedWaiter = nil
            await withTaskCancellationHandler {
              await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                if firstFinished {
                  continuation.resume()
                } else {
                  finishWaiter = continuation
                }
              }
            } onCancel: {
              Task { await self.markFirstCancelled() }
            }
            throw CancellationError()
          }
          return payload
        }

        private func markFirstCancelled() {
          firstCancelled = true
          cancelledWaiter?.resume()
          cancelledWaiter = nil
        }

        func waitUntilFirstStarted() async {
          if firstStarted { return }
          await withCheckedContinuation { continuation in
            startedWaiter = continuation
          }
        }

        func waitUntilFirstCancelled() async {
          if firstCancelled { return }
          await withCheckedContinuation { continuation in
            cancelledWaiter = continuation
          }
        }

        func finishFirstWithCancellation() {
          firstFinished = true
          finishWaiter?.resume()
          finishWaiter = nil
        }

        func readCount() -> Int { reads }
      }

      let directory = try root()
      defer { try? FileManager.default.removeItem(at: directory) }
      let source = ControlledCancelSource()
      let location = directory.appendingPathComponent("cache")
      let cache = try NativeStubRestoreCache(
        source: source, root: location, owner: geteuid(), identity: Data("cancel-join".utf8))
      let waiter1 = Task { try await cache.read(offset: 0, count: 65_536) }
      await source.waitUntilFirstStarted()
      waiter1.cancel()
      await source.waitUntilFirstCancelled()
      let waiter2 = Task { try await cache.read(offset: 0, count: 65_536) }
      try await Task.sleep(for: .milliseconds(30))
      await source.finishFirstWithCancellation()
      let result = try await waiter2.value
      _ = try? await waiter1.value
      XCTAssertEqual(result, Data(repeating: 0x6b, count: 65_536))
      let reads = await source.readCount()
      XCTAssertEqual(reads, 2)
    }

    actor OverlapGate {
      private var recoveryRange: Range<Int>?
      private var recoveryStarted = false
      private var overlapped = false
      private var waiters: [CheckedContinuation<Void, Never>] = []

      func arm(recoveryRange: Range<Int>) {
        self.recoveryRange = recoveryRange
      }

      func recordRead(offset: Int, count: Int) async {
        guard let recoveryRange else { return }
        let span = offset..<(offset + count)
        if span.overlaps(recoveryRange) {
          recoveryStarted = true
          let pending = waiters
          waiters.removeAll()
          for waiter in pending { waiter.resume() }
          return
        }
        if recoveryStarted {
          overlapped = true
          return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
          if recoveryStarted {
            continuation.resume()
          } else {
            waiters.append(continuation)
          }
        }
        if recoveryStarted { overlapped = true }
      }

      func didOverlap() -> Bool { overlapped }
    }

    struct OverlapSource: FirmwareRangeReading {
      let bytes: Data
      let gate: OverlapGate
      var sizeBytes: Int { bytes.count }
      func read(offset: Int, count: Int) async throws -> Data {
        await gate.recordRead(offset: offset, count: count)
        return bytes.subdata(in: offset..<(offset + count))
      }
    }

    func testRecoveryMemberOverlapsWithSmallStubCopiesAndPreservesReceiptOrder() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let vector = try XCTUnwrap(vectors().vectors.first { $0.success })
      let gate = OverlapGate()
      let archive = try await IPSWArchive.open(OverlapSource(bytes: vector.archive, gate: gate))
      let source = try await NativeStubFilePlan(
        archive: archive,
        source: NativeFirmwareSelection(
          version: "26.6.2", sourceURL: URL(string: "https://updates.cdn-apple.com/test.ipsw")!,
          stubBytes: 6_000_000_000),
        deviceClass: "j700ap", boardID: 1, chipID: 2)
      let recoveryOffset = try await source.archive.dataOffset(for: source.recoveryMember)
      let recoveryEnd = recoveryOffset + source.recoveryMember.compressedSize
      await gate.arm(recoveryRange: source.recoveryMember.localHeaderOffset..<recoveryEnd)
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved,
        plan: source, owner: geteuid(), platform: fixture.platform, cache: nil)
      try await execution.prepare(
        journal: fixture.journal, authorization: fixture.authorization,
        sourceBootstrap: fixture.bootstrap)
      let overlapped = await gate.didOverlap()
      XCTAssertTrue(overlapped)
      let recoveryIndex = source.copies.count + 2
      let recoveryReceiptURL = URL(
        fileURLWithPath: fixture.journal.path + ".native-stub-file-\(recoveryIndex).evidence")
      let recoveryEntry = try JSONDecoder().decode(
        NativeStubFilesExecution.Installed.self, from: Data(contentsOf: recoveryReceiptURL))
      let targetGroup = try XCTUnwrap(
        fixture.snapshot.containers[1].volumes.first { $0.roles == ["System"] }?.group)
      XCTAssertEqual(recoveryEntry.role, "Recovery")
      XCTAssertEqual(
        recoveryEntry.path, targetGroup + "/usr/standalone/firmware/arm64eBaseSystem.dmg")
      let summaryURL = URL(fileURLWithPath: fixture.journal.path + ".native-stub-files.evidence")
      let summary = try XCTUnwrap(
        try JSONSerialization.jsonObject(with: Data(contentsOf: summaryURL)) as? [String: Any])
      let files = try XCTUnwrap(summary["files"] as? [[String: Any]])
      let regularCopies = source.copies.filter { source.linkTargets[$0.member] == nil }.count
      XCTAssertEqual(files.count, regularCopies + 6)
    }

    actor CancelOverlapGate {
      private var recoveryRange: Range<Int>?
      private var smallInFlight = false
      private var smallCancelled = false
      private var smallStartedWaiters: [CheckedContinuation<Void, Never>] = []
      private var smallHoldWaiters: [Int: CheckedContinuation<Void, Error>] = [:]
      private var cancelledIDs: Set<Int> = []
      private var nextID = 0

      func arm(recoveryRange: Range<Int>) {
        self.recoveryRange = recoveryRange
      }

      func recordRead(offset: Int, count: Int) async throws {
        guard let recoveryRange else { return }
        let span = offset..<(offset + count)
        if span.overlaps(recoveryRange) { return }
        let id = nextID
        nextID += 1
        smallInFlight = true
        let waiters = smallStartedWaiters
        smallStartedWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
        do {
          try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation {
              (continuation: CheckedContinuation<Void, Error>) in
              if cancelledIDs.contains(id) {
                continuation.resume(throwing: CancellationError())
              } else {
                smallHoldWaiters[id] = continuation
              }
            }
          } onCancel: {
            Task { await self.cancelSmallRead(id: id) }
          }
        } catch is CancellationError {
          smallCancelled = true
          throw CancellationError()
        }
      }

      private func cancelSmallRead(id: Int) {
        cancelledIDs.insert(id)
        if let waiter = smallHoldWaiters.removeValue(forKey: id) {
          smallCancelled = true
          waiter.resume(throwing: CancellationError())
        }
      }

      func waitUntilSmallInFlight() async {
        if smallInFlight { return }
        await withCheckedContinuation { continuation in
          smallStartedWaiters.append(continuation)
        }
      }

      func didCancelSmallRead() -> Bool { smallCancelled }
    }

    struct CancelOverlapSource: FirmwareRangeReading {
      let bytes: Data
      let gate: CancelOverlapGate
      var sizeBytes: Int { bytes.count }
      func read(offset: Int, count: Int) async throws -> Data {
        try await gate.recordRead(offset: offset, count: count)
        return bytes.subdata(in: offset..<(offset + count))
      }
    }

    func testRecoveryFailureCancelsAndCleansUpOverlappedStubCopies() async throws {
      let fixture = try ExecutionFixture()
      defer { try? FileManager.default.removeItem(at: fixture.directory) }
      let vector = try XCTUnwrap(vectors().vectors.first { $0.name == "aea" })
      let gate = CancelOverlapGate()
      let archive = try await IPSWArchive.open(
        CancelOverlapSource(bytes: vector.archive, gate: gate))
      let source = try await NativeStubFilePlan(
        archive: archive,
        source: NativeFirmwareSelection(
          version: "26.6.2", sourceURL: URL(string: "https://updates.cdn-apple.com/test.ipsw")!,
          stubBytes: 6_000_000_000),
        deviceClass: "j700ap", boardID: 1, chipID: 2)
      let recoveryOffset = try await source.archive.dataOffset(for: source.recoveryMember)
      let recoveryEnd = recoveryOffset + source.recoveryMember.compressedSize
      await gate.arm(recoveryRange: source.recoveryMember.localHeaderOffset..<recoveryEnd)
      var platform = fixture.platform
      platform.decode = { _, _, _, _, _ in
        await gate.waitUntilSmallInFlight()
        throw NativeStubFileError.invalidImage
      }
      let execution = NativeStubFilesExecution(
        package: fixture.package, approved: fixture.approved,
        plan: source, owner: geteuid(), platform: platform, cache: nil)
      do {
        try await execution.prepare(
          journal: fixture.journal, authorization: fixture.authorization,
          sourceBootstrap: fixture.bootstrap)
        XCTFail("decode failure should abort stub_files")
      } catch let error as NativeStubFileError {
        XCTAssertEqual(error, .invalidImage)
      }
      let smallCancelled = await gate.didCancelSmallRead()
      XCTAssertTrue(smallCancelled)
      let decodeDir = fixture.directory.appendingPathComponent(
        "native-stub-decode-" + fixture.approved.planDigest)
      XCTAssertFalse(FileManager.default.fileExists(atPath: decodeDir.path))
    }
  }
#endif
