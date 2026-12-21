import AuroraDesignTokens
import AuroraInstallerUXCore
import SwiftUI

/// Shown under the masthead's title while Developer mode is on, so nobody
/// installs from a developer channel without knowing it. Its button, or
/// Command-D again, turns Developer mode off. `InstallerMasthead` lays it
/// out from the `developerModeTurnOff` environment value.
struct DeveloperModeBadge: View {
  var onTurnOff: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast
  private var tint: Color { flavour.palette.developer.color }

  var body: some View {
    let pillSize = CGFloat(AuroraDesign.Typography.pill.size)
    return HStack(spacing: Space.xs + 2) {
      Image(systemName: "hammer.fill")
        .font(.system(size: pillSize - 1, weight: .semibold))
        .foregroundStyle(tint).accessibilityHidden(true)
      Text(PlainLanguage.developerModeBadge)
        .font(.system(size: pillSize, weight: .medium))
      Text("·")
        .font(.system(size: pillSize, weight: .medium))
        .foregroundStyle(flavour.palette.secondaryText.color)
        .accessibilityHidden(true)
      Button(PlainLanguage.developerModeLeave, action: onTurnOff)
        .buttonStyle(.borderless).controlSize(.small)
        .font(.system(size: pillSize, weight: .semibold))
        .contentShape(.focusEffect, Capsule(style: .continuous))
        .accessibilityLabel(
          PlainLanguage.developerModeLeave + " " + PlainLanguage.developerModeBadge)
    }
    // Primary-colour text: orange text fails contrast in the light appearance.
    .foregroundStyle(flavour.palette.text.color)
    .padding(.horizontal, 11).padding(.vertical, 4)
    .background(
      Capsule(style: .continuous).fill(tint.opacity(contrast == .increased ? 0.22 : 0.14))
    )
    .overlay(
      Capsule(style: .continuous).strokeBorder(
        tint.opacity(contrast == .increased ? 0.9 : 0.5),
        lineWidth: contrast == .increased ? 1.5 : 1)
    )
    .help(PlainLanguage.developerModeBadgeHelp)
    .accessibilityElement(children: .contain)
    .accessibilityLabel(PlainLanguage.developerModeBadge)
  }
}
