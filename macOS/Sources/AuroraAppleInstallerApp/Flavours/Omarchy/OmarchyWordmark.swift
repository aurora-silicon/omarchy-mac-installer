import SwiftUI

/// The omarchy.org pixel wordmark, drawn from its cell grid so it stays crisp
/// at any size. The grid is Omarchy Mac's own (aurora-silicon/
/// omarchy-mac-installer, OmarchyWordmark.swift); here it is coloured with a
/// jade ramp, one colour per row, for the Osaka Jade flavour.
///
/// Motion, as in the Omarchy mockups: the rows fade and drop in one after
/// another (380 ms each, 60 ms apart), then the whole mark glints, a short
/// brightening every 4.8 s from 1.4 s on. With Reduce Motion, or
/// `animated: false`, it draws the final frame and never moves.
struct OmarchyWordmark: View {
  /// Whether to run the cascade and the glint.
  var animated = true
  /// Change to play the cascade again.
  var replayToken = 0

  @Environment(\.colorScheme) private var colorScheme
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerArtworkSettled) private var settled
  @State private var start = Date()

  /// 81 × 19 cells, sampled from the site's OpenGraph image.
  static let grid: [String] = [
    ".................###.............................................................",
    "..#####......###########......#######....#######....#######....#...#......#...#..",
    ".#######....#############....########...########...########...##...##....##...##.",
    "###...###..###...###...###..###...###..###...###..###...###..###...###..###...###",
    "###...###..###...###...###..###...###..###...###..###...###..###...###..###...###",
    "###...###..###...###...###..###...###..###...###..###...##...###...###..###...###",
    "###...###..###...###...###..###...###..###...###..###...#....###...###..###...###",
    "###...###..###...###...###..###...###..###...###..###........###...###..###...###",
    "###...###..###...###...###.##########.#########...###.......###########.#########",
    "###...###..###...###...###.##########.########....###......###########..#########",
    "###...###..###...###...###..###...###..###........###........###...###........###",
    "###...###..###...###...###..###...###.##########..###...#....###...###...##...###",
    "###...###..###...###...###..###...###.##########..###...##...###...###..###...###",
    "###...###..###...###...###..###...###..###...###..###...###..###...###..###...###",
    "###...###..###...###...###..###...###..###...###..###...###..###...###..###...###",
    ".#######....##...###...##...###...##...###...###..########...###...##....#######.",
    "..#####......#...###...#....###...#....###...###..#######....###...#......#####..",
    ".......................................###...##..................................",
    ".......................................###...#...................................",
  ]

  static let columns = grid[0].count
  static let rows = grid.count

  /// Each row's filled cells as runs (first column, length), worked out once.
  static let runs: [[(start: Int, length: Int)]] = grid.map { line in
    var result: [(start: Int, length: Int)] = []
    var runStart: Int?
    for (column, character) in line.enumerated() {
      if character == "#" {
        if runStart == nil { runStart = column }
      } else if let first = runStart {
        result.append((first, column - first))
        runStart = nil
      }
    }
    if let first = runStart { result.append((first, line.count - first)) }
    return result
  }

  // Timings from the mockup's CSS (rowin, glint), in seconds.
  static let rowDuration = 0.38
  static let rowStagger = 0.06
  /// How far a row drops while it fades in, in cells.
  static let rowDrop = 1.5
  static let glintDelay = 1.4
  static let glintPeriod = 4.8
  /// The glint's peak: brightness(1.35), at 80 % of each period.
  static let glintPeak = 1.35

  private var isStill: Bool { !animated || reduceMotion || settled }

  var body: some View {
    TimelineView(.animation(minimumInterval: 1.0 / 60, paused: isStill)) { timeline in
      let elapsed = isStill ? .infinity : timeline.date.timeIntervalSince(start)
      Canvas { context, size in
        draw(in: &context, size: size, elapsed: elapsed)
      }
    }
    .aspectRatio(CGFloat(Self.columns) / CGFloat(Self.rows), contentMode: .fit)
    .onAppear { start = Date() }
    .onChange(of: replayToken) { start = Date() }
    .accessibilityElement()
    .accessibilityLabel("Omarchy")
    .accessibilityAddTraits(.isImage)
  }

  private func draw(in context: inout GraphicsContext, size: CGSize, elapsed: TimeInterval) {
    let colors =
      colorScheme == .dark ? OmarchyPalette.wordmarkRowsDark : OmarchyPalette.wordmarkRowsLight
    let cell = min(size.width / CGFloat(Self.columns), size.height / CGFloat(Self.rows))
    let originX = (size.width - cell * CGFloat(Self.columns)) / 2
    let originY = (size.height - cell * CGFloat(Self.rows)) / 2

    let glint = Self.glint(at: elapsed)
    if glint > 1 {
      var matrix = ColorMatrix()
      matrix.r1 = Float(glint)
      matrix.g2 = Float(glint)
      matrix.b3 = Float(glint)
      context.addFilter(.colorMatrix(matrix))
    }

    for (row, rowRuns) in Self.runs.enumerated() {
      let progress = Self.rowProgress(row: row, elapsed: elapsed)
      guard progress > 0 else { continue }
      let drop = -Self.rowDrop * (1 - progress) * Double(cell)
      var path = Path()
      for run in rowRuns {
        // A hair of overlap so neighbouring cells never show a seam.
        path.addRect(
          CGRect(
            x: originX + CGFloat(run.start) * cell,
            y: originY + CGFloat(row) * cell + drop,
            width: CGFloat(run.length) * cell + 0.4,
            height: cell + 0.4))
      }
      context.opacity = progress
      context.fill(path, with: .color(colors[min(row, colors.count - 1)]))
    }
  }

  /// A row's fade-in, 0 to 1, eased out.
  static func rowProgress(row: Int, elapsed: TimeInterval) -> Double {
    guard elapsed.isFinite else { return 1 }
    let linear = (elapsed - Double(row) * rowStagger) / rowDuration
    let clamped = min(max(linear, 0), 1)
    return 1 - (1 - clamped) * (1 - clamped)
  }

  /// The brightness multiplier at `elapsed`: 1 except near 80 % of each
  /// glint period, where it rises smoothly to `glintPeak` and back (the
  /// mockup's keyframes 0 %, 70 %, 80 %, 100 %).
  static func glint(at elapsed: TimeInterval) -> Double {
    guard elapsed.isFinite, elapsed > glintDelay else { return 1 }
    let phase = (elapsed - glintDelay).truncatingRemainder(dividingBy: glintPeriod) / glintPeriod
    let rise: Double
    switch phase {
    case 0.7..<0.8: rise = (phase - 0.7) / 0.1
    case 0.8...1: rise = (1 - phase) / 0.2
    default: return 1
    }
    let eased = rise * rise * (3 - 2 * rise)
    return 1 + (glintPeak - 1) * eased
  }
}

private struct InstallerArtworkSettledKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  /// Draw animated artwork (the Omarchy wordmark's cascade, the terminal
  /// cursor) at its final frame. The screenshot harness sets it: it
  /// captures a fraction of a second after layout, mid-cascade, when only
  /// the wordmark's pale top rows have faded in.
  var installerArtworkSettled: Bool {
    get { self[InstallerArtworkSettledKey.self] }
    set { self[InstallerArtworkSettledKey.self] = newValue }
  }
}

struct OmarchyWordmarkPreviews: PreviewProvider {
  static var previews: some View {
    Group {
      OmarchyWordmark()
        .frame(width: 405, height: 95)
        .padding(40)
        .background(OmarchyPalette.ink)
        .environment(\.colorScheme, .dark)
        .previewDisplayName("Wordmark, dark")

      OmarchyWordmark(animated: false)
        .frame(width: 405, height: 95)
        .padding(40)
        .background(Color.white)
        .environment(\.colorScheme, .light)
        .previewDisplayName("Wordmark, light, still")
    }
  }
}
