import AppKit
import AuroraAppleInstallerTrustCore
import AuroraInstallerUXCore
import SwiftUI
import UniformTypeIdentifiers

/// Developer mode's first screen, in place of the chooser: the macOS stub,
/// how the Mac boots (chainload or a regular install with the `aura-proxy`
/// marker), the stub's name and size, optional custom Aura Stage 1 binary, and
/// the developer tools. Chainload has no distribution picker; Install goes on
/// to the chooser. The window draws it in the flavour's developer colour.
struct DeveloperSetupView: View {
  var device: MacHeaderDisplay
  var channel: ReleaseChannel?
  var backend: any DeveloperSetupBackend
  /// Install continues to the chooser; Chainload sets up the stub.
  var onContinue: (DeveloperSetupRequest) -> Void
  /// Opens the existing-installations flow to replace or update Aura Stage 1.
  var onReplaceStage1: (() -> Void)?
  /// Opens the removal sheet; nil leaves the tool out.
  var onErase: (() -> Void)?

  @State private var request: DeveloperSetupRequest
  /// The backend's stub check and the "at my own risk" tick.
  @State private var stubGate = DeveloperStubGate()
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.colorSchemeContrast) private var contrast
  @FocusState private var focusedStub: DeveloperStubOption?
  @FocusState private var focusedMode: DeveloperBootMode?
  @State private var copiedCommand = false

  init(
    device: MacHeaderDisplay, channel: ReleaseChannel? = nil,
    backend: any DeveloperSetupBackend, initialMode: DeveloperBootMode = .install,
    initialStub: DeveloperStubOption? = nil, initialCustomStub: String = "",
    onContinue: @escaping (DeveloperSetupRequest) -> Void,
    onReplaceStage1: (() -> Void)? = nil, onErase: (() -> Void)? = nil
  ) {
    self.device = device
    self.channel = channel
    self.backend = backend
    self.onContinue = onContinue
    self.onReplaceStage1 = onReplaceStage1
    self.onErase = onErase
    _request = State(
      initialValue: DeveloperSetupRequest(
        stub: initialStub ?? backend.stubOptions.first ?? .custom,
        customStub: initialCustomStub, mode: initialMode,
        stubName: PlainLanguage.developerStubNameDefault, stubSize: backend.defaultStubSize))
  }

  /// Why the primary action can't run, shown next to it; nil when it can.
  private var blockedReason: String? {
    if !backend.supports(request.mode) { return PlainLanguage.developerNotAvailable }
    if request.stub.isCustom, request.requestedStub == nil {
      return PlainLanguage.developerStubCustomEmpty
    }
    return stubGate.blockedReason(for: request)
  }

  var body: some View {
    InstallerPage(
      header: InstallerPageHeader(device: device, channel: channel), step: .choose,
      title: PlainLanguage.developerSetupTitle, scrolls: true
    ) {
      VStack(alignment: .leading, spacing: Space.l) {
        Text(PlainLanguage.developerSetupSubtitle)
          .foregroundStyle(flavour.palette.secondaryText.color)
        HStack(alignment: .top, spacing: Space.xl) {
          VStack(alignment: .leading, spacing: Space.xl) {
            stubSection
            modeSection
          }
          .frame(maxWidth: .infinity, alignment: .leading)
          VStack(alignment: .leading, spacing: Space.l) {
            layoutSection
            commandLine
            toolsSection
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      }
    } note: {
      Text(PlainLanguage.developerFooter)
    } actions: {
      if let blockedReason {
        Text(blockedReason)
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.secondaryText.color)
      }
      Button(
        request.mode.primaryAction(allowsDistributionPicker: flavour.allowsDistributionPicker)
      ) {
        backend.apply(request)
        onContinue(request)
      }
      .auroraPrimaryButton()
      .keyboardShortcut(.defaultAction)
      .disabled(blockedReason != nil)
    }
    .environment(\.installerFlavour, flavour.withStepBar(request.mode.stepBar))
    .onChange(of: request.stubPick) { stubGate.clearConfirmation() }
    .task(id: request.stubPick) {
      let asked = request
      // Wait for a pause in typing; the first check runs at once.
      if stubGate.hasChecked, asked.stub.isCustom {
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
      }
      let check = await backend.check(asked)
      // A newer pick's check replaces this one.
      guard !Task.isCancelled else { return }
      stubGate.record(check, for: asked)
    }
  }

  // MARK: Sections

  private var stubSection: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      SectionLabel(text: PlainLanguage.developerStubSection)
      ForEach(backend.stubOptions) { option in
        DeveloperOptionButton(
          title: option.isCustom ? PlainLanguage.developerStubCustom : option.title,
          detail: option.isCustom ? PlainLanguage.developerStubCustomNote : nil,
          selected: request.stub == option
        ) {
          request.stub = option
        }
        .focused($focusedStub, equals: option)
      }
      .onMoveCommand { direction in
        let options = backend.stubOptions
        guard let current = options.firstIndex(of: focusedStub ?? request.stub) else { return }
        let next =
          switch direction {
          case .up, .left: current - 1
          case .down, .right: current + 1
          @unknown default: current
          }
        guard next != current, options.indices.contains(next) else { return }
        request.stub = options[next]
        focusedStub = options[next]
      }
      if request.stub.isCustom {
        VStack(alignment: .leading, spacing: Space.xs) {
          Text(PlainLanguage.developerStubCustomLabel)
            .font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
          TextField(
            PlainLanguage.developerStubCustomLabel, text: $request.customStub,
            prompt: Text(PlainLanguage.developerStubCustomPrompt)
          )
          .textFieldStyle(.roundedBorder)
          .labelsHidden()
          .accessibilityLabel(PlainLanguage.developerStubCustomLabel)
          .autocorrectionDisabled()
        }
        .padding(.top, Space.xs)
      }
      stubCheck
    }
    // The refusal or caution and the tick are read with the stub rows.
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text(PlainLanguage.developerStubSection))
  }

  /// The backend's refusal or caution, one line each, and the tick any
  /// stub but the qualified default needs.
  @ViewBuilder private var stubCheck: some View {
    let check = stubGate.check(for: request)
    if let refusal = check.refusal {
      stubCheckLine(refusal, symbol: "xmark.circle.fill", tint: flavour.palette.danger.color)
    } else if let caution = check.caution {
      stubCheckLine(caution, symbol: "exclamationmark.triangle.fill", tint: InstallerTheme.caution)
    }
    if check.needsConfirm, check.refusal == nil {
      Toggle(
        PlainLanguage.developerStubConfirm,
        isOn: Binding(
          get: { stubGate.isConfirmed(for: request) },
          set: { stubGate.confirm($0, for: request) })
      )
      .toggleStyle(.checkbox)
      .font(InstallerTheme.body)
      .foregroundStyle(flavour.palette.text.color)
    }
  }

  /// A coloured symbol and primary-colour text: the colour is never the only
  /// signal.
  private func stubCheckLine(_ text: String, symbol: String, tint: Color) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: Space.s) {
      Image(systemName: symbol)
        .foregroundStyle(tint)
        .accessibilityHidden(true)
      Text(text)
        .font(InstallerTheme.detail)
        .foregroundStyle(flavour.palette.text.color)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(.top, Space.xs)
    .accessibilityElement(children: .combine)
  }

  private var modeSection: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      SectionLabel(text: PlainLanguage.developerBootSection)
      ForEach(DeveloperBootMode.allCases) { mode in
        DeveloperOptionButton(title: mode.title, detail: nil, selected: request.mode == mode) {
          request.mode = mode
        }
        .focused($focusedMode, equals: mode)
      }
      .onMoveCommand { direction in
        let modes = DeveloperBootMode.allCases
        guard let current = modes.firstIndex(of: focusedMode ?? request.mode) else { return }
        let next =
          switch direction {
          case .up, .left: current - 1
          case .down, .right: current + 1
          @unknown default: current
          }
        guard next != current, modes.indices.contains(next) else { return }
        request.mode = modes[next]
        focusedMode = modes[next]
      }
      Text(request.mode.help)
        .font(InstallerTheme.caption)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .fixedSize(horizontal: false, vertical: true)
    }
    .accessibilityElement(children: .contain)
    .accessibilityLabel(Text(PlainLanguage.developerBootSection))
  }

  private var layoutSection: some View {
    VStack(alignment: .leading, spacing: Space.m) {
      labelledField(PlainLanguage.developerStubNameLabel, text: $request.stubName)
      VStack(alignment: .leading, spacing: Space.xs) {
        SectionLabel(text: PlainLanguage.developerStubSizeLabel)
        Text(request.stubSize)
          .font(InstallerTheme.body)
          .foregroundStyle(flavour.palette.secondaryText.color)
          .accessibilityLabel("\(PlainLanguage.developerStubSizeLabel): \(request.stubSize)")
      }
      stage1Field
      stage2Field
      if !backend.setsStubLayout {
        Text(PlainLanguage.developerNotAvailable)
          .font(InstallerTheme.caption)
          .foregroundStyle(flavour.palette.tertiaryText.color)
      }
    }
    .disabled(!backend.setsStubLayout)
  }

  private var stage1Field: some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      SectionLabel(text: PlainLanguage.developerStage1Label)
      HStack(spacing: Space.s) {
        TextField(
          PlainLanguage.developerStage1Label, text: $request.customStage1Path,
          prompt: Text(PlainLanguage.developerStage1Prompt)
        )
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
        .autocorrectionDisabled()
        Button(PlainLanguage.developerStage1Choose) { chooseCustomStage1() }
          .buttonStyle(.bordered)
        if request.requestedStage1Path != nil {
          Button(PlainLanguage.developerStage1Clear) { request.customStage1Path = "" }
            .buttonStyle(.bordered)
        }
      }
    }
  }

  private func chooseCustomStage1() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    if let macho = UTType(filenameExtension: "macho") {
      panel.allowedContentTypes = [macho]
    }
    if panel.runModal() == .OK, let url = panel.url {
      request.customStage1Path = url.path
    }
  }

  private var stage2Field: some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      SectionLabel(text: PlainLanguage.developerStage2Label)
      HStack(spacing: Space.s) {
        TextField(
          PlainLanguage.developerStage2Label, text: $request.customStage2Path,
          prompt: Text(PlainLanguage.developerStage2Prompt)
        )
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
        .autocorrectionDisabled()
        Button(PlainLanguage.developerStage2Choose) { chooseCustomStage2() }
          .buttonStyle(.bordered)
        if request.requestedStage2Path != nil {
          Button(PlainLanguage.developerStage2Clear) { request.customStage2Path = "" }
            .buttonStyle(.bordered)
        }
      }
    }
  }

  private func chooseCustomStage2() {
    let panel = NSOpenPanel()
    panel.canChooseFiles = true
    panel.canChooseDirectories = false
    panel.allowsMultipleSelection = false
    if let bin = UTType(filenameExtension: "bin") {
      panel.allowedContentTypes = [bin]
    }
    if panel.runModal() == .OK, let url = panel.url {
      request.customStage2Path = url.path
    }
  }

  private func labelledField(_ label: String, text: Binding<String>) -> some View {
    VStack(alignment: .leading, spacing: Space.xs) {
      SectionLabel(text: label)
      TextField(label, text: text)
        .textFieldStyle(.roundedBorder)
        .labelsHidden()
        .accessibilityLabel(label)
        .autocorrectionDisabled()
    }
  }

  /// POSIX single-quote escaping for one argument (`DeveloperSetupRequest.shellQuoted`).
  nonisolated static func shellQuoted(_ argument: String) -> String {
    DeveloperSetupRequest.shellQuoted(argument)
  }

  /// Shell-quoted `aurora-installer …` invocation: what the screen shows and
  /// Copy puts on the clipboard, from the request's one argument serialization.
  nonisolated static func copyableCommandLine(for request: DeveloperSetupRequest) -> String {
    "aurora-installer " + request.commandLine
  }

  /// "Same as: aurora-installer …", for scripting the same setup.
  private var commandLine: some View {
    let display = "\(PlainLanguage.developerSameAs) \(Self.copyableCommandLine(for: request))"
    return HStack(alignment: .top, spacing: Space.s) {
      Text(verbatim: display)
        .font(InstallerTheme.technical)
        .foregroundStyle(flavour.palette.secondaryText.color)
        .textSelection(.enabled)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      Button {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(Self.copyableCommandLine(for: request), forType: .string)
        copiedCommand = true
        AccessibilityNotification.Announcement("Copied command").post()
      } label: {
        Image(systemName: copiedCommand ? "checkmark" : "doc.on.doc")
          .imageScale(.small)
      }
      .buttonStyle(.borderless)
      .foregroundStyle(
        copiedCommand ? flavour.palette.accent.color : flavour.palette.secondaryText.color
      )
      .help("Copy command")
      .accessibilityLabel(copiedCommand ? "Copied command" : "Copy command")
      .task(id: copiedCommand) {
        guard copiedCommand else { return }
        try? await Task.sleep(for: .milliseconds(1500))
        guard !Task.isCancelled else { return }
        copiedCommand = false
      }
    }
    .padding(Space.m)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous)
        .fill(flavour.palette.surface.color)
    )
    .overlay(
      RoundedRectangle(cornerRadius: InstallerTheme.controlRadius, style: .continuous)
        .strokeBorder(
          flavour.palette.strongBorder.color,
          style: StrokeStyle(lineWidth: contrast == .increased ? 1.5 : 1, dash: [4, 3]))
    )
    .accessibilityElement(children: .contain)
  }

  private var toolsSection: some View {
    VStack(alignment: .leading, spacing: Space.s) {
      SectionLabel(text: PlainLanguage.developerToolsSection)
      if flavour.showsChannels {
        VStack(alignment: .leading, spacing: Space.xxs) {
          Text(PlainLanguage.developerChannelTool).font(InstallerTheme.label)
            .foregroundStyle(flavour.palette.text.color)
          Text(PlainLanguage.developerChannelToolDetail).font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
        }
        .accessibilityElement(children: .combine)
      }
      if let onReplaceStage1 {
        Button(PlainLanguage.developerReplaceStage1Tool) {
          backend.apply(request)
          onReplaceStage1()
        }
        .buttonStyle(InstallerLinkButtonStyle())
        .disabled(
          request.requestedStage1Path != nil && stubGate.check(for: request).refusal != nil)
      }
      if let onErase {
        Button(PlainLanguage.developerEraseTool, action: onErase)
          .buttonStyle(InstallerLinkButtonStyle())
      }
    }
    .padding(.top, Space.s)
  }
}

/// One choice in a Developer setup group: a radio-like button with the
/// selected trait, drawn in the developer colour when chosen.
private struct DeveloperOptionButton: View {
  let title: String
  let detail: String?
  let selected: Bool
  let action: () -> Void
  @Environment(\.installerFlavour) private var flavour
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.colorSchemeContrast) private var contrast
  @State private var hovered = false
  private let shape = RoundedRectangle(
    cornerRadius: InstallerTheme.controlRadius, style: .continuous)

  var body: some View {
    Button(action: action) {
      HStack(spacing: Space.s) {
        Text(title).font(InstallerTheme.label)
          .foregroundStyle(
            selected ? flavour.palette.accent.color : flavour.palette.text.color)
        if let detail {
          Text(detail).font(InstallerTheme.caption)
            .foregroundStyle(flavour.palette.secondaryText.color)
        }
        Spacer(minLength: Space.s)
        if selected {
          Image(systemName: "checkmark.circle.fill")
            .foregroundStyle(flavour.palette.accent.color)
            .accessibilityHidden(true)
        }
      }
      .padding(.horizontal, Space.m).padding(.vertical, Space.s + Space.xxs)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(
        shape.fill(
          selected
            ? flavour.palette.accent.color.opacity(contrast == .increased ? 0.18 : 0.12)
            : (hovered ? flavour.palette.raised.color : flavour.palette.surface.color))
      )
      .overlay(
        shape.strokeBorder(
          selected
            ? flavour.palette.accent.color
            : (contrast == .increased
              ? flavour.palette.strongBorder.color : flavour.palette.border.color),
          lineWidth: selected ? 2 : (contrast == .increased ? 1.5 : 1))
      )
      .contentShape(shape)
    }
    .buttonStyle(.plain)
    .contentShape(.focusEffect, shape)
    .onHover { hovered = $0 }
    .animation(reduceMotion ? nil : .easeOut(duration: InstallerMotion.fast), value: hovered)
    .accessibilityLabel(detail.map { "\(title), \($0)" } ?? title)
    .accessibilityAddTraits(selected ? .isSelected : [])
  }
}

#Preview("Developer setup") {
  InstallerWindowChrome(developerMode: true, onTurnOffDeveloperMode: {}) {
    DeveloperSetupView(
      device: .simulation, channel: .edge, backend: SimulatedDeveloperSetup(),
      onContinue: { _ in }, onReplaceStage1: {}, onErase: {})
  }
  .installerWindowStyle()
  .frame(width: 840, height: 680)
}
