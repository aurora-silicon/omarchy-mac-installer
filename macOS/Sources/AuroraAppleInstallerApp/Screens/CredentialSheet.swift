import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import SwiftUI

/// Screen C — the machine-owner authorization sheet.
///
/// Password lifecycle (unchanged from the previous view): the password exists
/// only as sheet-local state, is converted straight into a
/// `MachineOwnerAuthorization` on submit, and is cleared at the same three
/// points — on submit, on cancel, and unconditionally on disappear. Nothing
/// above the XPC boundary can retain the string: the session and environment
/// APIs accept only `MachineOwnerAuthorization`.
struct CredentialSheet: View {
  let context: CredentialSheetContext
  let isSimulation: Bool
  let onCancel: () -> Void
  let onSubmit: (MachineOwnerAuthorization) -> Void
  /// Asks whether the helper is switched off, as the sheet appears.
  var onCheckHelper: () async -> Void = {}

  @State private var input = CredentialInput(username: "")
  @FocusState private var focus: Field?
  @Environment(\.installerFlavour) private var flavour

  private enum Field: Hashable {
    case username
    case password
  }

  var body: some View {
    VStack(alignment: .leading, spacing: Space.l) {
      Text(isRetry ? PlainLanguage.authorizeRetryTitle : PlainLanguage.authorizeTitle)
        .font(InstallerTheme.sheetTitle)
        .foregroundStyle(flavour.palette.text.color)
        .accessibilityAddTraits(.isHeader)

      Text(
        isSimulation
          ? "This simulation uses a test account. No real password is needed."
          : context.kind == .updateBootLoader
            ? "Use a macOS administrator account. Your password lets the installer prepare the boot loader and set this installation as the startup disk."
            : "Use a macOS administrator account. Your password approves the disk changes you reviewed and the final setup."
      )
      .font(InstallerTheme.body)
      .fixedSize(horizontal: false, vertical: true)

      if context.helperSwitchedOff && !isSimulation {
        CautionCallout(
          text: PlainLanguage.authorizeHelperSwitchedOffNotice, systemImage: "switch.2")
      }

      field(label: PlainLanguage.authorizeUsernameLabel, reason: input.usernameReason) {
        TextField("", text: isSimulation ? .constant("simulation") : $input.username)
          .textFieldStyle(.roundedBorder)
          .textContentType(.username)
          .accessibilityLabel(PlainLanguage.authorizeUsernameLabel)
          .autocorrectionDisabled()
          .focused($focus, equals: .username)
          .onSubmit { focus = .password }
          .disabled(isSimulation)
      }
      field(label: PlainLanguage.authorizePasswordLabel, reason: input.passwordReason) {
        SecureField("", text: isSimulation ? .constant("simulation-only") : $input.password)
          .textFieldStyle(.roundedBorder)
          .textContentType(.password)
          .accessibilityLabel(PlainLanguage.authorizePasswordLabel)
          .privacySensitive()
          .focused($focus, equals: .password)
          .onSubmit(submit)
          .disabled(isSimulation)
      }

      if !context.isVerifying, let message = errorMessage {
        HStack(alignment: .top, spacing: Space.s) {
          Image(systemName: "exclamationmark.triangle")
            .foregroundStyle(flavour.palette.danger.color)
            .accessibilityHidden(true)
          Text(message).foregroundStyle(flavour.palette.danger.color)
        }
        .font(InstallerTheme.detail)
        .lineSpacing(InstallerTheme.helpLineSpacing)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
      }

      HStack(spacing: Space.m) {
        if context.helperSwitchedOff && !isSimulation {
          Button(PlainLanguage.openLoginItems) {
            NSWorkspace.shared.open(PlainLanguage.loginItemsSettingsURL)
          }
          .auroraSecondaryButton(size: .large)
          .fixedSize()
        }
        Spacer(minLength: 0)
        NativeSpinner().controlSize(.small)
          .frame(width: 16, height: 16)
          .opacity(context.isVerifying ? 1 : 0)
          .accessibilityLabel(PlainLanguage.authorizeChecking)
          .accessibilityHidden(!context.isVerifying)
        Button(PlainLanguage.authorizeCancel, action: cancel)
          .auroraSecondaryButton(size: .large)
          .fixedSize()
          .keyboardShortcut(.cancelAction)
        Button(primaryTitle, action: submit)
          .auroraPrimaryButton(size: .large)
          .fixedSize()
          .keyboardShortcut(.defaultAction)
          .disabled(!input.isValid)
      }
      .padding(.top, Space.s)
    }
    .padding(Space.xl)
    .frame(width: 456)
    .auroraTypography()
    .foregroundStyle(flavour.palette.text.color)
    .background(flavour.palette.background.color)
    .disabled(context.isVerifying)
    .onAppear {
      input.username = isSimulation ? "simulation" : NSUserName()
      if isSimulation { input.password = "simulation-only" }
      if !isSimulation { focus = input.username.isEmpty ? .username : .password }
    }
    .onChange(of: context.error) { _, error in
      if error == .credentialsRejected {
        if isSimulation { input.password = "simulation-only" }
        if !isSimulation { focus = .password }
      }
    }
    .task { await onCheckHelper() }
    .onDisappear {
      input.clearPassword()
    }
  }

  private var isRetry: Bool {
    context.kind == .retryRecoveryAuthorization
  }

  private var primaryTitle: String {
    if context.helperSwitchedOff && !isSimulation {
      return isRetry
        ? PlainLanguage.authorizeTurnOnAndRetry : PlainLanguage.authorizeTurnOnAndInstall
    }
    if context.kind == .updateBootLoader { return "Update" }
    return isRetry ? "Continue" : "Install"
  }

  private var errorMessage: String? {
    switch context.error {
    case .credentialsRejected: PlainLanguage.authorizeRejected
    case .helperSetupCancelled: PlainLanguage.authorizeHelperCancelled
    case .helperSwitchedOff: PlainLanguage.authorizeHelperSwitchedOff
    case .helperSetupFailed: PlainLanguage.authorizeHelperFailed
    case .helperBusy: PlainLanguage.authorizeHelperBusy
    case .notAdministrator: PlainLanguage.authorizeNotAdministrator
    case nil: nil
    }
  }

  private func field<Content: View>(
    label: String,
    reason: String?,
    @ViewBuilder content: () -> Content
  ) -> some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      Text(label)
        .font(InstallerTheme.control)
        .foregroundStyle(flavour.palette.secondaryText.color)
      content()
        .controlSize(.large)
        .frame(minHeight: 32)
      if let reason {
        Text(reason)
          .font(InstallerTheme.detail)
          .foregroundStyle(flavour.palette.secondaryText.color)
      }
    }
    .frame(maxWidth: .infinity, alignment: .leading)

  }

  private func submit() {
    guard let authorization = input.validated() else {
      return
    }
    input.clearPassword()
    onSubmit(authorization)
  }

  private func cancel() {
    input.clearPassword()
    onCancel()
  }
}
