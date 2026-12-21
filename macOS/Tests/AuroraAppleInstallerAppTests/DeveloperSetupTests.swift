#if os(macOS)
  import AppKit
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import SwiftUI
  import XCTest
  @testable import AuroraAppleInstallerApp

  @MainActor
  final class DeveloperSetupTests: XCTestCase {
    // When Edge and the default coincide, the menu omits the duplicate row.
    // Exercise a distinct Edge choice independently of the current board policy.
    private let edgeOption = DeveloperStubOption(request: "27.3", note: "Edge", isDefault: false)

    private func request(
      _ stub: DeveloperStubOption, custom: String = "", mode: DeveloperBootMode = .chainload,
      stage1: String = "", stage2: String = ""
    ) -> DeveloperSetupRequest {
      DeveloperSetupRequest(
        stub: stub, customStub: custom, mode: mode, stubName: "Aurora Developer",
        stubSize: "2.5 GB", customStage1Path: stage1, customStage2Path: stage2)
    }

    func testTheSelectorMatchesEachBoardsRealPolicyAndNeverOffersUnsupportedStubs() {
      // Simulated MacBook Neo (apple,j700): minimum 26.6, never offers 13.5, 6.0 GB stub.
      let neo = SimulatedDeveloperSetup()
      XCTAssertEqual(neo.stubOptions.map(\.title), ["27.2 (Qualified Default)", "Custom"])
      XCTAssertFalse(neo.stubOptions.contains { $0.request == "13.5" })
      XCTAssertEqual(neo.stubOptions.filter(\.isDefault).count, 1)
      XCTAssertEqual(neo.defaultStubSize, "6.0 GB")

      // M2 MacBook Air (apple,j413): qualified default 27.2 since #336, 6.0 GB stub.
      let j413 = SimulatedDeveloperSetup(deviceIdentifier: "apple,j413")
      XCTAssertEqual(j413.stubOptions.map(\.title), ["27.2 (Qualified Default)", "Custom"])
      XCTAssertEqual(j413.defaultStubSize, "6.0 GB")

      // 27.2-only board (apple,j704): qualified default 27.2, no 13.5, no duplicate Edge row.
      let j704 = SimulatedDeveloperSetup(deviceIdentifier: "apple,j704")
      XCTAssertEqual(j704.stubOptions.map(\.title), ["27.2 (Qualified Default)", "Custom"])
      XCTAssertEqual(j704.defaultStubSize, "6.0 GB")

      // M4 Pro (apple,j616s): hardware launch 15.1, qualified default 27.2, 6.0 GB stub.
      let j616s = SimulatedDeveloperSetup(deviceIdentifier: "apple,j616s")
      XCTAssertEqual(j616s.stubOptions.map(\.title), ["27.2 (Qualified Default)", "Custom"])
      XCTAssertEqual(j616s.defaultStubSize, "6.0 GB")

      // Live backend also uses the board policy when given a board id, and ends in Custom.
      let liveNeo = LiveDeveloperSetup(deviceIdentifier: "apple,j700")
      XCTAssertEqual(liveNeo.stubOptions.map(\.title), ["27.2 (Qualified Default)", "Custom"])
      XCTAssertEqual(LiveDeveloperSetup().stubOptions.last, DeveloperStubOption.custom)
    }

    func testTheDefaultStubAsksForNoOverrideAndCustomAsksForWhatWasTyped() {
      let options = SimulatedDeveloperSetup().stubOptions
      XCTAssertNil(request(options[0]).requestedStub)
      XCTAssertEqual(request(edgeOption).requestedStub, "27.3")
      XCTAssertEqual(request(.custom, custom: " 24D60 ").requestedStub, "24D60")
      XCTAssertNil(request(.custom, custom: "  ").requestedStub)
    }

    func testTheCommandLineMatchesTheChoice() {
      let options = SimulatedDeveloperSetup().stubOptions
      XCTAssertEqual(request(options[0]).commandLine, "--chainload")
      XCTAssertEqual(
        request(edgeOption, mode: .chainload).commandLine, "--stub-version 27.3 --chainload")
      XCTAssertEqual(
        request(.custom, custom: "26.6", mode: .install).commandLine,
        "--stub-version 26.6 --proxy-marker")
      XCTAssertEqual(
        request(options[0], mode: .chainload, stage1: "/tmp/aura-boot.macho").commandLine,
        "--chainload --stage1 /tmp/aura-boot.macho")
      XCTAssertEqual(
        request(
          options[0], mode: .install, stage1: "/tmp/aura-boot.macho", stage2: "/tmp/boot.bin"
        ).commandLine,
        "--proxy-marker --stage1 /tmp/aura-boot.macho --stage2 /tmp/boot.bin")
    }

    func testOnlyInstallGoesOnToTheChooserAndHasASpaceStep() {
      XCTAssertEqual(DeveloperBootMode.allCases.filter(\.choosesDistribution), [.install])
      for mode in DeveloperBootMode.allCases {
        let hasSpace = mode.stepBar.contains { $0.steps.contains(.space) }
        XCTAssertEqual(hasSpace, mode == .install, mode.rawValue)
      }
    }

    func testTheLiveInstallerSupportsInstallModeAndStubLayout() {
      let live = LiveDeveloperSetup()
      XCTAssertEqual(DeveloperBootMode.allCases.filter { live.supports($0) }, [.install])
      XCTAssertTrue(live.setsStubLayout)
      let simulated = SimulatedDeveloperSetup()
      XCTAssertEqual(DeveloperBootMode.allCases.filter { simulated.supports($0) }.count, 2)
    }

    func testTheSimulatedCheckRefusesCautionsAndAsksForTheTick() async {
      // Simulated MacBook Neo (apple,j700): minimum 26.6, qualified default 27.2.
      let backend = SimulatedDeveloperSetup()
      let options = backend.stubOptions
      let qualified = await backend.check(request(options[0]))
      XCTAssertEqual(qualified, DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: false))
      let edge = await backend.check(request(edgeOption))
      XCTAssertEqual(edge, DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: true))
      for tooOld in ["13.5", "15.0", "26.0"] {
        let refused = await backend.check(request(.custom, custom: tooOld))
        XCTAssertEqual(refused.refusal, PlainLanguage.developerStubRefusal(tooOld), tooOld)
      }
      // 26.6 meets Neo's floor but is below qualified default 27.2: caution, not refusal.
      let caution = await backend.check(request(.custom, custom: "26.6"))
      XCTAssertNil(caution.refusal)
      XCTAssertEqual(caution.caution, PlainLanguage.developerStubCaution)
      XCTAssertTrue(caution.needsConfirm)
      // A build identifier ("24D60") has no numeric major to judge; it only needs the tick.
      let build = await backend.check(request(.custom, custom: "24D60"))
      XCTAssertEqual(build, DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: true))
    }

    func testJ616sCustomStubHonorsHardwareLaunchMinimumWhileKeeping272Default() async {
      let backend = SimulatedDeveloperSetup(deviceIdentifier: "apple,j616s")
      for allowed in ["26.6.2", "15.1"] {
        let check = await backend.check(request(.custom, custom: allowed))
        XCTAssertNil(check.refusal, allowed)
        XCTAssertEqual(check.caution, PlainLanguage.developerStubCaution, allowed)
        XCTAssertTrue(check.needsConfirm, allowed)
      }
      let refused = await backend.check(request(.custom, custom: "14.8.3"))
      XCTAssertEqual(refused.refusal, PlainLanguage.developerStubRefusal("14.8.3"))
    }

    func testTheLiveCheckAsksForTheTickOnEveryPickButTheDefault() async throws {
      let live = LiveDeveloperSetup()
      let options = live.stubOptions
      let fallback = await live.check(request(options[0]))
      XCTAssertEqual(fallback, DeveloperStubCheck(refusal: nil, caution: nil, needsConfirm: false))
      // Resolving a stub reads this Mac's board against the sealed policy,
      // which refuses a virtual Mac (unsupportedDevice).
      let model = (try? AppleSiliconHostInspector().inspectIdentity().model) ?? "VirtualMac"
      try XCTSkipIf(
        model.hasPrefix("VirtualMac"), "Resolving a stub needs a supported physical Mac.")
      let edge = await live.check(request(.custom, custom: "27.2"))
      XCTAssertNil(edge.refusal)
      XCTAssertTrue(edge.needsConfirm)
    }

    func testTheQualifiedDefaultRunsWithoutTheTick() async {
      let backend = SimulatedDeveloperSetup()
      let pick = request(backend.stubOptions[0])
      var gate = DeveloperStubGate()
      XCTAssertNil(gate.blockedReason(for: pick))
      let checked = await backend.check(pick)
      gate.record(checked, for: pick)
      XCTAssertNil(gate.blockedReason(for: pick))
    }

    func testEdgeAndCustomWaitForTheTick() async {
      let backend = SimulatedDeveloperSetup()
      for pick in [request(edgeOption), request(.custom, custom: "26.6")] {
        var gate = DeveloperStubGate()
        // Pending: the provisional check already asks for the tick.
        XCTAssertEqual(gate.blockedReason(for: pick), PlainLanguage.developerStubConfirmReason)
        let checked = await backend.check(pick)
        gate.record(checked, for: pick)
        XCTAssertEqual(gate.blockedReason(for: pick), PlainLanguage.developerStubConfirmReason)
        gate.confirm(true, for: pick)
        XCTAssertNil(gate.blockedReason(for: pick))
        gate.confirm(false, for: pick)
        XCTAssertEqual(gate.blockedReason(for: pick), PlainLanguage.developerStubConfirmReason)
      }
    }

    func testATickedPickStillWaitsForItsCheck() {
      let pick = request(edgeOption)
      var gate = DeveloperStubGate()
      gate.confirm(true, for: pick)
      XCTAssertEqual(gate.blockedReason(for: pick), PlainLanguage.developerStubChecking)
    }

    func testARefusalBlocksEvenWhenTicked() async {
      let backend = SimulatedDeveloperSetup()
      let pick = request(.custom, custom: "15.0")
      var gate = DeveloperStubGate()
      let checked = await backend.check(pick)
      gate.record(checked, for: pick)
      gate.confirm(true, for: pick)
      XCTAssertEqual(gate.blockedReason(for: pick), PlainLanguage.developerStubRefusedReason)
    }

    func testANewPickDropsTheTickAndTheOldCheck() async {
      let backend = SimulatedDeveloperSetup()
      let edge = request(edgeOption)
      var gate = DeveloperStubGate()
      let checked = await backend.check(edge)
      gate.record(checked, for: edge)
      gate.confirm(true, for: edge)
      XCTAssertNil(gate.blockedReason(for: edge))

      // Another pick is neither ticked nor judged by Edge's check.
      let refused = request(.custom, custom: "15.0")
      XCTAssertFalse(gate.isConfirmed(for: refused))
      XCTAssertEqual(gate.check(for: refused), .provisional(for: refused))
      // Typing more is a new pick too; spaces around it are not.
      XCTAssertNotEqual(
        request(.custom, custom: "26").stubPick, request(.custom, custom: "26.0").stubPick)
      XCTAssertEqual(
        request(.custom, custom: "26.0 ").stubPick, request(.custom, custom: "26.0").stubPick)

      // The screen clears the tick on every pick change, so coming back to
      // Edge starts unticked.
      gate.clearConfirmation()
      XCTAssertFalse(gate.isConfirmed(for: edge))
      XCTAssertEqual(gate.blockedReason(for: edge), PlainLanguage.developerStubConfirmReason)
    }

    func testTheStubCheckCopyFollowsTheRules() {
      for text in [
        PlainLanguage.developerStubRefusal("15.0"), PlainLanguage.developerStubCaution,
        PlainLanguage.developerStubConfirm, PlainLanguage.developerStubRefusedReason,
        PlainLanguage.developerStubConfirmReason, PlainLanguage.developerStubChecking,
      ] {
        XCTAssertFalse(text.contains("!"), text)
        XCTAssertFalse(text.contains("'"), text)
        XCTAssertFalse(text.contains("\n"), text)
      }
      XCTAssertEqual(PlainLanguage.developerStubConfirm, "Use an unqualified stub at my own risk")
    }

    func testTheModesUseRyansNames() {
      XCTAssertEqual(
        DeveloperBootMode.allCases.map(\.title),
        ["Chainload (+ Stage 2)", "Install"])
      XCTAssertEqual(PlainLanguage.developerStubNameDefault, "Aurora Developer")
      XCTAssertEqual(AuraProxyMarker.fileName, "aura-proxy")
    }

    func testCustomStage1PathAndCopyRules() {
      let mode = DeveloperMode()
      mode.isOn = true
      mode.customStage1Path = " /tmp/custom-stage1.macho "
      XCTAssertEqual(mode.customStage1Path, "/tmp/custom-stage1.macho")
      XCTAssertEqual(
        DeveloperMode.stage1Argument(["aurora-installer", "--stage1", "/tmp/a.macho"]),
        "/tmp/a.macho")
      XCTAssertEqual(
        DeveloperMode.stage1Argument(["aurora-installer", "--stage1=/tmp/b.bin"]),
        "/tmp/b.bin")
      mode.isOn = false
      XCTAssertNil(mode.customStage1Path)
      for text in [
        PlainLanguage.developerStage1Label, PlainLanguage.developerStage1Prompt,
        PlainLanguage.developerStage1Choose, PlainLanguage.developerStage1Clear,
        PlainLanguage.developerReplaceStage1Tool,
      ] {
        XCTAssertFalse(text.contains("!"), text)
        XCTAssertFalse(text.contains("'"), text)
        XCTAssertFalse(text.contains("\n"), text)
      }
    }

    func testDeveloperModeUsesTheDeveloperColourInEveryFlavour() {
      for flavour in [InstallerFlavour.aurora, .omarchy] {
        let developer = flavour.inDeveloperMode.palette
        XCTAssertEqual(developer.accent, flavour.palette.developer)
        XCTAssertEqual(developer.primary, flavour.palette.developer)
        XCTAssertEqual(developer.link, flavour.palette.developer)
        XCTAssertNotEqual(flavour.palette.developer, flavour.palette.accent)
        XCTAssertTrue(flavour.allowsDeveloperMode)
      }
    }

    func testPalettesFollowSystemAppearanceAndAccentColour() {
      for flavour in [InstallerFlavour.aurora, .omarchy] {
        let palette = flavour.palette
        XCTAssertEqual(palette.primary, .system(.accent))
        XCTAssertEqual(palette.accent, .system(.accent))
        XCTAssertEqual(palette.link, .system(.link))
        XCTAssertEqual(palette.background, InstallerPalette.Pair(0xFFFFFF, 0x000000))
        XCTAssertEqual(palette.surface, InstallerPalette.Pair(0xF7F8FA, 0x111113))
        XCTAssertEqual(palette.border, InstallerPalette.Pair(0xE2E5EB, 0x26262B))
        XCTAssertEqual(palette.text, .system(.label))
        XCTAssertEqual(palette.secondaryText, .system(.secondaryLabel))
        XCTAssertEqual(palette.tertiaryText, .system(.tertiaryLabel))
        XCTAssertEqual(palette.danger, .system(.systemRed))
        XCTAssertEqual(palette.developer, .system(.systemOrange))
      }
      #if DEBUG || AURORA_PLAYGROUND
        let controls = SimulationControls()
        XCTAssertEqual(controls.appearance, .system)
        XCTAssertNil(controls.appearance.colorScheme)
      #endif
    }

    private func readyHeight(developerMode: Bool) -> CGFloat {
      let plan = PlanDisplay(
        diskTotalBytes: 994_662_584_320, auroraBytes: 137_438_953_472,
        bindingDigest: "sha256:" + String(repeating: "b", count: 64))
      let ready = ReadyToInstallView(
        plan: plan, target: .fedora, selection: AuroraInstallationSelection(),
        allocationBytes: plan.auroraBytes, encryption: nil, encryptionEnabled: false,
        developerMode: developerMode
      ) {
        EmptyView()
      }
      return NSHostingView(rootView: ready.frame(width: 640)).fittingSize.height
    }

    /// Only a Developer mode install permits the host proxy, so only then
    /// does Ready to install (or Space, in a flavour without it) say so.
    func testTheStartupSecurityStatementShowsOnlyInDeveloperMode() {
      XCTAssertFalse(ReadyToInstallView<EmptyView>.showsStartupSecurity(developerMode: false))
      XCTAssertTrue(ReadyToInstallView<EmptyView>.showsStartupSecurity(developerMode: true))
      XCTAssertGreaterThan(readyHeight(developerMode: true), readyHeight(developerMode: false))
      for hasReview in [false, true] {
        XCTAssertFalse(
          OnePageInstallerView.showsStartupSecurityLine(hasReview: hasReview, developerMode: false))
        XCTAssertEqual(
          OnePageInstallerView.showsStartupSecurityLine(hasReview: hasReview, developerMode: true),
          !hasReview)
      }
      for text in [
        PlainLanguage.developerStartupSecurityTitle, PlainLanguage.developerStartupSecurityValue,
        PlainLanguage.developerStartupSecurityCaption, PlainLanguage.developerStartupSecurityLine,
      ] {
        XCTAssertFalse(text.contains("!"), text)
        XCTAssertFalse(text.contains("'"), text)
        XCTAssertFalse(text.contains("\n"), text)
      }
    }
  }

  final class InstallerEasterEggTests: XCTestCase {
    func testTheArchEggNeedsThreeQuickClicks() {
      var counter = RepeatTapCounter(
        needed: InstallerEasterEgg.archClicks, window: InstallerEasterEgg.archWindow)
      let start = Date(timeIntervalSinceReferenceDate: 0)
      XCTAssertFalse(counter.tap(at: start))
      XCTAssertFalse(counter.tap(at: start.addingTimeInterval(0.5)))
      XCTAssertTrue(counter.tap(at: start.addingTimeInterval(1)))
      // It starts again after firing.
      XCTAssertFalse(counter.tap(at: start.addingTimeInterval(1.2)))
    }

    func testSlowClicksNeverShowAnEgg() {
      var counter = RepeatTapCounter(
        needed: InstallerEasterEgg.canaryClicks, window: InstallerEasterEgg.canaryWindow)
      let start = Date(timeIntervalSinceReferenceDate: 0)
      for index in 0..<10 {
        XCTAssertFalse(counter.tap(at: start.addingTimeInterval(Double(index) * 2)))
      }
    }

    func testEggStringsFollowTheCopyRules() {
      for text in [PlainLanguage.easterEggArch, PlainLanguage.easterEggCanary] {
        XCTAssertFalse(text.contains("!"))
        XCTAssertFalse(text.isEmpty)
      }
      XCTAssertEqual(PlainLanguage.easterEggArch, "I use Arch, btw.")
    }

    func testAboutShowsTheHumanVersionFirstAndTheBuildSecond() {
      XCTAssertEqual(
        PlainLanguage.aboutVersion(short: "0.1", build: "2611301059"),
        "Version 0.1 · build 2611301059")
      XCTAssertEqual(PlainLanguage.aboutVersion(short: "0.1", build: "0.1"), "Version 0.1")
      XCTAssertEqual(PlainLanguage.aboutVersion(short: nil, build: "42"), "Build 42")
      XCTAssertEqual(
        PlainLanguage.aboutVersion(short: nil, build: nil), PlainLanguage.aboutVersionUnknown)
    }

    func testEveryFlavourLinksItsSourceAndLicences() {
      for flavour in [InstallerFlavour.aurora, .omarchy] {
        XCTAssertTrue(flavour.aboutLinks.contains { $0.title == "GitHub" }, flavour.productName)
        XCTAssertTrue(flavour.aboutLinks.contains { $0.title == "Licences" }, flavour.productName)
      }
    }
  }
#endif
