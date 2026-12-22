extension DistributionDescriptor {
  /// Enabled by default (opt out with AURORA_ENABLE_OMARCHY=0). It reuses the ALARM btrfs
  /// payload layout. The Omarchy flavour names the startup disk "Omarchy", as
  /// the earlier Omarchy installer did; the Aurora Installer names it "Aurora
  /// Omarchy". Each build recognizes both.
  public static let omarchy = DistributionDescriptor(
    distribution: .omarchy, title: "Omarchy Aurora", shortTitle: "Omarchy",
    desktops: [.hyprland],
    noticeMarkdown:
      "Omarchy Aurora combines Omarchy with Aurora's Arch Linux ARM hardware stack and is not "
      + "provided or endorsed by the Arch Linux or Arch Linux ARM projects.",
    legacyTitles: [omarchyOtherStartupName],
    payloadLayouts: [.init("alarm-btrfs-v1", filesystem: "btrfs")],
    availability: omarchyAvailability,
    summary: "Hyprland, keyboard first",
    pitch: "A beautiful, keyboard-first desktop on Arch and Hyprland. Set up and ready to go.",
    encryptsByDefault: true, logo: "omarchy", startupName: omarchyStartupName)
}

#if AURORA_ENABLE_OMARCHY
  private let omarchyAvailability = DistributionDescriptor.Availability.everyone
#else
  private let omarchyAvailability = DistributionDescriptor.Availability.hidden
#endif

#if AURORA_FLAVOUR_OMARCHY
  private let omarchyStartupName = "Omarchy"
  private let omarchyOtherStartupName = "Aurora Omarchy"
#else
  private let omarchyStartupName = "Aurora Omarchy"
  private let omarchyOtherStartupName = "Omarchy"
#endif
