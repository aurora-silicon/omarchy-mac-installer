extension DistributionDescriptor {
  /// Fedora's Remix mark follows the brand: "<name> Fedora Remix". The tile
  /// shows the Fedora Remix secondary mark, which Fedora lets content derived
  /// in part from Fedora use without permission; never the Fedora logo.
  public static let fedora = DistributionDescriptor(
    distribution: .fedora, title: "Aurora Fedora Remix", shortTitle: "Fedora Remix",
    desktops: [.kde, .gnome, .minimal], defaultDesktop: .gnome,
    noticeMarkdown:
      "Aurora Fedora Remix contains modified Fedora® software and is not provided or supported "
      + "by the Fedora Project. Official Fedora is available at "
      + "[fedoraproject.org](https://fedoraproject.org/). Fedora is a registered trademark of "
      + "Red Hat, Inc., or its subsidiaries in the United States and other countries.",
    legacyTitles: ["Fedora Aurora Remix"],
    payloadLayouts: [.init("fedora-btrfs-v1", filesystem: "btrfs")],
    availability: .everyone,
    summary: "Polished, up to date", logo: "fedora")
}
