#if os(macOS)
  import AuroraFirmware
  import Darwin
  import Foundation

  /// Per-model display calibration tables (`System/Library/Display/<Model>/`)
  /// from the stub's restore image, `Ap,DisplayVendorCalibration` from the
  /// stub's restore directory, and per-panel `ADCL-*`/`dCfg-*` factory records
  /// from the Hardware volume's `com.apple.factorydata`.
  enum NativeDisplayCalibrationInputs {
    struct Extracted: Sendable, Equatable {
      let build: String
      let machine: String
      /// File basename (e.g. `238-od.bin`) to raw calibration bytes.
      let files: [String: Data]

      var packageFiles: [String: Data] {
        Dictionary(
          uniqueKeysWithValues: files.map { ("apple/display/\(machine)/\($0.key)", $0.value) })
      }

      var fallbackFiles: [String: Data] {
        Dictionary(
          uniqueKeysWithValues: files.map { ("display/\(machine)/\($0.key)", $0.value) })
      }
    }

    struct VendorCalibration: Sendable, Equatable {
      let packageName: String
      let payload: Data
      let fallbackName: String
      let raw: Data
    }

    /// This Mac's `System/Library/Display/<Model>/*.bin` tables from the stub
    /// restore image's System volume, extracted by its sealed range recipe
    /// under `workingDirectory`. Returns `nil` when the stub image or Mac has
    /// no display calibration recipe (such as headless desktops or uncovered
    /// legacy stubs).
    static func stub(
      source: URL, machine: String, owner: uid_t, workingDirectory: URL
    ) async throws -> Extracted? {
      guard try DisplayCalibrationRestoreImages.covers(stubSource: source, machine: machine) else {
        return nil
      }
      let display = try DisplayCalibrationRestoreImages.source(
        stubSource: source, machine: machine)
      let root = try await NativeFirmwarePreparer(expectedOwnerID: owner).extract(
        display.plan, in: workingDirectory)
      let tree = try NativeHandoffFileTree(root, protected: true, owner: owner)
      var files = [String: Data]()
      var total = 0
      for output in display.plan.outputs {
        let name = String(output.name.split(separator: "/").last ?? "")
        guard !name.isEmpty, name != "dven.bin", !name.hasSuffix(".im4p"),
          NativeHandoffEvidence.safeRelative(name),
          !name.utf8.contains(UInt8(ascii: "/")), files[name] == nil
        else { throw NativeFirmwareInputFailure.invalidSource }
        let data = try tree.read(
          output.name, maximum: DisplayCalibrationFirmware.maximumRecordBytes)
        guard data.count >= 12, data.prefix(4) == DisplayCalibrationFirmware.lcdaMagic,
          data.count <= (64 << 20) - total
        else {
          throw NativeFirmwareInputFailure.invalidSource
        }
        total += data.count
        files[name] = data
      }
      guard !files.isEmpty else { throw NativeFirmwareInputFailure.invalidSource }
      return Extracted(build: display.build, machine: machine, files: files)
    }

    /// Per-panel `ADCL-*` and `dCfg-*` records from `com.apple.factorydata`.
    /// Absence is valid on Macs without a built-in calibrated display; a
    /// malformed or ambiguous record is logged and skipped so installation
    /// continues without it.
    static func factoryFiles(factory: [String: Data]) -> [String: Data] {
      var result = [String: Data]()
      let adclRecords = factory.filter { $0.key.hasPrefix("ADCL-") && !$0.key.contains("/") }
      if adclRecords.count == 1, let record = adclRecords.first {
        do {
          result[DisplayCalibrationFirmware.adclPackageName] =
            try DisplayCalibrationFirmware.extractADCL(record.value)
        } catch {
          InstallerLog.record(.error, "Display ADCL calibration not collected: \(error)")
        }
      } else if adclRecords.count > 1 {
        InstallerLog.record(
          .error,
          "Several display ADCL calibration records (\(adclRecords.count)); none collected.")
      }

      let dcfgRecords = factory.filter { $0.key.hasPrefix("dCfg-") && !$0.key.contains("/") }
      if dcfgRecords.count == 1, let record = dcfgRecords.first {
        do {
          result[DisplayCalibrationFirmware.dcfgPackageName] =
            try DisplayCalibrationFirmware.extractDCfg(record.value)
        } catch {
          InstallerLog.record(.error, "Display dCfg calibration not collected: \(error)")
        }
      } else if dcfgRecords.count > 1 {
        InstallerLog.record(
          .error,
          "Several display dCfg calibration records (\(dcfgRecords.count)); none collected.")
      }
      return result
    }

    /// Decode `Ap,DisplayVendorCalibration` (`*-dven.im4p`) from the stub's
    /// restore directory.
    static func vendorCalibration(_ data: Data, machine: String) throws -> VendorCalibration {
      let payload = try DisplayCalibrationFirmware.extractVendorCalibration(data)
      return VendorCalibration(
        packageName: DisplayCalibrationFirmware.dvenPackageName(machine: machine),
        payload: payload,
        fallbackName: DisplayCalibrationFirmware.dvenFallbackName(machine: machine),
        raw: data)
    }
  }
#endif
