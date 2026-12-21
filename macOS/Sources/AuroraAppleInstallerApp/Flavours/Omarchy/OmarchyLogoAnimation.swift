import SwiftUI

/// Omarchy's logo.txt wordmark running the terminal effect Omarchy itself
/// runs on it: ttfx's `colorshift` (github.com/omacom-io/ttfx, MIT, a Rust
/// port of TerminalTextEffects), ported to a SwiftUI Canvas. No script or
/// WebView: the effect's maths is reproduced here.
///
/// basecamp/omarchy (bin/omarchy-provision-owner, the greeter) invokes:
///
///     ttfx -i logo.txt --anchor-text c --frame-rate 60 --reuse-canvas \
///       --xterm-colors colorshift --gradient-stops 2 10 6 10 \
///       --gradient-frames 3 --cycles 1000 --final-gradient-stops 2
///
/// and the defaults that apply are `--gradient-steps 12`, travel direction
/// radial, loop on, final gradient direction vertical, 8 final steps. So:
/// a looped gradient through four stops, 12 steps a pair (49 colours), each
/// colour held 3 frames at 60 frames a second (2.45 s a cycle); every
/// character starts the loop rotated by its radial distance from the
/// logo's centre, so colour waves run in from the edges; once settled, each
/// character finishes its cycle and fades in 8 steps to the final colour.
///
/// By default the logo first appears with `OmarchyLaserEtch`, the effect the
/// x86 installer's dashboard reveals the same logo with (`reveal: false`
/// skips it).
///
/// Omarchy's ANSI 2, 10, 6, 10 become Osaka Jade colours (`Style.jade`), or
/// the theme's own terminal colours (`Style.osakaJadeTerminal`). The block
/// characters (▄ ▀ █) are drawn as cell rectangles, so the art is crisp at
/// any size and needs no font. Reduce Motion draws the final frame.
struct OmarchyLogoAnimation: View {
  /// The gradient the logo shimmers through and the colour it settles on,
  /// as 0xRRGGBB (the effect's integer colour steps need the raw values).
  struct Style: Sendable, Equatable {
    var shimmer: [UInt32]
    var settle: UInt32

    /// Omarchy's 2 / 10 / 6 / 10 mapped to the flavour's jade: green,
    /// bright green, Osaka Jade's cyan, bright green; settles on green.
    static let jade = Style(
      shimmer: [0x8BCF5A, 0xC2EE9E, 0x2DD5B7, 0xC2EE9E], settle: 0x8BCF5A)
    /// The same indices in Osaka Jade's terminal palette, as Omarchy draws
    /// them on a console themed Osaka Jade.
    static let osakaJadeTerminal = Style(
      shimmer: [0x549E6A, 0x63B07A, 0x2DD5B7, 0x63B07A], settle: 0x549E6A)
  }

  /// Set when the work is done: the shimmer finishes its current cycle and
  /// settles on `style.settle`, then the view stops redrawing.
  var settled = false
  var style: Style = .jade
  /// Draw the dark terminal well behind the logo.
  var showsWell = true
  /// Reveal the logo first with the x86 installer's laser etch
  /// (`OmarchyLaserEtch`, about 2 s), then shimmer.
  var reveal = true

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @State private var start = Date()
  @State private var settledAt: Date?
  /// The settle fade has finished: draw the final frame and stop.
  @State private var isDone = false
  @State private var revealed = false

  // MARK: The art and the effect's numbers

  /// basecamp/omarchy logo.txt (MIT, © David Heinemeier Hansson), verbatim.
  nonisolated static let logo: [String] = [
    "                 ▄▄▄",
    " ▄█████▄    ▄███████████▄    ▄███████   ▄███████   ▄███████   ▄█   █▄    ▄█   █▄",
    "███   ███  ███   ███   ███  ███   ███  ███   ███  ███   ███  ███   ███  ███   ███",
    "███   ███  ███   ███   ███  ███   ███  ███   ███  ███   █▀   ███   ███  ███   ███",
    "███   ███  ███   ███   ███ ▄███▄▄▄███ ▄███▄▄▄██▀  ███       ▄███▄▄▄███▄ ███▄▄▄███",
    "███   ███  ███   ███   ███ ▀███▀▀▀███ ▀███▀▀▀▀    ███      ▀▀███▀▀▀███  ▀▀▀▀▀▀███",
    "███   ███  ███   ███   ███  ███   ███ ██████████  ███   █▄   ███   ███  ▄██   ███",
    "███   ███  ███   ███   ███  ███   ███  ███   ███  ███   ███  ███   ███  ███   ███",
    " ▀█████▀    ▀█   ███   █▀   ███   █▀   ███   ███  ███████▀   ███   █▀    ▀█████▀",
    "                                       ███   █▀",
  ]
  nonisolated static let columns = logo.map(\.count).max() ?? 81
  nonisolated static let rows = logo.count

  static let frameRate = 60.0
  static let gradientSteps = 12
  static let gradientFrames = 3
  static let finalSteps = 8
  /// A terminal cell's width over its height.
  nonisolated static let cellAspect: CGFloat = 0.5

  /// One drawn character: its cell, its shape and where it starts the loop.
  struct Glyph: Sendable {
    enum Shape: Sendable { case full, upper, lower }
    let column: Int
    let line: Int
    let shape: Shape
    /// The loop rotation from the radial distance (`shift_distance`).
    let shift: Int
  }

  static func glyphs(spectrumCount: Int) -> [Glyph] {
    // ttfx's text rectangle: columns 1...right, rows 1...top counted from
    // the bottom; find_normalized_distance_from_center.
    let right = Double(columns)
    let top = Double(rows)
    let maxDistance = (right * right + (top * 2) * (top * 2)).squareRoot()
    var result: [Glyph] = []
    for (line, text) in logo.enumerated() {
      for (index, character) in text.enumerated() where character != " " {
        let column = Double(index + 1)
        let row = Double(rows - line)
        let dx = column - right / 2
        let dy = (row - top / 2) * 2
        let distance = (dx * dx + dy * dy).squareRoot() / (maxDistance / 2)
        let shape: Glyph.Shape =
          switch character {
          case "▀": .upper
          case "▄": .lower
          default: .full
          }
        result.append(
          Glyph(
            column: index, line: line, shape: shape,
            shift: min(Int(Double(spectrumCount) * distance), spectrumCount)))
      }
    }
    return result
  }

  /// ttfx Gradient::new: integer steps with floor-divided deltas, each
  /// pair's start skipped after the first, the end appended; `loops` adds
  /// the first stop again at the end.
  nonisolated static func spectrum(_ stops: [UInt32], steps: Int, loops: Bool) -> [UInt32] {
    guard let first = stops.first else { return [] }
    if stops.count == 1 { return Array(repeating: first, count: steps) }
    let all = loops ? stops + [first] : stops
    var result: [UInt32] = []
    for pair in 0..<(all.count - 1) {
      let start = channels(all[pair])
      let end = channels(all[pair + 1])
      let delta = (0..<3).map { floorDivide(end[$0] - start[$0], steps) }
      for step in (result.isEmpty ? 0 : 1)..<steps {
        let mixed = (0..<3).map { min(max(start[$0] + delta[$0] * step, 0), 255) }
        result.append(UInt32(mixed[0] << 16 | mixed[1] << 8 | mixed[2]))
      }
      result.append(all[pair + 1])
    }
    return result
  }

  nonisolated private static func channels(_ hex: UInt32) -> [Int] {
    [Int((hex >> 16) & 0xFF), Int((hex >> 8) & 0xFF), Int(hex & 0xFF)]
  }

  nonisolated private static func floorDivide(_ value: Int, _ divisor: Int) -> Int {
    let quotient = value / divisor
    return (value % divisor != 0 && (value < 0) != (divisor < 0)) ? quotient - 1 : quotient
  }

  // MARK: The view

  var body: some View {
    let loop = Self.spectrum(style.shimmer, steps: Self.gradientSteps, loops: true)
    let glyphs = Self.glyphs(spectrumCount: loop.count)
    let still = reduceMotion || isDone
    Group {
      if reveal && !revealed && !reduceMotion {
        OmarchyLaserEtch(settle: style.settle) {
          start = Date()
          revealed = true
        }
      } else {
        TimelineView(.animation(minimumInterval: 1 / Self.frameRate, paused: still)) {
          timeline in
          Canvas { context, size in
            draw(
              in: &context, size: size, glyphs: glyphs, loop: loop,
              frame: still ? nil : frame(at: timeline.date))
          }
        }
      }
    }
    .aspectRatio(
      CGFloat(Self.columns) * Self.cellAspect / CGFloat(Self.rows), contentMode: .fit
    )
    .shadow(color: OmarchyPalette.rgb(style.settle).opacity(0.35), radius: 8)
    .padding(showsWell ? 18 : 0)
    .background {
      if showsWell {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(OmarchyPalette.terminal)
          .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(OmarchyPalette.rgb(0x1F2D25)))
      }
    }
    .onAppear {
      start = Date()
      settledAt = settled ? Date() : nil
    }
    .onChange(of: settled) { _, isSettled in settledAt = isSettled ? Date() : nil }
    .task(id: settledAt) {
      isDone = false
      guard let settledAt else { return }
      let end =
        settleFrame(settledAt: settledAt, loopCount: loop.count)
        + (Self.finalSteps + 1) * Self.gradientFrames
      let remaining = Double(end - frame(at: Date())) / Self.frameRate
      if remaining > 0 { try? await Task.sleep(for: .seconds(remaining)) }
      guard !Task.isCancelled else { return }
      isDone = true
    }
    .accessibilityElement()
    .accessibilityLabel("Omarchy")
    .accessibilityAddTraits(.isImage)
  }

  private func frame(at date: Date) -> Int {
    max(0, Int(date.timeIntervalSince(start) * Self.frameRate))
  }

  /// The frame the settle fade starts on: the end of the loop cycle that
  /// was running when `settled` was set (every character's cycle is the
  /// same length and they all start together).
  private func settleFrame(settledAt: Date, loopCount: Int) -> Int {
    let cycle = loopCount * Self.gradientFrames
    let at = frame(at: settledAt)
    return (at + cycle - 1) / cycle * cycle
  }

  /// The colour of `glyph` at `frame`; nil frame is the final frame.
  private func color(of glyph: Glyph, loop: [UInt32], frame: Int?) -> UInt32 {
    guard let frame, !loop.isEmpty else { return style.settle }
    if let settledAt {
      let begin = settleFrame(settledAt: settledAt, loopCount: loop.count)
      if frame >= begin {
        // The last colour of this character's rotated loop, faded to the
        // settle colour in `finalSteps` (Gradient::with_steps(.., 8)).
        let last = loop[(glyph.shift + loop.count - 1) % loop.count]
        let fade = Self.spectrum([last, style.settle], steps: Self.finalSteps, loops: false)
        let step = (frame - begin) / Self.gradientFrames
        return fade[min(step, fade.count - 1)]
      }
    }
    return loop[(glyph.shift + frame / Self.gradientFrames) % loop.count]
  }

  private func draw(
    in context: inout GraphicsContext, size: CGSize, glyphs: [Glyph], loop: [UInt32],
    frame: Int?
  ) {
    let cellHeight = min(
      size.height / CGFloat(Self.rows),
      size.width / (CGFloat(Self.columns) * Self.cellAspect))
    let cellWidth = cellHeight * Self.cellAspect
    let originX = (size.width - cellWidth * CGFloat(Self.columns)) / 2
    let originY = (size.height - cellHeight * CGFloat(Self.rows)) / 2

    // One path per colour: a frame has at most a few dozen distinct colours.
    var paths: [UInt32: Path] = [:]
    for glyph in glyphs {
      let x = originX + CGFloat(glyph.column) * cellWidth
      let y = originY + CGFloat(glyph.line) * cellHeight
      let rect: CGRect =
        switch glyph.shape {
        case .full: CGRect(x: x, y: y, width: cellWidth, height: cellHeight)
        case .upper: CGRect(x: x, y: y, width: cellWidth, height: cellHeight / 2)
        case .lower:
          CGRect(x: x, y: y + cellHeight / 2, width: cellWidth, height: cellHeight / 2)
        }
      // A hair of overlap so neighbouring cells never show a seam.
      paths[color(of: glyph, loop: loop, frame: frame), default: Path()]
        .addRect(rect.insetBy(dx: -0.2, dy: -0.2))
    }
    for (hex, path) in paths {
      context.fill(path, with: .color(OmarchyPalette.rgb(hex)))
    }
  }
}

#Preview("Logo animation, shimmering") {
  OmarchyLogoAnimation()
    .frame(width: 600)
    .padding(30)
    .background(OmarchyPalette.ink)
}

#Preview("Logo animation, settles after 3 s") {
  struct Demo: View {
    @State private var settled = false
    var body: some View {
      VStack(spacing: 16) {
        OmarchyLogoAnimation(settled: settled)
        Button(settled ? "Shimmer" : "Settle") { settled.toggle() }
      }
      .frame(width: 600)
      .padding(30)
      .background(OmarchyPalette.ink)
      .task {
        try? await Task.sleep(for: .seconds(3))
        settled = true
      }
    }
  }
  return Demo()
}

#Preview("Logo animation, Osaka Jade terminal colours") {
  OmarchyLogoAnimation(style: .osakaJadeTerminal)
    .frame(width: 600)
    .padding(30)
    .background(OmarchyPalette.ink)
}
