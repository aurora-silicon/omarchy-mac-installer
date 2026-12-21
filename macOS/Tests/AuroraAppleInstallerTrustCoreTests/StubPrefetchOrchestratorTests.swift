#if os(macOS)
  import AuroraFirmware
  import CryptoKit
  import Darwin
  import Foundation
  import XCTest
  import zlib

  @testable import AuroraAppleInstallerTrustCore

  final class StubPrefetchOrchestratorTests: XCTestCase, @unchecked Sendable {

    // MARK: - Qualification table tests (zero hardcoded version)

    func testPickerAndPrefetchFollowPerBoardQualificationTableWithoutHardcodedVersion()
      async throws
    {
      let root = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: root) }

      let aeaPayload = makeSyntheticAEA1(bodyBytes: 64 * 1024)
      let j413IPSW = try makeSyntheticIPSW(
        deviceClass: "j413ap", boardID: 0x01, chipID: 0x8112,
        version: "27.4", build: "26D10", recoveryData: aeaPayload)
      let j700IPSW = try makeSyntheticIPSW(
        deviceClass: "j700ap", boardID: 0x02, chipID: 0x8140,
        version: "27.3", build: "26C60", recoveryData: aeaPayload)

      let j413URL = URL(
        string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.4_26D10_Restore.ipsw")!
      let j700URL = URL(
        string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.3_26C60_Restore.ipsw")!
      let futureGenericURL = URL(
        string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.5_26E1_Restore.ipsw")!

      let policy = try makePolicyFixture(
        extraFirmware: [
          [
            "expert": false,
            "minimumBoot": "mBoot-20457.41.3",
            "minimumMacOS": "27.3",
            "minimumRecovery": "26.3.60.0.0,0",
            "models": ["j700"],
            "pin": [
              "build": "26C60",
              "manifestSHA256": SHA256Digest(hashing: j700IPSW.manifest).rawValue,
              "sourceBytes": j700IPSW.archive.count,
            ],
            "sourceURL": j700URL.absoluteString,
            "version": "27.3",
          ],
          [
            "expert": false,
            "minimumBoot": "mBoot-20457.41.3",
            "minimumMacOS": "27.4",
            "minimumRecovery": "26.4.10.0.0,0",
            "models": ["j413"],
            "pin": [
              "build": "26D10",
              "manifestSHA256": SHA256Digest(hashing: j413IPSW.manifest).rawValue,
              "sourceBytes": j413IPSW.archive.count,
            ],
            "sourceURL": j413URL.absoluteString,
            "version": "27.4",
          ],
          // Generic (models: null) newer version must NOT hijack default selection.
          [
            "expert": false,
            "minimumBoot": "mBoot-20457.41.3",
            "minimumMacOS": "27.5",
            "minimumRecovery": "26.5.1.0.0,0",
            "models": NSNull(),
            "sourceURL": futureGenericURL.absoluteString,
            "version": "27.5",
          ],
        ],
        deviceRequiredDefaultBuilds: ["j700": "26C60"]
      )

      let j413Hardware = NativeInspectionHardware(
        chipID: 0x8112, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.5",
        recoveryVersion: "26.5.1.0.0,0")
      let j700Hardware = NativeInspectionHardware(
        chipID: 0x8140, bootVersion: "mBoot-20457.41.3", macOSVersion: "27.5",
        recoveryVersion: "26.5.1.0.0,0")
      let j413Facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: "apple,j413", hardware: j413Hardware)
      let j700Facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: "apple,j700", hardware: j700Hardware)

      // Default picker follows each board's qualified version from the table.
      let j413Default = try NativeFirmwareSelection.chooseQualifiedDefault(
        deviceIdentifier: "apple,j413", facts: j413Facts, policy: policy)
      XCTAssertEqual(j413Default.version, "27.4")
      XCTAssertEqual(j413Default.pin?.build, "26D10")

      let j700Default = try NativeFirmwareSelection.chooseQualifiedDefault(
        deviceIdentifier: "apple,j700", facts: j700Facts, policy: policy)
      XCTAssertEqual(j700Default.version, "27.3")
      XCTAssertEqual(j700Default.pin?.build, "26C60")

      // Board stub policy (UI picker) follows the same qualification table.
      let j413BoardPolicy = try XCTUnwrap(
        NativeStubOverride.boardPolicy(
          for: "apple,j413", hardware: j413Hardware, policy: policy))
      XCTAssertEqual(
        j413BoardPolicy.defaultChoice, StubOverrideChoice(version: "27.4", build: "26D10"))

      let j700BoardPolicy = try XCTUnwrap(
        NativeStubOverride.boardPolicy(
          for: "apple,j700", hardware: j700Hardware, policy: policy))
      XCTAssertEqual(
        j700BoardPolicy.defaultChoice, StubOverrideChoice(version: "27.3", build: "26C60"))

      // Explicit developer override still selects 27.5 (26E1) when requested.
      let meta = try makeUnrestrictedMetadata()
      let overridden = try NativeFirmwareSelection.choose(
        deviceIdentifier: "apple,j413", facts: j413Facts, metadata: meta, policy: policy,
        stubOverride: StubOverrideChoice(version: "27.5", build: "26E1"))
      XCTAssertEqual(overridden.version, "27.5")
      XCTAssertEqual(overridden.sourceURL, futureGenericURL)

      // Speculative prefetch on open fetches each board's exact qualified version.
      let j413Dir = root.appendingPathComponent("j413", isDirectory: true)
      let j413Source = RecordingRangeSource(bytes: j413IPSW.archive)
      let j413Prefetch = StubPrefetchOrchestrator(
        directory: j413Dir,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { j413Facts },
        boardIDProvider: { 0x01 },
        openSource: { url in
          XCTAssertEqual(url, j413URL)
          return j413Source
        }
      )
      j413Prefetch.beginForHost()
      await j413Prefetch.waitUntilSettled()
      XCTAssertEqual(
        j413Prefetch.currentState(),
        .ready(version: "27.4", build: "26D10", completedBytes: UInt64(aeaPayload.count)))
      let j413Ready = try XCTUnwrap(j413Prefetch.readyRecovery(for: j413Default))
      XCTAssertEqual(j413Ready.firmwareVersion, "27.4")
      XCTAssertEqual(j413Ready.firmwareBuild, "26D10")

      let j700Dir = root.appendingPathComponent("j700", isDirectory: true)
      let j700Source = RecordingRangeSource(bytes: j700IPSW.archive)
      let j700Prefetch = StubPrefetchOrchestrator(
        directory: j700Dir,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { j700Facts },
        boardIDProvider: { 0x02 },
        openSource: { url in
          XCTAssertEqual(url, j700URL)
          return j700Source
        }
      )
      j700Prefetch.beginForHost()
      await j700Prefetch.waitUntilSettled()
      XCTAssertEqual(
        j700Prefetch.currentState(),
        .ready(version: "27.3", build: "26C60", completedBytes: UInt64(aeaPayload.count)))
      let j700Ready = try XCTUnwrap(j700Prefetch.readyRecovery(for: j700Default))
      XCTAssertEqual(j700Ready.firmwareVersion, "27.3")
      XCTAssertEqual(j700Ready.firmwareBuild, "26C60")
    }

    // MARK: - Reuse, discard, metered network, low disk, and resume

    func testPrefetchPublishesReadyAEA1AndReusesWithZeroNetworkOnNextLaunch() async throws {
      let root = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: root) }

      let aeaPayload = makeSyntheticAEA1(bodyBytes: 128 * 1024)
      let ipsw = try makeSyntheticIPSW(
        deviceClass: "j413ap", boardID: 0x01, chipID: 0x8112,
        version: "27.4", build: "26D10", recoveryData: aeaPayload)
      let url = URL(
        string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.4_26D10_Restore.ipsw")!
      let (policy, facts, selection) = try makeSingleBoardSetup(
        board: "j413", chipID: 0x8112, version: "27.4", build: "26D10",
        url: url, ipsw: ipsw)

      let source = RecordingRangeSource(bytes: ipsw.archive)
      let first = StubPrefetchOrchestrator(
        directory: root,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in source }
      )
      first.beginForHost()
      await first.waitUntilSettled()
      let ready = try XCTUnwrap(first.readyRecovery(for: selection))
      XCTAssertEqual(try Data(contentsOf: ready.fileURL), aeaPayload)
      XCTAssertEqual(ready.sha256, SHA256Digest(hashing: aeaPayload).hexadecimal)

      // The range cache must be retired once ready.aea is published (no 2x disk).
      let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
      XCTAssertFalse(entries.contains { $0.hasPrefix(NativeStubRestoreCache.prefix) })
      XCTAssertTrue(entries.contains { $0.hasPrefix("ready-") })

      // Next launch reuses ready.aea with zero network opens.
      let secondOpens = CounterBox()
      let second = StubPrefetchOrchestrator(
        directory: root,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in
          secondOpens.increment()
          throw URLError(.notConnectedToInternet)
        }
      )
      second.beginForHost()
      await second.waitUntilSettled()
      XCTAssertEqual(secondOpens.value, 0)
      XCTAssertEqual(
        second.currentState(),
        .ready(version: "27.4", build: "26D10", completedBytes: UInt64(aeaPayload.count)))
      XCTAssertEqual(second.readyRecovery(for: selection), ready)
    }

    func testDevOverrideCancelsAndDiscardsSpeculativeCache() async throws {
      let root = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: root) }

      let aeaPayload = makeSyntheticAEA1(bodyBytes: 32 * 1024)
      let ipsw = try makeSyntheticIPSW(
        deviceClass: "j413ap", boardID: 0x01, chipID: 0x8112,
        version: "27.4", build: "26D10", recoveryData: aeaPayload)
      let url = URL(
        string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.4_26D10_Restore.ipsw")!
      let (policy, facts, selection) = try makeSingleBoardSetup(
        board: "j413", chipID: 0x8112, version: "27.4", build: "26D10",
        url: url, ipsw: ipsw)

      let orchestrator = StubPrefetchOrchestrator(
        directory: root,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in RecordingRangeSource(bytes: ipsw.archive) }
      )
      orchestrator.beginForHost()
      await orchestrator.waitUntilSettled()
      XCTAssertNotNil(orchestrator.readyRecovery(for: selection))

      orchestrator.cancelAndDiscard()
      await orchestrator.waitUntilSettled()
      XCTAssertEqual(orchestrator.currentState(), .discarded)
      XCTAssertNil(orchestrator.readyRecovery(for: selection))
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

      // Starting with an active dev override never touches the network.
      let opens = CounterBox()
      let overrideLaunch = StubPrefetchOrchestrator(
        directory: root,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in
          opens.increment()
          return RecordingRangeSource(bytes: ipsw.archive)
        }
      )
      overrideLaunch.beginForHost(hasDevOverride: true)
      await overrideLaunch.waitUntilSettled()
      XCTAssertEqual(opens.value, 0)
      XCTAssertEqual(overrideLaunch.currentState(), .discarded)
    }

    func testMeteredNetworkWaitsAndLowDiskPausesPrefetch() async throws {
      let root = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: root) }

      let aeaPayload = makeSyntheticAEA1(bodyBytes: 32 * 1024)
      let ipsw = try makeSyntheticIPSW(
        deviceClass: "j413ap", boardID: 0x01, chipID: 0x8112,
        version: "27.4", build: "26D10", recoveryData: aeaPayload)
      let url = URL(
        string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.4_26D10_Restore.ipsw")!
      let (policy, facts, _) = try makeSingleBoardSetup(
        board: "j413", chipID: 0x8112, version: "27.4", build: "26D10",
        url: url, ipsw: ipsw)

      // Metered network waits without opening the source until unmetered.
      let meteredDir = root.appendingPathComponent("metered", isDirectory: true)
      let network = StubMockNetworkPath(StubTestNetwork.expensive)
      let meteredOpens = CounterBox()
      let metered = StubPrefetchOrchestrator(
        directory: meteredDir,
        makeNetwork: { network },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in
          meteredOpens.increment()
          return RecordingRangeSource(bytes: ipsw.archive)
        }
      )
      metered.beginForHost()
      try await Task.sleep(for: .milliseconds(60))
      XCTAssertEqual(metered.currentState(), .waitingForUnmeteredNetwork)
      XCTAssertEqual(meteredOpens.value, 0)

      network.publish(StubTestNetwork.unmetered)
      await metered.waitUntilSettled()
      XCTAssertEqual(meteredOpens.value, 1)
      XCTAssertEqual(
        metered.currentState(),
        .ready(version: "27.4", build: "26D10", completedBytes: UInt64(aeaPayload.count)))

      // Low disk pauses without opening the network.
      let lowDiskDir = root.appendingPathComponent("low-disk", isDirectory: true)
      let lowDiskOpens = CounterBox()
      let lowDisk = StubPrefetchOrchestrator(
        directory: lowDiskDir,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 2 << 30) },
        minimumFreeBytes: 6 << 30,
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in
          lowDiskOpens.increment()
          return RecordingRangeSource(bytes: ipsw.archive)
        }
      )
      lowDisk.beginForHost()
      await lowDisk.waitUntilSettled()
      XCTAssertEqual(lowDiskOpens.value, 0)
      XCTAssertEqual(
        lowDisk.currentState(),
        .pausedLowDisk(requiredBytes: 6 << 30, availableBytes: 2 << 30))
    }

    func testQuitPreservesPartialRangesForNextLaunchResume() async throws {
      let root = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: root) }

      // > 8 MiB payload so prefetch issues multiple 4 MiB range reads.
      let aeaPayload = makeSyntheticAEA1(bodyBytes: 9 << 20)
      let ipsw = try makeSyntheticIPSW(
        deviceClass: "j413ap", boardID: 0x01, chipID: 0x8112,
        version: "27.4", build: "26D10", recoveryData: aeaPayload)
      let url = URL(
        string: "https://updates.cdn-apple.com/fixture/UniversalMac_27.4_26D10_Restore.ipsw")!
      let (policy, facts, selection) = try makeSingleBoardSetup(
        board: "j413", chipID: 0x8112, version: "27.4", build: "26D10",
        url: url, ipsw: ipsw)

      let firstRangePersisted = AsyncGate()
      let source1 = RecordingRangeSource(
        bytes: ipsw.archive,
        onRangeRead: { _, count, bodyRangeIndex in
          if count == StubPrefetchOrchestrator.rangeBytes && bodyRangeIndex >= 2 {
            try await Task.sleep(for: .seconds(30))
          }
        })
      let first = StubPrefetchOrchestrator(
        directory: root,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in source1 },
        onState: { next in
          if case .prefetching(_, _, let completed, _) = next,
            completed >= UInt64(StubPrefetchOrchestrator.rangeBytes)
          {
            firstRangePersisted.open()
          }
        }
      )
      first.beginForHost()
      await firstRangePersisted.wait()
      await first.pauseForInstall()
      XCTAssertEqual(first.currentState(), .cancelled)

      // Partial range cache must still exist on disk.
      let entries = try FileManager.default.contentsOfDirectory(atPath: root.path)
      XCTAssertTrue(entries.contains { $0.hasPrefix(NativeStubRestoreCache.prefix) })

      // Next launch resumes from disk without re-downloading cached 4 MiB ranges.
      let source2 = RecordingRangeSource(bytes: ipsw.archive)
      let second = StubPrefetchOrchestrator(
        directory: root,
        makeNetwork: { StubMockNetworkPath(StubTestNetwork.unmetered) },
        makeFreeSpace: { _ in StubMockFreeSpace(bytes: 20 << 30) },
        policyProvider: { policy },
        factsProvider: { facts },
        boardIDProvider: { 0x01 },
        openSource: { _ in source2 }
      )
      second.beginForHost()
      await second.waitUntilSettled()
      XCTAssertEqual(
        second.currentState(),
        .ready(version: "27.4", build: "26D10", completedBytes: UInt64(aeaPayload.count)))
      XCTAssertNotNil(second.readyRecovery(for: selection))
      XCTAssertLessThan(
        source2.totalBytesRead, aeaPayload.count,
        "Resumed launch should reuse cached ranges instead of re-downloading the full payload")
    }

    // MARK: - Cryptographic AEA1 anchor + trust boundary tests

    func testAEA1AnchorMatchesExactPrefixAndRejectsTamperOrWrongProfile() async throws {
      let root = try makeTempDir()
      defer { try? FileManager.default.removeItem(at: root) }

      let aeaPayload = makeSyntheticAEA1(bodyBytes: 4096)
      let ipsw = try makeSyntheticIPSW(
        deviceClass: "j413ap", boardID: 0x01, chipID: 0x8112,
        version: "27.4", build: "26D10", recoveryData: aeaPayload)
      let archive = try await IPSWArchive.open(RecordingRangeSource(bytes: ipsw.archive))
      let recovery = try XCTUnwrap(archive.members.first { $0.name == "recovery.dmg" })

      let rawPrefix = try await NativeStubAEAAnchor.readAuthenticatedPrefix(
        of: recovery, from: archive)
      let prefix = try XCTUnwrap(rawPrefix)
      XCTAssertEqual(prefix.count, NativeStubAEAAnchor.fixedPrefixOverhead + 16)

      let local = root.appendingPathComponent("prefetched.aea")
      try aeaPayload.write(to: local)
      try FileManager.default.setAttributes([.posixPermissions: 0o400], ofItemAtPath: local.path)
      XCTAssertTrue(
        NativeStubAEAAnchor.matches(
          prefetchedURL: local, owner: geteuid(), expectedSize: aeaPayload.count,
          authenticatedPrefix: prefix))

      // Flipping a single bit in the root header HMAC must fail immediately.
      var tampered = aeaPayload
      tampered[prefix.count - 1] ^= 0x01
      let badFile = root.appendingPathComponent("tampered.aea")
      try tampered.write(to: badFile)
      try FileManager.default.setAttributes(
        [.posixPermissions: 0o400], ofItemAtPath: badFile.path)
      XCTAssertFalse(
        NativeStubAEAAnchor.matches(
          prefetchedURL: badFile, owner: geteuid(), expectedSize: aeaPayload.count,
          authenticatedPrefix: prefix))

      // Wrong profile (!= 1) must not return an anchor prefix.
      var wrongProfile = aeaPayload
      wrongProfile[4] = 3
      let wrongIPSW = try makeSyntheticIPSW(
        deviceClass: "j413ap", boardID: 0x01, chipID: 0x8112,
        version: "27.4", build: "26D10", recoveryData: wrongProfile)
      let wrongArchive = try await IPSWArchive.open(
        RecordingRangeSource(bytes: wrongIPSW.archive))
      let wrongRecovery = try XCTUnwrap(
        wrongArchive.members.first { $0.name == "recovery.dmg" })
      let wrongPrefix = try await NativeStubAEAAnchor.readAuthenticatedPrefix(
        of: wrongRecovery, from: wrongArchive)
      XCTAssertNil(wrongPrefix)
    }

    // MARK: - Helpers

    private func makeTempDir() throws -> URL {
      let url = FileManager.default.temporaryDirectory.appendingPathComponent(
        "stub-prefetch-" + UUID().uuidString, isDirectory: true)
      try FileManager.default.createDirectory(
        at: url, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
      return url
    }

    private func makeUnrestrictedMetadata() throws -> NativeInstallationMetadata {
      let payload =
        #"{"os_list":[{"omarchy_target":"apple-silicon-full-os","#
        + #""default_os_name":"Fixture","partitions":[{"size":"1GiB"}]}]}"#
      return try NativeInstallationMetadata(data: Data(payload.utf8))
    }

    private func makePolicyFixture(
      extraFirmware: [[String: Any]],
      deviceRequiredDefaultBuilds: [String: String?] = [:]
    ) throws -> NativeInspectionPolicy {
      var object =
        try JSONSerialization.jsonObject(with: Data(NativeInspectionPolicySource.json.utf8))
        as! [String: Any]
      var entries = object["firmware"] as! [[String: Any]]
      entries.append(contentsOf: extraFirmware)
      object["firmware"] = entries
      if !deviceRequiredDefaultBuilds.isEmpty {
        var devices = object["devices"] as! [String: [String: Any]]
        for (board, build) in deviceRequiredDefaultBuilds {
          guard var device = devices[board] else { continue }
          if let build {
            device["requiredDefaultBuild"] = build
          } else {
            device.removeValue(forKey: "requiredDefaultBuild")
          }
          devices[board] = device
        }
        object["devices"] = devices
      }
      let encoded = try JSONSerialization.data(withJSONObject: object)
      return try JSONDecoder().decode(NativeInspectionPolicy.self, from: encoded)
    }

    private func makeSingleBoardSetup(
      board: String, chipID: UInt64, version: String, build: String,
      url: URL, ipsw: (archive: Data, manifest: Data)
    ) throws -> (
      policy: NativeInspectionPolicy,
      facts: NativeFirmwareSelection.Facts,
      selection: NativeFirmwareSelection
    ) {
      let policy = try makePolicyFixture(
        extraFirmware: [
          [
            "expert": false,
            "minimumBoot": "mBoot-20457.41.3",
            "minimumMacOS": version,
            "minimumRecovery": "26.4.10.0.0,0",
            "models": [board],
            "pin": [
              "build": build,
              "manifestSHA256": SHA256Digest(hashing: ipsw.manifest).rawValue,
              "sourceBytes": ipsw.archive.count,
            ],
            "sourceURL": url.absoluteString,
            "version": version,
          ]
        ]
      )
      let hw = NativeInspectionHardware(
        chipID: chipID, bootVersion: "mBoot-20457.41.3", macOSVersion: version,
        recoveryVersion: "26.4.10.0.0,0")
      let facts = NativeFirmwareSelection.Facts(
        deviceIdentifier: "apple," + board, hardware: hw)
      let selection = try NativeFirmwareSelection.chooseQualifiedDefault(
        deviceIdentifier: "apple," + board, facts: facts, policy: policy)
      return (policy, facts, selection)
    }

    private func makeSyntheticAEA1(bodyBytes: Int) -> Data {
      let authData = Data("auth-data-16byte".utf8)
      var data = Data()
      data.append(Data("AEA1".utf8))
      data.append(littleUInt32(1))
      data.append(littleUInt32(UInt32(authData.count)))
      data.append(authData)
      data.append(Data(repeating: 0xA5, count: 32))
      data.append(Data(repeating: 0x5A, count: 112))
      var body = Data(count: bodyBytes)
      for index in 0..<bodyBytes {
        body[index] = UInt8(truncatingIfNeeded: (index * 31) ^ 0x5C)
      }
      data.append(body)
      return data
    }

    private func makeSyntheticIPSW(
      deviceClass: String, boardID: UInt64, chipID: UInt64,
      version: String, build: String, recoveryData: Data
    ) throws -> (archive: Data, manifest: Data) {
      let identity: [String: Any] = [
        "ApBoardID": String(format: "0x%02llx", boardID),
        "ApChipID": String(format: "0x%04llx", chipID),
        "Info": [
          "BuildNumber": build,
          "DeviceClass": deviceClass,
          "RestoreBehavior": "Erase",
          "Variant": "macOS Customer",
        ],
        "Manifest": [
          "BaseSystem": ["Info": ["Path": "recovery.dmg"]],
          "KernelCache": ["Info": ["Path": "kernelcache.fixture"]],
        ],
      ]
      let manifest = try PropertyListSerialization.data(
        fromPropertyList: ["BuildIdentities": [identity]], format: .xml, options: 0)
      let systemVersion = try PropertyListSerialization.data(
        fromPropertyList: [
          "ProductVersion": version,
          "ProductUserVisibleVersion": version,
          "ProductBuildVersion": build,
        ], format: .xml, options: 0)
      let restoreVersion = try PropertyListSerialization.data(
        fromPropertyList: ["RestoreLongVersion": build], format: .xml, options: 0)
      let platformSupport = try PropertyListSerialization.data(
        fromPropertyList: ["SupportedModelProperties": [String]()], format: .xml, options: 0)
      let bootcaches = try PropertyListSerialization.data(
        fromPropertyList: ["bless2": [String: Any]()], format: .xml, options: 0)

      let files: [(String, Data)] = [
        ("BootabilityBundle/Restore/Bootability/manifest.im4m", Data("bootability".utf8)),
        (
          "BootabilityBundle/Restore/Firmware/Bootability.dmg.trustcache",
          Data("trust-cache".utf8)
        ),
        ("BuildManifest.plist", manifest),
        ("Firmware/Manifests/restore/macOS Customer/demo.im4m", Data("restore-manifest".utf8)),
        ("PlatformSupport.plist", platformSupport),
        ("RestoreVersion.plist", restoreVersion),
        ("SystemVersion.plist", systemVersion),
        ("kernelcache.fixture", Data("synthetic kernel".utf8)),
        ("recovery.dmg", recoveryData),
        ("usr/standalone/bootcaches.plist", bootcaches),
      ]
      return (buildStoredZIP(files), manifest)
    }

    private func buildStoredZIP(_ files: [(String, Data)]) -> Data {
      var body = Data()
      var central = Data()
      for (name, content) in files {
        let nameData = Data(name.utf8)
        let crc = content.withUnsafeBytes { raw -> UInt32 in
          guard let base = raw.baseAddress?.assumingMemoryBound(to: Bytef.self) else { return 0 }
          return UInt32(zlib.crc32(0, base, uInt(content.count)))
        }
        let localOffset = UInt32(body.count)
        body.append(littleUInt32(0x0403_4b50))
        body.append(littleUInt16(20))
        body.append(littleUInt16(0))
        body.append(littleUInt16(0))
        body.append(littleUInt16(0))
        body.append(littleUInt16(0))
        body.append(littleUInt32(crc))
        body.append(littleUInt32(UInt32(content.count)))
        body.append(littleUInt32(UInt32(content.count)))
        body.append(littleUInt16(UInt16(nameData.count)))
        body.append(littleUInt16(0))
        body.append(nameData)
        body.append(content)

        central.append(littleUInt32(0x0201_4b50))
        central.append(littleUInt16(0x0314))
        central.append(littleUInt16(20))
        central.append(littleUInt16(0))
        central.append(littleUInt16(0))
        central.append(littleUInt16(0))
        central.append(littleUInt16(0))
        central.append(littleUInt32(crc))
        central.append(littleUInt32(UInt32(content.count)))
        central.append(littleUInt32(UInt32(content.count)))
        central.append(littleUInt16(UInt16(nameData.count)))
        central.append(littleUInt16(0))
        central.append(littleUInt16(0))
        central.append(littleUInt16(0))
        central.append(littleUInt16(0))
        central.append(littleUInt32(0o100644 << 16))
        central.append(littleUInt32(localOffset))
        central.append(nameData)
      }
      let centralOffset = UInt32(body.count)
      body.append(central)
      body.append(littleUInt32(0x0605_4b50))
      body.append(littleUInt16(0))
      body.append(littleUInt16(0))
      body.append(littleUInt16(UInt16(files.count)))
      body.append(littleUInt16(UInt16(files.count)))
      body.append(littleUInt32(UInt32(central.count)))
      body.append(littleUInt32(centralOffset))
      body.append(littleUInt16(0))
      return body
    }

    private func littleUInt16(_ value: UInt16) -> Data {
      var v = value.littleEndian
      return Data(bytes: &v, count: 2)
    }

    private func littleUInt32(_ value: UInt32) -> Data {
      var v = value.littleEndian
      return Data(bytes: &v, count: 4)
    }
  }

  private enum StubTestNetwork {
    static let unmetered = InstallerNetworkPathSnapshot(
      isSatisfied: true, isExpensive: false, isConstrained: false)
    static let expensive = InstallerNetworkPathSnapshot(
      isSatisfied: true, isExpensive: true, isConstrained: false)
  }

  private final class StubMockNetworkPath: InstallerNetworkPathObserving, @unchecked Sendable {
    typealias Continuation = AsyncStream<InstallerNetworkPathSnapshot>.Continuation
    private let lock = NSLock()
    private var snapshot: InstallerNetworkPathSnapshot
    private var continuations: [UUID: Continuation] = [:]

    init(_ initial: InstallerNetworkPathSnapshot) {
      snapshot = initial
    }

    func current() -> InstallerNetworkPathSnapshot {
      lock.withLock { snapshot }
    }

    func updates() -> AsyncStream<InstallerNetworkPathSnapshot> {
      AsyncStream { continuation in
        let id = UUID()
        let initial = lock.withLock { () -> InstallerNetworkPathSnapshot in
          continuations[id] = continuation
          return snapshot
        }
        continuation.yield(initial)
        continuation.onTermination = { [weak self] _ in
          self?.lock.withLock { self?.continuations[id] = nil }
        }
      }
    }

    func publish(_ next: InstallerNetworkPathSnapshot) {
      let pending = lock.withLock { () -> [Continuation] in
        snapshot = next
        return Array(continuations.values)
      }
      for continuation in pending {
        continuation.yield(next)
      }
    }
  }

  private struct StubMockFreeSpace: InstallerFreeSpaceChecking, Sendable {
    let bytes: UInt64
    func availableBytes() throws -> UInt64 { bytes }
  }

  private final class CounterBox: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
  }

  private final class AsyncGate: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func open() {
      let pending = lock.withLock { () -> [CheckedContinuation<Void, Never>] in
        guard !opened else { return [] }
        opened = true
        let list = waiters
        waiters.removeAll()
        return list
      }
      for waiter in pending { waiter.resume() }
    }

    func wait() async {
      await withCheckedContinuation { continuation in
        let immediate = lock.withLock { () -> Bool in
          if opened { return true }
          waiters.append(continuation)
          return false
        }
        if immediate { continuation.resume() }
      }
    }
  }

  private final class RecordingRangeSource: FirmwareRangeReading, @unchecked Sendable {
    let bytes: Data
    private let lock = NSLock()
    private var bytesRead = 0
    private var bodyRangeCount = 0
    private let onRangeRead: (@Sendable (Int, Int, Int) async throws -> Void)?

    init(
      bytes: Data,
      onRangeRead: (@Sendable (Int, Int, Int) async throws -> Void)? = nil
    ) {
      self.bytes = bytes
      self.onRangeRead = onRangeRead
    }

    var sizeBytes: Int { bytes.count }
    var totalBytesRead: Int { lock.withLock { bytesRead } }

    func read(offset: Int, count: Int) async throws -> Data {
      try Task.checkCancellation()
      let rangeIndex = lock.withLock { () -> Int in
        bytesRead += count
        if count == StubPrefetchOrchestrator.rangeBytes {
          bodyRangeCount += 1
          return bodyRangeCount
        }
        return 0
      }
      if let onRangeRead {
        try await onRangeRead(offset, count, rangeIndex)
      }
      try Task.checkCancellation()
      return bytes.subdata(in: offset..<(offset + count))
    }
  }
#endif
