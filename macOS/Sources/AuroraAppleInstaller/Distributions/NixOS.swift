extension DistributionDescriptor {
  /// The NixOS logomark is CC BY 4.0 (NixOS/branding); credited in About.
  public static let nixos = DistributionDescriptor(
    distribution: .nixos, title: "Aurora NixOS", shortTitle: "NixOS",
    desktops: [.kde, .gnome, .minimal],
    noticeMarkdown:
      "Aurora NixOS is based on NixOS and is not provided or endorsed by the NixOS project.",
    payloadLayouts: [
      .init("nixos-ext4-v1", filesystem: "ext4"), .init("nixos-btrfs-v1", filesystem: "btrfs"),
    ],
    capabilities: [.desktopChoice, .requiresPortableGRUB],
    availability: .everyone,
    summary: "Declarative", logo: "nixos")
}
