import AppKit
import AuroraInstallerUXCore
import SwiftUI

/// The installer's About window, in place of the standard panel: the mark,
/// the name, the version (the human version first, the build second), one
/// line, the flavour's links, its credit, and a button to the Legal and
/// Trademarks window, which holds every notice.
struct InstallerAboutView: View {
  static let windowID = "about"
  static let size = CGSize(width: 480, height: 560)

  /// The bundle's versions; tests and previews pass their own.
  var shortVersion =
    Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString")
    as? String
  var buildVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.openWindow) private var openWindow
  @Environment(\.dismissWindow) private var dismissWindow
  @State private var egg: String?
  @State private var canaryTaps = RepeatTapCounter(
    needed: InstallerEasterEgg.canaryClicks, window: InstallerEasterEgg.canaryWindow)

  private static let markSize: CGFloat = 96

  var body: some View {
    VStack(spacing: Space.l) {
      Spacer(minLength: Space.xl)
      // The mark carries the hidden canary: a plain click target, not a
      // control, so it adds no focus stop, help tag or VoiceOver element.
      BrandImage(flavour.logo, in: flavour.logoSubdirectory)
        .frame(width: Self.markSize, height: Self.markSize)
        .contentShape(Rectangle())
        .onTapGesture {
          if canaryTaps.tap() { egg = PlainLanguage.easterEggCanary }
        }
        .accessibilityHidden(true)
      VStack(spacing: Space.xs) {
        Text(flavour.productName)
          .font(Font.title2.weight(.bold))
          .foregroundStyle(flavour.palette.text.color)
          .accessibilityAddTraits(.isHeader)
        Text(PlainLanguage.aboutVersion(short: shortVersion, build: buildVersion))
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .textSelection(.enabled)
      }
      Text(flavour.tagline)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .multilineTextAlignment(.center)
        .fixedSize(horizontal: false, vertical: true)
      HStack(spacing: Space.l) {
        ForEach(flavour.aboutLinks) { link in
          Link(link.title, destination: link.url)
            .foregroundStyle(flavour.palette.link.color)
            .pointerStyle(.link)
        }
      }
      if let credit = flavour.credit {
        Text(credit)
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.tertiaryText.color)
          .multilineTextAlignment(.center)
      }
      Spacer(minLength: Space.l)
      if let card = flavour.artwork.aboutCard() { card }
      Button(PlainLanguage.aboutLegalButton) {
        openWindow(id: LegalNoticesView.windowID)
      }
      .auroraSecondaryButton(size: .large)
    }
    .padding(.horizontal, Space.xxl)
    .padding(.bottom, Space.xl)
    .frame(width: Self.size.width, height: Self.size.height)
    .background(alignment: .top) { InstallerBackdrop() }
    .background(flavour.palette.background.color)
    .installerEggToast($egg, bottomPadding: Space.xxl * 2)
    .onExitCommand { dismissWindow(id: Self.windowID) }
  }
}

/// Every legal and trademark notice, word for word (`TrademarkNotice`),
/// spaced as paragraphs. Opened from About and from the Help menu.
struct LegalNoticesView: View {
  static let windowID = "legal"
  static let size = CGSize(width: 520, height: 560)

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.dismissWindow) private var dismissWindow

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(PlainLanguage.legalHeading)
        .font(Font.title2.weight(.bold))
        .foregroundStyle(flavour.palette.text.color)
        .accessibilityAddTraits(.isHeader)
        .padding(.bottom, Space.l)
      ScrollView(.vertical) {
        VStack(alignment: .leading, spacing: Space.m) {
          ForEach(TrademarkNotice.text, id: \.self) { notice in
            Text(notice)
              .foregroundStyle(flavour.palette.secondaryText.color)
              .fixedSize(horizontal: false, vertical: true)
              .frame(maxWidth: .infinity, alignment: .leading)
          }
        }
        .textSelection(.enabled)
      }
      .scrollBounceBehavior(.basedOnSize)
      HStack {
        Spacer()
        Button(PlainLanguage.legalDone) { dismissWindow(id: Self.windowID) }
          .auroraPrimaryButton(size: .large)
          .keyboardShortcut(.defaultAction)
      }
      .padding(.top, Space.l)
    }
    .padding(Space.xxl)
    .frame(width: Self.size.width, height: Self.size.height)
    .background(flavour.palette.background.color)
    .onExitCommand { dismissWindow(id: Self.windowID) }
  }
}

/// About and Help > Legal and Trademarks.
struct InstallerAboutCommands: Commands {
  @Environment(\.openWindow) private var openWindow

  var body: some Commands {
    CommandGroup(replacing: .appInfo) {
      Button("About \(InstallerFlavour.current.productName)") {
        openWindow(id: InstallerAboutView.windowID)
      }
    }
    CommandGroup(after: .help) {
      Button(PlainLanguage.legalWindowTitle) {
        openWindow(id: LegalNoticesView.windowID)
      }
    }
  }
}

#Preview("About, Aurora") {
  InstallerAboutView(shortVersion: "0.2.0", buildVersion: "2611301059")
}

#Preview("About, Omarchy") {
  InstallerAboutView(shortVersion: "1.0", buildVersion: "2612010100")
    .environment(\.installerFlavour, .omarchy)
}

#Preview("Legal") {
  LegalNoticesView()
}
