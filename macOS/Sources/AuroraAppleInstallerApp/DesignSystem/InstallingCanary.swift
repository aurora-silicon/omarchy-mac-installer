import AppKit
import SwiftUI

/// Refined progress emblem above the Installing headline: the Aurora brand mark
/// centered inside a subtle circular surface with an animated sweeping accent
/// progress arc. Still with Reduce Motion or in settled renders.
struct InstallingCanary: View {
  var size: CGFloat = 60
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerArtworkSettled) private var settled
  @Environment(\.colorSchemeContrast) private var contrast
  @State private var rotating = false

  var body: some View {
    let still = reduceMotion || settled
    ZStack {
      Circle()
        .fill(flavour.palette.surface.color)
      Circle()
        .strokeBorder(
          contrast == .increased
            ? flavour.palette.strongBorder.color : flavour.palette.border.color,
          lineWidth: contrast == .increased ? 1.5 : 1)
      Circle()
        .trim(from: 0, to: 0.28)
        .stroke(
          AngularGradient(
            colors: [flavour.palette.accent.color.opacity(0), flavour.palette.accent.color],
            center: .center,
            startAngle: .degrees(0),
            endAngle: .degrees(100)
          ),
          style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
        )
        .padding(1.25)
        .rotationEffect(.degrees(rotating ? 360 : 0))
      BrandImage(flavour.logo, in: flavour.logoSubdirectory)
        .frame(width: size * 0.48, height: size * 0.48)
    }
    .frame(width: size, height: size)
    .onAppear {
      guard !still else { return }
      withAnimation(.linear(duration: 2.2).repeatForever(autoreverses: false)) {
        rotating = true
      }
    }
    .accessibilityHidden(true)
  }
}

#Preview("Installing emblem") {
  InstallingCanary().padding(40).background(InstallerTheme.window)
}
