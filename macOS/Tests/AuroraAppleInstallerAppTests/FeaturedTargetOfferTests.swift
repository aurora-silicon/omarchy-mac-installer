#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import CryptoKit
  import XCTest

  @testable import AuroraAppleInstallerApp

  /// The Aurora flavour offers and features a target only when this build can
  /// install it. v0.2.0-alpha.2 showed Omarchy as the hero card from the
  /// flavour's own config while the registry hid Omarchy and the app carried
  /// no omarchy-hyprland release, so Install could only fail.
  @MainActor
  final class FeaturedTargetOfferTests: XCTestCase {
    func testAuroraFeaturesOmarchyOnlyWhenTheBuildCanInstallIt() {
      let aurora = InstallerFlavour.aurora
      let withoutOmarchy = aurora.offered(from: [.fedora, .arch])
      XCTAssertEqual(withoutOmarchy.map(\.targetID), ["fedora", "arch"])
      XCTAssertNil(aurora.featured(in: withoutOmarchy))

      let withOmarchy = aurora.offered(from: [.fedora, .arch, .omarchy])
      XCTAssertEqual(withOmarchy.map(\.targetID), ["omarchy", "fedora", "arch"])
      XCTAssertEqual(aurora.featured(in: withOmarchy)?.targetID, "omarchy")
    }

    func testThisBuildFeaturesOmarchyExactlyWhenItsRegistryCanInstallIt() {
      let aurora = InstallerFlavour.aurora
      for developerMode in [false, true] {
        let installable = DeveloperMode.distributions(isOn: developerMode)
        let canInstall = installable.contains { $0.distribution == .omarchy }
        let offered = aurora.offered(from: installable)
        let label = "Developer mode \(developerMode)"
        XCTAssertEqual(offered.contains { $0.distribution == .omarchy }, canInstall, label)
        XCTAssertEqual(aurora.featured(in: offered)?.distribution == .omarchy, canInstall, label)
      }
    }

    func testTheOmarchyFlavourStillOffersOmarchyFromItsOwnConfig() {
      for installable in [[], [DistributionDescriptor.fedora], DistributionRegistry.all] {
        let offered = InstallerFlavour.omarchy.offered(from: installable)
        XCTAssertEqual(offered.map(\.targetID), ["omarchy"])
        XCTAssertEqual(InstallerFlavour.omarchy.featured(in: offered)?.targetID, "omarchy")
      }
    }

    /// The failure alpha.2 users reached: no release for the profile.
    func testWithoutItsReleaseTheTargetIsNotCarriedAndCannotBePrepared() throws {
      let resources = try makeResources()
      defer { try? FileManager.default.removeItem(at: resources) }
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .omarchy, resources: resources))
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .omarchy, resources: nil))
      XCTAssertThrowsError(
        try LiveInstallerEnvironment.releaseConfiguration(
          for: AuroraInstallationSelection(.omarchy), resources: resources)
      ) { error in
        XCTAssertEqual(
          (error as? LocalizedError)?.errorDescription,
          "This build doesn’t include Omarchy Aurora · Hyprland.")
      }
    }

    func testATargetIsCarriedOnlyWithAVerifiedReleaseForEveryProfile() throws {
      let resources = try makeResources()
      defer { try? FileManager.default.removeItem(at: resources) }
      let key = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation

      try writeRelease(profile: "omarchy-hyprland", key: key, in: resources)
      XCTAssertTrue(LiveInstallerEnvironment.carriesRelease(for: .omarchy, resources: resources))

      try writeRelease(profile: "fedora-gnome", key: key, in: resources)
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .fedora, resources: resources))
      try writeRelease(profile: "fedora-kde", key: key, in: resources)
      try writeRelease(profile: "fedora-minimal", key: key, in: resources)
      XCTAssertTrue(LiveInstallerEnvironment.carriesRelease(for: .fedora, resources: resources))

      // A descriptor without its trust root is not a verified release.
      let arch = try writeRelease(profile: "arch-kde", key: key, in: resources)
      try FileManager.default.removeItem(at: arch.appendingPathComponent("trust-root.ed25519.pub"))
      try writeRelease(profile: "arch-gnome", key: key, in: resources)
      try writeRelease(profile: "arch-minimal", key: key, in: resources)
      XCTAssertFalse(LiveInstallerEnvironment.carriesRelease(for: .arch, resources: resources))
    }

    private func makeResources() throws -> URL {
      let resources = FileManager.default.temporaryDirectory.appendingPathComponent(
        "aurora-featured-offer-\(UUID().uuidString.lowercased())", isDirectory: true)
      try FileManager.default.createDirectory(
        at: resources, withIntermediateDirectories: false,
        attributes: [.posixPermissions: 0o700])
      return resources
    }

    /// A profile's release as the app bundles it:
    /// `Release/Profiles/<profile>/release.json` and its trust root.
    @discardableResult
    private func writeRelease(profile: String, key: Data, in resources: URL) throws -> URL {
      let directory = resources.appendingPathComponent("Release/Profiles/\(profile)")
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true,
        attributes: [.posixPermissions: 0o700])
      let fingerprint =
        "sha256:" + SHA256.hash(data: key).map { String(format: "%02x", $0) }.joined()
      let helper = InstallerProductIdentity.helperIdentifier
      let base = "https://releases.aurora.example/Profiles/\(profile)/channels"
      let paths = ["stable": "stable", "rc": "rc", "testing": "testing", "edge": "edge-alpha"]
      let channels = paths.mapValues { ["catalog_url": "\(base)/\($0)/catalog.signed.json"] }
      let descriptor: [String: Any] = [
        "schema_version": 3, "default_channel": "testing", "channels": channels,
        "trust_root_fingerprint": fingerprint, "helper_mach_service_name": helper,
        "helper_code_signing_requirement": "identifier \"\(helper)\"",
      ]
      try JSONSerialization.data(withJSONObject: descriptor).write(
        to: directory.appendingPathComponent("release.json"))
      try key.write(to: directory.appendingPathComponent("trust-root.ed25519.pub"))
      return directory
    }
  }
#endif
