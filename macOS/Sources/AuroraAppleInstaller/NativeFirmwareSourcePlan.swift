#if os(macOS)
  import AuroraFirmware
  import Foundation

  /// Firmware collection follows the single identity admitted for the stub:
  /// a restore image's erase identity or an update archive's update identity.
  struct NativeFirmwareSourcePlan: Sendable {
    struct FUD: Equatable, Sendable {
      let component: String
      let member: String
    }
    let machine: String
    /// The chip ID of the build identity the stub was planned for, which the
    /// stub plan already matched against this Mac's own chip.
    let chipID: UInt64
    let fud: [FUD]
    let kernel: String
    /// This Mac's N1 Wi-Fi and Bluetooth firmware, when its build identity
    /// has an N1: the one image its `Wireless1,` components name and the
    /// model's ticket, both read from the stub's restore directory, and the
    /// file the driver requests.
    struct Centauri: Equatable, Sendable {
      let image: String
      let ticket: String
      let name: String
    }
    let centauri: Centauri?
    /// Why an identity with an N1 has no `centauri`: it names more than one
    /// image. The Mac then installs without Wi-Fi and Bluetooth.
    let centauriProblem: String?
    /// Optional `Ap,DisplayVendorCalibration` (`*-dven.im4p`) component in the
    /// stub's restore directory.
    let displayVendorCalibration: String?

    init(manifest: Data) throws {
      guard
        let document = try PropertyListSerialization.propertyList(
          from: manifest, format: nil) as? [String: Any],
        let identities = document["BuildIdentities"] as? [[String: Any]], identities.count == 1,
        let identity = identities.first, let info = identity["Info"] as? [String: Any],
        [NativeRestoreSourceLayout.restoreImage, .updateArchive].contains(where: {
          info["RestoreBehavior"] as? String == $0.restoreBehavior
            && info["Variant"] as? String == $0.variant
        }),
        let device = info["DeviceClass"] as? String,
        let chip = identity["ApChipID"] as? String, chip.hasPrefix("0x"),
        let chipID = UInt64(chip.dropFirst(2), radix: 16),
        device.range(of: #"\A[jk][0-9]+[a-z]*ap\z"#, options: .regularExpression) != nil,
        let components = identity["Manifest"] as? [String: [String: Any]],
        !components.isEmpty, components.count <= 1024
      else { throw NativeStubFileError.invalidPlan }
      machine = String(device.dropLast(2))
      self.chipID = chipID
      var selected = [FUD]()
      var kernels = Set<String>()
      var wireless = Set<String>()
      var displayVendor: String?
      for key in components.keys.sorted() {
        // Firmware is read from the stub's restore directory, which holds
        // only the components the stub copies; only their paths are used.
        let copied = NativeStubFilePlan.restores(component: key)
        guard NativeHandoffEvidence.safeRelative(key), !key.utf8.contains(UInt8(ascii: "/")),
          let entry = components[key]?["Info"] as? [String: Any],
          let path = entry["Path"] as? String, !path.isEmpty, !path.utf8.contains(0),
          !copied || NativeHandoffEvidence.safeRelative(path)
        else { throw NativeStubFileError.invalidPlan }
        guard copied else { continue }
        if path.hasPrefix("kernelcache.") { kernels.insert(path) }
        if key.hasPrefix("Wireless1,") { wireless.insert(path) }
        if key == "Ap,DisplayVendorCalibration", path.hasSuffix(".im4p") {
          displayVendor = path
        }
        for flag in ["IsFUDFirmware", "IsLoadedByiBoot", "IsLoadedByiBootStage1"] {
          if let value = entry[flag], !(value is Bool) { throw NativeStubFileError.invalidPlan }
        }
        if entry["IsFUDFirmware"] as? Bool == true,
          entry["IsLoadedByiBoot"] as? Bool != true,
          entry["IsLoadedByiBootStage1"] as? Bool != true, path.hasSuffix(".im4p")
        {
          selected.append(FUD(component: key, member: path))
        }
      }
      guard kernels.count == 1, let kernel = kernels.first,
        Set(selected.map(\.component)).count == selected.count,
        !NativePeripheralInputPath.needsPreparation(machine: machine)
          || selected.contains(where: { $0.component == "Multitouch" })
      else { throw NativeStubFileError.invalidPlan }
      self.kernel = kernel
      fud = selected
      if wireless.count == 1, let image = wireless.first {
        centauri = Centauri(
          image: image, ticket: CentauriFirmware.ticketPath(deviceClass: device),
          name: CentauriFirmware.firmwareName(machine: machine))
        centauriProblem = nil
      } else if wireless.isEmpty {
        centauri = nil
        centauriProblem = nil
      } else {
        centauri = nil
        centauriProblem = "the build identity names \(wireless.count) different N1 images"
      }
      displayVendorCalibration = displayVendor
    }
  }
#endif
