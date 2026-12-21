import AuroraAppleInstallerTrustCore
import SwiftUI

/// All done (unified Finish screen for both flavours): Omarchy reveals its
/// wordmark via `OmarchyLaserEtch` (matching upstream `omarchy-install-dashboard`);
/// Aurora shows the Aurora + target marks over a glow. Both share the same
/// compact layout, two startup facts, and keyboard-first Reboot/Restart action,
/// fitting cleanly at 800×580, 840×680, and larger without clipping.
struct InstallerDoneView<Actions: View>: View {
  let headline: String
  let detail: String
  let targetName: String
  let restartMessage: String?
  let actions: Actions

  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.installerArtworkSettled) private var settled
  @AccessibilityFocusState private var headlineFocused: Bool
  @State private var celebrated = false

  init(
    headline: String, detail: String, targetName: String, restartMessage: String?,
    @ViewBuilder actions: () -> Actions
  ) {
    self.headline = headline
    self.detail = detail
    self.targetName = targetName
    self.restartMessage = restartMessage
    self.actions = actions()
  }

  /// The new system's registry entry, for its logo.
  private var target: DistributionDescriptor? {
    DistributionRegistry.all.first { $0.shortTitle == targetName }
  }

  /// The glow's one swell: 600 ms, once.
  private static var celebrate: Double { 0.6 }

  var body: some View {
    VStack(spacing: 0) {
      Spacer(minLength: Space.m)
      VStack(spacing: Space.m) {
        if let flavourDone = flavour.artwork.doneMark() {
          flavourDone
            .padding(.bottom, Space.xs)
        } else {
          marks
        }
        Text(headline)
          .font(Font.largeTitle.weight(.bold))
          .foregroundStyle(flavour.palette.text.color)
          .accessibilityAddTraits(.isHeader)
          .accessibilityFocused($headlineFocused)
        Text(detail)
          .font(InstallerTheme.body)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: 520)
        HStack(spacing: Space.m) {
          fact(InstallerDoneCopy.startsByDefault, value: targetName, logo: true)
          fact(
            InstallerDoneCopy.alsoOnThisMac, value: InstallerDoneCopy.macOSUntouched, logo: false)
        }
        .frame(maxWidth: 528)
        .padding(.top, Space.xs)
        if let restartMessage {
          CautionCallout(text: restartMessage).multilineTextAlignment(.leading)
            .frame(maxWidth: 528)
        }
        HStack(spacing: Space.m) { actions }
          .padding(.top, Space.s)
      }
      .multilineTextAlignment(.center)
      .offset(y: celebrated || reduceMotion || settled ? 0 : Space.m)
      .opacity(celebrated || reduceMotion || settled ? 1 : 0)
      Spacer(minLength: Space.m)
      if let mark = flavour.artwork.footerMark() {
        mark.padding(.bottom, Space.l)
      }
    }
    .padding(.horizontal, InstallerPage<EmptyView, EmptyView, EmptyView>.margin)
    .frame(maxWidth: .infinity, maxHeight: .infinity)
    .background(alignment: .top) { InstallerBackdrop(strength: celebrated ? 1.4 : 1) }
    .background(flavour.palette.background.color)
    .onAppear {
      headlineFocused = true
      guard !reduceMotion && !settled else {
        celebrated = true
        return
      }
      withAnimation(.easeOut(duration: Self.celebrate)) { celebrated = true }
    }
  }

  /// The flavour's mark, a plus, and the new system's logo, over a glow.
  private var marks: some View {
    HStack(spacing: Space.l) {
      BrandImage(flavour.logo, in: flavour.logoSubdirectory)
        .frame(width: 52, height: 52)
      Image(systemName: "plus")
        .font(InstallerTheme.heading)
        .foregroundStyle(flavour.palette.tertiaryText.color)
      if let target {
        TargetLogo(target: target, size: 52)
      }
    }
    .background {
      if !reduceTransparency {
        Circle()
          .fill(
            RadialGradient(
              colors: flavour.palette.glow.map { $0.color.opacity(0.35) } + [.clear],
              center: .center, startRadius: 0, endRadius: 100)
          )
          .frame(width: 200, height: 200)
          .scaleEffect(celebrated || reduceMotion || settled ? 1 : 0.6)
          .opacity(celebrated || reduceMotion || settled ? 1 : 0)
          .accessibilityHidden(true)
      }
    }
    .accessibilityHidden(true)
  }

  private func fact(_ title: String, value: String, logo: Bool) -> some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      Text(title)
        .font(InstallerTheme.caption)
        .foregroundStyle(flavour.palette.secondaryText.color)
      HStack(spacing: Space.s) {
        if logo, let target {
          TargetLogo(target: target, size: 20)
        }
        Text(value)
          .font(InstallerTheme.label)
          .foregroundStyle(flavour.palette.text.color)
          .lineLimit(1)
      }
    }
    .multilineTextAlignment(.leading)
    .padding(Space.m)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
        .fill(flavour.palette.surface.color)
    )
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.cardRadius, style: .continuous)
        .strokeBorder(
          contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.5 : 1)
    )
    .accessibilityElement(children: .combine)
    .accessibilityLabel("\(title): \(value)")
  }
}

#Preview("Done") {
  InstallerDoneView(
    headline: "Installed Omarchy",
    detail: "Restart your Mac to start Omarchy.",
    targetName: "Omarchy", restartMessage: nil
  ) {
    Button("Reboot Now") {}.auroraPrimaryButton()
  }
  .frame(width: 840, height: 680)
  .environment(\.installerFlavour, .omarchy)
}

/// All done's own words. Outside the view: a generic type can't hold static
/// stored properties.
enum InstallerDoneCopy {
  static let startsByDefault = "Starts by default"
  static let alsoOnThisMac = "Also on this Mac"
  static let macOSUntouched = "macOS, untouched"
}
