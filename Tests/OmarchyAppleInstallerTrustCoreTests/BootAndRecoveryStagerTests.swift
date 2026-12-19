#if os(macOS)
  import Darwin
  import Foundation
  import RecoveryAccountCore
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class BootAndRecoveryStagerTests: XCTestCase {
    private let espUUIDLower = "180190f8-1111-4222-8333-444444444444"
    private let espUUIDUpper = "180190F8-1111-4222-8333-444444444444"

    // MARK: - Path 1: Blank-Config Aurora Stage 1 Fill + Proxy Window & Boundary Checks

    func testBlankConfigAuroraStage1FillAndProxyWindowBoundaryChecks() throws {
      let blank = makeBlankAuroraRawStage1()
      let filled = try Stage1BootObjectBuilder.fillAuroraStage1(
        image: blank,
        espUUID: espUUIDLower,
        stage2Path: "m1n1/boot.bin",
        proxyWindowMs: 5_000
      )
      XCTAssertEqual(filled.count, blank.count)
      XCTAssertTrue(filled.suffix(8) == Data("STACKBOT".utf8))

      // Cross-check with RecoveryAccountCore.Stage1Configuration and RemovalEvidence.
      let parsed = try Stage1Configuration.read(filled)
      XCTAssertEqual(parsed.espUUID, espUUIDLower)
      XCTAssertEqual(parsed.stage2Path, "m1n1/boot.bin")
      XCTAssertEqual(RemovalEvidence.auroraStage1Partition(bootObject: filled), espUUIDUpper)

      // Proxy window boundaries: 0 and 99_999 accepted, 100_000 rejected.
      _ = try Stage1BootObjectBuilder.fillAuroraStage1(
        image: blank, espUUID: espUUIDLower, stage2Path: "m1n1/boot.bin", proxyWindowMs: 0)
      _ = try Stage1BootObjectBuilder.fillAuroraStage1(
        image: blank, espUUID: espUUIDLower, stage2Path: "m1n1/boot.bin", proxyWindowMs: 99_999)
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.fillAuroraStage1(
          image: blank, espUUID: espUUIDLower, stage2Path: "m1n1/boot.bin", proxyWindowMs: 100_000
        )
      ) {
        XCTAssertEqual($0 as? BootAndRecoveryStagingError, .invalidProxyWindow(100_000))
      }

      // Missing STACKBOT tail rejected.
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.fillAuroraStage1(
          image: Data(blank.dropLast(4)),
          espUUID: espUUIDLower,
          stage2Path: "m1n1/boot.bin",
          proxyWindowMs: 0
        )
      ) {
        XCTAssertEqual($0 as? BootAndRecoveryStagingError, .missingStackbotTail)
      }

      // Config block extending past STACKBOT boundary rejected.
      var overlapping = Data(repeating: 0, count: 64)
      overlapping.append(Data("AURORA-S1-CFG01\0".utf8))
      overlapping.append(contentsOf: [1, 0, 0, 0])
      // Too short for 260-byte config block before STACKBOT
      overlapping.append(Data(repeating: 0, count: 200))
      overlapping.append(Data("STACKBOT".utf8))
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.fillAuroraStage1(
          image: overlapping,
          espUUID: espUUIDLower,
          stage2Path: "m1n1/boot.bin",
          proxyWindowMs: 0
        )
      )

      // Duplicate config block magic rejected.
      var duplicated = Data(blank.dropLast(8))
      duplicated.append(Data("AURORA-S1-CFG01\0".utf8))
      duplicated.append(Data("STACKBOT".utf8))
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.fillAuroraStage1(
          image: duplicated,
          espUUID: espUUIDLower,
          stage2Path: "m1n1/boot.bin",
          proxyWindowMs: 0
        )
      )

      // Unsupported config version (!= 1) rejected.
      let v2 = makeBlankAuroraRawStage1(version: 2)
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.fillAuroraStage1(
          image: v2,
          espUUID: espUUIDLower,
          stage2Path: "m1n1/boot.bin",
          proxyWindowMs: 0
        )
      )

      // Uppercase UUID & invalid Stage 2 paths rejected.
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.fillAuroraStage1(
          image: blank, espUUID: espUUIDUpper, stage2Path: "m1n1/boot.bin", proxyWindowMs: 0))
      for badPath in [
        "", "/m1n1/boot.bin", "m1n1/../boot.bin", "m1n1;boot.bin",
        String(repeating: "a", count: 192),
      ] {
        XCTAssertThrowsError(
          try Stage1BootObjectBuilder.fillAuroraStage1(
            image: blank, espUUID: espUUIDLower, stage2Path: badPath, proxyWindowMs: 0),
          badPath
        )
      }
    }

    // MARK: - Path 2: Legacy m1n1 Chainload Appends

    func testLegacyM1N1ChainloadAppendsVarsDTBsAndUBoot() throws {
      let base = Data("M1N1_BINARY_##m1n1_ver##v1.4.20\0PADDING".utf8) + Data("STACKBOT".utf8)

      // Exact parity with .28/osinstall.py:189-200 + .28/m1n1.py:3-11
      let plain = try Stage1BootObjectBuilder.buildLegacyM1N1BootObject(
        baseImage: base,
        efiPartitionUUID: espUUIDUpper,
        nextObject: "m1n1/boot.bin",
        requireStackbotTail: true
      )
      let expectedVars = Data(
        "chosen.asahi,efi-system-partition=\(espUUIDLower)\nchainload=\(espUUIDLower);m1n1/boot.bin\n\0\0\0\0"
          .utf8
      )
      XCTAssertEqual(plain, base + expectedVars)
      XCTAssertEqual(
        Stage1BootObjectBuilder.extractLegacyM1N1Variables(from: plain),
        [
          "chosen.asahi,efi-system-partition=\(espUUIDLower)",
          "chainload=\(espUUIDLower);m1n1/boot.bin",
        ]
      )
      XCTAssertEqual(RemovalEvidence.efiPartitions(bootObject: plain), [espUUIDLower])

      // With extra config vars, DTB (0xD00DFEED), and u-boot.bin appended
      var dtb = Data([0xD0, 0x0D, 0xFE, 0xED])
      dtb.append(Data(repeating: 0x11, count: 60))
      let uBoot = Data("U-BOOT-PAYLOAD".utf8)
      let bundled = try Stage1BootObjectBuilder.buildLegacyM1N1BootObject(
        baseImage: base,
        efiPartitionUUID: espUUIDLower,
        nextObject: "m1n1/boot.bin",
        extraVariables: ["chosen.asahi,iboot-debug=0"],
        dtbs: [dtb],
        uBoot: uBoot,
        requireStackbotTail: true
      )
      XCTAssertEqual(
        Stage1BootObjectBuilder.extractLegacyM1N1Variables(from: bundled),
        [
          "chosen.asahi,efi-system-partition=\(espUUIDLower)",
          "chainload=\(espUUIDLower);m1n1/boot.bin",
          "chosen.asahi,iboot-debug=0",
        ]
      )
      XCTAssertEqual(RemovalEvidence.efiPartitions(bootObject: bundled), [espUUIDLower])
      XCTAssertTrue(bundled.suffix(uBoot.count) == uBoot)

      // Malformed DTB magic rejected
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.buildLegacyM1N1BootObject(
          baseImage: base,
          efiPartitionUUID: espUUIDLower,
          nextObject: "m1n1/boot.bin",
          dtbs: [Data(repeating: 0x00, count: 64)]
        )
      )
    }

    // MARK: - Path 3: J613 Board-Specific Aurora Raw & Common Raw Selection

    func testJ613AndCommonRawAndPreMachOSelection() throws {
      let fullMembers = [
        "esp/EFI/BOOT/BOOTAA64.EFI",
        "esp/aurora/stage1.bin",
        "esp/aurora/stage1-j613.bin",
        "esp/aurora/stage1-j700.bin",
        "esp/m1n1/boot.bin",
        "esp/m1n1/boot-j700.bin",
      ]

      // J613 on 26.6.2 without common policy -> J613 board-specific Aurora raw
      let j613New = try Stage1BootObjectBuilder.resolveStrategy(
        deviceClass: "j613ap",
        chipID: 0x8122,
        osFirmware: "26.6.2",
        espMembers: fullMembers,
        commonStage1Policy: nil
      )
      XCTAssertEqual(
        j613New,
        .boardAuroraRaw(Stage1BootObjectBuilder.boardStage1Table["j613ap"]!)
      )

      // J613 on 14.8.3 -> legacy m1n1
      let j613Old = try Stage1BootObjectBuilder.resolveStrategy(
        deviceClass: "j613ap",
        chipID: 0x8122,
        osFirmware: "14.8.3",
        espMembers: fullMembers,
        commonStage1Policy: nil
      )
      XCTAssertEqual(j613Old, .legacyM1N1)

      // Common raw policy qualified -> commonAuroraRaw
      let commonPolicy = CommonStage1Policy(qualifiedMachines: ["j314sap": ["14.8.3"]])
      let m1Common = try Stage1BootObjectBuilder.resolveStrategy(
        deviceClass: "j314sap",
        chipID: 0x6000,
        osFirmware: "14.8.3",
        espMembers: fullMembers,
        commonStage1Policy: commonPolicy
      )
      XCTAssertEqual(m1Common, .commonAuroraRaw(Stage1BootObjectBuilder.commonStage1))

      // Pre-Mach-O Neo (no stage1.macho in payload) -> boardAuroraRaw stage1-j700.bin (window 5000 ms)
      let neoRaw = try Stage1BootObjectBuilder.resolveStrategy(
        deviceClass: "j700ap",
        chipID: 0x8140,
        osFirmware: "26.6.2",
        espMembers: fullMembers
      )
      XCTAssertEqual(
        neoRaw,
        .boardAuroraRaw(Stage1BootObjectBuilder.preMachOStage1Table["j700ap"]!)
      )
    }

    // MARK: - Path 4: Confined Mach-O Stage 1 (Delegating to AuraStage1)

    func testConfinedMachOStage1StrategyFillAndRetargetDelegateToAuraStage1() throws {
      let members = [
        "esp/EFI/BOOT/BOOTAA64.EFI",
        "esp/aurora/stage1.macho",
        "esp/aurora/stage1-j700.bin",
        "esp/m1n1/boot.bin",
        "esp/m1n1/boot-j700.bin",
        "esp/m1n1/boot-ctxr.bin",
        "esp/m1n1/boot-ctxr-j713.bin",
      ]

      // M4 J713 selects board-specific boot-ctxr-j713.bin
      let m4Strategy = try Stage1BootObjectBuilder.resolveStrategy(
        deviceClass: "j713ap",
        chipID: 0x8132,
        osFirmware: "26.6.2",
        espMembers: members,
        nativeRecoveryGUI: true
      )
      XCTAssertEqual(
        m4Strategy,
        .confinedMachO(
          ConfinedStage1Selection(
            stage1Member: "esp/aurora/stage1.macho",
            stage2Member: "esp/m1n1/boot-ctxr-j713.bin"
          )
        )
      )
      XCTAssertEqual(m4Strategy.bootMode, .macho)

      // Neo (A18 Pro, 0x8140) with Mach-O selects shared boot-ctxr.bin (never falls back to raw!)
      let neoMachO = try Stage1BootObjectBuilder.resolveStrategy(
        deviceClass: "j700ap",
        chipID: 0x8140,
        osFirmware: "26.6.2",
        espMembers: members,
        nativeRecoveryGUI: true
      )
      XCTAssertEqual(
        neoMachO,
        .confinedMachO(
          ConfinedStage1Selection(
            stage1Member: "esp/aurora/stage1.macho",
            stage2Member: "esp/m1n1/boot-ctxr.bin"
          )
        )
      )

      // Neo with Mach-O present but unreadable chipID refuses instead of falling back to raw
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.resolveStrategy(
          deviceClass: "j700ap",
          chipID: nil,
          osFirmware: "26.6.2",
          espMembers: members
        )
      )

      // Mach-O build, fill, expand verification, and retargeting via AuraStage1
      let rawStage1 = makeBlankAuroraRawStage1()
      let macho = makeMinimalValidMachOStage1(rawStage1: rawStage1)
      try Stage1BootObjectBuilder.validateMachOStage1(image: macho)

      let filled = try Stage1BootObjectBuilder.fillMachOStage1(
        image: macho,
        espUUID: espUUIDLower
      )
      XCTAssertEqual(filled.count, macho.count)
      try MachOBootObject.check(filled)
      let parsed = try Stage1Configuration.read(filled)
      XCTAssertEqual(parsed.espUUID, espUUIDLower)
      XCTAssertEqual(parsed.stage2Path, "m1n1/boot-ctxr.bin")

      // Retarget delegates to Stage1Configuration.retargeted
      let retargeted = try Stage1BootObjectBuilder.retargetMachOStage1(
        image: filled,
        stage2Path: "m1n1/boot-alt.bin"
      )
      XCTAssertEqual(try Stage1Configuration.read(retargeted).stage2Path, "m1n1/boot-alt.bin")

      // Config block placed outside __TEXT_EXEC (in __PRELINK_INFO) MUST be rejected!
      let outsideMachO = makeMinimalValidMachOStage1(
        rawStage1: Data(repeating: 0, count: 0x1000),
        putConfigBlockInPrelinkInfo: true
      )
      XCTAssertThrowsError(
        try Stage1BootObjectBuilder.fillMachOStage1(image: outsideMachO, espUUID: espUUIDLower)
      )
    }

    // MARK: - Per-Board ESP Layout (Issue #288 Fix)

    func testPerBoardESPLayoutNeverLeavesStage1J700OnM1OrM2AndCleansOnDisk() throws {
      let members = [
        "esp/EFI/BOOT/BOOTAA64.EFI",
        "esp/aurora/stage1.bin",
        "esp/aurora/stage1.macho",
        "esp/aurora/stage1-j613.bin",
        "esp/aurora/stage1-j700.bin",
        "esp/m1n1/boot.bin",
        "esp/m1n1/boot-j700.bin",
        "esp/m1n1/boot-ctxr.bin",
        "esp/m1n1/boot-ctxr-j713.bin",
      ]

      // M1 Pro (j314sap) and M2 Max (j414sap) — Issue #288: NEVER stage1-j700.bin or stage1-j613.bin!
      for board in ["j314sap", "j414sap"] {
        let layout = try ESPBoardLayout.plan(
          deviceClass: board,
          osFirmware: "14.8.3",
          members: members,
          strategy: .legacyM1N1
        )
        XCTAssertEqual(
          layout,
          [
            "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
            "esp/m1n1/boot.bin": "m1n1/boot.bin",
          ],
          board
        )
      }

      // J613 on 26.6.2 keeps ONLY stage1-j613.bin (drops stage1-j700.bin!)
      let j613Layout = try ESPBoardLayout.plan(
        deviceClass: "j613ap",
        osFirmware: "26.6.2",
        members: members,
        strategy: .boardAuroraRaw(Stage1BootObjectBuilder.boardStage1Table["j613ap"]!)
      )
      XCTAssertEqual(
        j613Layout,
        [
          "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
          "esp/aurora/stage1-j613.bin": "aurora/stage1-j613.bin",
          "esp/m1n1/boot.bin": "m1n1/boot.bin",
        ]
      )

      // Confined Mach-O (Neo/M4) drops ALL raw stage1-*.bin and maps confined Stage 2 cleanly
      let neoMachOLayout = try ESPBoardLayout.plan(
        deviceClass: "j700ap",
        osFirmware: "26.6.2",
        members: members,
        strategy: .confinedMachO(
          ConfinedStage1Selection(
            stage1Member: "esp/aurora/stage1.macho",
            stage2Member: "esp/m1n1/boot-ctxr.bin"
          )
        )
      )
      XCTAssertEqual(
        neoMachOLayout,
        [
          "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
          "esp/m1n1/boot.bin": "m1n1/boot.bin",
          "esp/m1n1/boot-ctxr.bin": "m1n1/boot-ctxr.bin",
        ]
      )

      // Pre-Mach-O Neo (no stage1.macho) maps boot-j700.bin -> m1n1/boot.bin and keeps stage1-j700.bin
      let preMachOMembers = members.filter { $0 != "esp/aurora/stage1.macho" }
      let neoRawLayout = try ESPBoardLayout.plan(
        deviceClass: "j700ap",
        osFirmware: "26.6.2",
        members: preMachOMembers,
        strategy: .boardAuroraRaw(Stage1BootObjectBuilder.preMachOStage1Table["j700ap"]!)
      )
      XCTAssertEqual(
        neoRawLayout,
        [
          "esp/EFI/BOOT/BOOTAA64.EFI": "EFI/BOOT/BOOTAA64.EFI",
          "esp/aurora/stage1-j700.bin": "aurora/stage1-j700.bin",
          "esp/m1n1/boot-j700.bin": "m1n1/boot.bin",
        ]
      )

      // Verify on-disk ESP application removes stage1-j700.bin, prunes empty aurora/, strips AppleDouble.
      let espRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("esp-layout-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: espRoot, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: espRoot) }
      for member in members {
        let rel = String(member.dropFirst(4))
        let file = espRoot.appendingPathComponent(rel)
        try FileManager.default.createDirectory(
          at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(member.utf8).write(to: file)
      }
      // Seed genuine AppleDouble sidecar beside m1n1/boot.bin
      let sidecar = espRoot.appendingPathComponent("m1n1/._boot.bin")
      try Data([0x00, 0x05, 0x16, 0x07, 0x00, 0x02]).write(to: sidecar)

      let m1Layout = try ESPBoardLayout.plan(
        deviceClass: "j314sap",
        osFirmware: "14.8.3",
        members: members,
        strategy: .legacyM1N1
      )
      try ESPBoardLayout.apply(layout: m1Layout, allPayloadMembers: members, to: espRoot)

      XCTAssertFalse(
        FileManager.default.fileExists(
          atPath: espRoot.appendingPathComponent("aurora/stage1-j700.bin").path))
      XCTAssertFalse(
        FileManager.default.fileExists(atPath: espRoot.appendingPathComponent("aurora").path))
      XCTAssertFalse(FileManager.default.fileExists(atPath: sidecar.path))
      XCTAssertEqual(
        try Data(contentsOf: espRoot.appendingPathComponent("m1n1/boot.bin")),
        Data("esp/m1n1/boot.bin".utf8)
      )
    }

    // MARK: - In-Session install.conf (Descriptor-Relative, Replay Prevention, Retry Path)

    func testInSessionInstallConfWritesAtomicallyPreventsReplayAndPreservesRetryPath() throws {
      let espRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("esp-in-session-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: espRoot, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: espRoot) }

      let syncCounter = SyncCounter()
      let writer = InSessionInstallConfWriter(
        openMount: { _, url in
          let fd = Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
          guard fd >= 0 else { throw InstallConfESPError.mountFailed }
          return fd
        },
        synchronizeDirectory: { _ in syncCounter.increment() }
      )
      let stager = BootAndRecoveryStager(installConfWriter: writer)
      let conf = try InstallConf(encrypt: false, lane: "edge")

      // Non-enterRecovery next action refused
      XCTAssertThrowsError(
        try stager.stageInstallConf(
          conf,
          partitionIdentifier: "disk0s5",
          mountedAt: espRoot,
          operation: .install,
          nextAction: .verifyInstalledSystem
        )
      ) {
        XCTAssertEqual(
          $0 as? BootAndRecoveryStagingError,
          .installConfFailed(.notEligibleForOperation)
        )
      }

      // First valid write succeeds on mounted ESP
      let outcome = try stager.stageInstallConf(
        conf,
        partitionIdentifier: "disk0s5",
        mountedAt: espRoot,
        operation: .install,
        nextAction: .enterRecovery
      )
      XCTAssertEqual(outcome, .recorded)
      XCTAssertEqual(
        try Data(contentsOf: espRoot.appendingPathComponent("omarchy/install.conf")),
        conf.serializedData
      )
      XCTAssertGreaterThanOrEqual(syncCounter.count, 2)  // directory + newly created parent

      // Replay in same session rejected fail-closed!
      XCTAssertThrowsError(
        try stager.stageInstallConf(
          try InstallConf(encrypt: true, lane: "stable"),
          partitionIdentifier: "disk0s5",
          mountedAt: espRoot
        )
      ) {
        XCTAssertEqual($0 as? BootAndRecoveryStagingError, .installConfFailed(.replayRejected))
      }

      // Readback mismatch after confirmed atomic rename returns .unconfirmed AND blocks replay!
      let unconfirmedWriter = InSessionInstallConfWriter(
        openMount: { _, url in
          Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        },
        contentsOf: { _ in Data("corrupted".utf8) }
      )
      let retryOutcome = try unconfirmedWriter.write(
        try InstallConf(encrypt: true, lane: "rc"),
        partitionIdentifier: "disk0s5",
        mountedAt: espRoot,
        operation: .retryRecoveryAuthorization,
        nextAction: .enterRecovery
      )
      XCTAssertEqual(retryOutcome, .unconfirmed(encrypt: true))
      XCTAssertTrue(unconfirmedWriter.isConsumed)
      XCTAssertThrowsError(
        try unconfirmedWriter.write(
          conf,
          partitionIdentifier: "disk0s5",
          mountedAt: espRoot,
          operation: .retryRecoveryAuthorization,
          nextAction: .enterRecovery
        )
      ) {
        XCTAssertEqual($0 as? InSessionInstallConfError, .replayRejected)
      }

      // Symlink omarchy directory must be refused without touching target outside ESP.
      let linkESP = FileManager.default.temporaryDirectory
        .appendingPathComponent("esp-symlink-\(UUID().uuidString)", isDirectory: true)
      let outside = FileManager.default.temporaryDirectory
        .appendingPathComponent("esp-outside-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: linkESP, withIntermediateDirectories: true)
      try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
      defer {
        try? FileManager.default.removeItem(at: linkESP)
        try? FileManager.default.removeItem(at: outside)
      }
      let sentinel = outside.appendingPathComponent("install.conf")
      try Data("untouched".utf8).write(to: sentinel)
      try FileManager.default.createSymbolicLink(
        at: linkESP.appendingPathComponent("omarchy"),
        withDestinationURL: outside
      )
      let linkWriter = InSessionInstallConfWriter(
        openMount: { _, url in
          Darwin.open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
      )
      XCTAssertThrowsError(
        try linkWriter.write(conf, partitionIdentifier: "disk0s5", mountedAt: linkESP)
      ) {
        XCTAssertEqual($0 as? InSessionInstallConfError, .espError(.writeFailed))
      }
      XCTAssertEqual(try Data(contentsOf: sentinel), Data("untouched".utf8))
      XCTAssertFalse(linkWriter.isConsumed)
    }

    // MARK: - Single-Pass Fresh Recovery Staging

    func testFreshRecoveryStagingEnforcesCompiledCustomBootArgsCeiling() throws {
      for (deviceID, expectedCustomArgs) in [
        ("apple,j314s", false),
        ("apple,j700", true),
      ] {
        let root = FileManager.default.temporaryDirectory
          .appendingPathComponent("fresh-stage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let system = root.appendingPathComponent("SystemStub", isDirectory: true)
        let esp = root.appendingPathComponent("ESP", isDirectory: true)
        let template = root.appendingPathComponent(
          "Template/Omarchy Installer.app", isDirectory: true)
        try createMinimalRecoveryTemplate(at: template)
        try createStubAndESPFixtures(system: system, esp: esp)

        let target = RecoveryAccountTarget(
          volumeName: "Omarchy",
          systemUUID: "11111111-1111-4111-8111-111111111111",
          dataUUID: "22222222-2222-4222-8222-222222222222",
          groupUUID: "33333333-3333-4333-8333-333333333333",
          prebootUUID: "44444444-4444-4444-8444-444444444444"
        )
        let stager = BootAndRecoveryStager(
          signatureVerifier: AlwaysPassBundleVerifier()
        )
        let result = try stager.stageFreshRecovery(
          FreshRecoveryStagingRequest(
            target: target,
            espUUID: espUUIDUpper,
            deviceIdentifier: deviceID,
            bootMode: .raw,
            systemVolumeURL: system,
            espMountURL: esp,
            bootObjectURL: system.appendingPathComponent("boot.bin"),
            templateAppURL: template,
            signingRequirement: "pinned-test"
          )
        )
        XCTAssertEqual(result.configuration.allowCustomBootArguments, expectedCustomArgs, deviceID)
        XCTAssertFalse(
          FileManager.default.fileExists(
            atPath: system.appendingPathComponent(".omarchy-recovery-publication.json").path
          )
        )
        XCTAssertTrue(
          FileManager.default.fileExists(
            atPath: system.appendingPathComponent(
              "Omarchy Installer.app/Contents/MacOS/OmarchyRecovery"
            ).path
          )
        )
        XCTAssertTrue(
          FileManager.default.fileExists(atPath: system.appendingPathComponent("setup").path)
        )
      }

      // Interrupted publication journal from a different operation fails closed.
      let conflictRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("fresh-conflict-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: conflictRoot, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: conflictRoot) }
      let system = conflictRoot.appendingPathComponent("SystemStub", isDirectory: true)
      let esp = conflictRoot.appendingPathComponent("ESP", isDirectory: true)
      let template = conflictRoot.appendingPathComponent(
        "Template/Omarchy Installer.app", isDirectory: true)
      try createMinimalRecoveryTemplate(at: template)
      try createStubAndESPFixtures(system: system, esp: esp)
      try Data(
        #"{"identityDigest":"0000000000000000000000000000000000000000000000000000000000000000","launcherBase64":"","markerBase64":"","markerMode":420}"#
          .utf8
      ).write(to: system.appendingPathComponent(".omarchy-recovery-publication.json"))
      let target = RecoveryAccountTarget(
        volumeName: "Omarchy",
        systemUUID: "11111111-1111-4111-8111-111111111111",
        dataUUID: "22222222-2222-4222-8222-222222222222",
        groupUUID: "33333333-3333-4333-8333-333333333333",
        prebootUUID: "44444444-4444-4444-8444-444444444444"
      )
      XCTAssertThrowsError(
        try BootAndRecoveryStager(signatureVerifier: AlwaysPassBundleVerifier()).stageFreshRecovery(
          FreshRecoveryStagingRequest(
            target: target,
            espUUID: espUUIDUpper,
            deviceIdentifier: "apple,j314s",
            bootMode: .raw,
            systemVolumeURL: system,
            espMountURL: esp,
            bootObjectURL: system.appendingPathComponent("boot.bin"),
            templateAppURL: template,
            signingRequirement: "pinned-test"
          )
        )
      )
    }

    // MARK: - Synthetic Fixture Builders

    private func makeBlankAuroraRawStage1(version: UInt32 = 1) -> Data {
      var data = Data(repeating: 0, count: 0x820)
      // Insert AURALOAD header at 0x808 with memory size 1 MiB (fits 16 MiB auraSlot)
      data.replaceSubrange(0x808..<0x810, with: Data("AURALOAD".utf8))
      var memSize = UInt64(1 << 20).littleEndian
      withUnsafeBytes(of: &memSize) { data.replaceSubrange(0x818..<0x820, with: $0) }

      data.append(Data("AURORA-S1-CFG01\0".utf8))
      var verLE = version.littleEndian
      withUnsafeBytes(of: &verLE) { data.append(contentsOf: $0) }
      data.append(Data(repeating: 0, count: 240))  // remaining body (236) + CRC (4)
      data.append(Data("##aura_ver##1.0.0\0".utf8))
      data.append(Data("STACKBOT".utf8))
      return data
    }

    /// Constructs a valid minimal arm64 MH_FILESET Mach-O boot object accepted
    /// by `RecoveryAccountCore.MachOBootObject.check` and `expandExecuteWindow`.
    private func makeMinimalValidMachOStage1(
      rawStage1: Data,
      putConfigBlockInPrelinkInfo: Bool = false
    ) -> Data {
      let pageSize = 0x4000
      let baseVM: UInt64 = 0xFFFF_FE00_0700_4000
      let textSize = UInt64(pageSize)
      let textExecOff = textSize
      let textExecSize = UInt64(((rawStage1.count + pageSize - 1) / pageSize) * pageSize)
      let prelinkOff = textExecOff + textExecSize
      let prelinkSize = UInt64(pageSize)
      let linkeditOff = prelinkOff + prelinkSize
      let linkeditSize = UInt64(pageSize)
      let totalSize = Int(linkeditOff + linkeditSize)

      func segmentCmd(
        name: String, vmaddr: UInt64, vmsize: UInt64, fileoff: UInt64, filesize: UInt64
      )
        -> Data
      {
        var cmd = Data()
        appendU32(&cmd, 0x19)  // LC_SEGMENT_64
        appendU32(&cmd, 72)
        var nameBytes = Array(name.utf8.prefix(16))
        nameBytes.append(contentsOf: [UInt8](repeating: 0, count: 16 - nameBytes.count))
        cmd.append(contentsOf: nameBytes)
        appendU64(&cmd, vmaddr)
        appendU64(&cmd, vmsize)
        appendU64(&cmd, fileoff)
        appendU64(&cmd, filesize)
        appendU32(&cmd, 7)  // maxprot
        appendU32(&cmd, 5)  // initprot
        appendU32(&cmd, 0)  // nsects
        appendU32(&cmd, 0)  // flags
        return cmd
      }

      var unixThread = Data()
      let threadLen = UInt32(16 + 34 * 8)
      appendU32(&unixThread, 0x5)  // LC_UNIXTHREAD
      appendU32(&unixThread, threadLen)
      appendU32(&unixThread, 6)  // ARM_THREAD_STATE64
      appendU32(&unixThread, 68)  // count in 32-bit words
      for reg in 0..<34 {
        let value: UInt64 = reg == 32 ? (baseVM + textExecOff + 0x800) : 0
        appendU64(&unixThread, value)
      }

      var loadCommands = Data()
      loadCommands.append(
        segmentCmd(name: "__TEXT", vmaddr: baseVM, vmsize: textSize, fileoff: 0, filesize: textSize)
      )
      loadCommands.append(
        segmentCmd(
          name: "__TEXT_EXEC",
          vmaddr: baseVM + textExecOff,
          vmsize: textExecSize,
          fileoff: textExecOff,
          filesize: textExecSize
        )
      )
      loadCommands.append(
        segmentCmd(
          name: "__PRELINK_INFO",
          vmaddr: baseVM + prelinkOff,
          vmsize: prelinkSize,
          fileoff: prelinkOff,
          filesize: prelinkSize
        )
      )
      loadCommands.append(
        segmentCmd(
          name: "__LINKEDIT",
          vmaddr: baseVM + linkeditOff,
          vmsize: linkeditSize,
          fileoff: linkeditOff,
          filesize: linkeditSize
        )
      )
      loadCommands.append(unixThread)

      var header = Data()
      appendU32(&header, 0xFEED_FACF)  // MH_MAGIC_64
      appendU32(&header, 0x0100_000C)  // CPU_TYPE_ARM64
      appendU32(&header, 0)  // cpusubtype
      appendU32(&header, 12)  // MH_FILESET
      appendU32(&header, 5)  // ncmds
      appendU32(&header, UInt32(loadCommands.count))  // sizeofcmds
      appendU32(&header, 0)  // flags
      appendU32(&header, 0)  // reserved

      var image = Data(repeating: 0, count: totalSize)
      image.replaceSubrange(0..<header.count, with: header)
      image.replaceSubrange(header.count..<(header.count + loadCommands.count), with: loadCommands)

      let execStart = Int(textExecOff)
      if putConfigBlockInPrelinkInfo {
        var minimalAura = Data(repeating: 0, count: 0x820)
        minimalAura.replaceSubrange(0x808..<0x810, with: Data("AURALOAD".utf8))
        var memSize = UInt64(1 << 20).littleEndian
        withUnsafeBytes(of: &memSize) { minimalAura.replaceSubrange(0x818..<0x820, with: $0) }
        image.replaceSubrange(execStart..<(execStart + minimalAura.count), with: minimalAura)
        var strayBlock = Data("AURORA-S1-CFG01\0".utf8)
        appendU32(&strayBlock, 1)
        strayBlock.append(Data(repeating: 0, count: 240))
        let prelinkStart = Int(prelinkOff)
        image.replaceSubrange(prelinkStart..<(prelinkStart + strayBlock.count), with: strayBlock)
      } else {
        image.replaceSubrange(execStart..<(execStart + rawStage1.count), with: rawStage1)
      }
      return image
    }

    private func appendU32(_ data: inout Data, _ value: UInt32) {
      var le = value.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func appendU64(_ data: inout Data, _ value: UInt64) {
      var le = value.littleEndian
      withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }

    private func createMinimalRecoveryTemplate(at appURL: URL) throws {
      let fm = FileManager.default
      try fm.createDirectory(
        at: appURL.appendingPathComponent("Contents/MacOS"),
        withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o755]
      )
      let info: [String: Any] = [
        "CFBundleExecutable": "OmarchyRecovery",
        "CFBundleIdentifier": RecoveryTemplateIdentity.identifier,
        "CFBundleShortVersionString": "0.1",
        "CFBundleDisplayName": InstallerProductIdentity.appName,
        "OmarchyRecoveryBuildMode": "recovery",
        "OmarchyRecoveryDataLayout": "external-install-data-v1",
      ]
      try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        .write(to: appURL.appendingPathComponent("Contents/Info.plist"))
      let exec = appURL.appendingPathComponent("Contents/MacOS/OmarchyRecovery")
      try Data("synthetic-recovery-binary".utf8).write(to: exec)
      try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: exec.path)
    }

    private func createStubAndESPFixtures(system: URL, esp: URL) throws {
      let fm = FileManager.default
      try fm.createDirectory(
        at: system.appendingPathComponent("Finish Installation.app/Contents/Resources"),
        withIntermediateDirectories: true
      )
      try Data("#!/bin/sh\necho legacy\n".utf8).write(
        to: system.appendingPathComponent("Finish Installation.app/Contents/Resources/step2.sh")
      )
      try PropertyListSerialization.data(
        fromPropertyList: ["AppName": "Finish Installation.app"],
        format: .xml,
        options: 0
      ).write(to: system.appendingPathComponent(".IAPhysicalMedia"))
      try Data("stage1-bytes".utf8).write(to: system.appendingPathComponent("boot.bin"))

      try fm.createDirectory(
        at: esp.appendingPathComponent("m1n1"), withIntermediateDirectories: true)
      try fm.createDirectory(
        at: esp.appendingPathComponent("vendorfw"), withIntermediateDirectories: true)
      try Data("stage2-bytes".utf8).write(to: esp.appendingPathComponent("m1n1/boot.bin"))
      try Data("tar-bytes".utf8).write(to: esp.appendingPathComponent("vendorfw/firmware.tar"))
      try Data("cpio-bytes".utf8).write(to: esp.appendingPathComponent("vendorfw/firmware.cpio"))
      try Data("LINK firmware\n".utf8).write(
        to: esp.appendingPathComponent("vendorfw/manifest.txt"))
    }
  }

  private final class SyncCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func increment() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
  }

  private struct AlwaysPassBundleVerifier: BundleCodeSigningVerifying {
    func verifyBundle(at url: URL, requirement: String) throws {
      _ = url
      _ = requirement
    }
  }
#endif
