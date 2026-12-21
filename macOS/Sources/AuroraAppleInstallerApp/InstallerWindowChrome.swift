import SwiftUI

/// The installer window's content with Developer mode's badge. The app's
/// window and the screenshot tests compose it the same way.
///
/// Every `InstallerMasthead` draws the badge as a row under its title, from
/// the `developerModeTurnOff` environment value set here, so it never covers
/// the title. A screen without a masthead keeps the badge in a band at the
/// top, which moves its content down instead of covering it.
struct InstallerWindowChrome<Content: View>: View {
  let developerMode: Bool
  let onTurnOffDeveloperMode: () -> Void
  /// Whether the screen draws an `InstallerMasthead`, which then shows the badge.
  var showsMasthead = true
  @ViewBuilder let content: Content

  private var turnOff: (() -> Void)? { developerMode ? onTurnOffDeveloperMode : nil }
  @Environment(\.installerFlavour) private var flavour

  var body: some View {
    content
      .environment(\.developerModeTurnOff, turnOff)
      // Developer mode's colour replaces the accent on every control.
      .environment(\.installerFlavour, developerMode ? flavour.inDeveloperMode : flavour)
      .safeAreaInset(edge: .top, spacing: 0) {
        if developerMode, !showsMasthead {
          DeveloperModeBadge(onTurnOff: onTurnOffDeveloperMode)
            .fixedSize()
            .padding(.top, Space.s)
            .frame(maxWidth: .infinity)
        }
      }
  }
}

extension View {
  /// The installer window's size limits, type and background: content runs
  /// under the hidden title bar.
  func installerWindowStyle() -> some View {
    frame(minWidth: 800, maxWidth: .infinity, minHeight: 580, maxHeight: .infinity)
      .ignoresSafeArea(.container, edges: .top)
      .auroraTypography()
      // The window itself takes the theme colour, title bar included, so the
      // translucent system title bar never tints from the wallpaper behind.
      .containerBackground(InstallerTheme.window, for: .window)
  }
}
