import AuroraInstallerUXCore
import SwiftUI

/// A page with little to say: a failure, a refusal, a finished step. One
/// compact group in the middle of the page, as macOS shows an empty or error
/// state: a symbol, the headline, one short line per idea, then the page's
/// buttons right under it, so no empty band separates them from the text.
///
/// Colour stays on the symbol. The headline and lines use the primary and
/// secondary text colours, so a failure never reads as a block of red text.
struct InstallerMessage<Accessory: View, Actions: View>: View {
  /// The width the lines wrap at: short enough to read as a group.
  static var textWidth: CGFloat { 480 }
  static var symbolSize: CGFloat { 44 }

  var symbol: String?
  var tint: Color = InstallerTheme.secondaryText
  let headline: String
  /// What happened, one sentence per line.
  var lines: [String] = []
  /// What to do about it, one sentence per line, after `lines`.
  var remedy: [String] = []
  @ViewBuilder var accessory: () -> Accessory
  @ViewBuilder var actions: () -> Actions
  @Environment(\.installerFlavour) private var flavour
  @ScaledMetric(relativeTo: .largeTitle) private var scaledSymbolSize: CGFloat = Self.symbolSize
  @AccessibilityFocusState private var headlineFocused: Bool

  var body: some View {
    VStack(spacing: Space.xl) {
      VStack(spacing: Space.m) {
        if let symbol {
          Image(systemName: symbol)
            .font(.system(size: scaledSymbolSize, weight: .regular))
            .foregroundStyle(tint)
            .accessibilityHidden(true)
        }
        Text(headline)
          .font(InstallerTheme.title)
          .foregroundStyle(flavour.palette.text.color)
          .accessibilityAddTraits(.isHeader)
          .accessibilityFocused($headlineFocused)
        if !lines.isEmpty {
          lineGroup(lines, style: flavour.palette.secondaryText.color)
        }
        if !remedy.isEmpty {
          lineGroup(remedy, style: flavour.palette.text.color).padding(.top, Space.xs)
        }
        accessory()
      }
      // A page that draws its buttons elsewhere passes none.
      if Actions.self != EmptyView.self {
        HStack(spacing: Space.l) { actions() }
      }
    }
    .multilineTextAlignment(.center)
    .fixedSize(horizontal: false, vertical: true)
    .frame(maxWidth: Self.textWidth)
    .frame(maxWidth: .infinity)
    .onAppear { headlineFocused = true }
  }

  private func lineGroup(_ group: [String], style: Color) -> some View {
    VStack(spacing: Space.xs) {
      ForEach(Array(group.enumerated()), id: \.offset) { _, line in
        Text(line)
          .font(InstallerTheme.body)
          .foregroundStyle(style)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .accessibilityElement(children: .combine)
  }
}
