extension DistributionDescriptor {
  /// Enabled by default (opt out with AURORA_ENABLE_OMARCHY=0). It reuses the ALARM btrfs
  /// payload layout. "Omarchy" is what the earlier Omarchy installer named
  /// its installations.
  public static let omarchy = DistributionDescriptor(
    distribution: .omarchy, title: "Omarchy Aurora", shortTitle: "Omarchy",
    desktops: [.hyprland],
    noticeMarkdown:
      "Omarchy Aurora combines Omarchy with Aurora's Arch Linux ARM hardware stack and is not "
      + "provided or endorsed by the Arch Linux or Arch Linux ARM projects.",
    legacyTitles: ["Omarchy"],
    payloadLayouts: [.init("alarm-btrfs-v1", filesystem: "btrfs")],
    availability: omarchyAvailability,
    summary: "Hyprland, keyboard first",
    pitch: "A beautiful, keyboard-first desktop on Arch and Hyprland. Set up and ready to go.",
    encryptsByDefault: true, logo: "omarchy")
}

#if AURORA_ENABLE_OMARCHY
  private let omarchyAvailability = DistributionDescriptor.Availability.everyone
#else
  private let omarchyAvailability = DistributionDescriptor.Availability.hidden
#endif
