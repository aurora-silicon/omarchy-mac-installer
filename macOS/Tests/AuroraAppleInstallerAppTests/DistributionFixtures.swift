#if os(macOS)
  import AuroraAppleInstallerTrustCore

  /// Distributions that exist only in tests, built as a new distribution's
  /// file would build them. They prove the chooser needs no change per
  /// distribution. Their notices are placeholders, not reviewed wording.
  enum DistributionFixtures {
    /// One desktop that no registered distribution offers.
    static let steamOS = DistributionDescriptor(
      distribution: AuroraDistribution(id: "steamos"), title: "SteamOS for Aurora",
      shortTitle: "SteamOS",
      desktops: [
        DesktopDescriptor(
          AuroraDesktop(id: "gamemode"), title: "Game Mode", blurb: "Big-screen gaming",
          illustration: .shell)
      ],
      noticeMarkdown:
        "SteamOS for Aurora is a test fixture and is not provided or endorsed by Valve.",
      availability: .developerOnly)

    /// Like Omarchy, but with two tiling desktops, one of them new.
    static let omarchyNext = DistributionDescriptor(
      distribution: AuroraDistribution(id: "omarchynext"), title: "Omarchy Next Aurora",
      shortTitle: "Omarchy Next",
      desktops: [
        .hyprland,
        DesktopDescriptor(
          AuroraDesktop(id: "niri"), title: "niri", blurb: "Scrolling tiling",
          illustration: .tiling),
      ],
      noticeMarkdown:
        "Omarchy Next Aurora is a test fixture and is not provided or endorsed by the Omarchy "
        + "project. See [omarchy.org](https://omarchy.org/).",
      availability: .developerOnly)

    /// Today's four, then the two fixtures: a test-only registry.
    static let registry: [DistributionDescriptor] =
      [.fedora, .arch, .nixos, .debian, steamOS, omarchyNext]
  }
#endif
