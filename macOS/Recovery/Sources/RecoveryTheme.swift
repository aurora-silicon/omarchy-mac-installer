import AppKit

/// The installer's buttons, drawn from the flavour palette as in the mockups:
/// a filled accent primary with a soft glow, an outlined secondary, and a
/// link. They stay `NSButton`s, so titles, key equivalents, enabling, focus
/// and accessibility behave as AppKit's own.
class RecoveryStyledButton: NSButton {
  enum Role { case primary, secondary, link }

  let role: Role
  private let sheen = CAGradientLayer()
  private var hovering = false {
    didSet { if hovering != oldValue { restyle() } }
  }
  private var trackingArea: NSTrackingArea?

  init(role: Role, title: String, target: AnyObject?, action: Selector?) {
    self.role = role
    super.init(frame: .zero)
    self.title = title
    self.target = target
    self.action = action
    isBordered = false
    setButtonType(.momentaryChange)
    wantsLayer = true
    layer?.insertSublayer(sheen, at: 0)
    focusRingType = .exterior
    translatesAutoresizingMaskIntoConstraints = false
    let style: AuroraDesign.TextStyle
    switch role {
    case .primary:
      style = AuroraDesign.Typography.primaryButton
      contentTintColor = AuroraStyle.color(\.onAccent)
    case .secondary:
      style = AuroraDesign.Typography.secondaryButton
      contentTintColor = AuroraStyle.color(\.text)
    case .link:
      style = AuroraDesign.Typography.link
      contentTintColor = AuroraStyle.color(\.accentText)
    }
    font = AuroraStyle.font(style)
    restyle()
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override var intrinsicContentSize: NSSize {
    let text = (title as NSString).size(withAttributes: [.font: font ?? AuroraTheme.body])
    let padding: Double
    switch role {
    case .primary: padding = AuroraDesign.Size.primaryPadding
    case .secondary: padding = AuroraDesign.Size.secondaryPadding
    case .link: padding = AuroraDesign.Space.xs
    }
    let width = ceil(text.width) + CGFloat(padding * 2)
    return NSSize(
      width: role == .link ? width : max(CGFloat(AuroraDesign.Size.buttonMinWidth), width),
      height: AuroraTheme.buttonHeight)
  }

  override var title: String {
    didSet { invalidateIntrinsicContentSize() }
  }

  override var isEnabled: Bool {
    didSet { restyle() }
  }

  override var isHighlighted: Bool {
    didSet { restyle() }
  }

  override func viewDidChangeEffectiveAppearance() {
    super.viewDidChangeEffectiveAppearance()
    restyle()
  }

  override func updateTrackingAreas() {
    super.updateTrackingAreas()
    if let trackingArea { removeTrackingArea(trackingArea) }
    let area = NSTrackingArea(
      rect: .zero, options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
      owner: self, userInfo: nil)
    addTrackingArea(area)
    trackingArea = area
  }

  override func mouseEntered(with event: NSEvent) { hovering = true }
  override func mouseExited(with event: NSEvent) { hovering = false }

  override func layout() {
    super.layout()
    restyle()
  }

  override func drawFocusRingMask() {
    let radius = Self.focusRingRadius(role: role, bounds: bounds)
    NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
  }

  /// The focus ring follows the button's own shape: the filled and outlined
  /// pills get a pill, and a link, which has no chrome around its words,
  /// gets a softly rounded rectangle instead of a stretched capsule.
  static func focusRingRadius(role: Role, bounds: NSRect) -> CGFloat {
    switch role {
    case .primary, .secondary: bounds.height / 2
    case .link: min(CGFloat(AuroraDesign.Space.s), bounds.height / 2)
    }
  }

  override var focusRingMaskBounds: NSRect { bounds }

  /// Layer colours don't follow the appearance by themselves, so this runs on
  /// every appearance, layout or state change. Draws glass-crisp pill chrome
  /// matching Stage 1's `InstallerButtonStyle`.
  private func restyle() {
    guard let layer else { return }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    defer { CATransaction.commit() }
    let appearance = effectiveAppearance
    let isDark = AuroraStyle.isDark(appearance)
    let pillRadius = bounds.height > 0 ? bounds.height / 2 : AuroraTheme.buttonHeight / 2
    layer.cornerRadius = pillRadius
    layer.masksToBounds = true
    sheen.frame = bounds
    sheen.cornerRadius = pillRadius
    alphaValue = isEnabled ? 1 : CGFloat(AuroraDesign.Motion.disabledOpacity)
    func accentShade() -> NSColor {
      var color = AuroraStyle.nsColor(AuroraStyle.palette.accent.colour(dark: isDark))
      if isEnabled && isHighlighted {
        color =
          color.blended(withFraction: CGFloat(AuroraDesign.Motion.pressDarken), of: .black)
          ?? color
      } else if isEnabled && hovering {
        color =
          color.blended(withFraction: CGFloat(AuroraDesign.Motion.hoverLighten), of: .white)
          ?? color
      }
      return color
    }
    switch role {
    case .primary:
      let base = accentShade()
      let top = base.blended(withFraction: 0.08, of: .white) ?? base
      let bottom = base.blended(withFraction: 0.08, of: .black) ?? base
      layer.backgroundColor = base.cgColor
      sheen.isHidden = false
      sheen.colors = [top.cgColor, bottom.cgColor]
      sheen.startPoint = CGPoint(x: 0.5, y: 1.0)
      sheen.endPoint = CGPoint(x: 0.5, y: 0.0)
      layer.borderWidth = 1
      layer.borderColor =
        isDark
        ? NSColor(white: 1, alpha: 0.24).cgColor
        : NSColor(white: 0, alpha: 0.14).cgColor
    case .secondary:
      sheen.isHidden = true
      let fillAlpha: CGFloat
      if isEnabled && isHighlighted {
        fillAlpha = isDark ? 0.14 : 0.09
      } else if isEnabled && hovering {
        fillAlpha = isDark ? 0.11 : 0.065
      } else {
        fillAlpha = isDark ? 0.08 : 0.045
      }
      layer.backgroundColor =
        (isDark ? NSColor(white: 1, alpha: fillAlpha) : NSColor(white: 0, alpha: fillAlpha))
        .cgColor
      layer.borderWidth = 1
      layer.borderColor =
        (isDark ? NSColor(white: 1, alpha: 0.16) : NSColor(white: 0, alpha: 0.11)).cgColor
    case .link:
      sheen.isHidden = true
      layer.backgroundColor = nil
      layer.borderWidth = 0
    }
  }
}

/// A step's primary action: accent-filled, the window's default button.
final class RecoveryPrimaryButton: RecoveryStyledButton {
  init(title: String, target: AnyObject?, action: Selector?) {
    super.init(role: .primary, title: title, target: target, action: action)
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }
}

/// The same shape and height as RecoveryPrimaryButton, outlined, without the
/// default (Return) emphasis, so paired buttons match.
final class RecoverySecondaryButton: RecoveryStyledButton {
  init(title: String, target: AnyObject?, action: Selector?) {
    super.init(role: .secondary, title: title, target: target, action: action)
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }
}

/// A link-style action in the accent text colour.
final class RecoveryTextButton: RecoveryStyledButton {
  init(title: String, target: AnyObject?, action: Selector?) {
    super.init(role: .link, title: title, target: target, action: action)
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }
}

/// The error mark of the message pattern: bare danger icon with no box container.
final class RecoveryIssueBadge: AuroraLayerView {
  private let image = NSImageView()

  override init(frame frameRect: NSRect) {
    super.init(frame: frameRect)
    let side: CGFloat = 20
    image.translatesAutoresizingMaskIntoConstraints = false
    image.image = AuroraStyle.symbol("exclamationmark.circle.fill", label: "Problem")
    image.contentTintColor = AuroraStyle.color(\.danger)
    image.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 19, weight: .semibold)
    // A system without the symbol shows a plain "!" in its place.
    let mark: NSView
    if image.image != nil {
      mark = image
    } else {
      mark = AuroraStyle.label(
        "!", AuroraDesign.TextStyle(size: 18, weight: .bold), color: AuroraStyle.color(\.danger),
        alignment: .center)
    }
    addSubview(mark)
    NSLayoutConstraint.activate([
      widthAnchor.constraint(equalToConstant: side),
      heightAnchor.constraint(equalToConstant: side),
      mark.centerXAnchor.constraint(equalTo: centerXAnchor),
      mark.centerYAnchor.constraint(equalTo: centerYAnchor),
    ])
    setAccessibilityElement(false)
  }

  required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

  override func paint(_ layer: CALayer) {
    layer.backgroundColor = nil
    layer.borderWidth = 0
  }
}
