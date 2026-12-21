import SwiftUI

/// Every installer button: filled for the page's one default action, a
/// raised neutral for the others. Each state reads at a glance: hover
/// lightens, a press presses in, keyboard focus draws the system ring on
/// the button's shape, and a disabled button loses its colour, so an enabled
/// Continue never looks grey (it keeps its fill in an inactive window too).
struct InstallerButtonStyle: ButtonStyle {
  enum Role: Sendable {
    /// The page's default action, filled with the flavour's primary colour.
    case primary
    case secondary
    /// Erase and other destructive actions: a neutral button with red text,
    /// never the default action.
    case destructive
  }

  var role: Role

  func makeBody(configuration: Configuration) -> some View {
    InstallerButtonBody(configuration: configuration, role: role)
  }
}

private struct InstallerButtonBody: View {
  let configuration: ButtonStyleConfiguration
  let role: InstallerButtonStyle.Role
  @Environment(\.isEnabled) private var isEnabled
  @Environment(\.controlSize) private var controlSize
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast
  @State private var hovered = false

  private var palette: InstallerPalette { flavour.palette }
  private var isLarge: Bool { controlSize == .large || controlSize == .extraLarge }
  private var isDark: Bool { colorScheme == .dark }
  private var shape: Capsule { Capsule(style: .continuous) }

  var body: some View {
    configuration.label
      .font(isLarge ? Font.body.weight(.semibold) : Font.callout.weight(.semibold))
      .lineLimit(1)
      .padding(.horizontal, isLarge ? (role == .primary ? 22 : 18) : 14)
      .frame(minWidth: isLarge ? 92 : nil, minHeight: isLarge ? 36 : 28)
      .foregroundStyle(foreground)
      .background {
        ZStack {
          shape.fill(fill)
          if isEnabled && role == .primary {
            shape.fill(
              LinearGradient(
                colors: [
                  Color.white.opacity(0.18),
                  Color.clear,
                  Color.black.opacity(0.08),
                ],
                startPoint: .top, endPoint: .bottom))
          }
        }
      }
      .overlay {
        shape.strokeBorder(borderGradient, lineWidth: contrast == .increased ? 1.5 : 1)
      }
      .brightness(hovered && isEnabled && !configuration.isPressed ? 0.05 : 0)
      .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
      .contentShape(shape)
      .contentShape(.focusEffect, shape)
      .onHover { hovered = $0 }
      .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
      .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: hovered)
  }

  private var fill: Color {
    guard isEnabled else {
      return isDark ? Color.white.opacity(0.05) : Color.black.opacity(0.04)
    }
    switch role {
    case .primary:
      return configuration.isPressed
        ? palette.primary.color.opacity(0.86) : palette.primary.color
    case .secondary, .destructive:
      if configuration.isPressed {
        return isDark ? Color.white.opacity(0.13) : Color.black.opacity(0.09)
      }
      return isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.045)
    }
  }

  private var foreground: Color {
    guard isEnabled else { return palette.tertiaryText.color.opacity(0.8) }
    switch role {
    case .primary: return palette.onPrimary.color
    case .secondary: return palette.text.color
    case .destructive: return palette.danger.color
    }
  }

  private var borderGradient: LinearGradient {
    guard isEnabled else {
      return LinearGradient(
        colors: [palette.border.color, palette.border.color], startPoint: .top, endPoint: .bottom)
    }
    switch role {
    case .primary:
      return LinearGradient(
        colors: [
          Color.white.opacity(0.36),
          Color.white.opacity(isDark ? 0.10 : 0.06),
        ],
        startPoint: .top, endPoint: .bottom)
    case .secondary, .destructive:
      if contrast == .increased {
        return LinearGradient(
          colors: [palette.strongBorder.color, palette.strongBorder.color],
          startPoint: .top, endPoint: .bottom)
      }
      return LinearGradient(
        colors: [
          isDark ? Color.white.opacity(0.20) : Color.black.opacity(0.10),
          isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.14),
        ],
        startPoint: .top, endPoint: .bottom)
    }
  }
}

/// A text button in the link colour: Change, Back to Omarchy, Details.
struct InstallerLinkButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    InstallerLinkBody(configuration: configuration)
  }
}

private struct InstallerLinkBody: View {
  let configuration: ButtonStyleConfiguration
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.isEnabled) private var isEnabled
  @State private var hovered = false

  var body: some View {
    configuration.label
      .font(Font.callout.weight(.medium))
      .foregroundStyle(
        isEnabled ? flavour.palette.link.color : flavour.palette.tertiaryText.color
      )
      .underline(hovered && isEnabled)
      .opacity(configuration.isPressed ? 0.7 : 1)
      .contentShape(Rectangle())
      .contentShape(.focusEffect, RoundedRectangle(cornerRadius: 4, style: .continuous))
      .pointerStyle(isEnabled ? .link : .default)
      .onHover { hovered = $0 }
  }
}

#Preview("Buttons") {
  VStack(alignment: .leading, spacing: 16) {
    HStack {
      Button("Back") {}.auroraSecondaryButton()
      Button("Continue") {}.auroraPrimaryButton()
      Button("Continue") {}.auroraPrimaryButton().disabled(true)
    }
    HStack {
      Button("Erase…") {}.auroraDangerButton()
      Button("Change") {}.buttonStyle(InstallerLinkButtonStyle())
    }
  }
  .padding(40)
  .background(InstallerTheme.window)
}
