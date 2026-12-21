import AppKit
import AuroraInstallerUXCore
import SwiftUI

/// Where a Mac's power button is, drawn: Omarchy Mac's power-button art
/// (aurora-silicon/omarchy-mac-installer Design/Assets) with a soft pulsing
/// glow around the key.
///
/// The art already draws its own thin sand-gold outline around the key, so
/// this never draws another outline: the glow is a blurred halo anchored to
/// the key through the rect stored with each image, masked off the key
/// itself. With Reduce Motion the halo holds still at half strength.
/// A Mac without art (a 2024 Mac mini, an unknown model) gets the power
/// symbol and the guide's sentence.
struct PowerButtonArt: View {
  let family: MacPowerButtonGuide
  /// The halo's colour; the flavour's accent.
  var glow: Color = .accentColor

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerArtworkSettled) private var settled
  @ScaledMetric(relativeTo: .largeTitle) private var fallbackSymbolSize: CGFloat = 56

  /// One illustration and its key.
  struct Asset: Sendable, Equatable {
    /// A PNG in the app's resources.
    let resource: String
    /// The image's size in pixels.
    let pixelSize: CGSize
    /// The key's highlight as a fraction of the image (x, y, width, height
    /// from the top left), measured from the gold outline's pixels.
    let key: CGRect
    /// The key's corner radius as a fraction of the key's height; 0.5 with
    /// a square rect is a circle.
    let cornerFraction: CGFloat

    var aspectRatio: CGFloat { pixelSize.width / pixelSize.height }
  }

  /// MacBookPowerButton.png, 1599 × 984: the gold outline spans pixels
  /// (872, 414) to (1057, 539).
  static let notebook = Asset(
    resource: "MacBookPowerButton", pixelSize: CGSize(width: 1599, height: 984),
    key: CGRect(x: 872.0 / 1599, y: 414.0 / 984, width: 185.0 / 1599, height: 125.0 / 984),
    cornerFraction: 0.16)

  /// MacDesktopPowerButton.png, 1599 × 984: the round button's gold ring
  /// spans pixels (840, 453) to (964, 579).
  static let desktopRear = Asset(
    resource: "MacDesktopPowerButton", pixelSize: CGSize(width: 1599, height: 984),
    key: CGRect(x: 840.0 / 1599, y: 453.0 / 984, width: 124.0 / 1599, height: 126.0 / 984),
    cornerFraction: 0.5)

  /// The art for a guide, or nil where there is none.
  static func asset(for family: MacPowerButtonGuide) -> Asset? {
    switch family {
    case .notebook: notebook
    case .desktopRear: desktopRear
    case .desktopUnderside, .generic: nil
    }
  }

  var body: some View {
    if let asset = Self.asset(for: family),
      let url = InstallerResources.png(asset.resource),
      let image = NSImage(contentsOf: url)
    {
      Image(nsImage: image)
        .resizable().interpolation(.high)
        .aspectRatio(asset.aspectRatio, contentMode: .fit)
        .overlay {
          GeometryReader { proxy in
            KeyHalo(
              asset: asset, size: proxy.size, color: glow, still: reduceMotion || settled)
          }
          .allowsHitTesting(false)
        }
        .accessibilityElement()
        .accessibilityLabel(family.location)
        .accessibilityAddTraits(.isImage)
    } else {
      VStack(spacing: 12) {
        Image(systemName: "power")
          .font(.system(size: fallbackSymbolSize, weight: .light))
          .foregroundStyle(glow)
          .accessibilityHidden(true)
        Text(family.location)
          .font(.callout)
          .multilineTextAlignment(.center)
      }
      .frame(maxWidth: .infinity, maxHeight: .infinity)
      .accessibilityElement(children: .combine)
    }
  }
}

/// The pulse: a blurred halo just outside the key, swelling and fading
/// every 1.8 s (the mockup's pulse keyframes), with the key's own area cut
/// out so the art's outline and the key stay exactly as drawn.
private struct KeyHalo: View {
  let asset: PowerButtonArt.Asset
  let size: CGSize
  let color: Color
  let still: Bool

  static let period = 1.8
  /// How far the halo reaches past the key at its widest, in points.
  static let reach: CGFloat = 16

  var body: some View {
    let key = CGRect(
      x: asset.key.minX * size.width, y: asset.key.minY * size.height,
      width: asset.key.width * size.width, height: asset.key.height * size.height)
    let radius = key.height * asset.cornerFraction
    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still)) { timeline in
      let phase =
        still
        ? 0.35
        : timeline.date.timeIntervalSinceReferenceDate
          .truncatingRemainder(dividingBy: Self.period) / Self.period
      // box-shadow 0 → 16 px over the first 70 %, alpha 0.6 → 0, ease-out.
      let grow = min(phase / 0.7, 1)
      let eased = 1 - (1 - grow) * (1 - grow)
      let spread = 3 + Self.reach * eased
      let alpha = still ? 0.3 : 0.6 * (1 - eased)
      Canvas { context, canvasSize in
        // Keep the blur off the key: draw only outside it.
        var outside = Path(CGRect(origin: .zero, size: canvasSize))
        outside.addPath(Path(roundedRect: key, cornerRadius: radius, style: .continuous))
        context.clip(to: outside, style: FillStyle(eoFill: true))
        let outer = key.insetBy(dx: -spread, dy: -spread)
        var halo = Path(
          roundedRect: outer, cornerRadius: radius + spread, style: .continuous)
        halo.addPath(Path(roundedRect: key, cornerRadius: radius, style: .continuous))
        context.addFilter(.blur(radius: 5))
        context.fill(halo, with: .color(color.opacity(alpha)), style: FillStyle(eoFill: true))
      }
    }
    .blendMode(.screen)
  }
}

struct PowerButtonArtPreviews: PreviewProvider {
  static var previews: some View {
    Group {
      PowerButtonArt(family: .notebook)
        .frame(width: 470, height: 290)
        .background(OmarchyPalette.panel)
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(30)
        .background(OmarchyPalette.ink)
        .previewDisplayName("MacBook")

      PowerButtonArt(family: .desktopRear)
        .frame(width: 470, height: 290)
        .background(OmarchyPalette.panel)
        .padding(30)
        .background(OmarchyPalette.ink)
        .previewDisplayName("Mac mini / Studio")

      PowerButtonArt(family: .desktopUnderside)
        .frame(width: 470, height: 290)
        .foregroundStyle(OmarchyPalette.text)
        .padding(30)
        .background(OmarchyPalette.ink)
        .previewDisplayName("No art")
    }
  }
}
