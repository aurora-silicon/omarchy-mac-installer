import AppKit

/// A keyboard-modal AppKit sheet in the installer's palette. It keeps
/// `height` as its minimum and grows to fit a long wrapped message. An
/// optional accessory, such as a spinner, sits just left of the buttons; the
/// buttons stay anchored to the right edge whether or not it shows. With
/// `issue`, the title carries the error badge of the message pattern. The
/// sheet follows the app's appearance; it never forces its own.
final class RecoverySheet: NSPanel {
  init(
    title: String, message: String, width: CGFloat, height: CGFloat,
    body: NSView, bodyHeight: CGFloat, buttons: [NSButton], accessory: NSView? = nil,
    issue: Bool = false
  ) {
    super.init(
      contentRect: NSRect(x: 0, y: 0, width: width, height: height),
      styleMask: [.titled], backing: .buffered, defer: false)
    titleVisibility = .hidden
    titlebarAppearsTransparent = true
    titlebarSeparatorStyle = .none
    isReleasedWhenClosed = false
    backgroundColor = AuroraTheme.card
    for kind in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
      standardWindowButton(kind)?.isHidden = true
    }

    let root = SheetBackground(frame: NSRect(x: 0, y: 0, width: width, height: height))
    contentView = root
    let margin = CGFloat(AuroraDesign.Space.xxl - 4)

    let heading = AuroraStyle.label(
      title, AuroraDesign.Typography.sheetTitle, color: AuroraTheme.text)
    heading.preferredMaxLayoutWidth = width - margin * 2 - (issue ? 28 : 0)
    heading.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    heading.setAccessibilityRole(.staticText)
    let titleRow = NSStackView(views: issue ? [RecoveryIssueBadge(), heading] : [heading])
    titleRow.orientation = .horizontal
    titleRow.alignment = .centerY
    titleRow.spacing = CGFloat(AuroraDesign.Space.s)
    titleRow.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(titleRow)

    let explanation = AuroraStyle.label(
      message, AuroraDesign.Typography.body, color: AuroraTheme.secondaryText)
    explanation.preferredMaxLayoutWidth = width - margin * 2
    explanation.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    explanation.isSelectable = issue
    root.addSubview(explanation)

    body.translatesAutoresizingMaskIntoConstraints = false
    root.addSubview(body)

    let actions = NSStackView()
    actions.orientation = .horizontal
    actions.alignment = .centerY
    actions.spacing = CGFloat(AuroraDesign.Space.m)
    actions.translatesAutoresizingMaskIntoConstraints = false
    for button in buttons { actions.addArrangedSubview(button) }
    root.addSubview(actions)
    if let accessory {
      accessory.translatesAutoresizingMaskIntoConstraints = false
      root.addSubview(accessory)
      NSLayoutConstraint.activate([
        accessory.trailingAnchor.constraint(
          equalTo: actions.leadingAnchor, constant: -CGFloat(AuroraDesign.Space.m)),
        accessory.centerYAnchor.constraint(equalTo: actions.centerYAnchor),
      ])
    }

    NSLayoutConstraint.activate([
      titleRow.topAnchor.constraint(equalTo: root.topAnchor, constant: 26),
      titleRow.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      titleRow.trailingAnchor.constraint(lessThanOrEqualTo: root.trailingAnchor, constant: -margin),
      explanation.topAnchor.constraint(
        equalTo: titleRow.bottomAnchor, constant: CGFloat(AuroraDesign.Space.m)),
      explanation.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      explanation.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
      body.topAnchor.constraint(equalTo: explanation.bottomAnchor, constant: 18),
      body.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: margin),
      body.widthAnchor.constraint(lessThanOrEqualTo: root.widthAnchor, constant: -margin * 2),
      body.heightAnchor.constraint(equalToConstant: bodyHeight),
      actions.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -margin),
      actions.bottomAnchor.constraint(
        equalTo: root.bottomAnchor, constant: -CGFloat(AuroraDesign.Space.xl)),
      body.bottomAnchor.constraint(
        lessThanOrEqualTo: actions.topAnchor, constant: -CGFloat(AuroraDesign.Space.l)),
      root.widthAnchor.constraint(equalToConstant: width),
    ])
    // A long failure message must not overflow a fixed height.
    setContentSize(NSSize(width: width, height: max(height, root.fittingSize.height)))
  }

  /// The sheet's surface, repainted for the current appearance.
  private final class SheetBackground: AuroraLayerView {
    override init(frame frameRect: NSRect) {
      super.init(frame: frameRect)
      translatesAutoresizingMaskIntoConstraints = true
    }

    required init?(coder: NSCoder) { fatalError("Use the programmatic initializer") }

    override func paint(_ layer: CALayer) {
      layer.backgroundColor = cg(\.surface)
      layer.cornerRadius = AuroraTheme.cardRadius
    }
  }
}
