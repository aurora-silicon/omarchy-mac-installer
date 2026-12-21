import Foundation
import SwiftUI

/// The installer's two hidden jokes (installer-ui skill, Easter eggs): no
/// glyph, help tag or hint anywhere; no state, setting, network or log
/// change; never announced to VoiceOver; never in an error, sheet, progress,
/// credential or destructive flow.
enum InstallerEasterEgg {
  /// The tile that says "I use Arch, btw.", by target id.
  static let archTargetID = "arch"
  /// Clicks on the already-selected Arch Linux ARM tile, within `archWindow`.
  static let archClicks = 3
  static let archWindow: TimeInterval = 2
  /// Clicks on the mark in About, within `canaryWindow`.
  static let canaryClicks = 5
  static let canaryWindow: TimeInterval = 3
  /// How long an egg's toast stays.
  static let toastSeconds: Double = 2
}

/// Counts quick repeated clicks: `tap` returns true on the click that makes
/// `needed` within `window` seconds, then starts again.
struct RepeatTapCounter: Equatable, Sendable {
  let needed: Int
  let window: TimeInterval
  private var taps = [Date]()

  init(needed: Int, window: TimeInterval) {
    self.needed = needed
    self.window = window
  }

  mutating func tap(at now: Date = Date()) -> Bool {
    taps = taps.filter { now.timeIntervalSince($0) <= window } + [now]
    guard taps.count >= needed else { return false }
    taps.removeAll()
    return true
  }

  mutating func reset() { taps.removeAll() }
}

extension View {
  /// An egg's toast: shown for a moment, hidden from VoiceOver and never
  /// announced, no hit testing, and only a fade with Reduce Motion.
  func installerEggToast(_ message: Binding<String?>, bottomPadding: CGFloat = 84) -> some View {
    modifier(EggToastPresenter(message: message, bottomPadding: bottomPadding))
  }
}

private struct EggToastPresenter: ViewModifier {
  @Binding var message: String?
  let bottomPadding: CGFloat
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.overlay(alignment: .bottom) {
      if let message {
        InstallerToast(text: message)
          .padding(.bottom, bottomPadding)
          .allowsHitTesting(false)
          .accessibilityHidden(true)
          .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 8)))
          .task(id: message) {
            try? await Task.sleep(for: .seconds(InstallerEasterEgg.toastSeconds))
            guard !Task.isCancelled else { return }
            self.message = nil
          }
      }
    }
    .animation(
      reduceMotion ? nil : .easeOut(duration: InstallerMotion.standard), value: message)
  }
}
