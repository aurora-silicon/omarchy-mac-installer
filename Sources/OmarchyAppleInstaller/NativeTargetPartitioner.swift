#if os(macOS)
  import Darwin
  import Foundation

  /// Approved candidate kind for `NativeTargetPartitioner`.
  public enum TargetPartitionCandidateKind: Equatable, Sendable {
    case resize(sourceIdentifier: String, minimumContainerBytes: UInt64)
    case free(afterIdentifier: String)
  }

  /// Filesystem formatting instruction for one OS partition created after the
  /// APFS stub.
  public enum OSPartitionFormat: Equatable, Sendable {
    case none
    case fat32(volumeID: String? = nil)
  }

  /// Specification for one partition created inside the approved OS extent
  /// after the APFS stub (exact parity with `.28/osinstall.py` + `omarchy_asahi.py`).
  public struct OSPartitionSpec: Equatable, Sendable {
    public let role: PreWritePartitionRole
    public let name: String
    /// Partition type passed to `diskutil addPartition` as `%\(partitionType)%`
    /// (for example `"EFI"` or `"Linux"`).
    public let partitionType: String
    /// Expected GPT `Content` value reported by `diskutil info -plist` after
    /// creation (for example `"EFI"` or `"Linux Filesystem"`).
    public let expectedContentTypes: Set<String>
    public let sizeBytes: UInt64
    public let expand: Bool
    public let format: OSPartitionFormat
    public let expectedImageSHA256: SHA256Digest?
    public let minimumImageBytes: UInt64?

    public init(
      role: PreWritePartitionRole,
      name: String,
      partitionType: String,
      expectedContentTypes: Set<String>,
      sizeBytes: UInt64,
      expand: Bool = false,
      format: OSPartitionFormat = .none,
      expectedImageSHA256: SHA256Digest? = nil,
      minimumImageBytes: UInt64? = nil
    ) {
      self.role = role
      self.name = name
      self.partitionType = partitionType
      self.expectedContentTypes = expectedContentTypes
      self.sizeBytes = sizeBytes
      self.expand = expand
      self.format = format
      self.expectedImageSHA256 = expectedImageSHA256
      self.minimumImageBytes = minimumImageBytes
    }

    /// Standard Omarchy 3-partition layout after the APFS stub: FAT32 EFI
    /// (`EFI - Omarchy` -> 11-char FAT label `EFI - Omarc` / `EFI - OMARC`),
    /// Linux Boot, and expandable Linux Root.
    public static func omarchyDefaultLayout(
      efiSizeBytes: UInt64 = 500_000_000,
      bootSizeBytes: UInt64 = 1_000_000_000,
      rootMinimumSizeBytes: UInt64 = 12_000_000_000,
      efiVolumeID: String? = nil,
      expectedBootSHA256: SHA256Digest? = nil,
      expectedRootSHA256: SHA256Digest? = nil,
      minimumBootImageBytes: UInt64? = nil,
      minimumRootImageBytes: UInt64? = nil
    ) -> [OSPartitionSpec] {
      [
        OSPartitionSpec(
          role: .efi,
          name: "EFI",
          partitionType: "EFI",
          expectedContentTypes: ["EFI", "EFI System Partition"],
          sizeBytes: efiSizeBytes,
          expand: false,
          format: .fat32(volumeID: efiVolumeID)
        ),
        OSPartitionSpec(
          role: .boot,
          name: "Boot",
          partitionType: "Linux",
          expectedContentTypes: ["Linux Filesystem"],
          sizeBytes: bootSizeBytes,
          expand: false,
          format: .none,
          expectedImageSHA256: expectedBootSHA256,
          minimumImageBytes: minimumBootImageBytes
        ),
        OSPartitionSpec(
          role: .root,
          name: "Root",
          partitionType: "Linux",
          expectedContentTypes: ["Linux Filesystem"],
          sizeBytes: rootMinimumSizeBytes,
          expand: true,
          format: .none,
          expectedImageSHA256: expectedRootSHA256,
          minimumImageBytes: minimumRootImageBytes
        ),
      ]
    }
  }

  /// Approved target-partitioning plan verified before any disk mutation.
  public struct TargetPartitionPlan: Equatable, Sendable {
    public let planDigest: String
    public let storeIdentifier: String
    public let candidateKind: TargetPartitionCandidateKind
    public let offsetBytes: UInt64
    public let lengthBytes: UInt64
    public let stubSizeBytes: UInt64
    public let osName: String
    public let osPartitions: [OSPartitionSpec]

    public init(
      planDigest: String,
      storeIdentifier: String,
      candidateKind: TargetPartitionCandidateKind,
      offsetBytes: UInt64,
      lengthBytes: UInt64,
      stubSizeBytes: UInt64,
      osName: String = "Omarchy",
      osPartitions: [OSPartitionSpec] = OSPartitionSpec.omarchyDefaultLayout()
    ) {
      self.planDigest = planDigest
      self.storeIdentifier = storeIdentifier
      self.candidateKind = candidateKind
      self.offsetBytes = offsetBytes
      self.lengthBytes = lengthBytes
      self.stubSizeBytes = stubSizeBytes
      self.osName = osName
      self.osPartitions = osPartitions
    }
  }

  /// Live snapshot of a target physical disk's partitions and APFS containers.
  public struct LiveTargetDiskState: Equatable, Sendable {
    public let storeIdentifier: String
    public let diskSizeBytes: UInt64
    public let partitions: [StoragePartition]
    public let containers: [StorageAPFSContainer]

    public init(
      storeIdentifier: String,
      diskSizeBytes: UInt64,
      partitions: [StoragePartition],
      containers: [StorageAPFSContainer]
    ) {
      self.storeIdentifier = storeIdentifier
      self.diskSizeBytes = diskSizeBytes
      self.partitions = partitions.sorted { $0.offsetBytes < $1.offsetBytes }
      self.containers = containers
    }

    public func container(forPhysicalStore identifier: String) -> StorageAPFSContainer? {
      containers.first { $0.physicalStoreIdentifier == identifier }
    }

    public var usableGPTRange: (start: UInt64, end: UInt64)? {
      let header = StorageTopology.gptHeaderReserveBytes
      let backup = StorageTopology.gptBackupReserveBytes
      guard diskSizeBytes > header + backup else { return nil }
      let rawEnd = diskSizeBytes - backup
      let alignedEnd = rawEnd - (rawEnd % StorageTopology.gptUsableEndAlignmentBytes)
      guard alignedEnd > header else { return nil }
      return (header, alignedEnd)
    }

    /// Ordered partitions interleaved with synthesized free-space segments
    /// larger than `StorageTopology.freeSpaceThresholdBytes` (16 MiB), matching
    /// upstream `DiskUtil.get_partitions`.
    public var diskSegments: [StorageDiskSegment] {
      guard let range = usableGPTRange else {
        return partitions.map { .partition($0) }
      }
      var segments = [StorageDiskSegment]()
      var cursor = range.start
      var previousIdentifier = storeIdentifier
      for partition in partitions {
        if partition.offsetBytes > cursor,
          partition.offsetBytes - cursor > StorageTopology.freeSpaceThresholdBytes
        {
          segments.append(
            .freeSpace(
              afterIdentifier: previousIdentifier,
              offsetBytes: cursor,
              sizeBytes: partition.offsetBytes - cursor
            )
          )
        }
        segments.append(.partition(partition))
        previousIdentifier = partition.identifier
        let end = partition.offsetBytes.addingReportingOverflow(partition.sizeBytes)
        if !end.overflow, end.partialValue > cursor {
          cursor = end.partialValue
        }
      }
      if range.end > cursor,
        range.end - cursor > StorageTopology.freeSpaceThresholdBytes
      {
        segments.append(
          .freeSpace(
            afterIdentifier: previousIdentifier,
            offsetBytes: cursor,
            sizeBytes: range.end - cursor
          )
        )
      }
      return segments
    }
  }

  /// Immutable pre-mutation disk snapshot used to bracket intermediate checks
  /// (such as Preboot inspection) and detect geometry drift before any write.
  public struct TargetPartitionSnapshot: Equatable, Sendable {
    public struct Row: Equatable, Sendable {
      public let identifier: String
      public let isFree: Bool
      public let contentType: String?
      public let offsetBytes: UInt64
      public let sizeBytes: UInt64
      public let partitionUUID: String?
      public let containerUUID: String?
      public let capacityCeilingBytes: UInt64?
    }

    public let planDigest: String
    public let rows: [Row]

    public init(planDigest: String, state: LiveTargetDiskState) {
      self.planDigest = planDigest
      self.rows = state.diskSegments.map { segment in
        switch segment {
        case .freeSpace(let after, let offset, let size):
          return Row(
            identifier: after,
            isFree: true,
            contentType: nil,
            offsetBytes: offset,
            sizeBytes: size,
            partitionUUID: nil,
            containerUUID: nil,
            capacityCeilingBytes: nil
          )
        case .partition(let part):
          let container = state.container(forPhysicalStore: part.identifier)
          let normalizedPartUUID = NativeRawPartitionWriter.canonicalUUID(
            part.uuid,
            uppercase: true
          )
          let normalizedContainerUUID = container.flatMap {
            NativeRawPartitionWriter.canonicalUUID($0.containerUUID, uppercase: true)
          }
          return Row(
            identifier: part.identifier,
            isFree: false,
            contentType: part.contentType,
            offsetBytes: part.offsetBytes,
            sizeBytes: part.sizeBytes,
            partitionUUID: normalizedPartUUID,
            containerUUID: normalizedContainerUUID,
            capacityCeilingBytes: container?.capacityCeilingBytes
          )
        }
      }
    }
  }

  /// Exact 1 MiB-aligned allocation computed for one OS partition.
  public struct PlannedOSPartitionAllocation: Equatable, Sendable {
    public let spec: OSPartitionSpec
    public let allocatedSizeBytes: UInt64
    public let fatVolumeLabel: String?

    public init(
      spec: OSPartitionSpec,
      allocatedSizeBytes: UInt64,
      fatVolumeLabel: String?
    ) {
      self.spec = spec
      self.allocatedSizeBytes = allocatedSizeBytes
      self.fatVolumeLabel = fatVolumeLabel
    }
  }

  /// Result of `NativeTargetPartitioner.prepareTarget`.
  public struct PreparedStubTarget: Equatable, Sendable {
    public let planDigest: String
    public let partition: StoragePartition
    public let targetEvidenceJSON: Data

    public init(planDigest: String, partition: StoragePartition, targetEvidenceJSON: Data) {
      self.planDigest = planDigest
      self.partition = partition
      self.targetEvidenceJSON = targetEvidenceJSON
    }
  }

  /// Complete partitioned target layout with its durable pre-write receipt
  /// persisted BEFORE any image population.
  public struct PartitionedTargetLayout: Equatable, Sendable {
    public let stub: StoragePartition
    public let efi: StoragePartition
    public let boot: StoragePartition
    public let root: StoragePartition
    public let receipt: PreWritePartitionReceipt

    public var allPartitions: [StoragePartition] {
      [stub, efi, boot, root]
    }
  }

  /// Mutating stage at which `diskutil` / `newfs_msdos` / receipt persistence failed.
  public enum TargetMutationStage: Equatable, Sendable {
    case preflight
    case betweenChecks
    case resizeContainer(partitionIdentifier: String, newSizeBytes: UInt64)
    case addStubPartition(afterIdentifier: String, sizeBytes: UInt64)
    case addOSPartition(name: String, afterIdentifier: String, sizeBytes: UInt64)
    case formatFAT32(partitionIdentifier: String, volumeLabel: String)
    case recordPreWriteReceipt
  }

  /// Diagnostic and safety errors from `NativeTargetPartitioner`.
  public enum TargetPartitioningError: Error, Equatable, Sendable {
    case invalidPlan(String)
    case approvedExtentTooSmall(available: UInt64, required: UInt64)
    case missingAPFSContainer(partitionIdentifier: String)
    case invalidAPFSContainerUUID(partitionIdentifier: String)
    case trappedAPFSContainer(
      partitionIdentifier: String,
      ceilingBytes: UInt64,
      partitionSizeBytes: UInt64
    )
    case sourcePartitionMissingOrAmbiguous(identifier: String)
    case approvedSourceGeometryChanged(
      sourceIdentifier: String,
      expectedOffset: UInt64,
      actualOffset: UInt64
    )
    case freeExtentMissingOrAmbiguous(offsetBytes: UInt64, requiredLengthBytes: UInt64)
    case resizeLimitsUnavailable(partitionIdentifier: String)
    case resizeContainerSizeDrift(
      partitionIdentifier: String,
      expectedSizeBytes: UInt64,
      reportedSizeBytes: UInt64
    )
    case resizeWouldCrossPlanMinimum(requestedBytes: UInt64, planMinimumBytes: UInt64)
    case resizeWouldCrossLiveMinimum(
      requestedBytes: UInt64,
      minimumPreferredBytes: UInt64,
      minimumNoGuardBytes: UInt64?
    )
    case geometryDriftBeforeMutation
    case preparedStubVerificationFailed(String)
    case createdPartitionVerificationFailed(name: String, reason: String)
    case preMutationCheckFailed(
      stage: TargetMutationStage,
      detail: String,
      cleanAbort: Bool
    )
    case mutationFailedAfterStart(
      stage: TargetMutationStage,
      detail: String,
      createdPartitionsSoFar: [StoragePartition]
    )
  }

  /// Injectable command runner for `NativeTargetPartitioner` so all unit tests
  /// run deterministically without mutating any real disk.
  public protocol TargetPartitionCommandRunning: Sendable {
    func readLiveDiskState(storeIdentifier: String) throws -> LiveTargetDiskState
    func readResizeLimits(partitionIdentifier: String) throws -> APFSResizeLimits
    func resizeAPFSContainer(partitionIdentifier: String, newSizeBytes: UInt64) throws
    func addPartition(
      afterIdentifier: String,
      filesystem: String,
      label: String,
      sizeBytes: UInt64
    ) throws
    func formatFAT32(
      partitionIdentifier: String,
      volumeLabel: String,
      volumeID: String?
    ) throws
  }

  /// Pure command-argument builder for `diskutil` and `newfs_msdos` mutations,
  /// ensuring safe validated arguments and exact parity with upstream
  /// `.28/diskutil.py` + `.28/osinstall.py`.
  public enum TargetPartitionCommandBuilder {
    public static func resizeContainerArguments(
      partitionIdentifier: String,
      newSizeBytes: UInt64
    ) throws -> [String] {
      guard NativeRawPartitionWriter.isValidPartitionIdentifier(partitionIdentifier),
        newSizeBytes > 0
      else {
        throw TargetPartitioningError.invalidPlan("invalid resizeContainer arguments")
      }
      return ["apfs", "resizeContainer", partitionIdentifier, String(newSizeBytes)]
    }

    public static func addPartitionArguments(
      afterIdentifier: String,
      filesystem: String,
      label: String,
      sizeBytes: UInt64
    ) throws -> [String] {
      guard isValidPartitionOrWholeDiskIdentifier(afterIdentifier),
        !filesystem.isEmpty,
        !label.isEmpty,
        sizeBytes > 0
      else {
        throw TargetPartitioningError.invalidPlan("invalid addPartition arguments")
      }
      return ["addPartition", afterIdentifier, filesystem, label, String(sizeBytes)]
    }

    public static func formatFAT32Arguments(
      partitionIdentifier: String,
      volumeLabel: String,
      volumeID: String?
    ) throws -> [String] {
      guard NativeRawPartitionWriter.isValidPartitionIdentifier(partitionIdentifier),
        !volumeLabel.isEmpty,
        volumeLabel.utf8.count <= 11
      else {
        throw TargetPartitioningError.invalidPlan("invalid newfs_msdos arguments")
      }
      var args = ["-F", "32", "-v", volumeLabel]
      if let volumeID {
        guard volumeID.range(of: #"^[0-9A-Fa-f]{1,8}$"#, options: .regularExpression) != nil else {
          throw TargetPartitioningError.invalidPlan("invalid FAT32 volume_id")
        }
        args.append(contentsOf: ["-I", volumeID])
      }
      args.append("/dev/r\(partitionIdentifier)")
      return args
    }

    /// Cleans a FAT32 volume label with exact parity to `.28/osinstall.py:97-101`:
    /// strips forbidden FAT characters, applies NFKD ASCII normalization, and
    /// truncates to 11 ASCII characters.
    public static func cleanedFAT32VolumeLabel(partitionName: String, osName: String) throws
      -> String
    {
      let raw = "\(partitionName) - \(osName)"
      let forbidden = Set<Character>("*?/\\|,;:+=<>[]\"")
      let filtered = String(raw.filter { !forbidden.contains($0) })
      let normalized = filtered.decomposedStringWithCompatibilityMapping
      let ascii = String(normalized.unicodeScalars.filter(\.isASCII).map(Character.init))
      let truncated = String(ascii.prefix(11))
      guard !truncated.trimmingCharacters(in: .whitespaces).isEmpty else {
        throw TargetPartitioningError.invalidPlan("empty FAT32 volume label")
      }
      return truncated
    }

    static func isValidPartitionOrWholeDiskIdentifier(_ identifier: String) -> Bool {
      identifier.range(of: #"^disk[0-9]+(s[0-9]+)?$"#, options: .regularExpression) != nil
    }
  }

  /// Native Swift port of `omarchy_asahi.py`'s `preflight_stage` /
  /// `prepare_target` + `.28/osinstall.py`'s `partition_disk`, enforcing live
  /// bracketed `MinimumSizePreferred` + `MinimumSizeNoGuard` checks, container
  /// consistency, exact 1 MiB partition alignment, and atomic pre-write receipt
  /// persistence before any image write.
  public struct NativeTargetPartitioner: Sendable {
    public static let partitionAlignmentBytes: UInt64 = 1024 * 1024
    public static let stubToleranceLowerRatio = 0.95
    public static let stubToleranceUpperRatio = 1.05

    private static let storePattern = #"^disk[0-9]+$"#

    private let runner: any TargetPartitionCommandRunning

    public init(runner: any TargetPartitionCommandRunning) {
      self.runner = runner
    }

    /// Aligns `value` upward to `partitionAlignmentBytes` (1 MiB) with overflow
    /// protection (`OSInstaller.align` in `.28/osinstall.py:41-42`).
    public static func alignUpTo1MiB(_ value: UInt64) throws -> UInt64 {
      guard value > 0 else {
        throw TargetPartitioningError.invalidPlan("partition size must be positive")
      }
      let (added, overflow) = value.addingReportingOverflow(partitionAlignmentBytes - 1)
      guard !overflow else {
        throw TargetPartitioningError.invalidPlan("partition size overflows alignment")
      }
      return (added / partitionAlignmentBytes) * partitionAlignmentBytes
    }

    /// Computes exact 1 MiB-aligned OS partition allocations for `plan`,
    /// validating extent bounds, single expandable partition, and FAT labels.
    public static func computeOSPartitionAllocations(
      for plan: TargetPartitionPlan
    ) throws -> [PlannedOSPartitionAllocation] {
      try validatePlanBasics(plan)
      guard plan.osPartitions.count == 3,
        plan.osPartitions.map(\.role) == [.efi, .boot, .root]
      else {
        throw TargetPartitioningError.invalidPlan(
          "OS partition layout must contain EFI, Boot, and Root in order"
        )
      }
      let expandCount = plan.osPartitions.filter(\.expand).count
      guard expandCount <= 1 else {
        throw TargetPartitioningError.invalidPlan("at most one OS partition may expand")
      }

      var alignedSizes = [UInt64]()
      var minimumOSBytes: UInt64 = 0
      for spec in plan.osPartitions {
        let aligned = try alignUpTo1MiB(spec.sizeBytes)
        let (sum, overflow) = minimumOSBytes.addingReportingOverflow(aligned)
        guard !overflow else {
          throw TargetPartitioningError.invalidPlan("OS partition sizes overflow")
        }
        minimumOSBytes = sum
        alignedSizes.append(aligned)
      }

      let (minimumTotalBytes, totalOverflow) = plan.stubSizeBytes.addingReportingOverflow(
        minimumOSBytes
      )
      guard !totalOverflow else {
        throw TargetPartitioningError.invalidPlan("stub + OS sizes overflow")
      }
      guard plan.lengthBytes >= minimumTotalBytes else {
        throw TargetPartitioningError.approvedExtentTooSmall(
          available: plan.lengthBytes,
          required: minimumTotalBytes
        )
      }

      let osTotalBytes = plan.lengthBytes - plan.stubSizeBytes
      let expandBytes = osTotalBytes - minimumOSBytes

      return try zip(plan.osPartitions, alignedSizes).map { spec, aligned in
        let allocated: UInt64
        if spec.expand {
          let (expanded, overflow) = aligned.addingReportingOverflow(expandBytes)
          guard !overflow else {
            throw TargetPartitioningError.invalidPlan("expanded partition size overflow")
          }
          allocated = expanded
        } else {
          allocated = aligned
        }
        let fatLabel: String?
        switch spec.format {
        case .fat32:
          fatLabel = try TargetPartitionCommandBuilder.cleanedFAT32VolumeLabel(
            partitionName: spec.name,
            osName: plan.osName
          )
        case .none:
          fatLabel = nil
        }
        return PlannedOSPartitionAllocation(
          spec: spec,
          allocatedSizeBytes: allocated,
          fatVolumeLabel: fatLabel
        )
      }
    }

    /// Strictly read-only preflight before recording mutation intent
    /// (`AsahiStage1Adapter.preflight_stage`). Returns an immutable disk
    /// snapshot used to detect drift across intermediate checks.
    public func preflight(plan: TargetPartitionPlan) throws -> TargetPartitionSnapshot {
      _ = try Self.computeOSPartitionAllocations(for: plan)
      let state = try runner.readLiveDiskState(storeIdentifier: plan.storeIdentifier)
      try verifyAllAPFSContainersConsistent(in: state)
      switch plan.candidateKind {
      case .resize(let sourceIdentifier, let minimumContainerBytes):
        _ = try verifyResizeCandidate(
          sourceIdentifier: sourceIdentifier,
          minimumContainerBytes: minimumContainerBytes,
          plan: plan,
          in: state
        )
      case .free:
        _ = try locateApprovedFreeExtent(plan: plan, in: state)
      }
      return TargetPartitionSnapshot(planDigest: plan.planDigest, state: state)
    }

    /// Runs the second bracketed check (after optional `betweenChecks`, e.g.,
    /// Preboot verification), verifies zero geometry drift, re-checks live
    /// `MinimumSizePreferred` + `MinimumSizeNoGuard`, then executes
    /// `resizeContainer` (if `.resize`) and `addPartition` for the APFS stub.
    public func prepareTarget(
      plan: TargetPartitionPlan,
      preflightSnapshot: TargetPartitionSnapshot? = nil,
      prebootMayMutate: Bool = false,
      betweenChecks: (() throws -> Void)? = nil
    ) throws -> PreparedStubTarget {
      _ = try Self.computeOSPartitionAllocations(for: plan)
      var mutationAttempted = false

      if let betweenChecks {
        do {
          try betweenChecks()
        } catch {
          let cleanAbort = evaluateCleanAbort(
            plan: plan,
            preflightSnapshot: preflightSnapshot,
            prebootMayMutate: prebootMayMutate,
            mutationAttempted: mutationAttempted
          )
          throw TargetPartitioningError.preMutationCheckFailed(
            stage: .betweenChecks,
            detail: String(describing: error),
            cleanAbort: cleanAbort
          )
        }
      }

      var state = try runner.readLiveDiskState(storeIdentifier: plan.storeIdentifier)
      if let preflightSnapshot {
        let currentSnapshot = TargetPartitionSnapshot(planDigest: plan.planDigest, state: state)
        guard preflightSnapshot.planDigest == plan.planDigest,
          currentSnapshot == preflightSnapshot
        else {
          throw TargetPartitioningError.geometryDriftBeforeMutation
        }
      }
      try verifyAllAPFSContainersConsistent(in: state)

      if case .resize(let sourceIdentifier, let minimumContainerBytes) = plan.candidateKind {
        let (source, newSize) = try verifyResizeCandidate(
          sourceIdentifier: sourceIdentifier,
          minimumContainerBytes: minimumContainerBytes,
          plan: plan,
          in: state
        )
        mutationAttempted = true
        do {
          try runner.resizeAPFSContainer(
            partitionIdentifier: source.identifier,
            newSizeBytes: newSize
          )
        } catch {
          throw TargetPartitioningError.mutationFailedAfterStart(
            stage: .resizeContainer(partitionIdentifier: source.identifier, newSizeBytes: newSize),
            detail: String(describing: error),
            createdPartitionsSoFar: []
          )
        }
        state = try runner.readLiveDiskState(storeIdentifier: plan.storeIdentifier)
      }

      let freeExtent: (afterIdentifier: String, offsetBytes: UInt64, sizeBytes: UInt64)
      do {
        freeExtent = try locateApprovedFreeExtent(plan: plan, in: state)
      } catch let error as TargetPartitioningError {
        if mutationAttempted {
          throw TargetPartitioningError.mutationFailedAfterStart(
            stage: .addStubPartition(afterIdentifier: "", sizeBytes: plan.stubSizeBytes),
            detail: String(describing: error),
            createdPartitionsSoFar: []
          )
        }
        throw error
      }

      mutationAttempted = true
      do {
        try runner.addPartition(
          afterIdentifier: freeExtent.afterIdentifier,
          filesystem: "apfs",
          label: plan.osName,
          sizeBytes: plan.stubSizeBytes
        )
      } catch {
        throw TargetPartitioningError.mutationFailedAfterStart(
          stage: .addStubPartition(
            afterIdentifier: freeExtent.afterIdentifier,
            sizeBytes: plan.stubSizeBytes
          ),
          detail: String(describing: error),
          createdPartitionsSoFar: []
        )
      }

      let afterStubState = try runner.readLiveDiskState(storeIdentifier: plan.storeIdentifier)
      let stubPartition = try locateAndVerifyCreatedStub(
        afterIdentifier: freeExtent.afterIdentifier,
        plan: plan,
        in: afterStubState
      )
      let evidence = try Self.encodeTargetEvidence(planDigest: plan.planDigest, stub: stubPartition)
      return PreparedStubTarget(
        planDigest: plan.planDigest,
        partition: stubPartition,
        targetEvidenceJSON: evidence
      )
    }

    /// Creates EFI (`EFI - Omarc` FAT32), Linux Boot, and Linux Root partitions
    /// immediately after `preparedStub`, and atomically writes + `fsync`s the
    /// durable `PreWritePartitionReceipt` (and optional legacy removal receipt)
    /// BEFORE any image population may begin.
    public func createOSPartitionsAndRecordReceipt(
      plan: TargetPartitionPlan,
      preparedStub: PreparedStubTarget,
      receiptURL: URL,
      legacyRemovalReceiptURL: URL? = nil
    ) throws -> PartitionedTargetLayout {
      let allocations = try Self.computeOSPartitionAllocations(for: plan)
      guard preparedStub.planDigest == plan.planDigest,
        preparedStub.partition.offsetBytes == plan.offsetBytes
      else {
        throw TargetPartitioningError.preparedStubVerificationFailed(
          "prepared stub does not match approved plan"
        )
      }
      let planEnd = plan.offsetBytes + plan.lengthBytes

      var created = [StoragePartition]()
      var seenUUIDs: Set<String> = [
        NativeRawPartitionWriter.canonicalUUID(preparedStub.partition.uuid, uppercase: true)
          ?? preparedStub.partition.uuid.uppercased()
      ]
      var previousPartition = preparedStub.partition

      for allocation in allocations {
        let spec = allocation.spec
        let filesystem = "%\(spec.partitionType)%"
        do {
          try runner.addPartition(
            afterIdentifier: previousPartition.identifier,
            filesystem: filesystem,
            label: "%noformat%",
            sizeBytes: allocation.allocatedSizeBytes
          )
        } catch {
          throw TargetPartitioningError.mutationFailedAfterStart(
            stage: .addOSPartition(
              name: spec.name,
              afterIdentifier: previousPartition.identifier,
              sizeBytes: allocation.allocatedSizeBytes
            ),
            detail: String(describing: error),
            createdPartitionsSoFar: [preparedStub.partition] + created
          )
        }

        let state = try runner.readLiveDiskState(storeIdentifier: plan.storeIdentifier)
        let newPartition: StoragePartition
        do {
          newPartition = try locateAndVerifyCreatedOSPartition(
            spec: spec,
            after: previousPartition,
            planEndBytes: planEnd,
            seenUUIDs: seenUUIDs,
            in: state
          )
        } catch let error as TargetPartitioningError {
          throw TargetPartitioningError.mutationFailedAfterStart(
            stage: .addOSPartition(
              name: spec.name,
              afterIdentifier: previousPartition.identifier,
              sizeBytes: allocation.allocatedSizeBytes
            ),
            detail: String(describing: error),
            createdPartitionsSoFar: [preparedStub.partition] + created
          )
        }

        if let uuid = NativeRawPartitionWriter.canonicalUUID(newPartition.uuid, uppercase: true) {
          seenUUIDs.insert(uuid)
        }
        created.append(newPartition)

        if case .fat32(let volumeID) = spec.format {
          guard let label = allocation.fatVolumeLabel else {
            throw TargetPartitioningError.invalidPlan("missing FAT32 volume label")
          }
          do {
            try runner.formatFAT32(
              partitionIdentifier: newPartition.identifier,
              volumeLabel: label,
              volumeID: volumeID
            )
          } catch {
            throw TargetPartitioningError.mutationFailedAfterStart(
              stage: .formatFAT32(
                partitionIdentifier: newPartition.identifier,
                volumeLabel: label
              ),
              detail: String(describing: error),
              createdPartitionsSoFar: [preparedStub.partition] + created
            )
          }
        }

        previousPartition = newPartition
      }

      guard created.count == 3 else {
        throw TargetPartitioningError.createdPartitionVerificationFailed(
          name: "OS",
          reason: "expected 3 OS partitions"
        )
      }
      let efi = created[0]
      let boot = created[1]
      let root = created[2]

      let records: [PreWritePartitionRecord] = [
        PreWritePartitionRecord(
          role: .stub,
          partitionIdentifier: preparedStub.partition.identifier,
          uuid: preparedStub.partition.uuid,
          offsetBytes: preparedStub.partition.offsetBytes,
          sizeBytes: preparedStub.partition.sizeBytes
        ),
        PreWritePartitionRecord(
          role: .efi,
          partitionIdentifier: efi.identifier,
          uuid: efi.uuid,
          offsetBytes: efi.offsetBytes,
          sizeBytes: efi.sizeBytes,
          expectedSHA256: allocations[0].spec.expectedImageSHA256
        ),
        PreWritePartitionRecord(
          role: .boot,
          partitionIdentifier: boot.identifier,
          uuid: boot.uuid,
          offsetBytes: boot.offsetBytes,
          sizeBytes: boot.sizeBytes,
          expectedSHA256: allocations[1].spec.expectedImageSHA256
        ),
        PreWritePartitionRecord(
          role: .root,
          partitionIdentifier: root.identifier,
          uuid: root.uuid,
          offsetBytes: root.offsetBytes,
          sizeBytes: root.sizeBytes,
          expectedSHA256: allocations[2].spec.expectedImageSHA256
        ),
      ]
      let receipt = PreWritePartitionReceipt(
        planDigest: plan.planDigest,
        partitions: records
      )
      do {
        try receipt.validate(planOffset: plan.offsetBytes, planLength: plan.lengthBytes)
        try receipt.writeAtomically(to: receiptURL, legacyRemovalFormat: false)
        if let legacyRemovalReceiptURL {
          try receipt.writeAtomically(to: legacyRemovalReceiptURL, legacyRemovalFormat: true)
        }
      } catch {
        throw TargetPartitioningError.mutationFailedAfterStart(
          stage: .recordPreWriteReceipt,
          detail: String(describing: error),
          createdPartitionsSoFar: [preparedStub.partition] + created
        )
      }

      return PartitionedTargetLayout(
        stub: preparedStub.partition,
        efi: efi,
        boot: boot,
        root: root,
        receipt: receipt
      )
    }

    // MARK: - Validation Helpers

    private static func validatePlanBasics(_ plan: TargetPartitionPlan) throws {
      guard SHA256Digest(hexadecimal: plan.planDigest) != nil else {
        throw TargetPartitioningError.invalidPlan("invalid plan_digest")
      }
      guard plan.storeIdentifier.range(of: storePattern, options: .regularExpression) != nil else {
        throw TargetPartitioningError.invalidPlan("invalid store identifier")
      }
      guard plan.lengthBytes > 0,
        plan.stubSizeBytes > 0,
        plan.offsetBytes.addingReportingOverflow(plan.lengthBytes).overflow == false
      else {
        throw TargetPartitioningError.invalidPlan("invalid target extent or stub size")
      }
      guard !plan.osName.isEmpty, plan.osName.count <= 80, !plan.osName.contains("/") else {
        throw TargetPartitioningError.invalidPlan("invalid OS name")
      }
      if case .resize(let sourceIdentifier, let minimumContainerBytes) = plan.candidateKind {
        guard NativeRawPartitionWriter.isValidPartitionIdentifier(sourceIdentifier),
          sourceIdentifier.hasPrefix(plan.storeIdentifier + "s"),
          minimumContainerBytes > 0
        else {
          throw TargetPartitioningError.invalidPlan("invalid resize source candidate")
        }
      } else if case .free(let afterIdentifier) = plan.candidateKind {
        guard TargetPartitionCommandBuilder.isValidPartitionOrWholeDiskIdentifier(afterIdentifier),
          afterIdentifier == plan.storeIdentifier
            || afterIdentifier.hasPrefix(plan.storeIdentifier + "s")
        else {
          throw TargetPartitioningError.invalidPlan("invalid free-space predecessor identifier")
        }
      }
    }

    private func verifyAllAPFSContainersConsistent(in state: LiveTargetDiskState) throws {
      for partition in state.partitions where partition.contentType == "Apple_APFS" {
        try verifyContainerCapacity(for: partition, in: state)
      }
    }

    private func verifyContainerCapacity(
      for partition: StoragePartition,
      in state: LiveTargetDiskState
    ) throws {
      guard let container = state.container(forPhysicalStore: partition.identifier) else {
        throw TargetPartitioningError.missingAPFSContainer(
          partitionIdentifier: partition.identifier
        )
      }
      guard NativeRawPartitionWriter.canonicalUUID(container.containerUUID, uppercase: true) != nil
      else {
        throw TargetPartitioningError.invalidAPFSContainerUUID(
          partitionIdentifier: partition.identifier
        )
      }
      guard container.capacityCeilingBytes == partition.sizeBytes else {
        throw TargetPartitioningError.trappedAPFSContainer(
          partitionIdentifier: partition.identifier,
          ceilingBytes: container.capacityCeilingBytes,
          partitionSizeBytes: partition.sizeBytes
        )
      }
    }

    private func verifyResizeCandidate(
      sourceIdentifier: String,
      minimumContainerBytes: UInt64,
      plan: TargetPartitionPlan,
      in state: LiveTargetDiskState
    ) throws -> (source: StoragePartition, newSizeBytes: UInt64) {
      let matches = state.partitions.filter { $0.identifier == sourceIdentifier }
      guard matches.count == 1, let source = matches.first else {
        throw TargetPartitioningError.sourcePartitionMissingOrAmbiguous(
          identifier: sourceIdentifier
        )
      }
      try verifyContainerCapacity(for: source, in: state)
      let (sourceEnd, overflow) = source.offsetBytes.addingReportingOverflow(source.sizeBytes)
      guard !overflow, source.sizeBytes >= plan.lengthBytes else {
        throw TargetPartitioningError.approvedSourceGeometryChanged(
          sourceIdentifier: source.identifier,
          expectedOffset: plan.offsetBytes,
          actualOffset: source.offsetBytes
        )
      }
      let derivedOffset = sourceEnd - plan.lengthBytes
      guard derivedOffset == plan.offsetBytes else {
        throw TargetPartitioningError.approvedSourceGeometryChanged(
          sourceIdentifier: source.identifier,
          expectedOffset: plan.offsetBytes,
          actualOffset: derivedOffset
        )
      }
      let newSize = source.sizeBytes - plan.lengthBytes
      guard newSize >= minimumContainerBytes else {
        throw TargetPartitioningError.resizeWouldCrossPlanMinimum(
          requestedBytes: newSize,
          planMinimumBytes: minimumContainerBytes
        )
      }
      try verifyLiveResizeLimits(for: source, requestedNewSizeBytes: newSize)
      return (source, newSize)
    }

    private func verifyLiveResizeLimits(
      for source: StoragePartition,
      requestedNewSizeBytes: UInt64
    ) throws {
      let limits = try runner.readResizeLimits(partitionIdentifier: source.identifier)
      if let currentSize = limits.currentSizeBytes, currentSize != source.sizeBytes {
        throw TargetPartitioningError.resizeContainerSizeDrift(
          partitionIdentifier: source.identifier,
          expectedSizeBytes: source.sizeBytes,
          reportedSizeBytes: currentSize
        )
      }
      if let containerCurrent = limits.containerCurrentSizeBytes,
        containerCurrent != source.sizeBytes
      {
        throw TargetPartitioningError.resizeContainerSizeDrift(
          partitionIdentifier: source.identifier,
          expectedSizeBytes: source.sizeBytes,
          reportedSizeBytes: containerCurrent
        )
      }
      guard limits.minimumPreferredSizeBytes > 0,
        limits.minimumPreferredSizeBytes <= source.sizeBytes
      else {
        throw TargetPartitioningError.resizeLimitsUnavailable(
          partitionIdentifier: source.identifier
        )
      }
      if let noGuard = limits.minimumNoGuardSizeBytes {
        guard noGuard > 0, noGuard <= source.sizeBytes else {
          throw TargetPartitioningError.resizeLimitsUnavailable(
            partitionIdentifier: source.identifier
          )
        }
      }
      let effectiveMinimum = limits.effectiveMinimumSizeBytes
      guard requestedNewSizeBytes >= effectiveMinimum else {
        throw TargetPartitioningError.resizeWouldCrossLiveMinimum(
          requestedBytes: requestedNewSizeBytes,
          minimumPreferredBytes: limits.minimumPreferredSizeBytes,
          minimumNoGuardBytes: limits.minimumNoGuardSizeBytes
        )
      }
    }

    private func locateApprovedFreeExtent(
      plan: TargetPartitionPlan,
      in state: LiveTargetDiskState
    ) throws -> (afterIdentifier: String, offsetBytes: UInt64, sizeBytes: UInt64) {
      let matches = state.diskSegments.compactMap {
        segment -> (afterIdentifier: String, offsetBytes: UInt64, sizeBytes: UInt64)? in
        guard case .freeSpace(let after, let offset, let size) = segment,
          offset == plan.offsetBytes,
          size >= plan.lengthBytes
        else {
          return nil
        }
        return (after, offset, size)
      }
      guard matches.count == 1, let match = matches.first else {
        throw TargetPartitioningError.freeExtentMissingOrAmbiguous(
          offsetBytes: plan.offsetBytes,
          requiredLengthBytes: plan.lengthBytes
        )
      }
      return match
    }

    private func locateAndVerifyCreatedStub(
      afterIdentifier: String,
      plan: TargetPartitionPlan,
      in state: LiveTargetDiskState
    ) throws -> StoragePartition {
      let candidate: StoragePartition?
      if afterIdentifier == plan.storeIdentifier {
        candidate = state.partitions.first
      } else if let prevIndex = state.partitions.firstIndex(where: {
        $0.identifier == afterIdentifier
      }),
        prevIndex + 1 < state.partitions.count
      {
        candidate = state.partitions[prevIndex + 1]
      } else {
        candidate = nil
      }
      let minStub = UInt64(Double(plan.stubSizeBytes) * Self.stubToleranceLowerRatio)
      let maxStub = UInt64(Double(plan.stubSizeBytes) * Self.stubToleranceUpperRatio)
      guard let stub = candidate,
        stub.identifier != afterIdentifier,
        NativeRawPartitionWriter.isValidPartitionIdentifier(stub.identifier),
        stub.contentType == "Apple_APFS",
        stub.offsetBytes == plan.offsetBytes,
        stub.sizeBytes >= minStub,
        stub.sizeBytes <= maxStub,
        NativeRawPartitionWriter.canonicalUUID(stub.uuid, uppercase: true) != nil
      else {
        throw TargetPartitioningError.preparedStubVerificationFailed(
          "prepared APFS target partition did not match the approved plan"
        )
      }
      return stub
    }

    private func locateAndVerifyCreatedOSPartition(
      spec: OSPartitionSpec,
      after previous: StoragePartition,
      planEndBytes: UInt64,
      seenUUIDs: Set<String>,
      in state: LiveTargetDiskState
    ) throws -> StoragePartition {
      guard
        let prevIndex = state.partitions.firstIndex(where: { $0.identifier == previous.identifier }
        ),
        prevIndex + 1 < state.partitions.count
      else {
        throw TargetPartitioningError.createdPartitionVerificationFailed(
          name: spec.name,
          reason: "newly created partition not found after \(previous.identifier)"
        )
      }
      let created = state.partitions[prevIndex + 1]
      guard NativeRawPartitionWriter.isValidPartitionIdentifier(created.identifier),
        created.identifier != previous.identifier,
        spec.expectedContentTypes.contains(created.contentType),
        let uuid = NativeRawPartitionWriter.canonicalUUID(created.uuid, uppercase: true),
        !seenUUIDs.contains(uuid),
        created.sizeBytes > 0,
        created.offsetBytes >= previous.endBytes,
        created.offsetBytes.addingReportingOverflow(created.sizeBytes).overflow == false,
        created.endBytes <= planEndBytes
      else {
        throw TargetPartitioningError.createdPartitionVerificationFailed(
          name: spec.name,
          reason: "created partition geometry, UUID, or type violated the approved plan"
        )
      }
      if let minimumImageBytes = spec.minimumImageBytes, created.sizeBytes < minimumImageBytes {
        throw TargetPartitioningError.createdPartitionVerificationFailed(
          name: spec.name,
          reason:
            "created partition (\(created.sizeBytes) B) is smaller than image (\(minimumImageBytes) B)"
        )
      }
      return created
    }

    private func evaluateCleanAbort(
      plan: TargetPartitionPlan,
      preflightSnapshot: TargetPartitionSnapshot?,
      prebootMayMutate: Bool,
      mutationAttempted: Bool
    ) -> Bool {
      guard !prebootMayMutate,
        !mutationAttempted,
        let preflightSnapshot,
        preflightSnapshot.planDigest == plan.planDigest
      else {
        return false
      }
      guard let current = try? runner.readLiveDiskState(storeIdentifier: plan.storeIdentifier)
      else {
        return false
      }
      do {
        try verifyAllAPFSContainersConsistent(in: current)
      } catch {
        return false
      }
      return TargetPartitionSnapshot(planDigest: plan.planDigest, state: current)
        == preflightSnapshot
    }

    static func encodeTargetEvidence(planDigest: String, stub: StoragePartition) throws -> Data {
      struct TargetEvidence: Encodable {
        let planDigest: String
        let partitionIdentifier: String
        let offsetBytes: UInt64
        let sizeBytes: UInt64
        let uuid: String

        enum CodingKeys: String, CodingKey {
          case planDigest = "plan_digest"
          case partitionIdentifier = "partition_identifier"
          case offsetBytes = "offset_bytes"
          case sizeBytes = "size_bytes"
          case uuid
        }
      }
      let evidence = TargetEvidence(
        planDigest: planDigest,
        partitionIdentifier: stub.identifier,
        offsetBytes: stub.offsetBytes,
        sizeBytes: stub.sizeBytes,
        uuid: stub.uuid
      )
      let encoder = JSONEncoder()
      encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
      return try encoder.encode(evidence)
    }
  }
#endif
