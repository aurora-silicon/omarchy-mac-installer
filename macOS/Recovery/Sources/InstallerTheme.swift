import AppKit

/// Stage 2's names for the shared design tokens (`AuroraDesign`). Every colour
/// follows the window's appearance and the flavour; nothing forces dark.
enum AuroraTheme {
  static let window = AuroraStyle.color(\.background)
  static let card = AuroraStyle.color(\.surface)
  static let text = AuroraStyle.color(\.text)
  static let secondaryText = AuroraStyle.color(\.secondaryText)
  static let tertiaryText = AuroraStyle.color(\.tertiaryText)
  static let ledeText = AuroraStyle.color(\.ledeText)
  static let fieldLabel = AuroraStyle.color(\.fieldLabel)
  static let separator = AuroraStyle.color(\.border)
  static let track = AuroraStyle.color(\.progressTrack)
  static let accent = AuroraStyle.color(\.accent)
  static let accentText = AuroraStyle.color(\.onAccent)
  static let link = AuroraStyle.color(\.accentText)
  static let joiner = AuroraStyle.color(\.joiner)
  /// Form hints keep the system red, as before.
  static let danger = NSColor.systemRed
  static let caution = NSColor.systemOrange

  static let cardRadius = CGFloat(AuroraDesign.Radius.card)
  static let buttonRadius = CGFloat(AuroraDesign.Radius.control)
  static let buttonHeight = CGFloat(AuroraDesign.Size.buttonHeight)

  static let title = AuroraStyle.font(AuroraDesign.Typography.pageTitle)
  static let heading = AuroraStyle.font(AuroraDesign.Typography.sheetTitle)
  static let body = AuroraStyle.font(AuroraDesign.Typography.body)
  static let detail = AuroraStyle.font(AuroraDesign.Typography.detail)
  static let control = AuroraStyle.font(AuroraDesign.Typography.fieldLabel)
  static let button = AuroraStyle.font(AuroraDesign.Typography.primaryButton)

  static func font(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
    .systemFont(ofSize: size, weight: weight)
  }
}
