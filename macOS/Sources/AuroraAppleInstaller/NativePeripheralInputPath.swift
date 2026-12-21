#if os(macOS)
  import AuroraFirmware

  /// The bundled recipe supplies prepared peripherals. Camera setfiles
  /// must come from the selected restore image, which can differ from
  /// the image used to prepare the radios.
  enum NativePeripheralInputPath {
    static func needsPreparation(deviceIdentifier: String) -> Bool {
      FirmwareExtractionPlan.hasBundledRecipe(for: deviceIdentifier)
    }

    /// For a restore manifest's machine name (`j700`), as the source plans use.
    static func needsPreparation(machine: String) -> Bool {
      needsPreparation(deviceIdentifier: "apple," + machine)
    }
  }
#endif
