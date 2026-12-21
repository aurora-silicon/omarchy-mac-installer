#if os(macOS)
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class OmarchyFlavourGatingTests: XCTestCase {
    func testOmarchyFlavourHasEmptyAlternatesAndNoDistributionPicker() {
      let omarchy = InstallerFlavour.omarchy
      XCTAssertEqual(omarchy.alternates, [])
      XCTAssertFalse(omarchy.allowsDistributionPicker)
      XCTAssertFalse(omarchy.showsVisibleEncryptionOption)
      XCTAssertTrue(omarchy.has(.review))
      XCTAssertTrue(omarchy.hiddenOptions.contains { $0.kind == .encryption && $0.key == "e" })

      // Aurora keeps all alternates and visible encryption option.
      let aurora = InstallerFlavour.aurora
      XCTAssertNil(aurora.alternates)
      XCTAssertTrue(aurora.allowsDistributionPicker)
      XCTAssertTrue(aurora.showsVisibleEncryptionOption)
    }

    func testNoNonOmarchyDistributionIsReachableInOmarchyFlavour() {
      let omarchy = InstallerFlavour.omarchy
      let all = DistributionRegistry.all
      let devOn = DeveloperMode.distributions(isOn: true)
      let devOff = DeveloperMode.distributions(isOn: false)

      for input in [all, devOn, devOff] {
        let offered = omarchy.offered(from: input)
        XCTAssertEqual(offered.map(\.targetID), ["omarchy"])
        XCTAssertTrue(omarchy.isSingleTarget(offered))

        let shown = AuroraWelcomeView.shown(input, in: omarchy)
        XCTAssertEqual(shown.map(\.targetID), ["omarchy"])
      }
    }

    func testOmarchyFlavourClampsAnySavedOrExternalSelectionToOmarchy() {
      let omarchy = InstallerFlavour.omarchy
      for distro in AuroraDistribution.allCases {
        let clamped = omarchy.clampSelection(AuroraInstallationSelection(distribution: distro))
        XCTAssertEqual(clamped.distribution, .omarchy, "Failed to clamp \(distro)")
      }
      // Aurora leaves explicit selections untouched.
      let fedora = InstallerFlavour.aurora.clampSelection(
        AuroraInstallationSelection(distribution: .fedora))
      XCTAssertEqual(fedora.distribution, .fedora)
    }

    func testDeveloperModeInstallButtonNeverSaysChooseADistributionInOmarchy() {
      let omarchyAction = DeveloperBootMode.install.primaryAction(
        allowsDistributionPicker: InstallerFlavour.omarchy.allowsDistributionPicker)
      XCTAssertFalse(omarchyAction.localizedCaseInsensitiveContains("distribution"))
      XCTAssertEqual(omarchyAction, "Continue to Omarchy")

      let auroraAction = DeveloperBootMode.install.primaryAction(
        allowsDistributionPicker: InstallerFlavour.aurora.allowsDistributionPicker)
      XCTAssertEqual(auroraAction, "Choose a Distribution")
    }
  }
#endif
