#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import XCTest
  @testable import AuroraAppleInstallerApp

  final class InstallerLaunchSelectionTests: XCTestCase {
    private func parse(
      _ arguments: [String], allowed: Bool = true,
      offered: [DistributionDescriptor] = DistributionRegistry.installable
    ) throws -> InstallerLaunchSelection {
      try InstallerLaunchSelection(
        arguments: arguments, allowsSelection: allowed, offered: offered,
        checkDescriptor: { _ in })
    }

    func testOrdinaryLaunchAndOtherOptionsLeaveBothChoicesUnset() throws {
      let options = try parse(
        ["--stub-version", "25G83", "--stage1=/a/file", "--proxy-marker"], allowed: false)
      XCTAssertNil(options.channel)
      XCTAssertNil(options.profile)
    }

    func testChannelLabelsAndCatalogNamesUseTheSameFourChannels() throws {
      let names: [String: ReleaseChannel] = [
        "Stable": .stable, "beta": .rc, "rc": .rc, "Nightly": .testing,
        "testing": .testing, "EDGE": .edge,
      ]
      for (name, channel) in names {
        XCTAssertEqual(try parse(["--channel", name]).channel, channel)
        XCTAssertEqual(try parse(["--channel=" + name]).channel, channel)
      }
    }

    func testAllPublicProfilesWithEveryChannel() throws {
      for distribution in DistributionRegistry.installable
      where distribution.availability == .everyone {
        for desktop in distribution.desktops {
          let expected = AuroraInstallationSelection(distribution, desktop: desktop.desktop)
          for channel in ReleaseChannel.allCases {
            var checked = [AuroraInstallationSelection]()
            let result = try InstallerLaunchSelection(
              arguments: [
                "--profile=" + expected.profileID, "--stub-version=26.6.2",
                "--channel", channel.rawValue,
              ], allowsSelection: true, offered: [distribution]
            ) { checked.append($0) }
            XCTAssertEqual(result.channel, channel)
            XCTAssertEqual(result.profile, expected)
            XCTAssertEqual(checked, [expected])
          }
        }
      }
    }

    func testProfileWithoutChannelKeepsAutomaticChannelSelection() throws {
      let options = try parse(["--profile", "nixos-kde"])
      XCTAssertEqual(options.profile?.profileID, "nixos-kde")
      XCTAssertNil(options.channel)
    }

    func testNoFallbackForMalformedOrUnavailableChoices() {
      for args in [
        ["--channel"], ["--profile="], ["--channel="], ["--profile"],
        ["--channel", "--profile", "nixos-gnome"],
        ["--channel=developer"], ["--channel", "https://example.invalid"],
        ["--profile", "../nixos-kde"], ["--profile=nixos-hyprland"],
        ["--profile", "nixos-gnome", "--profile=nixos-gnome"],
        ["--channel=nightly", "--channel", "testing"],
      ] {
        XCTAssertThrowsError(try parse(args), String(describing: args))
      }
      XCTAssertThrowsError(try parse(["--profile=nixos-kde"], offered: [.fedora]))
      XCTAssertThrowsError(try parse(["--profile=nixos-gnome"], allowed: false))
      XCTAssertThrowsError(try parse(["--channel=edge"], allowed: false))
    }

    func testDescriptorFailureRefusesBothOptions() {
      XCTAssertThrowsError(
        try InstallerLaunchSelection(
          arguments: ["--channel=edge", "--profile", "arch-minimal"],
          allowsSelection: true, offered: [.arch]
        ) { _ in throw AuroraProfileError.selectionMismatch }
      ) { error in
        XCTAssertEqual(error as? InstallerLaunchSelection.UsageError, .missingDescriptor)
      }
    }
  }
#endif
