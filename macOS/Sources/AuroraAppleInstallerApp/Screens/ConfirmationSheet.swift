import AuroraInstallerUXCore
import SwiftUI

/// The app's own confirmation: roomier than the system dialog, with the
/// wording, the buttons, and the space between them under the app's control.
/// Every confirmation in the installer uses this so they all look alike.
///
/// A destructive confirmation draws its action in red and never binds it to
/// Return: Return and Escape both choose Cancel, as in a destructive alert.
struct ConfirmationSheet: View {
  enum Choice: Equatable {
    case cancel, action
  }

  let title: String
  let message: String
  let action: String
  var destructive = false
  let onConfirm: () -> Void
  let onCancel: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @AccessibilityFocusState private var titleFocused: Bool

  /// The button Return presses.
  var returnKeyChoice: Choice { destructive ? .cancel : .action }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(title)
        .font(InstallerTheme.sheetTitle)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityAddTraits(.isHeader)
        .accessibilityFocused($titleFocused)
        .padding(.bottom, Space.m)
      Text(message)
        .font(InstallerTheme.body)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.bottom, Space.xxl)
      HStack(spacing: Space.l) {
        Spacer(minLength: 0)
        if returnKeyChoice == .cancel {
          Button(PlainLanguage.cancel, action: onCancel)
            .auroraPrimaryButton(size: .large)
            .keyboardShortcut(.defaultAction)
        } else {
          Button(PlainLanguage.cancel, action: onCancel)
            .auroraSecondaryButton(size: .large)
            .keyboardShortcut(.cancelAction)
        }
        if destructive {
          Button(action, role: .destructive, action: onConfirm)
            .auroraDangerButton(size: .large)
        } else {
          Button(action, action: onConfirm)
            .auroraPrimaryButton(size: .large)
            .keyboardShortcut(.defaultAction)
        }
      }
      .background {
        // Cancel holds Return here, so Escape needs its own (unseen) button.
        if returnKeyChoice == .cancel {
          Button(PlainLanguage.cancel, action: onCancel)
            .keyboardShortcut(.cancelAction)
            .frame(width: 0, height: 0)
            .opacity(0)
            .accessibilityHidden(true)
        }
      }
    }
    .padding(Space.xxl)
    .frame(width: 520)
    .auroraTypography()
    .foregroundStyle(flavour.palette.text.color)
    .background(flavour.palette.background.color)
    .onAppear { titleFocused = true }
  }
}

extension ConfirmationSheet {
  /// The one Shut Down confirmation, for an installation's Recovery hand-off
  /// and for a boot loader update alike. Shutting down isn't destructive, so
  /// the action stays the Return default. A caller that does more than shut
  /// down names it in `action`.
  static func shutDown(
    volumeName: String = "Aurora", targetDetail: String? = nil, updatingBootLoader: Bool = false,
    action: String = PlainLanguage.shutdownConfirmationAction,
    onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void
  ) -> ConfirmationSheet {
    ConfirmationSheet(
      title: PlainLanguage.shutdownConfirmationTitle,
      message: updatingBootLoader
        ? PlainLanguage.bootLoaderShutdownBody
        : PlainLanguage.shutdownConfirmationBody(
          volumeName: volumeName, targetDetail: targetDetail),
      action: action,
      onConfirm: onConfirm, onCancel: onCancel)
  }

  /// Start over can leave Linux unable to start, so it is destructive.
  static func startOver(
    onConfirm: @escaping () -> Void, onCancel: @escaping () -> Void
  ) -> ConfirmationSheet {
    ConfirmationSheet(
      title: PlainLanguage.startOverConfirmationTitle,
      message: PlainLanguage.startOverConfirmationBody,
      action: PlainLanguage.startOverConfirmationAction,
      destructive: true,
      onConfirm: onConfirm, onCancel: onCancel)
  }
}
