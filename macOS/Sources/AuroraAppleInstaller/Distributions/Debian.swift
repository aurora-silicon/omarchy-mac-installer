extension DistributionDescriptor {
  /// The chooser entry is Aurora with a factual description. Its startup
  /// volume is "Aurora Debian Testing": Ryan decided on 2026-12-20 that the
  /// startup disk names the distribution it holds, Debian included. The tile
  /// shows the Debian Open Use Logo to say what the entry installs.
  public static let debian = DistributionDescriptor(
    distribution: .debian, title: "Aurora, based on Debian testing", shortTitle: "Debian Testing",
    desktops: [.kde, .gnome, .minimal],
    noticeMarkdown:
      "Aurora, based on Debian testing, is not provided or endorsed by the Debian project. "
      + "Debian is a registered trademark owned by Software in the Public Interest, Inc.",
    payloadLayouts: [.init("debian-btrfs-v1", filesystem: "btrfs")],
    availability: .everyone,
    summary: "Testing branch", logo: "debian")
}
