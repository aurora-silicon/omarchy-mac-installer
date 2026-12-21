import SwiftUI

/// The x86 Omarchy installer's logo reveal: ttfx `laseretch` on logo.txt,
/// ported to a SwiftUI Canvas. omacom/omarchy-iso
/// (configs/airootfs/usr/local/bin/omarchy-install-dashboard, render_finish)
/// runs:
///
///     ttfx -i logo.txt --anchor-text c --frame-rate 520 --reuse-canvas \
///       --xterm-colors laseretch --final-gradient-stops 2
///
/// with laseretch's defaults: etch pattern "algorithm" (a recursive
/// backtracker's visiting order), etch speed 1 and delay 1 (one character
/// every 2 frames), cool gradient ffe680 → ff7b00 → final (8 steps),
/// laser gradient ffffff ↔ 376cff (6 steps, looped), spark gradient
/// ffffff, ffe680, ff7b00, 1a0900 (3 then 8 steps, 7 frames each), sparks
/// falling 0.3 cells a frame with OutSine easing. Each etched character
/// shows "^" in ffe680 for 3 frames, then cools to the final colour. About
/// 2 s at 520 frames a second; the display shows whichever frame is due.
///
/// The maze order and the sparks come from a seeded generator, so every
/// run looks alike (ttfx's own runs differ by seed). Reduce Motion draws
/// the final frame and reports `onFinished` at once.
struct OmarchyLaserEtch: View {
  /// The colour every character settles on (Omarchy: ANSI 2, its green).
  var settle: UInt32 = 0x8BCF5A
  /// Called once when the last spark has gone.
  var onFinished: (@MainActor () -> Void)? = nil

  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.installerArtworkSettled) private var settled
  @State private var start = Date()
  @State private var isDone = false

  static let frameRate = 520.0

  var body: some View {
    let plan = Self.plan(settle: settle)
    let still = reduceMotion || settled || isDone
    TimelineView(.animation(minimumInterval: 1.0 / 120, paused: still)) { timeline in
      Canvas { context, size in
        let frame =
          still ? Int.max / 2 : Int(timeline.date.timeIntervalSince(start) * Self.frameRate)
        plan.draw(in: &context, size: size, frame: frame)
      }
    }
    .aspectRatio(
      CGFloat(OmarchyLogoAnimation.columns) * OmarchyLogoAnimation.cellAspect
        / CGFloat(OmarchyLogoAnimation.rows),
      contentMode: .fit
    )
    .task {
      start = Date()
      if !reduceMotion && !settled {
        try? await Task.sleep(for: .seconds(Double(plan.totalFrames) / Self.frameRate))
        guard !Task.isCancelled else { return }
      }
      isDone = true
      onFinished?()
    }
    .accessibilityElement()
    .accessibilityLabel("Omarchy")
    .accessibilityAddTraits(.isImage)
  }

  // MARK: The precomputed run

  /// Everything the effect does, worked out once: which character is etched
  /// on which frame, and each spark's flight.
  struct Plan: Sendable {
    struct Cell: Sendable {
      let column: Int
      let line: Int
      let character: Character
      /// The frame it is etched on.
      let etchFrame: Int
    }
    struct Spark: Sendable {
      let start: CGPoint
      let control: CGPoint
      let end: CGPoint
      let frame: Int
      let steps: Int
      let symbol: String
    }

    let cells: [Cell]
    let sparks: [Spark]
    let cool: [UInt32]
    let laser: [UInt32]
    let sparkColors: [UInt32]
    let lastEtch: Int
    let totalFrames: Int
    let settle: UInt32

    static let sparkFrames = 7
    static let colourFrames = 3
  }

  static func plan(settle: UInt32) -> Plan {
    let lines = OmarchyLogoAnimation.logo.map { Array($0) }
    let columns = OmarchyLogoAnimation.columns
    let rows = lines.count
    func character(_ line: Int, _ column: Int) -> Character {
      column < lines[line].count ? lines[line][column] : " "
    }

    // RecursiveBacktracker over the text rectangle, north/east/south/west.
    var rng = SplitMix64(seed: 0x6F6D_6172_6368_79)
    var visited = Array(repeating: Array(repeating: false, count: columns), count: rows)
    let first = (line: rng.below(rows), column: rng.below(columns))
    var order = [first]
    var stack = [first]
    visited[first.line][first.column] = true
    while let current = stack.last {
      let around = [
        (current.line - 1, current.column), (current.line, current.column + 1),
        (current.line + 1, current.column), (current.line, current.column - 1),
      ].filter { cell in
        cell.0 >= 0 && cell.0 < rows && cell.1 >= 0 && cell.1 < columns
          && !visited[cell.0][cell.1]
      }
      if around.isEmpty {
        stack.removeLast()
      } else {
        let next = around[rng.below(around.count)]
        visited[next.0][next.1] = true
        order.append((next.0, next.1))
        stack.append((next.0, next.1))
      }
    }

    // One non-space character every 2 frames (etch speed 1, delay 1); the
    // laser sits on it and throws one spark.
    var cells: [Plan.Cell] = []
    var sparks: [Plan.Spark] = []
    let symbols = [".", ",", "*"]
    for position in order where character(position.line, position.column) != " " {
      let frame = cells.count * 2
      cells.append(
        Plan.Cell(
          column: position.column, line: position.line,
          character: character(position.line, position.column), etchFrame: frame))
      // In cells, y down; the canvas bottom is the logo's last row.
      let start = CGPoint(x: Double(position.column), y: Double(position.line))
      let end = CGPoint(
        x: Double(position.column + rng.between(-20, 20)), y: Double(rows - 1))
      let control = CGPoint(x: end.x, y: start.y - Double(rng.between(-10, 20)))
      let length = bezierLength(start, control, end)
      sparks.append(
        Plan.Spark(
          start: start, control: control, end: end, frame: frame,
          steps: max(1, Int((length / 0.3).rounded(.toNearestOrEven))),
          symbol: symbols[rng.below(symbols.count)]))
    }
    let spectrum = OmarchyLogoAnimation.spectrum
    let cool = spectrum([0xFFE680, 0xFF7B00, settle], 8, false)
    let sparkColors: [UInt32] =
      spectrum([0xFFFFFF, 0xFFE680], 3, false)
      + spectrum([0xFFE680, 0xFF7B00], 8, false).dropFirst()
      + spectrum([0xFF7B00, 0x1A0900], 8, false).dropFirst()
    let lastEtch = max(0, (cells.count - 1) * 2)
    let sparkLife = sparkColors.count * Plan.sparkFrames
    let coolLife = (cool.count + 1) * Plan.colourFrames
    return Plan(
      cells: cells, sparks: sparks, cool: cool,
      laser: spectrum([0xFFFFFF, 0x376CFF], 6, true),
      sparkColors: sparkColors, lastEtch: lastEtch,
      totalFrames: lastEtch + max(sparkLife, coolLife), settle: settle)
  }

  nonisolated private static func bezierLength(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint) -> Double {
    var length = 0.0
    var previous = a
    for step in 1...16 {
      let point = bezier(a, c, b, Double(step) / 16)
      length += hypot(point.x - previous.x, point.y - previous.y)
      previous = point
    }
    return length
  }

  nonisolated fileprivate static func bezier(_ a: CGPoint, _ c: CGPoint, _ b: CGPoint, _ t: Double)
    -> CGPoint
  {
    let u = 1 - t
    return CGPoint(
      x: u * u * a.x + 2 * u * t * c.x + t * t * b.x,
      y: u * u * a.y + 2 * u * t * c.y + t * t * b.y)
  }
}

extension OmarchyLaserEtch.Plan {
  func draw(in context: inout GraphicsContext, size: CGSize, frame: Int) {
    let columns = CGFloat(OmarchyLogoAnimation.columns)
    let rows = CGFloat(OmarchyLogoAnimation.rows)
    let aspect = OmarchyLogoAnimation.cellAspect
    let cellHeight = min(size.height / rows, size.width / (columns * aspect))
    let cellWidth = cellHeight * aspect
    let origin = CGPoint(
      x: (size.width - cellWidth * columns) / 2, y: (size.height - cellHeight * rows) / 2)
    func rect(_ column: Double, _ line: Double) -> CGRect {
      CGRect(
        x: origin.x + column * cellWidth, y: origin.y + line * cellHeight,
        width: cellWidth, height: cellHeight)
    }
    let font = Font.system(size: cellHeight * 0.9, weight: .bold, design: .monospaced)
    func glyph(_ text: String, _ hex: UInt32, in cell: CGRect) {
      context.draw(
        Text(text).font(font).foregroundStyle(OmarchyPalette.rgb(hex)),
        at: CGPoint(x: cell.midX, y: cell.midY))
    }

    // The etched characters: "^" for one colour step, then cooling.
    var blocks: [UInt32: Path] = [:]
    for cell in cells where frame >= cell.etchFrame {
      let step = (frame - cell.etchFrame) / Self.colourFrames
      let box = rect(Double(cell.column), Double(cell.line))
      if step == 0 {
        glyph("^", 0xFFE680, in: box)
        continue
      }
      let hex = cool[min(step - 1, cool.count - 1)]
      let shape: CGRect =
        switch cell.character {
        case "▀": CGRect(x: box.minX, y: box.minY, width: box.width, height: box.height / 2)
        case "▄": CGRect(x: box.minX, y: box.midY, width: box.width, height: box.height / 2)
        default: box
        }
      blocks[hex, default: Path()].addRect(shape.insetBy(dx: -0.2, dy: -0.2))
    }
    for (hex, path) in blocks {
      context.fill(path, with: .color(OmarchyPalette.rgb(hex)))
    }

    // The laser: "*" on the current character, "/" up and to the right to
    // the top of the canvas, its colours rolling along the beam.
    if frame <= lastEtch, !cells.isEmpty {
      let current = cells[min(frame / 2, cells.count - 1)]
      var index = 0
      var line = current.line
      var column = current.column
      while line >= 0 {
        let hex = laser[(frame / Self.colourFrames + index) % laser.count]
        glyph(index == 0 ? "*" : "/", hex, in: rect(Double(column), Double(line)))
        index += 1
        line -= 1
        column += 1
      }
    }

    // The sparks: falling along their curve while they cool, then gone.
    for spark in sparks where frame >= spark.frame {
      let age = frame - spark.frame
      let colour = age / Self.sparkFrames
      guard colour < sparkColors.count else { continue }
      let linear = min(Double(age) / Double(spark.steps), 1)
      let eased = sin(linear * .pi / 2)
      let point = OmarchyLaserEtch.bezier(spark.start, spark.control, spark.end, eased)
      glyph(spark.symbol, sparkColors[colour], in: rect(point.x, point.y))
    }
  }
}

/// A small seeded generator, so the maze and the sparks are the same on
/// every run.
private struct SplitMix64 {
  var state: UInt64
  init(seed: UInt64) { state = seed }

  mutating func next() -> UInt64 {
    state &+= 0x9E37_79B9_7F4A_7C15
    var z = state
    z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
    z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
    return z ^ (z >> 31)
  }

  /// 0 ..< bound.
  mutating func below(_ bound: Int) -> Int { Int(next() % UInt64(max(bound, 1))) }

  /// low ... high, inclusive (Python's randint).
  mutating func between(_ low: Int, _ high: Int) -> Int { low + below(high - low + 1) }
}

#Preview("Laser etch") {
  struct Demo: View {
    @State private var run = 0
    var body: some View {
      VStack(spacing: 16) {
        OmarchyLaserEtch().id(run)
        Button("Replay") { run += 1 }
      }
      .frame(width: 600)
      .padding(30)
      .background(OmarchyPalette.terminal)
    }
  }
  return Demo()
}
