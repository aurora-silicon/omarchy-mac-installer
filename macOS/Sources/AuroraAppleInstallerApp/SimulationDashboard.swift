#if DEBUG || AURORA_PLAYGROUND
  import AppKit
  import AuroraAppleInstallerTrustCore
  import AuroraInstallerUXCore
  import SwiftUI

  @MainActor @Observable
  final class SimulationControls {
    enum AppearanceOverride: String, CaseIterable, Identifiable {
      case system = "System"
      case light = "Light"
      case dark = "Dark"
      var id: String { rawValue }
      var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
      }
    }

    var scenario = launchScenario
    var channel = InstallerSimulationEnvironment.launchChannel
    var slow = false
    /// Follows macOS system appearance live by default; testers may override
    /// from the Simulation menu.
    var appearance: AppearanceOverride = .system
    var generation = UUID()
    var environment = InstallerSimulationEnvironment(scenario: launchScenario)
    var canChangeChannel = false
    var session: InstallerSession?
    var previewsRecoveryHandoff = false
    var heldScreen = launchHeldScreen

    static var launchHeldScreen: String {
      let prefix = "--preview-screen="
      return CommandLine.arguments.first(where: { $0.hasPrefix(prefix) })
        .map { String($0.dropFirst(prefix.count)) } ?? ""
    }
    var removalScenario = RemovalPreviewScenario.success

    static var launchScenario: InstallerSimulationScenario {
      let prefix = "--simulate-scenario="
      guard let argument = ProcessInfo.processInfo.arguments.first(where: { $0.hasPrefix(prefix) })
      else { return .success }
      return InstallerSimulationScenario(rawValue: String(argument.dropFirst(prefix.count)))
        ?? .success
    }

    func reset() {
      environment.cancel()
      environment = InstallerSimulationEnvironment(
        scenario: scenario, channel: channel,
        delay: slow ? .seconds(2) : .milliseconds(400))
      generation = UUID()
      canChangeChannel = false
      session = nil
      previewsRecoveryHandoff = false
    }

    func showGuidance() {
      let alert = NSAlert()
      alert.messageText = "Simulation"
      alert.informativeText =
        scenario.guidance + "\n\nUses test data. No accounts, disk changes or restarts."
      alert.addButton(withTitle: "OK")
      alert.runModal()
    }
  }

  struct SimulationDashboard: View {
    @Bindable var controls: SimulationControls
    var selection = InstallerFlavour.current.clampSelection(AuroraInstallationSelection())
    var onSessionAvailable: ((InstallerSession) -> Void)? = nil
    var onRemoveLinux: () -> Void = {}
    var onEraseInstallation: (DiskLayoutDisplay.EraseTarget) -> Void = { _ in }
    var onChooseSystem: (() -> Void)? = nil

    var body: some View {
      Group {
        if controls.previewsRecoveryHandoff {
          RecoveryHandoffView(volumeName: "Aurora")
        } else {
          OnePageInstallerView(
            environment: controls.environment, channel: controls.channel,
            selection: selection, startAtPlan: true,
            onChannelAvailability: { controls.canChangeChannel = $0 },
            onSessionAvailable: {
              controls.session = $0
              onSessionAvailable?($0)
            },
            onRemoveLinux: onRemoveLinux,
            onEraseInstallation: onEraseInstallation,
            onChooseSystem: onChooseSystem
          )
          .id(controls.generation)
          .task { await continueAtLaunch() }
        }
      }
      .preferredColorScheme(controls.appearance.colorScheme)
      .onChange(of: controls.scenario) { _, _ in controls.reset() }
      .onChange(of: controls.slow) { _, _ in controls.reset() }
      .onChange(of: controls.channel) { _, _ in controls.reset() }
    }

    private func continueAtLaunch() async {
      guard ProcessInfo.processInfo.arguments.contains("--simulate-continue") else { return }
      for _ in 0..<100 {
        if Task.isCancelled { return }
        if let session = controls.session, case .welcome = session.phase {
          await session.continueToPlan()
          return
        }
        try? await Task.sleep(for: .milliseconds(100))
      }
    }
  }
#endif
