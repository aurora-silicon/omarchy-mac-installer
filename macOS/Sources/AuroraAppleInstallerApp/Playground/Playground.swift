import AppKit
import SwiftUI

/// A playground build (`AURORA_PLAYGROUND=1`, see Package.swift) is a release
/// build that carries the simulation and starts in it, so a person can click
/// through every screen without touching a disk. Use Real Disk… relaunches
/// the same app with `--live` after a confirmation. A normal release build
/// compiles none of this: `isAvailable` is false and `isSimulating` false.
enum Playground {
  /// The launch argument that leaves the simulation.
  static let liveArgument = "--live"

  static var isAvailable: Bool {
    #if AURORA_PLAYGROUND
      true
    #else
      false
    #endif
  }

  /// A preview bundle (`AuroraPreviewOnly`, Packaging/build-aurora-preview.sh)
  /// is ad-hoc signed and never runs on the real disk.
  static var isPreviewOnly: Bool {
    Bundle.main.object(forInfoDictionaryKey: "AuroraPreviewOnly") as? Bool == true
  }

  /// This launch runs the simulation. A preview bundle always does.
  static var isSimulating: Bool {
    isAvailable && (isPreviewOnly || !ProcessInfo.processInfo.arguments.contains(liveArgument))
  }

  /// Use Real Disk… is offered only by a signed playground build.
  static var offersRealDisk: Bool { isSimulating && !isPreviewOnly }

  /// Opens a new instance of this app on the real disk and ends this one.
  @MainActor static func relaunchLive() {
    guard offersRealDisk else { return }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.arguments = [liveArgument]
    configuration.createsNewApplicationInstance = true
    // The new instance needs the one-instance lease this one holds.
    releaseInstanceLease()
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: configuration) {
      _, _ in
      Task { @MainActor in NSApplication.shared.terminate(nil) }
    }
  }
}

/// The playground's badge at the bottom left of the window: "Simulation" and
/// Use Real Disk…, which asks first.
struct PlaygroundBadge: View {
  @State private var confirming = false
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    HStack(spacing: Space.s) {
      Label("Simulation", systemImage: "play.circle.fill")
        .font(Font.caption.weight(.semibold))
        .foregroundStyle(flavour.palette.onAccent.color)
        .padding(.horizontal, Space.s).padding(.vertical, 3)
        .background(Capsule().fill(flavour.palette.accent.color))
      if Playground.offersRealDisk {
        Button("Use Real Disk…") { confirming = true }
          .buttonStyle(InstallerLinkButtonStyle())
      }
    }
    .confirmationDialog(
      "Use the real disk?", isPresented: $confirming, titleVisibility: .visible
    ) {
      Button("Relaunch on the Real Disk") { Playground.relaunchLive() }
      Button("Stay in the Simulation", role: .cancel) {}
    } message: {
      Text("The installer quits and opens again. From then on, it changes this Mac’s disk.")
    }
    .accessibilityElement(children: .contain)
  }
}

extension View {
  /// Adds the playground badge in a playground build's simulation; does
  /// nothing otherwise.
  @ViewBuilder func playgroundBadge() -> some View {
    if Playground.isSimulating {
      safeAreaInset(edge: .bottom, alignment: .leading, spacing: 0) {
        PlaygroundBadge().padding(.leading, 40).padding(.bottom, Space.s)
      }
    } else {
      self
    }
  }
}
