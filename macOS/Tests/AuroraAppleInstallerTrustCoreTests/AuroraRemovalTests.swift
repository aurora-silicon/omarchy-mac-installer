#if os(macOS)
  import Foundation
  import XCTest
  @testable import AuroraAppleInstallerTrustCore

  final class AuroraRemovalTests: XCTestCase {
    typealias F = RemovalFixtures

    // MARK: Recognised layouts

    func testConvergedLayoutFromM2ReturnsAllFourPartitionsToMacOS() throws {
      let plan = try AuroraRemovalPlan(disks: FakeRemovalDisk())
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(plan.installation?.name, "Aurora")
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      XCTAssertEqual(plan.reclaimBytes, 319_999_180_800)
      XCTAssertEqual(plan.targetMacOSBytes, 994_662_584_320)
    }

    func testANeoInstallWithItsMacos26StubIsRecognised() throws {
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      let plan = try AuroraRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      XCTAssertEqual(
        plan.evidence?.stubBootLoader, BootLoaderVersion(loader: .m1n1, version: "v1.5.2"))
    }

    func testANeoStubBootingAuraStage1IsRecognised() throws {
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      disk.files!.stubBootObject = Self.auroraStage1(
        esp: F.convergedInstall.esp.lowercased(), marker: "##aura_ver##1.0b1")
      let plan = try AuroraRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      XCTAssertEqual(
        plan.evidence?.stubBootLoader, BootLoaderVersion(loader: .aura, version: "1.0b1"))
    }

    func testNeoWipeKeepsIndependentProxyAndStopsGrowthAtItsBoundary() throws {
      let disk = FakeRemovalDisk(F.neoWithPreservedProxy())
      let original = disk.state
      let proxy = try XCTUnwrap(original.partitions.first { $0.uuid == F.proxyStore })
      let proxyContainer = original.containers.first { $0.storeUUID == F.proxyStore }
      let plan = try AuroraRemovalPlan(disks: disk)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      XCTAssertEqual(plan.macOS.offset + plan.targetMacOSBytes, proxy.offset)
      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.kept.last?.title, "Separate startup container “Aura Proxy”")
      XCTAssertEqual(ticket.kept.last?.detail, proxy.identifier)
      XCTAssertEqual(ticket.deletions.count, 4)
      XCTAssertEqual(
        ticket.notes,
        [
          "The separate startup container “Aura Proxy” is kept. macOS grows only up to it."
        ])
      try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in }
      XCTAssertEqual(
        disk.operations,
        [
          "container:\(F.convergedInstall.stub)", "erase:\(F.convergedInstall.esp)",
          "erase:\(F.convergedInstall.linux[0])", "erase:\(F.convergedInstall.linux[1])",
          "grow:\(F.mac)",
        ])
      XCTAssertEqual(disk.state.partitions.map(\.uuid), [F.isc, F.mac, F.proxyStore, F.recovery])
      XCTAssertEqual(disk.state.partitions.first { $0.uuid == F.proxyStore }, proxy)
      XCTAssertEqual(disk.state.containers.first { $0.storeUUID == F.proxyStore }, proxyContainer)
      XCTAssertEqual(disk.state.partitions[1].end, proxy.offset)
    }

    func testChangedPreservedProxyStopsBeforeAnyDeletion() throws {
      let disk = FakeRemovalDisk(F.neoWithPreservedProxy())
      let plan = try AuroraRemovalPlan(disks: disk)
      let index = try XCTUnwrap(disk.state.partitions.firstIndex { $0.uuid == F.proxyStore })
      disk.state.partitions[index].size += 4096
      XCTAssertThrowsError(try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in })
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testPreservedProxyDoesNotRelaxPrimaryInstallationEvidence() throws {
      let disk = FakeRemovalDisk(F.neoWithPreservedProxy())
      disk.files!.stubBootObject = Self.auroraStage1(esp: F.id(77).lowercased())
      XCTAssertThrowsError(try AuroraRemovalPlan(disks: disk))
      disk.files = F.files(for: F.convergedInstall, in: disk.state)
      disk.files!.installerLog!.append(
        Data(
          "\nNew partition: Partition(name='Proxy', offset=1, size=1, free=False, type='Apple_APFS', uuid='\(F.proxyStore)')"
            .utf8))
      XCTAssertThrowsError(try AuroraRemovalPlan(disks: disk))
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testReturningFreeSpaceAfterWipeStillPreservesProxy() throws {
      let disk = FakeRemovalDisk(F.neoWithPreservedProxy())
      let members = Set(
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      disk.state.partitions.removeAll { members.contains($0.uuid) }
      disk.state.containers.removeAll { members.contains($0.storeUUID) }
      let proxy = try XCTUnwrap(disk.state.partitions.first { $0.uuid == F.proxyStore })
      let plan = try AuroraRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .freeSpace)
      XCTAssertTrue(plan.members.isEmpty)
      XCTAssertEqual(plan.macOS.offset + plan.targetMacOSBytes, proxy.offset)
      try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in }
      XCTAssertEqual(disk.operations, ["grow:\(F.mac)"])
      XCTAssertEqual(disk.state.partitions[1].end, proxy.offset)
      XCTAssertEqual(disk.state.partitions.first { $0.uuid == F.proxyStore }, proxy)
    }

    func testANeoStubBootingAurorasJ700Stage1IsRecognised() throws {
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      disk.files!.stubBootObject = Self.auroraStage1(esp: F.convergedInstall.esp.lowercased())
      let plan = try AuroraRemovalPlan(disks: disk)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      XCTAssertEqual(
        plan.evidence?.stubBootLoader, BootLoaderVersion(loader: .m1n1, version: "v1.6.1"))
    }

    func testAuroraStage1RejectsAnotherESP() {
      assertRejectsAuroraBootObject(Self.auroraStage1(esp: F.id(77).lowercased()))
    }

    func testAuroraStage1RejectsCorruptCRC() {
      assertRejectsAuroraBootObject(
        Self.auroraStage1(esp: F.convergedInstall.esp.lowercased(), corruptCRC: true))
    }

    func testAuroraStage1RejectsUnknownConfigVersion() {
      assertRejectsAuroraBootObject(
        Self.auroraStage1(esp: F.convergedInstall.esp.lowercased(), version: 2))
    }

    func testAuroraStage1RejectsDuplicateConfigBlocks() {
      let block = Self.auroraStage1(esp: F.convergedInstall.esp.lowercased())
      assertRejectsAuroraBootObject(block + block)
    }

    private func assertRejectsAuroraBootObject(
      _ bootObject: Data, file: StaticString = #filePath, line: UInt = #line
    ) {
      let disk = FakeRemovalDisk(F.neoMacos26(), install: F.convergedInstall)
      disk.files!.stubBootObject = bootObject
      XCTAssertThrowsError(try AuroraRemovalPlan(disks: disk), file: file, line: line) { error in
        XCTAssertTrue(
          (error as? RemovalFailure)?.message.contains(
            "the bootloader in its startup container doesn’t point to this EFI partition")
            ?? false, "\(error)", file: file, line: line)
      }
    }

    /// Aurora's J700 Stage 1 as aurora-silicon/aura tools/fill_stage1_config.py
    /// fills it: a version marker (aura's, or the legacy m1n1 one older installs
    /// carry), one config block, a STACKBOT tail.
    static func auroraStage1(
      esp: String, version: UInt32 = 1, corruptCRC: Bool = false,
      marker: String = "##m1n1_ver##v1.6.1"
    ) -> Data {
      func le(_ value: UInt32) -> [UInt8] {
        (0..<4).map { UInt8(truncatingIfNeeded: value >> (8 * $0)) }
      }
      var body = le(version) + le(5000)
      body += Array(esp.utf8) + [UInt8](repeating: 0, count: 40 - esp.utf8.count)
      let path = Array(";m1n1/boot.bin".utf8)
      body += path + [UInt8](repeating: 0, count: 192 - path.count)
      var image = Data("stage 1 \(marker)\0 code STACKBOT data ".utf8)
      image.append(Data("AURORA-S1-CFG01\0".utf8))
      image.append(contentsOf: body + le(RemovalEvidence.crc32(body) ^ (corruptCRC ? 1 : 0)))
      image.append(Data(" more code STACKBOT".utf8))
      return image
    }

    func testOlderOmarchyMacInstallIsRecognisedWithItsOneRootPartition() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      let plan = try AuroraRemovalPlan(disks: disk)
      XCTAssertEqual(plan.installation?.name, "Asahi Alarm Minimal")
      XCTAssertEqual(plan.members.map(\.identifier), ["disk0s3", "disk0s4", "disk0s5"])
      XCTAssertEqual(plan.reclaimBytes, 32_800_505_856)
      XCTAssertEqual(
        plan.summary,
        "Found “Asahi Alarm Minimal”. Removal permanently deletes it and everything in it, then gives its space back to macOS."
      )
      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.confirmation, "erase linux and its data")
      XCTAssertEqual(
        ticket.deletions,
        [
          AuroraRemovalItem(
            title: "Startup container “Asahi Alarm Minimal”", detail: "disk0s3 · APFS",
            bytes: 2_499_805_184),
          AuroraRemovalItem(
            title: "EFI partition “EFI - ASAHI”", detail: "disk0s4", bytes: 524_288_000),
          AuroraRemovalItem(title: "Linux partition", detail: "disk0s5", bytes: 29_776_412_672),
        ])
      XCTAssertEqual(
        ticket.kept.map(\.title),
        ["macOS “Macintosh HD”", "Apple system container", "Apple Recovery"])
      XCTAssertEqual(ticket.kept[0].detail, "disk0s2 · grows to 494.4 GB")
      XCTAssertTrue(ticket.notes.isEmpty)
    }

    func testFedoraInstallWithTrailingFreeSpaceReclaimsEverythingUpToRecovery() throws {
      let plan = try AuroraRemovalPlan(
        disks: FakeRemovalDisk(F.fedora(), install: F.fedoraInstall))
      XCTAssertEqual(plan.members.count, 4)
      XCTAssertEqual(
        plan.reclaimBytes, 2_499_805_184 + 524_288_000 + 1_073_741_824 + 70_000_000_000)
    }

    func testUEFIOnlyInstallIsRemovableAndWarnsAboutExternalSystems() throws {
      let plan = try AuroraRemovalPlan(
        disks: FakeRemovalDisk(F.uefiOnly(), install: F.uefiInstall))
      XCTAssertEqual(plan.members.map(\.identifier), ["disk0s3", "disk0s4"])
      XCTAssertEqual(
        plan.ticket(id: UUID()).notes,
        [
          "This installation has no Linux partitions of its own. A Linux system that starts through it (for example from an external disk) won’t start after removal. Its data isn’t touched."
        ])
    }

    func testFreeSpaceOnlyIsOfferedAsGrowOnlyWithItsOwnPhrase() throws {
      let plan = try AuroraRemovalPlan(disks: FakeRemovalDisk(F.freeSpaceOnly(), install: nil))
      XCTAssertEqual(plan.kind, .freeSpace)
      XCTAssertTrue(plan.members.isEmpty)
      XCTAssertEqual(plan.reclaimBytes, 32_800_505_856)
      XCTAssertEqual(
        plan.summary,
        "No installation found, but 32.8 GB after macOS is free. macOS can take it back. Nothing is deleted."
      )
      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.confirmation, "return free space to macos")
      XCTAssertTrue(ticket.deletions.isEmpty)
    }

    func testFreeSpaceOnlyIgnoresTheStartupSetting() throws {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      disk.startupState = .unknown
      XCTAssertNoThrow(try AuroraRemovalPlan(disks: disk))
    }

    func testFreeSpaceBeyondMacOSGrowthLimitIsRefused() {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      disk.limitOverride = 461_584_287_744
      assertRefusal(
        disk,
        "32.8 GB directly after macOS is unallocated, but macOS reports it can only grow to 461.6 GB. Nothing was changed."
      )
    }

    func testSmallOrNoGapIsReportedAsNothingToDo() {
      assertRefusal(
        FakeRemovalDisk(F.snapshot(macOSSize: 400_000_000_000, [.free(500_000_000)]), install: nil),
        "No Aurora or Asahi installation found. The 500.0 MB free after macOS is too small to give back. The disk wasn’t changed."
      )
      assertRefusal(
        FakeRemovalDisk(F.snapshot(macOSSize: 400_000_000_000, []), install: nil),
        "No Aurora or Asahi installation found, and there’s no free space after macOS. The disk wasn’t changed."
      )
    }

    // MARK: Refusal fixtures

    func testForeignAPFSContainerIsRefusedByName() {
      assertRefusal(
        FakeRemovalDisk(F.foreignAPFS(), install: nil),
        "Found a partition that isn’t part of an installation made with the Aurora installer: disk0s3 (APFS container, 50.0 GB, volumes “Shared”). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
    }

    func testWindowsPartitionIsRefusedByName() {
      assertRefusal(
        FakeRemovalDisk(F.windows(), install: nil),
        "Found a partition that isn’t part of an installation made with the Aurora installer: disk0s3 (Microsoft Basic Data, “BOOTCAMP”, 60.0 GB). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
    }

    func testSecondMacOSIsRefused() {
      assertRefusal(
        FakeRemovalDisk(F.secondMacOS(), install: nil),
        "Found another system: disk0s3 (APFS container, 80.0 GB, volumes “Macintosh HD 2”, “Macintosh HD 2 - Data”, “Preboot”, “Recovery”, “VM”). It looks like another macOS, and removal never deletes macOS. Nothing was changed."
      )
    }

    func testFreeSpaceBehindAnotherPartitionIsRefusedAndExplained() {
      assertRefusal(
        FakeRemovalDisk(F.nonContiguousFree(), install: nil),
        "Found disk0s3 (Linux partition, 10.0 GB) without a startup container. This looks like a partly removed installation and needs a manual check. 32.8 GB of unallocated space isn’t directly after macOS: disk0s3 sits between them, so macOS can’t grow into it. Nothing was changed."
      )
    }

    func testInstallationNextToWindowsIsRefusedWithoutTouchingEither() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000, name: "EFI - ASAHI"),
          .part(F.alarmInstall.linux[0], "Linux Filesystem", 29_776_412_672),
          .part(F.id(44), "Microsoft Basic Data", 60_000_000_000, name: "BOOTCAMP"),
        ], installs: [F.alarmInstall])
      let disk = FakeRemovalDisk(snapshot, install: F.alarmInstall)
      assertRefusal(
        disk,
        "Found a partition that isn’t part of an installation made with the Aurora installer: disk0s6 (Microsoft Basic Data, “BOOTCAMP”, 60.0 GB). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
      XCTAssertEqual(disk.evidenceReads, 0)
    }

    func testTwoInstallationsAreRefused() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000, name: "EFI - ASAHI"),
          .part(F.alarmInstall.linux[0], "Linux Filesystem", 29_776_412_672),
          .part(F.uefiInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.uefiInstall.esp, "EFI", 500_170_752, name: "EFI - UEFI"),
        ], installs: [F.alarmInstall, F.uefiInstall])
      assertRefusal(
        FakeRemovalDisk(snapshot, install: F.alarmInstall),
        "Found more than one installation: disk0s3 (APFS container, 2.5 GB, volumes “Asahi Alarm Minimal”, “Asahi Alarm Minimal - Data”, “Preboot”, “Recovery”); disk0s6 (APFS container, 2.5 GB, volumes “UEFI boot”, “UEFI boot - Data”, “Preboot”, “Recovery”). Removal handles one at a time, so it stopped. Nothing was changed."
      )
    }

    func testPartlyRemovedInstallationIsRefused() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .free(2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000, name: "EFI - ASAHI"),
          .part(F.alarmInstall.linux[0], "Linux Filesystem", 29_776_412_672),
        ])
      assertRefusal(
        FakeRemovalDisk(snapshot, install: nil),
        "Found disk0s3 (EFI partition, “EFI - ASAHI”, 524.3 MB); disk0s4 (Linux partition, 29.8 GB) without a startup container. This looks like a partly removed installation and needs a manual check. Nothing was changed."
      )
    }

    // MARK: Partial installations

    /// A journal source that names one creator for one startup container.
    final class FakeJournals: RemovalInstallJournals, @unchecked Sendable {
      var creators: [String: String]
      var installers: [String: String]
      init(_ creators: [String: String], installers: [String: String] = [:]) {
        self.creators = creators
        self.installers = installers
      }
      func creator(of stub: RemovalPartition, in snapshot: RemovalSnapshot) throws -> String? {
        creators[stub.uuid]
      }
      func installer(of installation: RemovalInstallation, in snapshot: RemovalSnapshot) throws
        -> String?
      { installers[installation.stub.uuid] }
    }

    // MARK: Native installations

    /// An installation the native installer made: no asahi/installer.log and
    /// no m1n1 step-2 object.
    private func nativeInstallation() -> FakeRemovalDisk {
      let disk = FakeRemovalDisk(F.neoWithPreservedProxy())
      disk.files?.installerLog = nil
      disk.files?.stubBootObject = nil
      return disk
    }

    private func refusesWithoutInstallerRecord(_ journals: FakeJournals?) {
      XCTAssertThrowsError(try AuroraRemovalPlan(disks: nativeInstallation(), journals: journals)) {
        error in
        let message = (error as? RemovalFailure)?.message ?? ""
        XCTAssertTrue(
          message.contains("its EFI partition has no installer record (asahi/installer.log)"),
          message)
      }
    }

    func testANativeInstallWithoutItsJournalIsRefused() {
      refusesWithoutInstallerRecord(nil)
      refusesWithoutInstallerRecord(FakeJournals([:]))
    }

    /// Its own completed journal is the proof.
    func testANativeInstallItsJournalInstalledIsRemovedWithoutAsahiFiles() throws {
      let disk = nativeInstallation()
      let binding = String(repeating: "e", count: 64)
      let journals = FakeJournals([:], installers: [F.convergedInstall.stub: binding])
      let plan = try AuroraRemovalPlan(disks: disk, journals: journals)
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertEqual(plan.nativeJournal, binding)
      XCTAssertEqual(
        plan.members.map(\.uuid),
        [F.convergedInstall.stub, F.convergedInstall.esp] + F.convergedInstall.linux)
      try AuroraRemovalExecutor(disks: disk, journals: journals).execute(plan) { _ in }
      XCTAssertEqual(
        disk.operations,
        [
          "container:\(F.convergedInstall.stub)", "erase:\(F.convergedInstall.esp)",
          "erase:\(F.convergedInstall.linux[0])", "erase:\(F.convergedInstall.linux[1])",
          "grow:\(F.mac)",
        ])
    }

    /// The journal is checked again before anything is deleted.
    func testANativeInstallWhoseJournalNoLongerProvesItIsKept() throws {
      let disk = nativeInstallation()
      let journals = FakeJournals(
        [:], installers: [F.convergedInstall.stub: String(repeating: "e", count: 64)])
      let plan = try AuroraRemovalPlan(disks: disk, journals: journals)
      journals.installers = [F.convergedInstall.stub: String(repeating: "f", count: 64)]
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: disk, journals: journals).execute(plan) { _ in })
      journals.installers = [:]
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: disk, journals: journals).execute(plan) { _ in })
      XCTAssertThrowsError(try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in })
      XCTAssertTrue(disk.operations.isEmpty)
    }

    /// An installation whose asahi files prove it never needs a journal.
    func testAnAsahiInstallIsNotTiedToANativeJournal() throws {
      let journals = FakeJournals([:], installers: [F.convergedInstall.stub: "unused"])
      let plan = try AuroraRemovalPlan(disks: FakeRemovalDisk(), journals: journals)
      XCTAssertNil(plan.nativeJournal)
    }

    /// What the MacBook Neo was left with: a 6 GB startup container right
    /// after a shrunk macOS, then the 38 GB the failed install never used.
    private func neoPartial() -> RemovalSnapshot {
      F.snapshot(
        macOSSize: 195_100_000_256,
        [.part(F.convergedInstall.stub, "Apple_APFS", 5_999_951_872), .free(38_000_001_024)],
        installs: [F.convergedInstall])
    }

    func testAPartialInstallItsJournalCreatedIsRemovedAndMacOSGrowsBack() throws {
      let snapshot = neoPartial()
      let disk = FakeRemovalDisk(snapshot, install: nil)
      let journals = FakeJournals([F.convergedInstall.stub: String(repeating: "c", count: 64)])
      let plan = try AuroraRemovalPlan(disks: disk, journals: journals)
      let parts = snapshot.partitions.sorted { $0.offset < $1.offset }
      XCTAssertEqual(plan.kind, .installation)
      XCTAssertNil(plan.installation)
      XCTAssertEqual(plan.partial?.name, "Aurora")
      XCTAssertEqual(plan.members.map(\.uuid), [F.convergedInstall.stub])
      XCTAssertEqual(plan.targetMacOSBytes, parts[parts.count - 1].offset - parts[1].offset)
      XCTAssertEqual(plan.reclaimBytes, 5_999_951_872 + 38_000_001_024)
      XCTAssertEqual(disk.evidenceReads, 0)
      let ticket = plan.ticket(id: UUID())
      XCTAssertEqual(ticket.confirmation, AuroraRemovalTicket.confirmation)
      XCTAssertEqual(ticket.deletions.map(\.title), ["Startup container “Aurora”"])
      XCTAssertTrue(plan.summary.contains("left by an installation that didn’t finish."))

      var phases = [String]()
      try AuroraRemovalExecutor(disks: disk, journals: journals).execute(plan) {
        phases.append($0)
      }
      XCTAssertEqual(
        disk.operations, ["container:\(F.convergedInstall.stub)", "grow:\(F.mac)"])
      XCTAssertEqual(phases.last, "complete")
      XCTAssertEqual(disk.state.partitions.map(\.uuid), [F.isc, F.mac, F.recovery])
      XCTAssertEqual(
        disk.state.partitions.first { $0.uuid == F.mac }?.size, plan.targetMacOSBytes)
    }

    func testAPartialInstallWithoutItsJournalIsLeftAlone() throws {
      for journals in [nil, FakeJournals([:])] as [FakeJournals?] {
        let disk = FakeRemovalDisk(neoPartial(), install: nil)
        XCTAssertThrowsError(try AuroraRemovalPlan(disks: disk, journals: journals)) { error in
          XCTAssertTrue(
            (error as? RemovalFailure)?.message.hasPrefix(
              "Found a startup container, but its partitions don’t match one installation")
              == true, "\(error)")
        }
        XCTAssertTrue(disk.operations.isEmpty)
      }
      // A journal that no longer proves the container by the time removal
      // runs stops it before anything is deleted.
      let disk = FakeRemovalDisk(neoPartial(), install: nil)
      let journals = FakeJournals([F.convergedInstall.stub: String(repeating: "c", count: 64)])
      let plan = try AuroraRemovalPlan(disks: disk, journals: journals)
      for creator in [nil, String(repeating: "d", count: 64)] {
        journals.creators[F.convergedInstall.stub] = creator
        XCTAssertThrowsError(
          try AuroraRemovalExecutor(disks: disk, journals: journals).execute(plan) { _ in })
        XCTAssertTrue(disk.operations.isEmpty)
      }
      XCTAssertThrowsError(try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in })
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testUnexpectedPartitionShapesAreRefused() {
      let cases: [[F.Row]] = [
        // Startup container without its ESP.
        [.part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184)],
        // ESP not next to the startup container.
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184), .free(100_000_000),
          .part(F.alarmInstall.esp, "EFI", 524_288_000),
        ],
        // Three Linux partitions.
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 524_288_000),
          .part(F.id(5), "Linux Filesystem", 1_000_000_000),
          .part(F.id(6), "Linux Filesystem", 1_000_000_000),
          .part(F.id(7), "Linux Filesystem", 1_000_000_000),
        ],
        // ESP larger than 1 GiB.
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.alarmInstall.esp, "EFI", 2_000_000_000),
        ],
      ]
      for rows in cases {
        let disk = FakeRemovalDisk(
          F.snapshot(macOSSize: 400_000_000_000, rows, installs: [F.alarmInstall]),
          install: nil)
        XCTAssertThrowsError(try AuroraRemovalPlan(disks: disk)) { error in
          XCTAssertTrue(
            (error as? RemovalFailure)?.message.hasPrefix(
              "Found a startup container, but its partitions don’t match one installation")
              == true, "\(error)")
        }
        XCTAssertEqual(disk.evidenceReads, 0)
      }
    }

    func testLUKSRetypedPartitionAndOddStubSizesAreRefused() {
      var luks = F.alarm()
      let root = luks.partitions[4]
      luks.partitions[4] = RemovalPartition(
        identifier: root.identifier, uuid: root.uuid,
        type: "CA7D7CCB-63ED-4C53-861C-1742536059CC", offset: root.offset, size: root.size,
        name: "")
      assertRefusal(
        FakeRemovalDisk(luks, install: F.alarmInstall),
        "Found a partition that isn’t part of an installation made with the Aurora installer: disk0s5 (CA7D7CCB-63ED-4C53-861C-1742536059CC, 29.8 GB). Removal only deletes partitions it can prove belong to one installation, so it stopped. Nothing was changed."
      )
      let grown = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.alarmInstall.stub, "Apple_APFS", 5_000_000_000),
          .part(F.alarmInstall.esp, "EFI", 524_288_000),
        ], installs: [F.alarmInstall])
      assertRefusalPrefix(FakeRemovalDisk(grown, install: nil), "Found another system:")
    }

    func testStubVolumesMustBeExactlyOneInstallationsVolumeGroup() {
      var snapshot = F.alarm()
      let index = snapshot.containers.firstIndex { $0.storeUUID == F.alarmInstall.stub }!
      let stub = snapshot.containers[index]
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID,
        volumes: stub.volumes.map {
          $0.roles == ["Data"]
            ? RemovalVolume(
              uuid: $0.uuid, name: $0.name, roles: $0.roles, group: F.id(999),
              identifier: $0.identifier) : $0
        })
      assertRefusalPrefix(
        FakeRemovalDisk(snapshot, install: F.alarmInstall), "Found another system:")
      snapshot = F.alarm()
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID,
        volumes: stub.volumes + [RemovalVolume(uuid: F.id(998), name: "VM", roles: ["VM"])])
      assertRefusalPrefix(
        FakeRemovalDisk(snapshot, install: F.alarmInstall), "Found another system:")
    }

    /// macOS 27.2 can give a new startup container an Update volume.
    func testAStubWithTheUpdateVolumeMacOS27AddsIsStillTheInstallations() throws {
      func update(_ number: Int, group: String? = nil) -> RemovalVolume {
        RemovalVolume(uuid: F.id(number), name: "Update", roles: ["Update"], group: group)
      }
      var snapshot = F.alarm()
      let index = snapshot.containers.firstIndex { $0.storeUUID == F.alarmInstall.stub }!
      let stub = snapshot.containers[index]
      snapshot.containers[index] = RemovalContainer(
        uuid: stub.uuid, storeUUID: stub.storeUUID, volumes: stub.volumes + [update(997)])
      let plan = try AuroraRemovalPlan(disks: FakeRemovalDisk(snapshot, install: F.alarmInstall))
      XCTAssertEqual(plan.installation?.name, "Asahi Alarm Minimal")
      XCTAssertEqual(plan.members.map(\.identifier), ["disk0s3", "disk0s4", "disk0s5"])
      for extra in [[update(997), update(996)], [update(997, group: F.id(999))]] {
        snapshot.containers[index] = RemovalContainer(
          uuid: stub.uuid, storeUUID: stub.storeUUID, volumes: stub.volumes + extra)
        assertRefusalPrefix(
          FakeRemovalDisk(snapshot, install: F.alarmInstall), "Found another system:")
      }
    }

    func testFrameMustBeISCThenBootedMacOSThenRecovery() {
      for index in [0, 1, 6] {
        var snapshot = F.converged()
        snapshot.partitions.remove(at: index)
        assertRefusalPrefix(FakeRemovalDisk(snapshot), "The disk isn’t laid out as removal expects")
      }
      let original = F.converged()
      let booted = RemovalSnapshot(
        disk: original.disk, devicePath: original.devicePath, diskSize: original.diskSize,
        macOSStoreUUID: F.convergedInstall.stub, macOSContainerUUID: F.id(800),
        partitions: original.partitions, containers: original.containers)
      assertRefusalPrefix(FakeRemovalDisk(booted), "The disk isn’t laid out as removal expects")
    }

    func testOverlappingOrDuplicatedPartitionsAreRefused() {
      var overlap = F.converged()
      let esp = overlap.partitions[3]
      overlap.partitions[3] = RemovalPartition(
        identifier: esp.identifier, uuid: esp.uuid, type: esp.type, offset: esp.offset - 4096,
        size: esp.size, name: esp.name)
      assertRefusalPrefix(FakeRemovalDisk(overlap), "Couldn’t read the disk’s partition map")
      var duplicate = F.converged()
      duplicate.partitions.append(duplicate.partitions[3])
      assertRefusalPrefix(FakeRemovalDisk(duplicate), "Couldn’t read the disk’s partition map")
    }

    // MARK: Evidence from the installation's files

    func testUnrelatedLinuxPartitionNextToAnInstallationIsNotErased() {
      let snapshot = F.snapshot(
        macOSSize: 400_000_000_000,
        [
          .part(F.uefiInstall.stub, "Apple_APFS", 2_499_805_184),
          .part(F.uefiInstall.esp, "EFI", 500_170_752, name: "EFI - UEFI"),
          .part(F.id(25), "Linux Filesystem", 30_000_000_000),
        ], installs: [F.uefiInstall])
      assertRefusal(
        FakeRemovalDisk(snapshot, install: F.uefiInstall),
        "Found “UEFI boot” (disk0s3, disk0s4, disk0s5), but the installer record on its EFI partition doesn’t match the disk: disk0s5 wasn’t created by that installer. It can’t be confirmed as one installation. The disk wasn’t changed."
      )
    }

    func testEveryEvidenceCheckRefusesWithItsReason() {
      let esp = F.alarmInstall.esp.lowercased()
      let other = F.id(77).lowercased()
      let cases: [(String, (inout RemovalInstallFiles) -> Void)] = [
        ("its EFI partition has no m1n1/boot.bin", { $0.espBootObject = nil }),
        ("its EFI partition has no readable asahi/stub_info.json", { $0.stubInfo = nil }),
        (
          "its EFI partition has no readable asahi/stub_info.json",
          { $0.stubInfo = Data("{not json".utf8) }
        ),
        (
          "the asahi/stub_info.json on its EFI partition names a different startup container",
          { $0.stubInfo = Data(#"{"vgid": "\#(F.id(601))"}"#.utf8) }
        ),
        (
          "its EFI partition has no installer record (asahi/installer.log)",
          { $0.installerLog = nil }
        ),
        (
          "the installer record on its EFI partition (asahi/installer.log) has entries that couldn’t be read",
          { $0.installerLog?.append(Data("\nINFO New partition: Partition(name='disk0s9'".utf8)) }
        ),
        (
          "the installer record on its EFI partition doesn’t match the disk: 1 partition it created is gone",
          {
            $0.installerLog?.append(
              Data(
                "\nINFO New partition: Partition(name='disk0s9', offset=1, size=1, free=False, type='Linux Filesystem', uuid='\(F.id(78))', desc=None)"
                  .utf8))
          }
        ),
        (
          "its startup container holds a full system (a Library folder), unlike a startup container made by the Aurora installer",
          { $0.stubHasLibrary = true }
        ),
        (
          "its startup container has no bootloader boot object (Finish Installation.app)",
          { $0.stubBootObject = nil }
        ),
        (
          "the boot object in its startup container isn’t aura or m1n1",
          {
            $0.stubBootObject = Data(
              "kernel STACKBOT chosen.asahi,efi-system-partition=\(esp)\n\0".utf8)
          }
        ),
        (
          "the bootloader in its startup container doesn’t point to this EFI partition",
          {
            $0.stubBootObject = Data(
              "##m1n1_ver##1\0STACKBOTchosen.asahi,efi-system-partition=\(other)\n\0".utf8)
          }
        ),
        (
          "the bootloader in its startup container doesn’t point to this EFI partition",
          {
            $0.stubBootObject = Data(
              "##m1n1_ver##1\0STACKBOTchosen.asahi,efi-system-partition=\(esp)\nchosen.asahi,efi-system-partition=\(esp)\n\0"
                .utf8)
          }
        ),
        (
          "the bootloader in its startup container doesn’t point to this EFI partition",
          {
            $0.stubBootObject = Data(
              "##m1n1_ver##1\0STACKBOTchosen.asahi,efi-system-partition=\(esp)".utf8)
          }
        ),
      ]
      for (reason, change) in cases {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        change(&disk.files!)
        assertRefusal(
          disk,
          "Found “Asahi Alarm Minimal” (disk0s3, disk0s4, disk0s5), but \(reason). It can’t be confirmed as one installation. The disk wasn’t changed."
        )
      }
    }

    func testRealInstallerLogLinesFromTheM2Parse() {
      // Verbatim (cut after `info={`) from the M2 ESP's asahi/installer.log.
      let log = Data(
        """
        09-27 12:59 root         INFO     New partition: Partition(name='disk0s3', offset=675187716096, size=2499805184, free=False, type='Apple_APFS', uuid='A0913035-21F1-4CC5-B940-A26FD42BFA5C', desc=None, label='Aurora', info={'AESHardware': True, 'APFSContainerReference': 'disk2', 'Bootable': True, 'BusProtocol': 'Apple Fabric', 'C
        09-27 12:59 root         INFO     New partition: Partition(name='disk0s4', offset=677687521280, size=524288000, free=False, type='EFI', uuid='BB18E021-9D1B-499C-8F25-849B7F5FCDCC', desc=None, label=None, info={'AESHardware': True, 'Bootable': False, 'BusProtocol': 'Apple Fabric', 'CanBeMadeBootable': False, 'CanBeMadeBootableReq
        09-27 12:59 root         INFO     New partition: Partition(name='disk0s5', offset=678211809280, size=2147483648, free=False, type='Linux Filesystem', uuid='E94DF227-99CE-438F-BE4B-9B7687487BDC', desc=None, label=None, info={'AESHardware': True, 'Bootable': False, 'BusProtocol': 'Apple Fabric', 'CanBeMadeBootable': False, 'CanBeM
        09-27 13:00 root         INFO     New partition: Partition(name='disk0s6', offset=680359292928, size=314827603968, free=False, type='Linux Filesystem', uuid='2CE86A5F-AF65-404E-A04C-B51092F45D8F', desc=None, label=None, info={'AESHardware': True, 'Bootable': False, 'BusProtocol': 'Apple Fabric', 'CanBeMadeBootable': False, 'CanB
        09-27 13:00 root         INFO       chosen.asahi,efi-system-partition=bb18e021-9d1b-499c-8f25-849b7f5fcdcc
        """.utf8)
      let install = F.convergedInstall
      XCTAssertEqual(
        RemovalEvidence.createdPartitions(log: log),
        [
          RemovalCreatedPartition(uuid: install.stub, type: "Apple_APFS"),
          RemovalCreatedPartition(uuid: install.esp, type: "EFI"),
          RemovalCreatedPartition(uuid: install.linux[0], type: "Linux Filesystem"),
          RemovalCreatedPartition(uuid: install.linux[1], type: "Linux Filesystem"),
        ])
    }

    func testTicketFromAnOlderHelperStillDecodes() throws {
      let json = #"{"id":"\#(UUID().uuidString)","reclaimBytes":1,"macOSBytesAfter":2}"#
      let ticket = try JSONDecoder().decode(AuroraRemovalTicket.self, from: Data(json.utf8))
      XCTAssertEqual(ticket.kind, .installation)
      XCTAssertEqual(ticket.confirmation, AuroraRemovalTicket.confirmation)
      XCTAssertTrue(ticket.deletions.isEmpty)
      // An older helper names no startup container; the app's targeted
      // Erase refuses such a ticket rather than guess.
      XCTAssertNil(ticket.startupContainerUUID)
    }

    func testDuplicatedInstallerRecordIsUnreadable() {
      let log = Data(
        """
        New partition: Partition(name='disk0s3', offset=1, size=1, free=False, type='Apple_APFS', uuid='\(F.id(3))', desc=None)
        New partition: Partition(name='disk0s3', offset=1, size=1, free=False, type='Apple_APFS', uuid='\(F.id(3))', desc=None)
        """.utf8)
      XCTAssertNil(RemovalEvidence.createdPartitions(log: log))
      XCTAssertEqual(
        RemovalEvidence.createdPartitions(log: Data("no records here".utf8)), [])
    }

    func testUnreadableInstallationFilesAreReported() {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.files = nil
      assertRefusal(
        disk,
        "Found “Asahi Alarm Minimal” (disk0s3, disk0s4, disk0s5), but couldn’t check its files: disk0s4 couldn’t be read without mounting it. The disk wasn’t changed."
      )
    }

    // MARK: Startup disk

    func testPlanSetsMacOSAsTheStartupDiskFirstWhenItIsNot() throws {
      let cases: [(RemovalStartup, String)] = [
        (.other("Asahi Alarm Minimal"), "Your Mac starts up from “Asahi Alarm Minimal” now"),
        (.nextStartupOverride, "Replaces a one-time startup choice for the next restart"),
        (.unknown, "macOS couldn’t report which system your Mac starts up from"),
      ]
      for (startup, detail) in cases {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        disk.startupState = startup
        let plan = try AuroraRemovalPlan(disks: disk)
        XCTAssertEqual(plan.startup, startup)
        let ticket = plan.ticket(id: UUID())
        XCTAssertEqual(
          ticket.startupDisk,
          AuroraRemovalItem(
            title: "Set macOS “Macintosh HD” as the startup disk", detail: detail, bytes: 0))
        XCTAssertEqual(ticket.deletions.count, 3)
        XCTAssertEqual(
          plan.summary,
          "Found “Asahi Alarm Minimal”. Removal sets macOS as the startup disk, then permanently deletes “Asahi Alarm Minimal” and everything in it, and gives its space back to macOS."
        )
        XCTAssertTrue(disk.startupWrites.isEmpty, "planning is read-only")
      }
      let plan = try AuroraRemovalPlan(disks: FakeRemovalDisk(F.alarm(), install: F.alarmInstall))
      XCTAssertNil(plan.startup)
      XCTAssertNil(plan.ticket(id: UUID()).startupDisk)
    }

    func testStartupDiskIsSetAndConfirmedBeforeAnythingIsDeleted() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try AuroraRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.macOS)]
      var journal = [String]()
      try AuroraRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
        journal.append($0)
      }
      XCTAssertEqual(disk.startupWrites.map(\.nextOnly), [false])
      XCTAssertEqual(disk.startupWrites.map(\.afterDeletion), [false])
      XCTAssertEqual(disk.startupPasswords, [Data("test-password".utf8)])
      XCTAssertEqual(disk.operations.first, "container:\(F.alarmInstall.stub)")
      XCTAssertEqual(journal.last, "complete")
    }

    func testOneTimeChoiceLeftAfterSettingIsReplacedForTheNextRestart() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .nextStartupOverride
      let plan = try AuroraRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.nextStartupOverride), .success(.macOS)]
      try AuroraRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) { _ in }
      XCTAssertEqual(disk.startupWrites.map(\.nextOnly), [false, true])
      XCTAssertEqual(disk.startupWrites.map(\.afterDeletion), [false, false])
      XCTAssertEqual(disk.operations.count, 4)
    }

    func testStartupDiskFailuresStopWithTheExactReasonAndDeleteNothing() throws {
      let refused = RemovalStartupRefusal(reason: "Failed to authenticate owner")
      let cases: [(RemovalStartup, [Result<RemovalStartup, RemovalStartupRefusal>], String)] = [
        (
          .other("Asahi Alarm Minimal"), [.failure(refused)],
          "macOS didn’t set “Macintosh HD” as the startup disk. It reported: “Failed to authenticate owner”. Nothing was deleted."
        ),
        (
          .other("Asahi Alarm Minimal"), [.success(.other("Asahi Alarm Minimal"))],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that your Mac starts up from “Asahi Alarm Minimal”. Nothing was deleted."
        ),
        (
          .unknown, [.success(.unknown)],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that it can’t tell which system your Mac starts up from. Nothing was deleted."
        ),
        (
          .nextStartupOverride, [.success(.nextStartupOverride), .success(.nextStartupOverride)],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that a one-time startup choice for the next restart is still set. Nothing was deleted."
        ),
        (
          .nextStartupOverride, [.success(.nextStartupOverride), .failure(refused)],
          "macOS set “Macintosh HD” as the startup disk, but afterwards it reports that a one-time startup choice for the next restart is still set, and replacing it didn’t work. It reported: “Failed to authenticate owner”. Nothing was deleted."
        ),
      ]
      for (before, results, message) in cases {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        disk.startupState = before
        let plan = try AuroraRemovalPlan(disks: disk)
        disk.startupAfterSet = results
        var journal = [String]()
        XCTAssertThrowsError(
          try AuroraRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
            journal.append($0)
          }
        ) { error in
          let failure = error as? RemovalFailure
          XCTAssertEqual(failure?.message, message)
          XCTAssertEqual(failure?.complete, true)
        }
        XCTAssertEqual(disk.startupWrites.count, results.count)
        XCTAssertTrue(disk.operations.isEmpty)
        XCTAssertTrue(journal.isEmpty)
      }
    }

    func testStopAfterTheStartupDiskChangedSaysSoUntilSomethingIsDeleted() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try AuroraRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.macOS)]
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
          _ in throw RemovalFailure(message: "The removal record couldn’t be saved.")
        }
      ) { error in
        let failure = error as? RemovalFailure
        XCTAssertEqual(
          failure?.message,
          "The removal record couldn’t be saved. Your Mac now starts up from macOS “Macintosh HD”. Nothing was deleted."
        )
        XCTAssertEqual(failure?.complete, true)
      }
      XCTAssertTrue(disk.operations.isEmpty)

      let deleting = FakeRemovalDisk(F.alarm(), install: F.alarmInstall, failAt: 1)
      deleting.startupState = .other("Asahi Alarm Minimal")
      let next = try AuroraRemovalPlan(disks: deleting)
      deleting.startupAfterSet = [.success(.macOS)]
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: deleting).execute(next, authorization: authorization()) {
          _ in
        }
      ) { error in
        // Nothing was deleted and the disk is as reviewed: the stop is
        // recorded so it doesn't block a fresh review.
        let stopped = error as? RemovalStopped
        XCTAssertEqual(stopped?.detail, "injected command failure")
        XCTAssertEqual(stopped?.removed, [])
      }
    }

    func testStartupChangedSinceReviewIsNotSetWithoutAFreshReview() throws {
      let changes: [(RemovalStartup?, RemovalStartup)] = [
        (nil, .other("Asahi Alarm Minimal")),
        (nil, .unknown),
        (.other("Asahi Alarm Minimal"), .other("Another System")),
        (.other("Asahi Alarm Minimal"), .nextStartupOverride),
        (.nextStartupOverride, .unknown),
      ]
      for (reviewed, live) in changes {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        disk.startupState = reviewed ?? .macOS
        let plan = try AuroraRemovalPlan(disks: disk)
        disk.afterPlanning = { $0.startupState = live }
        disk.startupAfterSet = [.success(.macOS)]
        XCTAssertThrowsError(
          try AuroraRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) {
            _ in
          }
        ) { error in
          XCTAssertEqual((error as? RemovalFailure)?.message, RemovalText.startupChanged)
        }
        XCTAssertTrue(disk.startupWrites.isEmpty)
        XCTAssertTrue(disk.operations.isEmpty)
      }
    }

    func testStartupFixedSinceReviewNeedsNoChange() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try AuroraRemovalPlan(disks: disk)
      disk.afterPlanning = { $0.startupState = .macOS }
      try AuroraRemovalExecutor(disks: disk).execute(plan, authorization: authorization()) { _ in }
      XCTAssertTrue(disk.startupWrites.isEmpty)
      XCTAssertEqual(disk.operations.count, 4)
    }

    func testStartupStepNeedsTheAdministratorAccount() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let plan = try AuroraRemovalPlan(disks: disk)
      disk.startupAfterSet = [.success(.macOS)]
      XCTAssertThrowsError(try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in })
      XCTAssertTrue(disk.startupWrites.isEmpty)
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testTicketCarriesTheStartupStepToTheApp() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      disk.startupState = .other("Asahi Alarm Minimal")
      let ticket = try AuroraRemovalPlan(disks: disk).ticket(id: UUID())
      let decoded = try JSONDecoder().decode(
        AuroraRemovalTicket.self, from: JSONEncoder().encode(ticket))
      XCTAssertEqual(decoded, ticket)
      XCTAssertEqual(decoded.startupDisk?.title, "Set macOS “Macintosh HD” as the startup disk")
      // The app checks this against the row the person chose to erase.
      XCTAssertEqual(decoded.startupContainerUUID, F.alarmInstall.stub)
    }

    // MARK: Execution

    func testExecutionPreservesApplePartitionsAndGrowsMacOSByUUID() throws {
      let disk = FakeRemovalDisk()
      let original = try disk.snapshot()
      let plan = try AuroraRemovalPlan(disks: disk)
      var journal = [String]()
      try AuroraRemovalExecutor(disks: disk).execute(plan) { journal.append($0) }
      let install = F.convergedInstall
      XCTAssertEqual(
        disk.operations,
        ["container:\(install.stub)", "erase:\(install.esp)"] + install.linux.map { "erase:\($0)" }
          + ["grow:\(F.mac)"])
      let result = try disk.snapshot()
      XCTAssertEqual(result.partitions.first, original.partitions.first)
      XCTAssertEqual(result.partitions.last, original.partitions.last)
      XCTAssertEqual(result.partitions.count, 3)
      XCTAssertEqual(result.partitions[1].size, plan.targetMacOSBytes)
      XCTAssertEqual(journal.last, "complete")
    }

    func testOlderOmarchyMacInstallIsRemovedAndReclaimed() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      let plan = try AuroraRemovalPlan(disks: disk)
      try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in }
      XCTAssertEqual(
        disk.operations,
        [
          "container:\(F.alarmInstall.stub)", "erase:\(F.alarmInstall.esp)",
          "erase:\(F.alarmInstall.linux[0])", "grow:\(F.mac)",
        ])
      XCTAssertEqual(disk.state.partitions.map(\.uuid), [F.isc, F.mac, F.recovery])
      XCTAssertEqual(disk.state.partitions[1].size, 494_384_793_600)
    }

    func testFreeSpaceOnlyOnlyGrowsMacOS() throws {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let plan = try AuroraRemovalPlan(disks: disk)
      var journal = [String]()
      try AuroraRemovalExecutor(disks: disk).execute(plan) { journal.append($0) }
      XCTAssertEqual(disk.operations, ["grow:\(F.mac)"])
      XCTAssertEqual(journal, ["returning-space-to-macos", "complete"])
      XCTAssertEqual(disk.state.partitions[1].size, 494_384_793_600)
    }

    func testFreeSpaceGrowthLimitAtExecutionLeavesNoJournal() throws {
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let plan = try AuroraRemovalPlan(disks: disk)
      disk.limitOverride = 461_584_287_744
      var journal = [String]()
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: disk).execute(plan) { journal.append($0) })
      XCTAssertTrue(journal.isEmpty)
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testChangedFilesOrStartupSinceReviewStopBeforeAnyChange() throws {
      let changes: [(FakeRemovalDisk) -> Void] = [
        { $0.files?.installerLog?.append(Data("\nmore".utf8)) },
        { $0.files?.stubHasLibrary = true },
        { $0.startupState = .nextStartupOverride },
      ]
      for change in changes {
        let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
        let plan = try AuroraRemovalPlan(disks: disk)
        disk.afterPlanning = change
        var journal = [String]()
        XCTAssertThrowsError(
          try AuroraRemovalExecutor(disks: disk).execute(plan) { journal.append($0) })
        XCTAssertTrue(disk.operations.isEmpty)
        XCTAssertTrue(journal.isEmpty)
      }
    }

    func testEveryCommandFailureStopsWithoutReplayingOrGrowing() throws {
      for failure in 1...5 {
        let disk = FakeRemovalDisk(failAt: failure)
        let plan = try AuroraRemovalPlan(disks: disk)
        XCTAssertThrowsError(try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in })
        XCTAssertEqual(disk.operations.count, failure)
        XCTAssertEqual(disk.state.partitions[0].uuid, F.isc)
        XCTAssertEqual(disk.state.partitions.last?.uuid, F.recovery)
        XCTAssertEqual(disk.state.partitions[1].size, plan.macOS.size)
      }
    }

    func testGrowthLimitAfterDeletionStopsBeforeResizing() throws {
      let disk = FakeRemovalDisk(F.alarm(), install: F.alarmInstall)
      let plan = try AuroraRemovalPlan(disks: disk)
      disk.limitOverride = 470_000_000_000
      XCTAssertThrowsError(try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in })
      XCTAssertEqual(disk.operations.count, 3)
      XCTAssertFalse(disk.operations.contains("grow:\(F.mac)"))
    }

    func testJournalFailurePreventsFirstMutation() throws {
      let disk = FakeRemovalDisk()
      let plan = try AuroraRemovalPlan(disks: disk)
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in
          throw RemovalFailure(message: "journal full")
        })
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testChangedMacOSOrRecoveryIdentityStopsBeforeDeletion() throws {
      for index in [0, 1, 6] {
        let disk = FakeRemovalDisk()
        let plan = try AuroraRemovalPlan(disks: disk)
        disk.state.partitions[index].size += 4096
        XCTAssertThrowsError(try AuroraRemovalExecutor(disks: disk).execute(plan) { _ in })
        XCTAssertTrue(disk.operations.isEmpty)
      }
    }

    func testSuccessfulCommandWithoutActualGrowthIsNotSuccess() throws {
      let disk = FakeRemovalDisk(skipGrowth: true)
      let plan = try AuroraRemovalPlan(disks: disk)
      var journal = [String]()
      XCTAssertThrowsError(
        try AuroraRemovalExecutor(disks: disk).execute(plan) { journal.append($0) })
      XCTAssertFalse(journal.contains("complete"))
    }

    func testRenumberedBSDIdentifiersStillMatchUUIDBoundPlan() throws {
      let plan = try AuroraRemovalPlan(disks: FakeRemovalDisk())
      var changed = F.converged()
      changed.partitions = changed.partitions.enumerated().map { index, part in
        RemovalPartition(
          identifier: "disk0s\(index + 20)", uuid: part.uuid, type: part.type, offset: part.offset,
          size: part.size, name: part.name)
      }
      XCTAssertNoThrow(try plan.validate(changed, removed: []))
      XCTAssertEqual(try plan.live(plan.members[0], in: changed).identifier, "disk0s22")
    }

    // MARK: Helper service

    func testServerEnforcesExactPhraseAndSingleUseTicket() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      let server = server(root: root, disk: disk)
      let inspection = try await server.removal(ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      XCTAssertEqual(ticket.kind, .installation)
      XCTAssertEqual(ticket.deletions.count, 4)
      for phrase in [
        "", "delete aurora", "Delete aurora installation and data",
        AuroraRemovalTicket.confirmation + " ", AuroraRemovalTicket.freeSpaceConfirmation,
      ] {
        do {
          _ = try await server.removal(
            ticketID: ticket.id, confirmation: phrase, authorization: authorization())
          XCTFail("Incorrect phrase accepted")
        } catch {}
        XCTAssertTrue(disk.operations.isEmpty)
      }
      let freshReply = try await server.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let fresh = try XCTUnwrap(freshReply.ticket)
      let result = try await server.removal(
        ticketID: fresh.id, confirmation: AuroraRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(
        result.message,
        "“Aurora” and its data have been removed. The freed space is now part of macOS.")
      do {
        _ = try await server.removal(
          ticketID: fresh.id, confirmation: AuroraRemovalTicket.confirmation,
          authorization: authorization())
        XCTFail("Replayed ticket accepted")
      } catch {}
      XCTAssertEqual(disk.operations.count, 5)
    }

    func testSuccessfulRemovalRetiresInstallJournalsSoTheSamePlanRunsAgain() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      let finished = Data(#"{"completion":"awaiting_recovery"}"#.utf8)
      try finished.write(to: journals.appendingPathComponent("abc.jsonl"))
      let service = server(root: root, disk: FakeRemovalDisk())
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(
        result.message,
        "“Aurora” and its data have been removed. The freed space is now part of macOS.")
      XCTAssertFalse(FileManager.default.fileExists(atPath: journals.path))
      let kept = root.appendingPathComponent(
        "retired-execution-journals/\(ticket.id.uuidString)/abc.jsonl")
      XCTAssertEqual(try Data(contentsOf: kept), finished)
    }

    func testRemovalKeepsTheAdministratorProcessAvailable() async throws {
      for (failAt, completed) in [(Int?.none, true), (3, false)] {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let uninstaller = RecordingSelfUninstaller()
        let service = ClosedEngineHelperServer(
          workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: false),
          removalDisks: failAt.map { FakeRemovalDisk(failAt: $0) } ?? FakeRemovalDisk(),
          removalAdminValidator: { _ in }, selfUninstaller: uninstaller)
        let inspection = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        XCTAssertEqual(uninstaller.calls, 0, "inspecting never uninstalls")
        let ticket = try XCTUnwrap(inspection.ticket)
        let result = try await service.removal(
          ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
        XCTAssertEqual(result.completed, completed, result.message)
        XCTAssertEqual(uninstaller.calls, 0, "erasing Linux keeps the installer usable")
      }
    }

    func testCompletedRemovalCanRetireHelperWithoutDeletingJournal() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let uninstaller = RecordingSelfUninstaller()
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: FakeRemovalDisk(),
        removalAdminValidator: { _ in }, selfUninstaller: uninstaller)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed)

      await service.retireAfterCompletion()
      XCTAssertEqual(uninstaller.calls, 1)
      let record = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
      XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
      XCTAssertThrowsError(
        try service.work.beginJob(), "new disk work must wait for helper removal")
      // A retiring helper says so: the app then treats it as gone.
      XCTAssertTrue(service.isRetiring)
      let endpoint = ClosedEngineXPCServiceEndpoint(server: service, version: "28")
      let ping = await withCheckedContinuation { c in endpoint.ping { c.resume(returning: $0) } }
      XCTAssertFalse(ping)
    }

    func testRemovalReplyTriggersHelperRetirement() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let uninstaller = RecordingSelfUninstaller()
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: FakeRemovalDisk(),
        removalAdminValidator: { _ in }, selfUninstaller: uninstaller)
      let endpoint = ClosedEngineXPCServiceEndpoint(server: service, version: "28")
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let response: Data = try await withCheckedThrowingContinuation { continuation in
        endpoint.removal(
          ticket: ticket.id.uuidString, confirmation: ticket.confirmation,
          machineOwner: "test-admin", password: Data("test-password".utf8)
        ) { data, error in
          if let error {
            continuation.resume(throwing: error)
          } else if let data {
            continuation.resume(returning: data)
          } else {
            continuation.resume(throwing: ClosedEngineHelperError.invalidOperation)
          }
        }
      }
      XCTAssertTrue(try JSONDecoder().decode(AuroraRemovalReply.self, from: response).completed)
      for _ in 0..<50 where uninstaller.calls == 0 {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertEqual(uninstaller.calls, 1)
      let record = root.appendingPathComponent("removal-\(ticket.id.uuidString).json")
      XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
    }

    func testCompletedRemovalPreservesJournalAndAcceptsAnotherRequest() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: FakeRemovalDisk(),
        removalAdminValidator: { _ in }, selfUninstaller: RecordingSelfUninstaller())
      let endpoint = ClosedEngineXPCServiceEndpoint(server: service, version: "28")
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let before = await withCheckedContinuation { c in endpoint.ping { c.resume(returning: $0) } }
      XCTAssertTrue(before)

      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)

      XCTAssertFalse(service.isRetiring)
      let journals = try FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil
      ).filter { $0.lastPathComponent.hasPrefix("removal-") }
      let journal =
        try JSONSerialization.jsonObject(with: Data(contentsOf: XCTUnwrap(journals.first)))
        as? [String: Any]
      XCTAssertEqual(journal?["phase"] as? String, "complete")
      let ping = await withCheckedContinuation { c in endpoint.ping { c.resume(returning: $0) } }
      let version = await withCheckedContinuation { c in
        endpoint.helperVersion { c.resume(returning: $0) }
      }
      XCTAssertTrue(ping)
      XCTAssertEqual(version, "28")
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("There is no more Linux installation to erase")
      } catch let error as RemovalFailure {
        XCTAssertTrue(error.message.contains("No Aurora or Asahi installation"), error.message)
      }

    }

    func testHelperErrorCodesKeepTheirValuesAcrossVersions() {
      // XPC carries these as NSError codes between app and helper builds. Swift
      // numbers cases with a value first, then the rest in order; new cases
      // go last so none of these ever changes.
      let codes: [(ClosedEngineHelperError, Int)] = [
        (.unsupportedDevice("x"), 0), (.busy, 1), (.invalidOperation, 2),
        (.invalidMachineOwnerCredentials, 3), (.invalidClientRequirement, 4),
        (.transcriptDeviceMismatch, 5), (.transcriptIncomplete, 6), (.transcriptPlanMismatch, 7),
        (.installConfPlanIncomplete, 8), (.installConfTargetMismatch, 9),
        (.installConfReplay, 10), (.retiring, 11), (.beingReplaced, 12),
      ]
      for (error, code) in codes {
        XCTAssertEqual((error as NSError).code, code, "\(error)")
      }
    }

    func testFailedRemovalKeepsInstallJournals() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let journals = root.appendingPathComponent("execution-journals", isDirectory: true)
      try FileManager.default.createDirectory(at: journals, withIntermediateDirectories: false)
      let service = server(root: root, disk: FakeRemovalDisk(failAt: 3))
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: AuroraRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(FileManager.default.fileExists(atPath: journals.path))
    }

    func testServerFreeSpaceNeedsItsOwnPhraseAndNeverClaimsRemoval() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil)
      let service = server(root: root, disk: disk)
      let firstReply = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let first = try XCTUnwrap(firstReply.ticket)
      XCTAssertEqual(first.kind, .freeSpace)
      do {
        _ = try await service.removal(
          ticketID: first.id, confirmation: AuroraRemovalTicket.confirmation,
          authorization: authorization())
        XCTFail("Deletion phrase accepted for free space")
      } catch {}
      let secondReply = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let second = try XCTUnwrap(secondReply.ticket)
      let result = try await service.removal(
        ticketID: second.id, confirmation: "return free space to macos",
        authorization: authorization())
      XCTAssertTrue(result.completed)
      XCTAssertEqual(result.message, "The free space is now part of macOS.")
      XCTAssertEqual(disk.operations, ["grow:\(F.mac)"])
    }

    func testServerFreeSpaceResizeFailureDoesNotMentionRemoval() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(F.freeSpaceOnly(), install: nil, failAt: 1)
      let service = server(root: root, disk: disk)
      let ticketReply = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(ticketReply.ticket)
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(result.requiresReview)
      XCTAssertTrue(result.message.hasPrefix("macOS couldn’t confirm it took the free space."))
      XCTAssertFalse(result.message.contains("Aurora"))
    }

    func testServerRefusalCarriesTheExactFinding() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let service = server(root: root, disk: FakeRemovalDisk(F.windows(), install: nil))
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Windows layout accepted")
      } catch {
        XCTAssertTrue((error as? RemovalFailure)?.message.contains("“BOOTCAMP”") == true)
      }
    }

    func testCredentialAndAdministratorRejectionPrecedeDeletion() async throws {
      for rejectAdmin in [false, true] {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = FakeRemovalDisk()
        let service = ClosedEngineHelperServer(
          workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
          credentialValidator: RemovalCredentials(reject: !rejectAdmin), removalDisks: disk,
          removalAdminValidator: { _ in
            if rejectAdmin { throw RemovalFailure(message: "not administrator") }
          })
        let inspection = try await service.removal(
          ticketID: nil, confirmation: "", authorization: nil)
        let result = try await service.removal(
          ticketID: XCTUnwrap(inspection.ticket).id,
          confirmation: AuroraRemovalTicket.confirmation, authorization: authorization())
        XCTAssertFalse(result.completed)
        XCTAssertTrue(disk.operations.isEmpty)
      }
    }

    func testServerSetsTheStartupDiskWithTheAccountFromTheSheet() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      disk.startupState = .other("Aurora")
      disk.startupAfterSet = [.success(.macOS)]
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      XCTAssertEqual(ticket.startupDisk?.detail, "Your Mac starts up from “Aurora” now")
      let result = try await service.removal(
        ticketID: ticket.id, confirmation: ticket.confirmation, authorization: authorization())
      XCTAssertTrue(result.completed, result.message)
      XCTAssertEqual(disk.startupPasswords, [Data("test-password".utf8)])
      XCTAssertEqual(disk.operations.count, 5)
    }

    func testServerStartupFailureSaysNothingWasDeletedAndKeepsNoRecord() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      disk.startupState = .other("Aurora")
      disk.startupAfterSet = [
        .failure(RemovalStartupRefusal(reason: "Failed to authenticate owner"))
      ]
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: AuroraRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertFalse(result.requiresReview)
      XCTAssertEqual(
        result.message,
        "macOS didn’t set “Macintosh HD” as the startup disk. It reported: “Failed to authenticate owner”. Nothing was deleted."
      )
      XCTAssertTrue(disk.operations.isEmpty)
      XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
      let next = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
      XCTAssertNotNil(next.ticket, "a refused startup change doesn't block the next review")
    }

    func testInterruptedJournalBlocksNewRequestsAfterHelperRestart() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(failAt: 3)
      let first = server(root: root, disk: disk)
      let inspection = try await first.removal(ticketID: nil, confirmation: "", authorization: nil)
      let result = try await first.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: AuroraRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(result.message.contains("some data in “Aurora” may already be deleted"))
      let restarted = server(root: root, disk: disk)
      do {
        _ = try await restarted.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Interrupted removal was ignored")
      } catch { XCTAssertTrue(error.localizedDescription.contains("earlier removal")) }
    }

    func testCompleteJournalFromEarlierVersionDoesNotBlock() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let old = #"{"plan":{"members":[],"targetMacOSBytes":1},"phase":"complete"}"#
      try Data(old.utf8).write(to: root.appendingPathComponent("removal-\(UUID()).json"))
      let service = server(root: root, disk: FakeRemovalDisk())
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      XCTAssertNotNil(inspection.ticket)
      try Data(#"{"phase":"removing-x"}"#.utf8).write(
        to: root.appendingPathComponent("removal-\(UUID()).json"))
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Interrupted removal was ignored")
      } catch { XCTAssertTrue(error.localizedDescription.contains("earlier removal")) }
    }

    func testResizeFailureReportsDataRemovedWithoutSuccess() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk(failAt: 5)
      let service = server(root: root, disk: disk)
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let result = try await service.removal(
        ticketID: XCTUnwrap(inspection.ticket).id, confirmation: AuroraRemovalTicket.confirmation,
        authorization: authorization())
      XCTAssertFalse(result.completed)
      XCTAssertTrue(result.message.contains("“Aurora” was removed"))
      XCTAssertFalse(result.message.contains("The disk wasn’t changed"))
      let files = try FileManager.default.contentsOfDirectory(
        at: root, includingPropertiesForKeys: nil)
      let data = try Data(contentsOf: XCTUnwrap(files.first))
      let text = String(decoding: data, as: UTF8.self)
      XCTAssertFalse(text.contains("test-password"))
      XCTAssertFalse(text.contains("Test Owner"))
    }

    func testHelperRejectsForeignTicketBeforeAuthenticationOrDeletion() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = FakeRemovalDisk()
      let service = server(root: root, disk: disk)
      _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
      do {
        _ = try await service.removal(
          ticketID: UUID(), confirmation: AuroraRemovalTicket.confirmation,
          authorization: authorization())
        XCTFail("Foreign ticket accepted")
      } catch {}
      XCTAssertTrue(disk.operations.isEmpty)
    }

    func testInstallAndAnotherRemovalAreBlockedWhileRemoving() async throws {
      let root = try temporaryDirectory()
      defer { try? FileManager.default.removeItem(at: root) }
      let disk = BlockingRemovalDisk()
      let service = ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: disk,
        removalAdminValidator: { _ in })
      let inspection = try await service.removal(
        ticketID: nil, confirmation: "", authorization: nil)
      let ticket = try XCTUnwrap(inspection.ticket)
      let auth = try authorization()
      let task = Task {
        try await service.removal(
          ticketID: ticket.id, confirmation: AuroraRemovalTicket.confirmation, authorization: auth)
      }
      let entered = await Task.detached { disk.waitUntilEntered() }.value
      defer { disk.resume.signal() }
      XCTAssertTrue(entered)
      do {
        _ = try await service.removal(ticketID: nil, confirmation: "", authorization: nil)
        XCTFail("Concurrent removal accepted")
      } catch { XCTAssertEqual(error as? ClosedEngineHelperError, .busy) }
      do {
        _ = try await service.submit(packageDirectory: .standardInput, authorization: auth)
        XCTFail("Concurrent install accepted")
      } catch { XCTAssertEqual(error as? ClosedEngineHelperError, .busy) }
      disk.resume.signal()
      let result = try await task.value
      XCTAssertTrue(result.completed)
    }

    func testSystemAccountIsNotAcceptedAsAdministrator() throws {
      XCTAssertThrowsError(
        try requireRemovalAdministrator(
          MachineOwnerAuthorization(username: "nobody", password: Data("unused".utf8))))
    }

    func testPrivateMountPointReturnsCreatedTemporaryDirectory() throws {
      let directory = try MacRemovalDiskOperator.privateMountPoint()
      defer { try? FileManager.default.removeItem(at: directory) }
      let resolved = directory.resolvingSymlinksInPath().path
      let tempRoot = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().path
      XCTAssertTrue(resolved.hasPrefix(tempRoot + "/aurora-removal-"), resolved)
      var isDirectory: ObjCBool = false
      XCTAssertTrue(
        FileManager.default.fileExists(atPath: resolved, isDirectory: &isDirectory)
          && isDirectory.boolValue)
    }

    // MARK: Helpers

    private func assertRefusal(
      _ disk: FakeRemovalDisk, _ message: String, file: StaticString = #filePath,
      line: UInt = #line
    ) {
      XCTAssertThrowsError(try AuroraRemovalPlan(disks: disk), file: file, line: line) { error in
        XCTAssertEqual((error as? RemovalFailure)?.message, message, file: file, line: line)
      }
      XCTAssertTrue(disk.operations.isEmpty, file: file, line: line)
    }

    private func assertRefusalPrefix(
      _ disk: FakeRemovalDisk, _ prefix: String, file: StaticString = #filePath,
      line: UInt = #line
    ) {
      XCTAssertThrowsError(try AuroraRemovalPlan(disks: disk), file: file, line: line) { error in
        let message = (error as? RemovalFailure)?.message ?? "\(error)"
        XCTAssertTrue(message.hasPrefix(prefix), message, file: file, line: line)
        XCTAssertTrue(
          message.hasSuffix("Nothing was changed.")
            || message.hasSuffix("The disk wasn’t changed."),
          message, file: file, line: line)
      }
    }

    private func server(root: URL, disk: FakeRemovalDisk) -> ClosedEngineHelperServer {
      ClosedEngineHelperServer(
        workingDirectory: root, executor: UnusedRemovalHandoffExecutor(),
        credentialValidator: RemovalCredentials(reject: false), removalDisks: disk,
        removalAdminValidator: { _ in })
    }
    private func authorization() throws -> MachineOwnerAuthorization {
      try MachineOwnerAuthorization(username: "test-admin", password: Data("test-password".utf8))
    }
    private func temporaryDirectory() throws -> URL {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(
        "removal-tests-\(UUID())")
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
      return root
    }
  }

  private struct RemovalCredentials: MachineOwnerCredentialValidating {
    let reject: Bool
    func validate(_ authorization: MachineOwnerAuthorization) throws {
      if reject { throw RemovalFailure(message: "password rejected") }
    }
  }
  private struct UnusedRemovalHandoffExecutor: ImportedEngineHandoffExecuting {
    func execute(
      _ package: ImportedEngineHandoffPackage, authorization: MachineOwnerAuthorization,
      operation: EngineHandoffOperation
    ) async throws -> Data {
      XCTFail("Removal must not use the install engine")
      throw RemovalFailure(message: "unexpected install")
    }
  }

  private final class BlockingRemovalDisk: RemovalDiskOperating, @unchecked Sendable {
    let entered = DispatchSemaphore(value: 0)
    let resume = DispatchSemaphore(value: 0)
    private let disk = FakeRemovalDisk()
    func waitUntilEntered() -> Bool { entered.wait(timeout: .now() + 5) == .success }
    func snapshot() throws -> RemovalSnapshot { try disk.snapshot() }
    func evidence(for installation: RemovalInstallation, disk: String) throws -> RemovalEvidence {
      try self.disk.evidence(for: installation, disk: disk)
    }
    func startup(_ snapshot: RemovalSnapshot) throws -> RemovalStartup {
      try disk.startup(snapshot)
    }
    func setMacOSStartup(
      _ snapshot: RemovalSnapshot, nextOnly: Bool, authorization: MachineOwnerAuthorization
    ) throws {
      try disk.setMacOSStartup(snapshot, nextOnly: nextOnly, authorization: authorization)
    }
    func growLimit(_ macOS: RemovalPartition, disk: String) throws -> UInt64 {
      try self.disk.growLimit(macOS, disk: disk)
    }
    func deleteContainer(_ stub: RemovalPartition, disk: String) throws {
      entered.signal()
      guard resume.wait(timeout: .now() + 10) == .success else {
        throw RemovalFailure(message: "test timeout")
      }
      try self.disk.deleteContainer(stub, disk: disk)
    }
    func erasePartition(_ partition: RemovalPartition, disk: String) throws {
      try self.disk.erasePartition(partition, disk: disk)
    }
    func growContainer(_ macOS: RemovalPartition, disk: String) throws {
      try self.disk.growContainer(macOS, disk: disk)
    }
  }

  private final class RecordingSelfUninstaller: HelperSelfUninstalling, @unchecked Sendable {
    let shouldRetire = true
    private let lock = NSLock()
    private var count = 0
    var calls: Int { lock.withLock { count } }
    func uninstallAfterRemoval() { lock.withLock { count += 1 } }
  }
#endif
