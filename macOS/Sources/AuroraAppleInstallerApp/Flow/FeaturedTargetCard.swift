import AuroraAppleInstallerTrustCore
import SwiftUI

/// The chooser's hero: the flavour's featured target, already selected. Its
/// logo, name and Recommended tag, its pitch and the flavour's note in the
/// left half, a picture of its desktop in the right half (mockup Main). The
/// card takes the height it is given, up to `maxHeight`; the text is centred
/// in its half. One shape draws the fill, clips both halves and strokes the
/// border, so the picture's wash ends exactly on the border at every corner.
struct FeaturedTargetCard: View {
  let target: DistributionDescriptor
  var note: String?
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

  private static let radius: CGFloat = 16
  private static var shape: RoundedRectangle {
    RoundedRectangle(cornerRadius: radius, style: .continuous)
  }

  nonisolated static func accessibilitySummary(
    target: DistributionDescriptor, note: String?
  ) -> String {
    ["\(target.shortTitle), recommended", target.pitch, note]
      .compactMap { $0 }
      .filter { !$0.isEmpty }
      .joined(separator: ". ")
  }

  var body: some View {
    // Two equal halves on one clean card surface: top-aligned identity + copy
    // on the left, sharp non-rounded desktop screenshot on the right.
    HStack(alignment: .top, spacing: Space.xl) {
      text
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      picture
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
    }
    .padding(Space.xl)
    // Zero minimums: the card is exactly the size it is given, so nothing
    // inside can grow it past its own border.
    .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
    .background(flavour.palette.surface.color)
    .clipShape(Self.shape)
    .overlay(
      Self.shape.strokeBorder(
        contrast == .increased ? flavour.palette.strongBorder.color : flavour.palette.border.color,
        lineWidth: contrast == .increased ? 1.5 : 1)
    )
    .contentShape(Self.shape)
    .accessibilityElement(children: .combine)
    .accessibilityLabel(Self.accessibilitySummary(target: target, note: note))
    .accessibilityAddTraits(.isSelected)
  }

  private var text: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      HStack(spacing: Space.m) {
        TargetLogo(target: target, size: 42)
        Text(target.shortTitle)
          .font(Font.title.weight(.bold))
          .foregroundStyle(flavour.palette.text.color)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let pitch = target.pitch {
        Text(pitch)
          .font(InstallerTheme.body)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .fixedSize(horizontal: false, vertical: true)
      }
      if !specTags.isEmpty {
        HStack(spacing: Space.xs + 2) {
          ForEach(specTags, id: \.self) { tag in
            Text(tag)
              .font(Font.caption.weight(.medium))
              .foregroundStyle(flavour.palette.secondaryText.color)
              .padding(.horizontal, Space.s)
              .padding(.vertical, 3)
              .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                  .fill(flavour.palette.raised.color)
              )
              .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                  .strokeBorder(flavour.palette.border.color, lineWidth: 1)
              )
          }
        }
      }
      if let note {
        Spacer(minLength: Space.xs)
        Text(note)
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.tertiaryText.color)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
  }

  private var specTags: [String] {
    var tags: [String] = []
    if let desktop = target.desktops.first(where: { $0.desktop == target.defaultDesktop }) {
      tags.append(desktop.title)
    }
    if target.encryptsByDefault {
      tags.append("Encrypted")
    }
    return tags
  }

  /// The default desktop's screenshot or illustration, framed with crisp
  /// square corners matching Omarchy's sharp tiling aesthetic.
  @ViewBuilder private var picture: some View {
    if let desktop = target.desktops.first(where: { $0.desktop == target.defaultDesktop })
      ?? target.desktops.first
    {
      DesktopPreview(desktop: desktop, aspectRatio: nil)
        .overlay(
          Rectangle()
            .strokeBorder(flavour.palette.border.color, lineWidth: 1)
        )
        .shadow(
          color: Color.black.opacity(colorScheme == .dark ? 0.32 : 0.12),
          radius: 14, y: 6
        )
        .accessibilityHidden(true)
    }
  }
}

/// Subtle capsule pill for an "Also available" entry below the flagship hero.
struct InstallerChipButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    InstallerChipBody(configuration: configuration)
  }
}

private struct InstallerChipBody: View {
  let configuration: ButtonStyleConfiguration
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.colorSchemeContrast) private var contrast
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var hovered = false

  private let shape = Capsule(style: .continuous)

  var body: some View {
    configuration.label
      .font(Font.callout.weight(.medium))
      .foregroundStyle(flavour.palette.text.color)
      .padding(.horizontal, Space.m)
      .frame(minHeight: 30)
      .background(
        shape.fill(hovered ? flavour.palette.raised.color : flavour.palette.surface.color)
      )
      .overlay(
        shape.strokeBorder(
          hovered || contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.5 : 1)
      )
      .opacity(configuration.isPressed ? 0.7 : 1)
      .contentShape(shape)
      .contentShape(.focusEffect, shape)
      .onHover { hovered = $0 }
      .animation(reduceMotion ? nil : .easeOut(duration: InstallerMotion.fast), value: hovered)
  }
}

#Preview("Featured card") {
  FeaturedTargetCard(target: .omarchy, note: "Our flagship, tuned for Apple silicon.")
    .padding(40)
    .frame(width: 900)
    .background(InstallerTheme.window)
}
