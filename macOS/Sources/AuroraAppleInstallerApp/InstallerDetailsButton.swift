import AppKit
import AuroraInstallerUXCore
import SwiftUI

/// Details stay in a compact prompt instead of expanding the installer page.
/// A small bordered button, with an ellipsis because it opens a sheet.
struct InstallerDetailsButton: View {
  let title: String
  let text: String
  @State private var presented = false

  var body: some View {
    Button(InstallerDetailsSheet.buttonTitle(title)) { presented = true }
      .auroraSecondaryButton(size: .small)
      .sheet(isPresented: $presented) {
        InstallerDetailsSheet(title: title, text: text) { presented = false }
      }
  }
}

/// The full technical text, never cut: it scrolls once it is taller than
/// `maxTextHeight`. Copy says Copied for a moment so the click is seen.
struct InstallerDetailsSheet: View {
  static let maxTextHeight: CGFloat = 320
  static let copiedFeedback: Duration = .milliseconds(1500)

  let title: String
  let text: String
  let onDone: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @AccessibilityFocusState private var titleFocused: Bool
  @State private var copied = false
  @State private var copiedReset: Task<Void, Never>? = nil

  init(title: String, text: String, onDone: @escaping () -> Void) {
    self.title = title
    self.text = text
    self.onDone = onDone
  }

  /// A push button that opens a sheet ends in an ellipsis.
  static func buttonTitle(_ title: String) -> String {
    title.hasSuffix("…") ? title : title + "…"
  }

  static func copyTitle(copied: Bool) -> String { copied ? "Copied" : "Copy" }

  var body: some View {
    VStack(alignment: .leading, spacing: Space.l) {
      Text(title)
        .font(InstallerTheme.sheetTitle)
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($titleFocused)
      ScrollView(.vertical) {
        Text(text).font(InstallerTheme.technical).textSelection(.enabled)
          .fixedSize(horizontal: false, vertical: true)
          .frame(maxWidth: .infinity, alignment: .leading)
      }
      .scrollBounceBehavior(.basedOnSize)
      .frame(maxHeight: Self.maxTextHeight)
      HStack(spacing: Space.m) {
        Button(Self.copyTitle(copied: copied), action: copy)
          .auroraSecondaryButton(size: .large)
        Spacer()
        Button("Done", action: onDone)
          .auroraPrimaryButton(size: .large).keyboardShortcut(.defaultAction)
      }
    }
    .padding(Space.xl).frame(width: 520)
    .foregroundStyle(flavour.palette.text.color)
    .background(flavour.palette.background.color)
    .onAppear { titleFocused = true }
    .onExitCommand(perform: onDone)
    .onDisappear { copiedReset?.cancel() }
  }

  private func copy() {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(text, forType: .string)
    copied = true
    AccessibilityNotification.Announcement("Copied").post()
    copiedReset?.cancel()
    copiedReset = Task { @MainActor in
      try? await Task.sleep(for: Self.copiedFeedback)
      guard !Task.isCancelled else { return }
      copied = false
    }
  }
}
