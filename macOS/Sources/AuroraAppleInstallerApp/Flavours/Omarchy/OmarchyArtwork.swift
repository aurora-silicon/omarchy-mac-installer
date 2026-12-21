import SwiftUI

/// The Omarchy flavour's artwork for the shared screens: its mark in the
/// masthead, its welcome instead of the chooser, the real `progress-icon.sh`
/// mark on Installing, the `laseretch` wordmark reveal on Finish, and the
/// credit with "Powered by Aurora" in every footer.
struct OmarchyArtwork: FlavourArtwork {
  @MainActor func mastheadTitle(_ productName: String) -> AnyView? {
    AnyView(OmarchyProductMark())
  }

  @MainActor func welcome(target: any InstallTarget, onContinue: @escaping () -> Void)
    -> AnyView?
  {
    AnyView(OmarchyWelcome(target: target))
  }

  @MainActor func installing() -> AnyView {
    AnyView(OmarchyProgressMark(perMille: 500).frame(width: 152, height: 152))
  }

  @MainActor func doneMark() -> AnyView? {
    AnyView(OmarchyDoneWordmark())
  }

  @MainActor func footerMark() -> AnyView? {
    AnyView(OmarchyCredit())
  }

  @MainActor func aboutCard() -> AnyView? {
    AnyView(BuiltOnAuroraCard())
  }
}

/// The Omarchy finish-screen wordmark: runs `OmarchyLaserEtch` (matching
/// upstream `omarchy-install-dashboard`'s `render_finish`), adapting its
/// settled green to light/dark mode and drawing settled immediately when
/// Reduce Motion or screenshot settlement is active.
private struct OmarchyDoneWordmark: View {
  @Environment(\.colorScheme) private var colorScheme

  var body: some View {
    OmarchyLaserEtch(settle: colorScheme == .dark ? 0x8BCF5A : 0x3E7F1C)
      .frame(maxWidth: 460)
      .frame(height: 64)
  }
}
