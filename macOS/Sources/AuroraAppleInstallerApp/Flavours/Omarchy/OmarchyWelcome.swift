import AuroraAppleInstallerTrustCore
import SwiftUI

/// The Omarchy flavour's first screen, in place of any distribution picker:
/// the pixel wordmark, Omarchy's upstream greeter tagline ("Beautiful, Fun &
/// Agentic Linux by DHH"), two concise Apple silicon facts, and the Osaka
/// Jade terminal card. The page template draws the masthead, the step bar,
/// the credit footer ("Made with ♥ by Omarchy Team M & The Community" +
/// "Powered by Aurora") and the primary Install Omarchy button (Return).
struct OmarchyWelcome: View {
  let target: any InstallTarget
  var strings: OmarchyStrings = .current
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast

  static let terminalWidth: CGFloat = 290
  static let terminalHeight: CGFloat = 210
  /// The wordmark's width (405 by 95 for 81 by 19 cells).
  static let wordmarkWidth: CGFloat = 350

  var body: some View {
    HStack(alignment: .center, spacing: Space.xl) {
      copy.frame(maxWidth: .infinity, alignment: .leading)
      terminal.frame(width: Self.terminalWidth)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity)
  }

  private var copy: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      OmarchyWordmark()
        .frame(maxWidth: Self.wordmarkWidth, alignment: .leading)
        .accessibilityLabel(target.displayName)
      Text(strings.greeterTagline)
        .font(Font.title2.weight(.bold))
        .foregroundStyle(flavour.palette.text.color)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
        .padding(.top, Space.s)
      Text(Self.pitch(for: target))
        .font(InstallerTheme.body)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .fixedSize(horizontal: false, vertical: true)
      VStack(alignment: .leading, spacing: Space.xs) {
        fact("macOS stays as it is")
        fact("One restart to finish")
      }
      .padding(.top, Space.xxs)
    }
  }

  /// Concise Apple silicon context beneath the upstream tagline.
  static func pitch(for target: any InstallTarget) -> String {
    "Tuned for Apple silicon. Lives alongside macOS — pick either at startup."
  }

  private func fact(_ text: String) -> some View {
    HStack(spacing: Space.s) {
      Image(systemName: "checkmark.circle.fill")
        .imageScale(.small)
        .foregroundStyle(flavour.palette.accent.color)
        .accessibilityHidden(true)
      Text(text).font(InstallerTheme.body).foregroundStyle(flavour.palette.text.color)
    }
    .accessibilityElement(children: .combine)
  }

  /// "~ omarchy / arch · hyprland / theme: osaka jade / > ready when you are_",
  /// decoration only.
  private var terminal: some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      Text("~ omarchy").foregroundStyle(flavour.palette.accent.color)
      Text("arch · hyprland").foregroundStyle(flavour.palette.secondaryText.color)
      Text("theme: osaka jade").foregroundStyle(flavour.palette.secondaryText.color)
      HStack(spacing: 0) {
        Text("> ready when you are").foregroundStyle(flavour.palette.text.color)
        BlinkingCursor(animated: !reduceMotion)
          .foregroundStyle(flavour.palette.accent.color)
      }
      .padding(.top, Space.s)
      HStack(spacing: Space.xs) {
        Rectangle().fill(flavour.palette.accent.color)
        Rectangle().fill(flavour.palette.raised.color)
        Rectangle().fill(flavour.palette.raised.color)
      }
      .frame(width: 96, height: 8)
      .padding(.top, Space.l)
    }
    .font(.system(.callout, design: .monospaced))
    .padding(Space.l)
    .frame(maxWidth: .infinity, minHeight: Self.terminalHeight, alignment: .topLeading)
    .background(
      flavour.palette.surface.color, in: RoundedRectangle(cornerRadius: InstallerTheme.cardRadius)
    )
    .overlay {
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius)
        .strokeBorder(
          contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.5 : 1)
    }
    .accessibilityHidden(true)
  }
}

/// The terminal card's "_", blinking every 1.1 s; still with Reduce Motion
/// or in settled artwork (the screenshot harness).
private struct BlinkingCursor: View {
  var animated: Bool
  @Environment(\.installerArtworkSettled) private var settled

  static let period: TimeInterval = 1.1

  var body: some View {
    TimelineView(.animation(minimumInterval: Self.period / 2, paused: !animated || settled)) {
      context in
      let phase = context.date.timeIntervalSinceReferenceDate
        .truncatingRemainder(dividingBy: Self.period)
      Text("_").opacity(!animated || settled || phase < Self.period / 2 ? 1 : 0)
    }
  }
}

#Preview("Omarchy welcome") {
  OmarchyWelcome(target: DistributionDescriptor.omarchy)
    .padding(40)
    .frame(width: 840, height: 480)
    .environment(\.installerFlavour, .omarchy)
}
