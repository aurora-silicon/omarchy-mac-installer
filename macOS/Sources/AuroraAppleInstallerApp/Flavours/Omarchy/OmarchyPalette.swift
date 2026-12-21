import SwiftUI

/// The Omarchy flavour's own brand colours: Osaka Jade, green #8BCF5A on
/// #0F1814. `InstallerPalette.omarchy` carries the colours every shared
/// component reads; this holds what only Omarchy's pieces draw (the
/// wordmark ramp, the logo animation's stops, the credit's heart).
enum OmarchyPalette {
  /// The jade green: accents, the settled logo, the pulse glow.
  static let jade = rgb(0x8BCF5A)
  /// Hover and highlight green.
  static let jadeBright = rgb(0xC2EE9E)
  /// The darker green of gradients and the progress stripes.
  static let jadeDeep = rgb(0x6FB23F)
  /// Light-mode accent green: jade at readable contrast on white.
  static let jadeInk = rgb(0x3E7F1C)
  /// The window.
  static let ink = rgb(0x0F1814)
  /// Cards and the About window.
  static let panel = rgb(0x13201A)
  /// The terminal-style well the logo animation sits in.
  static let terminal = rgb(0x0A110E)
  /// Card edges.
  static let line = rgb(0x2C4235)
  static let text = rgb(0xE3ECE5)
  static let secondaryText = rgb(0x94A69A)
  static let tertiaryText = rgb(0x7E9184)
  /// The credit's heart.
  static let heart = rgb(0xF7768E)

  /// Osaka Jade's terminal colours (themes/osaka-jade/colors.toml in
  /// basecamp/omarchy): ANSI 2, 10 and 6, the indices the Omarchy greeter
  /// runs its ttfx colorshift with.
  static let ansiGreen = rgb(0x549E6A)
  static let ansiBrightGreen = rgb(0x63B07A)
  static let ansiCyan = rgb(0x2DD5B7)

  /// The pixel wordmark's row colours on a dark window, top to bottom: pale
  /// jade to deep jade, one per cell row (19).
  static let wordmarkRowsDark: [Color] = [
    0xF2FFE8, 0xE8F8DD, 0xDEF0D1, 0xD4E9C6, 0xCAE1BB, 0xC0DAAF, 0xB6D3A4,
    0xACCB99, 0xA2C48D, 0x98BC82, 0x8EB577, 0x84AE6B, 0x7AA660, 0x709F55,
    0x669849, 0x5C903E, 0x528933, 0x488127, 0x3E7A1C,
  ].map(rgb)

  /// The same ramp on a light window without its pale top, which vanishes
  /// on white: mid jade down to the light-mode ink green.
  static let wordmarkRowsLight: [Color] = [
    0x6FB23F, 0x6BAD3C, 0x67A83A, 0x63A337, 0x5F9E35, 0x5B9932, 0x579430,
    0x538F2D, 0x4F8A2B, 0x4B8528, 0x478026, 0x437B23, 0x3F7621, 0x3B711E,
    0x376C1C, 0x336719, 0x2F6217, 0x2B5D14, 0x275812,
  ].map(rgb)

  /// `0xRRGGBB` as an sRGB colour.
  nonisolated static func rgb(_ hex: UInt32) -> Color {
    Color(
      .sRGB,
      red: Double((hex >> 16) & 0xFF) / 255,
      green: Double((hex >> 8) & 0xFF) / 255,
      blue: Double(hex & 0xFF) / 255)
  }
}

struct OmarchyPalettePreviews: PreviewProvider {
  private static let swatches: [(String, Color)] = [
    ("jade", OmarchyPalette.jade), ("jadeBright", OmarchyPalette.jadeBright),
    ("jadeDeep", OmarchyPalette.jadeDeep), ("jadeInk", OmarchyPalette.jadeInk),
    ("ink", OmarchyPalette.ink), ("panel", OmarchyPalette.panel),
    ("terminal", OmarchyPalette.terminal), ("line", OmarchyPalette.line),
    ("text", OmarchyPalette.text), ("secondaryText", OmarchyPalette.secondaryText),
    ("heart", OmarchyPalette.heart), ("ansiCyan", OmarchyPalette.ansiCyan),
  ]

  static var previews: some View {
    VStack(alignment: .leading, spacing: 6) {
      ForEach(swatches, id: \.0) { name, color in
        HStack(spacing: 10) {
          RoundedRectangle(cornerRadius: 4).fill(color).frame(width: 44, height: 20)
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(OmarchyPalette.line))
          Text(name).font(.system(size: 12, design: .monospaced))
            .foregroundStyle(OmarchyPalette.text)
        }
      }
      HStack(spacing: 0) {
        ForEach(Array(OmarchyPalette.wordmarkRowsDark.enumerated()), id: \.offset) { _, color in
          color.frame(width: 14, height: 14)
        }
      }
    }
    .padding(20)
    .background(OmarchyPalette.ink)
    .previewDisplayName("Omarchy palette")
  }
}
