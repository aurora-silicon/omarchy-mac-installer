extension DistributionDescriptor {
  /// Uses the Aurora Alarm title, with the notice saying "based on". Its
  /// startup volume is "Aurora Arch Linux ARM", and the Arch Linux ARM logo
  /// shows on the chooser chip, both under Arch Linux ARM's permission
  /// (written 2026-12-02; the startup name confirmed 2026-12-20).
  public static let arch = DistributionDescriptor(
    distribution: .arch, title: "Aurora Alarm", shortTitle: "Arch Linux ARM",
    desktops: [.kde, .gnome, .minimal],
    noticeMarkdown:
      "Aurora Alarm is based on Arch Linux ARM and is not provided or endorsed by the "
      + "Arch Linux or Arch Linux ARM projects.",
    legacyTitles: ["Aurora ALARM"],
    payloadLayouts: [
      .init("alarm-ext4-v1", filesystem: "ext4"), .init("alarm-btrfs-v1", filesystem: "btrfs"),
    ],
    availability: .everyone,
    summary: "Rolling, hands on", logo: "arch")
}
