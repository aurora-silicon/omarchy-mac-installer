#if os(macOS)
  import Foundation
  import XCTest

  @testable import OmarchyAppleInstallerTrustCore

  final class NativeTargetPartitionerTests: XCTestCase {
    private let planDigest = String(repeating: "b", count: 64)
    private let diskSize: UInt64 = 500_000_000_000
    private let iscOffset: UInt64 = 24_576
    private let iscSize: UInt64 = 524_288_000
    private let macOSOffset: UInt64 = 524_312_576
    private let macOSSize: UInt64 = 490_000_000_000
    private let recoveryOffset: UInt64 = 494_000_000_000
    private let recoverySize: UInt64 = 5_368_709_120
    private let stubSize: UInt64 = 2_500_000_000

    func testAlignmentAndOSPartitionAllocationsMatch1MiBArithmetic() throws {
      XCTAssertEqual(try NativeTargetPartitioner.alignUpTo1MiB(1), 1_048_576)
      XCTAssertEqual(try NativeTargetPartitioner.alignUpTo1MiB(1_048_576), 1_048_576)
      XCTAssertEqual(try NativeTargetPartitioner.alignUpTo1MiB(500_000_000), 500_170_752)
      XCTAssertEqual(try NativeTargetPartitioner.alignUpTo1MiB(1_000_000_000), 1_000_341_504)
      XCTAssertThrowsError(try NativeTargetPartitioner.alignUpTo1MiB(0))
      XCTAssertThrowsError(try NativeTargetPartitioner.alignUpTo1MiB(UInt64.max))

      let plan = TargetPartitionPlan(
        planDigest: planDigest,
        storeIdentifier: "disk0",
        candidateKind: .free(afterIdentifier: "disk0s2"),
        offsetBytes: macOSOffset + 400_000_000_000,
        lengthBytes: 100_000_000_000,
        stubSizeBytes: stubSize,
        osName: "Omarchy"
      )
      let allocations = try NativeTargetPartitioner.computeOSPartitionAllocations(for: plan)
      XCTAssertEqual(allocations.count, 3)
      XCTAssertEqual(allocations[0].spec.role, .efi)
      XCTAssertEqual(allocations[0].allocatedSizeBytes, 500_170_752)
      XCTAssertEqual(allocations[0].fatVolumeLabel, "EFI - Omarc")
      XCTAssertEqual(allocations[1].spec.role, .boot)
      XCTAssertEqual(allocations[1].allocatedSizeBytes, 1_000_341_504)
      XCTAssertNil(allocations[1].fatVolumeLabel)
      XCTAssertEqual(allocations[2].spec.role, .root)
      // Total of EFI + Boot + Root equals plan.lengthBytes - stubSizeBytes exactly.
      let totalOS = allocations.reduce(UInt64(0)) { $0 + $1.allocatedSizeBytes }
      XCTAssertEqual(totalOS, plan.lengthBytes - plan.stubSizeBytes)
    }

    func testFAT32LabelCleaningAndCommandBuildersValidateArguments() throws {
      XCTAssertEqual(
        try TargetPartitionCommandBuilder.cleanedFAT32VolumeLabel(
          partitionName: "EFI",
          osName: "Omarchy"
        ),
        "EFI - Omarc"
      )
      XCTAssertEqual(
        try TargetPartitionCommandBuilder.cleanedFAT32VolumeLabel(
          partitionName: "EFI",
          osName: "Om*r?c/h:y"
        ),
        "EFI - Omrch"
      )
      XCTAssertEqual(
        try TargetPartitionCommandBuilder.resizeContainerArguments(
          partitionIdentifier: "disk0s2",
          newSizeBytes: 390_000_000_000
        ),
        ["apfs", "resizeContainer", "disk0s2", "390000000000"]
      )
      XCTAssertEqual(
        try TargetPartitionCommandBuilder.addPartitionArguments(
          afterIdentifier: "disk0s4",
          filesystem: "%EFI%",
          label: "%noformat%",
          sizeBytes: 500_170_752
        ),
        ["addPartition", "disk0s4", "%EFI%", "%noformat%", "500170752"]
      )
      XCTAssertEqual(
        try TargetPartitionCommandBuilder.formatFAT32Arguments(
          partitionIdentifier: "disk0s5",
          volumeLabel: "EFI - Omarc",
          volumeID: "1234ABCD"
        ),
        ["-F", "32", "-v", "EFI - Omarc", "-I", "1234ABCD", "/dev/rdisk0s5"]
      )
      XCTAssertThrowsError(
        try TargetPartitionCommandBuilder.formatFAT32Arguments(
          partitionIdentifier: "disk0s5",
          volumeLabel: "TOO_LONG_LABEL",
          volumeID: nil
        )
      )
    }

    func testResizeCandidateExecutesBracketedChecksCreatesAllFourPartitionsAndRecordsReceipt()
      throws
    {
      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("partitioner-resize-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let installLength: UInt64 = 100_000_000_000
      let targetOffset = macOSOffset + macOSSize - installLength
      let expectedNewMacOSSize = macOSSize - installLength

      let bootDigest = SHA256Digest(hashing: Data("boot.img".utf8))
      let rootDigest = SHA256Digest(hashing: Data("root.img".utf8))
      let plan = TargetPartitionPlan(
        planDigest: planDigest,
        storeIdentifier: "disk0",
        candidateKind: .resize(
          sourceIdentifier: "disk0s2",
          minimumContainerBytes: 300_000_000_000
        ),
        offsetBytes: targetOffset,
        lengthBytes: installLength,
        stubSizeBytes: stubSize,
        osName: "Omarchy",
        osPartitions: OSPartitionSpec.omarchyDefaultLayout(
          expectedBootSHA256: bootDigest,
          expectedRootSHA256: rootDigest
        )
      )

      let runner = SimulatedDiskRunner(
        diskSize: diskSize,
        initialPartitions: [
          StoragePartition(
            identifier: "disk0s1",
            uuid: "00000001-0000-4000-8000-000000000001",
            contentType: "Apple_APFS_ISC",
            offsetBytes: iscOffset,
            sizeBytes: iscSize
          ),
          StoragePartition(
            identifier: "disk0s2",
            uuid: "00000002-0000-4000-8000-000000000002",
            contentType: "Apple_APFS",
            offsetBytes: macOSOffset,
            sizeBytes: macOSSize
          ),
          StoragePartition(
            identifier: "disk0s3",
            uuid: "00000003-0000-4000-8000-000000000003",
            contentType: "Apple_APFS_Recovery",
            offsetBytes: recoveryOffset,
            sizeBytes: recoverySize
          ),
        ],
        containers: [
          StorageAPFSContainer(
            containerReference: "disk3",
            containerUUID: "AAAAAAAA-0000-4000-8000-000000000001",
            physicalStoreIdentifier: "disk0s2",
            physicalStoreUUID: "00000002-0000-4000-8000-000000000002",
            capacityCeilingBytes: macOSSize,
            capacityFreeBytes: 300_000_000_000,
            volumes: []
          )
        ],
        resizeLimits: APFSResizeLimits(
          minimumPreferredSizeBytes: 250_000_000_000,
          minimumNoGuardSizeBytes: 260_000_000_000,
          currentSizeBytes: macOSSize,
          containerCurrentSizeBytes: macOSSize
        )
      )

      let partitioner = NativeTargetPartitioner(runner: runner)
      let snapshot = try partitioner.preflight(plan: plan)
      let preparedStub = try partitioner.prepareTarget(
        plan: plan,
        preflightSnapshot: snapshot,
        betweenChecks: { runner.recordCustomEvent("betweenChecks") }
      )
      XCTAssertEqual(preparedStub.partition.identifier, "disk0s4")
      XCTAssertEqual(preparedStub.partition.contentType, "Apple_APFS")
      XCTAssertEqual(preparedStub.partition.offsetBytes, targetOffset)
      XCTAssertEqual(preparedStub.partition.sizeBytes, stubSize)

      let receiptURL = tempDir.appendingPathComponent("prewrite.receipt.json")
      let legacyReceiptURL = tempDir.appendingPathComponent("journal.partitions.receipt")
      let layout = try partitioner.createOSPartitionsAndRecordReceipt(
        plan: plan,
        preparedStub: preparedStub,
        receiptURL: receiptURL,
        legacyRemovalReceiptURL: legacyReceiptURL
      )

      XCTAssertEqual(
        layout.allPartitions.map(\.identifier), ["disk0s4", "disk0s5", "disk0s6", "disk0s7"])
      XCTAssertEqual(layout.efi.contentType, "EFI")
      XCTAssertEqual(layout.boot.contentType, "Linux Filesystem")
      XCTAssertEqual(layout.root.contentType, "Linux Filesystem")

      // Verify exact command sequence including bracketed live checks.
      XCTAssertEqual(
        runner.commands,
        [
          "readLiveDiskState(disk0)",
          "readResizeLimits(disk0s2)",
          "betweenChecks",
          "readLiveDiskState(disk0)",
          "readResizeLimits(disk0s2)",
          "resizeAPFSContainer(disk0s2,\(expectedNewMacOSSize))",
          "readLiveDiskState(disk0)",
          "addPartition(disk0s2,apfs,Omarchy,\(stubSize))",
          "readLiveDiskState(disk0)",
          "addPartition(disk0s4,%EFI%,%noformat%,500170752)",
          "readLiveDiskState(disk0)",
          "formatFAT32(disk0s5,EFI - Omarc,nil)",
          "addPartition(disk0s5,%Linux%,%noformat%,1000341504)",
          "readLiveDiskState(disk0)",
          "addPartition(disk0s6,%Linux%,%noformat%,95999487744)",
          "readLiveDiskState(disk0)",
        ]
      )

      // Verify durable receipts persisted cleanly on disk.
      let loaded = try PreWritePartitionReceipt.read(from: receiptURL)
      XCTAssertEqual(loaded, layout.receipt)
      XCTAssertEqual(loaded.partitions[2].expectedSHA256, bootDigest)
      XCTAssertEqual(loaded.partitions[3].expectedSHA256, rootDigest)
      let loadedLegacy = try LegacyAsahiReceiptReader.readLegacyPartitionReceipt(
        at: legacyReceiptURL)
      XCTAssertEqual(loadedLegacy.partitions.count, 4)
      XCTAssertEqual(loadedLegacy.partitions[0].uuid, layout.stub.uuid.uppercased())
    }

    func testFreeSpaceCandidateSkipsResizeContainer() throws {
      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("partitioner-free-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let shrunkMacOSSize: UInt64 = 390_000_000_000
      let freeOffset = macOSOffset + shrunkMacOSSize
      let freeLength: UInt64 = 100_000_000_000
      let plan = TargetPartitionPlan(
        planDigest: planDigest,
        storeIdentifier: "disk0",
        candidateKind: .free(afterIdentifier: "disk0s2"),
        offsetBytes: freeOffset,
        lengthBytes: freeLength,
        stubSizeBytes: stubSize
      )
      let runner = SimulatedDiskRunner(
        diskSize: diskSize,
        initialPartitions: [
          StoragePartition(
            identifier: "disk0s1",
            uuid: "00000001-0000-4000-8000-000000000001",
            contentType: "Apple_APFS_ISC",
            offsetBytes: iscOffset,
            sizeBytes: iscSize
          ),
          StoragePartition(
            identifier: "disk0s2",
            uuid: "00000002-0000-4000-8000-000000000002",
            contentType: "Apple_APFS",
            offsetBytes: macOSOffset,
            sizeBytes: shrunkMacOSSize
          ),
          StoragePartition(
            identifier: "disk0s3",
            uuid: "00000003-0000-4000-8000-000000000003",
            contentType: "Apple_APFS_Recovery",
            offsetBytes: recoveryOffset,
            sizeBytes: recoverySize
          ),
        ],
        containers: [
          StorageAPFSContainer(
            containerReference: "disk3",
            containerUUID: "AAAAAAAA-0000-4000-8000-000000000001",
            physicalStoreIdentifier: "disk0s2",
            physicalStoreUUID: "00000002-0000-4000-8000-000000000002",
            capacityCeilingBytes: shrunkMacOSSize,
            capacityFreeBytes: 200_000_000_000,
            volumes: []
          )
        ],
        resizeLimits: APFSResizeLimits(minimumPreferredSizeBytes: 200_000_000_000)
      )

      let partitioner = NativeTargetPartitioner(runner: runner)
      let snapshot = try partitioner.preflight(plan: plan)
      let stub = try partitioner.prepareTarget(plan: plan, preflightSnapshot: snapshot)
      let layout = try partitioner.createOSPartitionsAndRecordReceipt(
        plan: plan,
        preparedStub: stub,
        receiptURL: tempDir.appendingPathComponent("receipt.json")
      )
      XCTAssertFalse(runner.commands.contains { $0.hasPrefix("resizeAPFSContainer") })
      XCTAssertEqual(layout.allPartitions.count, 4)
    }

    func testLiveNoGuardMinimumAndTrappedContainerAndGeometryDriftRefuseBeforeMutation() throws {
      let installLength: UInt64 = 100_000_000_000
      let targetOffset = macOSOffset + macOSSize - installLength
      let plan = TargetPartitionPlan(
        planDigest: planDigest,
        storeIdentifier: "disk0",
        candidateKind: .resize(
          sourceIdentifier: "disk0s2",
          minimumContainerBytes: 300_000_000_000
        ),
        offsetBytes: targetOffset,
        lengthBytes: installLength,
        stubSizeBytes: stubSize
      )

      // 1. MinimumSizeNoGuard > MinimumSizePreferred blocks resize (requested 390 GB < NoGuard 410 GB)
      let noGuardRunner = makeBaseResizeRunner(
        ceiling: macOSSize,
        limits: APFSResizeLimits(
          minimumPreferredSizeBytes: 300_000_000_000,
          minimumNoGuardSizeBytes: 410_000_000_000,
          currentSizeBytes: macOSSize,
          containerCurrentSizeBytes: macOSSize
        )
      )
      XCTAssertThrowsError(try NativeTargetPartitioner(runner: noGuardRunner).preflight(plan: plan))
      {
        XCTAssertEqual(
          $0 as? TargetPartitioningError,
          .resizeWouldCrossLiveMinimum(
            requestedBytes: 390_000_000_000,
            minimumPreferredBytes: 300_000_000_000,
            minimumNoGuardBytes: 410_000_000_000
          )
        )
      }

      // 2. Trapped APFS container (ceiling < partition size) refuses before any mutation
      let trappedRunner = makeBaseResizeRunner(
        ceiling: macOSSize - 10_000_000_000,
        limits: APFSResizeLimits(minimumPreferredSizeBytes: 250_000_000_000)
      )
      XCTAssertThrowsError(try NativeTargetPartitioner(runner: trappedRunner).preflight(plan: plan))
      {
        XCTAssertEqual(
          $0 as? TargetPartitioningError,
          .trappedAPFSContainer(
            partitionIdentifier: "disk0s2",
            ceilingBytes: macOSSize - 10_000_000_000,
            partitionSizeBytes: macOSSize
          )
        )
      }

      // 3. Geometry drift between preflight and mutation fails closed with zero mutating calls
      let driftRunner = makeBaseResizeRunner(
        ceiling: macOSSize,
        limits: APFSResizeLimits(
          minimumPreferredSizeBytes: 250_000_000_000,
          minimumNoGuardSizeBytes: 260_000_000_000
        )
      )
      let partitioner = NativeTargetPartitioner(runner: driftRunner)
      let snapshot = try partitioner.preflight(plan: plan)
      XCTAssertThrowsError(
        try partitioner.prepareTarget(
          plan: plan,
          preflightSnapshot: snapshot,
          betweenChecks: {
            // Simulate concurrent disk resize shrinking container ceiling mid-check
            driftRunner.shrinkCeilingExternally(by: 4096)
          }
        )
      ) {
        XCTAssertEqual($0 as? TargetPartitioningError, .geometryDriftBeforeMutation)
      }
      XCTAssertFalse(driftRunner.commands.contains { $0.hasPrefix("resizeAPFSContainer") })
      XCTAssertFalse(driftRunner.commands.contains { $0.hasPrefix("addPartition") })
    }

    func testCleanAbortAndPartialFailureReportExactCreatedPartitions() throws {
      let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("partitioner-fail-\(UUID().uuidString)", isDirectory: true)
      try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
      defer { try? FileManager.default.removeItem(at: tempDir) }

      let installLength: UInt64 = 100_000_000_000
      let targetOffset = macOSOffset + macOSSize - installLength
      let plan = TargetPartitionPlan(
        planDigest: planDigest,
        storeIdentifier: "disk0",
        candidateKind: .resize(
          sourceIdentifier: "disk0s2",
          minimumContainerBytes: 300_000_000_000
        ),
        offsetBytes: targetOffset,
        lengthBytes: installLength,
        stubSizeBytes: stubSize
      )

      // Clean abort when betweenChecks fails and prebootMayMutate == false
      let cleanRunner = makeBaseResizeRunner(
        ceiling: macOSSize,
        limits: APFSResizeLimits(minimumPreferredSizeBytes: 250_000_000_000)
      )
      let cleanPartitioner = NativeTargetPartitioner(runner: cleanRunner)
      let snapshot = try cleanPartitioner.preflight(plan: plan)
      XCTAssertThrowsError(
        try cleanPartitioner.prepareTarget(
          plan: plan,
          preflightSnapshot: snapshot,
          prebootMayMutate: false,
          betweenChecks: { throw SimulatedRunnerError.injected("owner check failed") }
        )
      ) { error in
        guard
          case .preMutationCheckFailed(.betweenChecks, _, let cleanAbort) = error
            as? TargetPartitioningError
        else {
          return XCTFail("Expected preMutationCheckFailed, got \(error)")
        }
        XCTAssertTrue(cleanAbort)
      }

      // Partial failure during Boot addPartition reports [stub, efi] and writes NO receipt
      let failRunner = makeBaseResizeRunner(
        ceiling: macOSSize,
        limits: APFSResizeLimits(minimumPreferredSizeBytes: 250_000_000_000),
        failOnAddPartitionCall: 3  // 1=stub, 2=EFI, 3=Boot (fails!)
      )
      let failPartitioner = NativeTargetPartitioner(runner: failRunner)
      let snap2 = try failPartitioner.preflight(plan: plan)
      let stub = try failPartitioner.prepareTarget(plan: plan, preflightSnapshot: snap2)
      let receiptURL = tempDir.appendingPathComponent("should-not-exist.json")
      XCTAssertThrowsError(
        try failPartitioner.createOSPartitionsAndRecordReceipt(
          plan: plan,
          preparedStub: stub,
          receiptURL: receiptURL
        )
      ) { error in
        guard
          case .mutationFailedAfterStart(
            .addOSPartition(let name, _, _), _, let createdSoFar
          ) = error as? TargetPartitioningError
        else {
          return XCTFail("Expected mutationFailedAfterStart, got \(error)")
        }
        XCTAssertEqual(name, "Boot")
        XCTAssertEqual(createdSoFar.map(\.identifier), ["disk0s4", "disk0s5"])
      }
      XCTAssertFalse(FileManager.default.fileExists(atPath: receiptURL.path))
    }

    private func makeBaseResizeRunner(
      ceiling: UInt64,
      limits: APFSResizeLimits,
      failOnAddPartitionCall: Int? = nil
    ) -> SimulatedDiskRunner {
      SimulatedDiskRunner(
        diskSize: diskSize,
        initialPartitions: [
          StoragePartition(
            identifier: "disk0s1",
            uuid: "00000001-0000-4000-8000-000000000001",
            contentType: "Apple_APFS_ISC",
            offsetBytes: iscOffset,
            sizeBytes: iscSize
          ),
          StoragePartition(
            identifier: "disk0s2",
            uuid: "00000002-0000-4000-8000-000000000002",
            contentType: "Apple_APFS",
            offsetBytes: macOSOffset,
            sizeBytes: macOSSize
          ),
          StoragePartition(
            identifier: "disk0s3",
            uuid: "00000003-0000-4000-8000-000000000003",
            contentType: "Apple_APFS_Recovery",
            offsetBytes: recoveryOffset,
            sizeBytes: recoverySize
          ),
        ],
        containers: [
          StorageAPFSContainer(
            containerReference: "disk3",
            containerUUID: "AAAAAAAA-0000-4000-8000-000000000001",
            physicalStoreIdentifier: "disk0s2",
            physicalStoreUUID: "00000002-0000-4000-8000-000000000002",
            capacityCeilingBytes: ceiling,
            capacityFreeBytes: 300_000_000_000,
            volumes: []
          )
        ],
        resizeLimits: limits,
        failOnAddPartitionCall: failOnAddPartitionCall
      )
    }
  }

  private enum SimulatedRunnerError: Error {
    case injected(String)
  }

  private final class SimulatedDiskRunner: TargetPartitionCommandRunning, @unchecked Sendable {
    private let diskSize: UInt64
    private var partitions: [StoragePartition]
    private var containers: [StorageAPFSContainer]
    private var resizeLimits: APFSResizeLimits
    private let failOnAddPartitionCall: Int?
    private var addPartitionCallCount = 0
    private var nextSliceNumber = 4
    private(set) var commands = [String]()

    init(
      diskSize: UInt64,
      initialPartitions: [StoragePartition],
      containers: [StorageAPFSContainer],
      resizeLimits: APFSResizeLimits,
      failOnAddPartitionCall: Int? = nil
    ) {
      self.diskSize = diskSize
      self.partitions = initialPartitions
      self.containers = containers
      self.resizeLimits = resizeLimits
      self.failOnAddPartitionCall = failOnAddPartitionCall
    }

    func recordCustomEvent(_ event: String) {
      commands.append(event)
    }

    func shrinkCeilingExternally(by delta: UInt64) {
      containers = containers.map { c in
        StorageAPFSContainer(
          containerReference: c.containerReference,
          containerUUID: c.containerUUID,
          physicalStoreIdentifier: c.physicalStoreIdentifier,
          physicalStoreUUID: c.physicalStoreUUID,
          capacityCeilingBytes: c.capacityCeilingBytes - delta,
          capacityFreeBytes: c.capacityFreeBytes,
          volumes: c.volumes
        )
      }
    }

    func readLiveDiskState(storeIdentifier: String) throws -> LiveTargetDiskState {
      commands.append("readLiveDiskState(\(storeIdentifier))")
      return LiveTargetDiskState(
        storeIdentifier: storeIdentifier,
        diskSizeBytes: diskSize,
        partitions: partitions,
        containers: containers
      )
    }

    func readResizeLimits(partitionIdentifier: String) throws -> APFSResizeLimits {
      commands.append("readResizeLimits(\(partitionIdentifier))")
      return resizeLimits
    }

    func resizeAPFSContainer(partitionIdentifier: String, newSizeBytes: UInt64) throws {
      commands.append("resizeAPFSContainer(\(partitionIdentifier),\(newSizeBytes))")
      guard let index = partitions.firstIndex(where: { $0.identifier == partitionIdentifier })
      else {
        throw SimulatedRunnerError.injected("missing source")
      }
      let old = partitions[index]
      partitions[index] = StoragePartition(
        identifier: old.identifier,
        uuid: old.uuid,
        contentType: old.contentType,
        offsetBytes: old.offsetBytes,
        sizeBytes: newSizeBytes,
        volumeName: old.volumeName
      )
      containers = containers.map { c in
        guard c.physicalStoreIdentifier == partitionIdentifier else { return c }
        return StorageAPFSContainer(
          containerReference: c.containerReference,
          containerUUID: c.containerUUID,
          physicalStoreIdentifier: c.physicalStoreIdentifier,
          physicalStoreUUID: c.physicalStoreUUID,
          capacityCeilingBytes: newSizeBytes,
          capacityFreeBytes: c.capacityFreeBytes,
          volumes: c.volumes
        )
      }
    }

    func addPartition(
      afterIdentifier: String,
      filesystem: String,
      label: String,
      sizeBytes: UInt64
    ) throws {
      commands.append("addPartition(\(afterIdentifier),\(filesystem),\(label),\(sizeBytes))")
      addPartitionCallCount += 1
      if failOnAddPartitionCall == addPartitionCallCount {
        throw SimulatedRunnerError.injected("diskutil addPartition failed")
      }
      guard let prev = partitions.first(where: { $0.identifier == afterIdentifier }) else {
        throw SimulatedRunnerError.injected("missing predecessor \(afterIdentifier)")
      }
      let slice = nextSliceNumber
      nextSliceNumber += 1
      let id = "disk0s\(slice)"
      let uuid = String(format: "000000%02d-0000-4000-8000-0000000000%02d", slice, slice)
      let contentType: String
      switch filesystem {
      case "apfs": contentType = "Apple_APFS"
      case "%EFI%": contentType = "EFI"
      case "%Linux%": contentType = "Linux Filesystem"
      default: contentType = filesystem
      }
      let created = StoragePartition(
        identifier: id,
        uuid: uuid,
        contentType: contentType,
        offsetBytes: prev.endBytes,
        sizeBytes: sizeBytes,
        volumeName: label == "%noformat%" ? "" : label
      )
      partitions.append(created)
      partitions.sort { $0.offsetBytes < $1.offsetBytes }
    }

    func formatFAT32(
      partitionIdentifier: String,
      volumeLabel: String,
      volumeID: String?
    ) throws {
      commands.append(
        "formatFAT32(\(partitionIdentifier),\(volumeLabel),\(volumeID ?? "nil"))"
      )
    }
  }
#endif
