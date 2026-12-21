#if os(macOS)
  import Foundation

  extension PlainLanguage {
    // MARK: Developer setup

    // Developer words (stub, Stage 1, proxy) are allowed on these screens
    // and only here.

    public static let developerSetupTitle = "Developer setup"
    public static let developerSetupSubtitle = "Pick a stub and how this Mac should boot."
    public static let developerStubSection = "macOS stub"
    public static let developerBootSection = "Boot into"
    /// The channel a qualified default stub belongs to, after its version:
    /// "13.5 (Qualified Default)", "27.2 (Edge)".
    public static let developerStubQualifiedNote = "Qualified Default"
    public static let developerStubAutomatic = "Automatic"
    public static let developerStubCustom = "Custom"
    public static let developerStubCustomNote = "Any version or build"
    public static let developerStubCustomLabel = "Any macOS version or build"
    public static let developerStubCustomPrompt = "e.g. 15.3, 26.6 or 24D60"
    public static let developerStubCustomEmpty = "Type a macOS version or build."
    /// A stub this Mac can't start: one line under the stub rows.
    public static func developerStubRefusal(_ version: String) -> String {
      "This Mac can’t start macOS \(version). Pick another version or build."
    }
    /// A stub this Mac may not start: one line under the stub rows.
    public static let developerStubCaution =
      "Below this Mac’s recommended startup firmware. It may not start."
    /// The checkbox any stub other than the qualified default needs.
    public static let developerStubConfirm = "Use an unqualified stub at my own risk"
    /// The disabled primary's reasons, one line each.
    public static let developerStubRefusedReason = "This Mac can’t start that stub."
    public static let developerStubConfirmReason = "Confirm the unqualified stub first."
    public static let developerStubChecking = "Checking the stub."
    public static let developerStubNameLabel = "Startup Options name"
    public static let developerStubNameDefault = "Aurora Developer"
    public static let developerStubSizeLabel = "Stub size"
    public static let developerStage1Label = "Aura Stage 1"
    public static let developerStage1Prompt = "Bundled default (.macho)"
    public static let developerStage1Choose = "Choose…"
    public static let developerStage1Clear = "Use bundled"
    public static let developerStage2Label = "Aura Stage 2"
    public static let developerStage2Prompt = "Bundled default (boot.bin)"
    public static let developerStage2Choose = "Choose…"
    public static let developerStage2Clear = "Use bundled"
    public static let developerSameAs = "Same as:"
    public static let developerFooter =
      "Not for daily use. You can remove it later from Installation."
    /// One line in a live build, where a mode or field has no backend yet.
    public static let developerNotAvailable = "Not available in this build yet"
    public static let developerToolsSection = "Developer tools"
    public static let developerChannelTool = "Release channel"
    public static let developerChannelToolDetail = "Change it in the Release Channel menu."
    public static let developerReplaceStage1Tool = "Replace or Update Aura Stage 1…"
    public static let developerEraseTool = "Erase a Stub or Installation…"

    /// The step bar's names for each developer task.
    public static let developerStepSetUp = "Set up"
    public static let developerStepInstall = "Install"
    public static let developerStepFinish = "Finish"

    /// Ready to install's fixed row while Developer mode is on: only a
    /// Developer mode install writes the startup policy that permits the
    /// host proxy. Normal installs keep secure boot enforced.
    public static let developerStartupSecurityTitle = "Startup security"
    public static let developerStartupSecurityValue = "Allows a USB host proxy (Developer mode)"
    public static let developerStartupSecurityCaption = "Normal installs don’t allow this."
    /// The same statement as one line, for a flavour without Ready to install.
    public static let developerStartupSecurityLine =
      "Startup security: allows a USB host proxy (Developer mode)"

    // MARK: Easter eggs

    // Hidden, harmless, never announced: see the installer-ui skill.

    /// Three more clicks on the selected Arch Linux ARM tile.
    public static let easterEggArch = "I use Arch, btw."
    /// Five clicks on the mark in About: a nod to the 27.2 "Aurora Canary" stub.
    public static let easterEggCanary = "tweet tweet: canary build spotted"

    // MARK: About

    public static let aboutVersionUnknown = "Development build"
    public static let aboutLegalButton = "Legal and trademarks"
    public static let legalWindowTitle = "Legal and Trademarks"
    public static let legalHeading = "Legal"
    public static let legalDone = "Done"

    /// "Version 0.1 · build 2611301059": the human version first, the build
    /// second; either alone when the bundle names only one.
    public static func aboutVersion(short: String?, build: String?) -> String {
      let short = short?.trimmingCharacters(in: .whitespaces).nilIfEmpty
      let build = build?.trimmingCharacters(in: .whitespaces).nilIfEmpty
      switch (short, build) {
      case (let short?, let build?) where short != build: return "Version \(short) · build \(build)"
      case (let short?, _): return "Version \(short)"
      case (nil, let build?): return "Build \(build)"
      case (nil, nil): return aboutVersionUnknown
      }
    }
  }

  extension String {
    fileprivate var nilIfEmpty: String? { isEmpty ? nil : self }
  }
#endif
