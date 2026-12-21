#if os(macOS)
  import AuroraFirmware
  import Foundation
  import RecoveryAccountCore

  /// A recorded description of one Mac, as the native inspection would see it:
  /// identity, boot firmware versions and the internal disk graph. Fixtures are
  /// captured read-only from real machines and replayed here without any disk,
  /// helper, network or Recovery authority.
  public struct NativeInstallerDryRunMachine: Decodable, Sendable {
    let deviceIdentifier: String
    let hardware: NativeInspectionHardware
    let snapshot: RemovalSnapshot
    let containers: [NativeContainerFacts]
  }

  /// Runs the same inspection, firmware selection, planning and boot-chain
  /// admission code an installation uses, against a recorded machine and an
  /// authenticated payload's metadata. It returns what the installer would do
  /// and never does any of it.
  public enum NativeInstallerDryRun {
    public static func run(
      machine machineData: Data, metadata: Data, payloadDigest: String,
      archive: IPSWArchive?
    ) async throws -> Data {
      let machine = try JSONDecoder().decode(NativeInstallerDryRunMachine.self, from: machineData)
      let policy = try NativeInspectionPolicy.sealed()
      let device = machine.deviceIdentifier
      var result: [String: Any] = [
        "schema": 1, "device_identifier": device,
        "policy_runtime": policy.runtimeVersion,
      ]
      let supported =
        !AppleSiliconHostInspector.isExplicitlyUnsupported(device)
        && policy.supports(device, hardware: machine.hardware)
      result["supported"] = supported
      result["one_true_recovery_boot_policy"] = RecoveryBootPolicyArguments.bootPolicy(
        deviceIdentifier: device)
      guard supported else {
        result["unsupported_reason"] =
          AppleSiliconHostInspector.isExplicitlyUnsupported(device)
          ? "explicitly refused model"
          : policy.devices[String(device.dropFirst(6))] == nil
            ? "model not in the inspection policy"
            : policy.chipMinimum[String(machine.hardware.chipID)] == nil
              ? "chip not in the inspection policy" : "expert-only model"
        return try encode(result)
      }
      let installation = try NativeInstallationMetadata(data: metadata)
      let stub = try policy.stubBytes(device, hardware: machine.hardware, metadata: installation)
      result["inspection_stub_bytes"] = stub
      var firmware: NativeFirmwareSelection?
      do {
        firmware = try NativeFirmwareSelection.choose(
          deviceIdentifier: device,
          facts: .init(deviceIdentifier: device, hardware: machine.hardware),
          metadata: installation, policy: policy)
        result["firmware"] = [
          "version": firmware!.version, "source_url": firmware!.sourceURL.absoluteString,
          "stub_bytes": firmware!.stubBytes,
        ]
      } catch {
        result["firmware_error"] = String(describing: error)
      }
      let transcript = try NativeDiskInventory.transcript(
        device: device, snapshot: machine.snapshot, containers: machine.containers,
        metadata: installation, stubBytes: stub)
      let inspection = try AppleInstallerTrustCore().validateEngineTranscript(transcript)
      guard let inventory = inspection.inventory else {
        throw NativeInspectionError.invalidLayout
      }
      let identity = try NativePlanIdentity(
        engineVersion: "native-v1", engineDigest: SHA256Digest(hashing: Data()).rawValue,
        metadataDigest: SHA256Digest(hashing: metadata).rawValue, payloadDigest: payloadDigest)
      var candidates = [[String: Any]]()
      for candidate in inventory.candidates {
        var row: [String: Any] = [
          "kind": candidate.kind, "source": candidate.sourceIdentifier,
          "offset_bytes": candidate.offsetBytes, "length_bytes": candidate.lengthBytes,
          "minimum_install_bytes": candidate.minimumInstallBytes,
          "minimum_container_bytes": candidate.minimumContainerBytes,
        ]
        if let bytes = candidate.recommendedInstallBytes {
          row["recommended_install_bytes"] = bytes
        }
        do {
          let length = try requestedLength(candidate, in: inventory)
          let request = try NativePlanRequest(
            inventory: inventory, candidate: candidate, requestedLengthBytes: length)
          let planned = try NativeInstallerPlanner.transcript(
            inspection: inspection, request: request, identity: identity)
          guard let plan = try AppleInstallerTrustCore().validateEngineTranscript(planned).plan
          else { throw NativeInstallerPlanningError.inspectionRequired }
          var planRow: [String: Any] = [
            "offset_bytes": plan.offsetBytes, "length_bytes": plan.lengthBytes,
            "required_human_steps": plan.requiredHumanSteps,
          ]
          if let firmware, plan.lengthBytes > firmware.stubBytes {
            let available = NativeInspectionMath.alignDown(plan.lengthBytes - firmware.stubBytes)
            planRow["stub_bytes"] = firmware.stubBytes
            planRow["os_partitions"] = try NativeOSPartitionPlan(
              metadata: metadata, available: available
            ).parts.map {
              ["name": $0.name, "type": $0.type, "bytes": $0.bytes] as [String: Any]
            }
          }
          row["plan"] = planRow
        } catch {
          row["plan_error"] = String(describing: error)
          if case InstallerAllocationRecommendationError.insufficientSpace = error {
            row["insufficient_space"] = true
          }
        }
        candidates.append(row)
      }
      result["candidates"] = candidates
      let collected = NativeCollectedDisk(
        snapshot: machine.snapshot, containers: machine.containers)
      // What the Partitions screen would list, in disk order.
      if let layout = try? NativeDiskLayout(collected) {
        result["disk_layout"] = [
          "regions": layout.regions.map {
            [
              "kind": $0.kind.rawValue, "name": $0.name, "identifier": $0.identifier ?? "",
              "offset_bytes": $0.offsetBytes, "length_bytes": $0.lengthBytes,
              "recognized": $0.recognized,
            ] as [String: Any]
          },
          "removable_startup_container": layout.removableStartupContainerUUID ?? "",
        ]
      }
      result["known_installations"] = try NativeKnownInstallations.recognize(collected).map {
        [
          "source": $0.sourceIdentifier, "offset_bytes": $0.offsetBytes,
          "length_bytes": $0.lengthBytes,
        ]
      }
      let executeWindow = AuraStage1Format.usesExecuteWindow(chipID: machine.hardware.chipID)
      result["uses_execute_window"] = executeWindow
      if let archive, let firmware {
        do {
          let boot: NativeBootChainAdmission
          var confinedStage2Missing = false
          do {
            boot = try await NativeBootChain.admit(
              metadata: metadata, archive: archive, deviceIdentifier: device,
              firmware: firmware.version, executeWindow: executeWindow)
          } catch NativeBootChainError.missingConfinedStage2 {
            confinedStage2Missing = true
            boot = try await NativeBootChain.admit(
              metadata: metadata, archive: archive, deviceIdentifier: device,
              firmware: firmware.version, executeWindow: executeWindow,
              requireConfinedStage2: false)
          }
          var chain: [String: Any] = [
            "esp_layout": boot.espLayout, "window_milliseconds": boot.windowMilliseconds,
            "stage1_mode": NativeRecoveryBootMode(executeWindow: boot.executeWindow).rawValue,
            "stage2_path": boot.stage2Path, "confined_stage2_missing": confinedStage2Missing,
          ]
          if let member = boot.stage1MachOMember { chain["stage1_macho_member"] = member }
          if let bytes = boot.expandedStage1Bytes { chain["expanded_stage1_bytes"] = bytes }
          if let member = boot.stage1Member,
            let stage = archive.members.first(where: { $0.name == member })
          {
            let bytes = try await archive.read(stage, maximumBytes: 64 << 20)
            let filled = try NativeBootChain.fillStage1(
              bytes, uuid: "00000000-0000-4000-8000-000000000001", path: boot.stage2Path,
              windowMilliseconds: boot.windowMilliseconds)
            chain["stage1_member"] = member
            chain["stage1_bytes"] = filled.count
            chain["stage1_sha256"] = SHA256Digest(hashing: bytes).rawValue
          }
          result["boot_chain"] = chain
        } catch {
          result["boot_chain_error"] = String(describing: error)
        }
      }
      return try encode(result)
    }

    /// Replay the app's allocation for each target using the recorded geometry.
    /// Live staging reservations and snapshot constraints are checked by the app.
    static func requestedLength(
      _ candidate: ValidatedEngineCandidate, in inventory: ValidatedEngineInventory
    ) throws -> UInt64 {
      let target: InstallerPlanTarget
      switch candidate.kind {
      case "free":
        target = .freeSpace(offsetBytes: candidate.offsetBytes)
      case "resize":
        target = .shrink(sourceIdentifier: candidate.sourceIdentifier)
      default:
        return candidate.lengthBytes
      }
      return try InstallerAllocationRecommendation(
        inventory: inventory, target: target
      ).requestedLengthBytes
    }

    private static func encode(_ value: [String: Any]) throws -> Data {
      try JSONSerialization.data(
        withJSONObject: value, options: [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes])
    }
  }

  /// The paired Recovery commands each Mac's enrollment runs. The Recovery app
  /// receives the boot-policy choice through its install configuration.
  public enum RecoveryBootPolicyArguments {
    /// Only the MacBook Neo opts in to custom boot arguments (`bputil -nca`).
    public static func allowsCustomBootArguments(deviceIdentifier: String) -> Bool {
      deviceIdentifier == "apple,j700"
    }

    public static func bootPolicy(deviceIdentifier: String) -> [String] {
      [allowsCustomBootArguments(deviceIdentifier: deviceIdentifier) ? "-nca" : "-nc"]
    }
  }
#endif
