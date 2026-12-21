import Foundation

/// Upstream Omarchy installer copy and translations, reused verbatim from
/// `omacom/omarchy-iso` (`configs/airootfs/usr/share/omarchy-iso/i18n/*.json`,
/// MIT, © Anton Hvornum). Resolves the user's preferred macOS language when a
/// bundled catalog matches, falling back to English for missing keys.
@MainActor
struct OmarchyStrings: Sendable {
  static let subdirectory = "OmarchyI18n"

  /// The 21 tips shown during install on Apple silicon, in upstream
  /// `omarchy-install-dashboard` order (the x86-only `progress.tip.windows`
  /// entry is omitted on arm64, matching upstream's `uname -m == x86_64` check).
  nonisolated static let tipKeys: [String] = [
    "progress.tip.menu",
    "progress.tip.keybindings",
    "progress.tip.superKey",
    "progress.tip.agents",
    "progress.tip.localSend",
    "progress.tip.webApps",
    "progress.tip.terminal",
    "progress.tip.files",
    "progress.tip.presentations",
    "progress.tip.webcam",
    "progress.tip.ocr",
    "progress.tip.screenshots",
    "progress.tip.reminders",
    "progress.tip.themes",
    "progress.tip.barBackground",
    "progress.tip.desktop",
    "progress.tip.games",
    "progress.tip.clipboard",
    "progress.tip.workspaces",
    "progress.tip.colorPicker",
    "progress.tip.update",
  ]

  /// Embedded English defaults so unit tests and unbundled builds always
  /// resolve every key identically to upstream `en.json`.
  nonisolated static let englishDefaults: [String: String] = [
    "greeter.tagline": "Beautiful, Fun & Agentic Linux by DHH",
    "greeter.hint": "Press Return to Start Install",
    "common.yes": "Yes",
    "common.back": "Back",
    "common.change": "No, change it",
    "summary.field": "Field",
    "summary.value": "Value",
    "summary.prompt": "Does this look right?",
    "install.yes": "Yes, install",
    "disk.intro": "Let's select where to install Omarchy...",
    "mode.intro": "Let's select how to install Omarchy...",
    "progress.tipLine": "Tip: %1",
    "progress.tip.menu": "Super + Space opens the Omarchy menu for apps, settings, and more",
    "progress.tip.keybindings": "Super + K shows all the key bindings",
    "progress.tip.superKey": "Super is the Windows or command key on your keyboard",
    "progress.tip.agents": "Super + Ctrl + X opens the panel for your AI agents",
    "progress.tip.localSend": "Share files with phones and laptops using LocalSend",
    "progress.tip.webApps": "Turn any website into an app with Install > Web App in the menu",
    "progress.tip.terminal": "Super + Return opens a terminal, Super + Shift + Return the browser",
    "progress.tip.files": "Super + Shift + F opens your files, Space previews the selected one",
    "progress.tip.presentations": "Turn a Markdown file into a presentation with Hype",
    "progress.tip.webcam": "Record yourself on your webcam with Monologue",
    "progress.tip.ocr": "Super + Ctrl + Print grabs text off the screen with OCR",
    "progress.tip.screenshots": "Print takes a screenshot, Alt + Print records the screen",
    "progress.tip.reminders": "Set a reminder with Super + Ctrl + R",
    "progress.tip.themes": "Switch themes from Appearance > Theme in the Omarchy menu",
    "progress.tip.barBackground":
      "Double-click the menu bar to make it clear, glassy, or opaque",
    "progress.tip.desktop": "Double-click the desktop to pick a new background",
    "progress.tip.games": "Play chess, solitaire, and more in Game Vibes",
    "progress.tip.clipboard": "Super + Ctrl + V opens the clipboard manager",
    "progress.tip.workspaces":
      "Super + 1 through 0 switches workspaces, add Shift to bring the window",
    "progress.tip.colorPicker": "Super + Print picks a color from anywhere on screen",
    "progress.tip.update": "Keep the system fresh with Update in the Omarchy menu",
    "finish.title": "Installed Omarchy",
    "finish.titleWithTime": "Installed Omarchy in %1",
    "finish.reboot": "Reboot Now",
  ]

  /// Catalog codes bundled in `Resources/OmarchyI18n/`.
  nonisolated static let bundledCodes: Set<String> = [
    "bg", "ca", "cs", "da", "de", "el", "en", "es-MX", "et", "fi", "fil", "fr", "ga", "hr",
    "hu", "id", "is", "it", "ja", "ko", "lt", "lv", "ms", "nl", "no", "pl", "pt", "pt-BR",
    "ro", "ru", "sk", "sl", "sr", "sv", "sw", "tr", "uk", "uz", "zh-CN", "zh-TW",
  ]

  static let current: OmarchyStrings = {
    let code = preferredCatalogCode(for: Locale.preferredLanguages)
    return OmarchyStrings(languageCode: code)
  }()

  let languageCode: String
  private let table: [String: String]
  private let fallback: [String: String]

  init(languageCode: String = "en") {
    self.languageCode = languageCode
    let en = Self.loadCatalog(code: "en") ?? Self.englishDefaults
    self.fallback = en
    if languageCode == "en" {
      self.table = en
    } else {
      self.table = Self.loadCatalog(code: languageCode) ?? en
    }
  }

  /// Resolves the first preferred macOS language that matches a bundled
  /// Omarchy catalog (`pt-BR`, `zh-Hans` -> `zh-CN`, `zh-Hant` -> `zh-TW`,
  /// `nb`/`nn` -> `no`, `es` -> `es-MX`, or base 2-letter code).
  nonisolated static func preferredCatalogCode(for languages: [String]) -> String {
    for raw in languages {
      let normalized = raw.replacingOccurrences(of: "_", with: "-")
      if bundledCodes.contains(normalized) { return normalized }
      let parts = normalized.split(separator: "-").map(String.init)
      guard let base = parts.first?.lowercased() else { continue }
      if base == "zh" {
        if normalized.localizedCaseInsensitiveContains("hant")
          || normalized.localizedCaseInsensitiveContains("tw")
          || normalized.localizedCaseInsensitiveContains("hk")
        {
          return "zh-TW"
        }
        return "zh-CN"
      }
      if base == "nb" || base == "nn" { return "no" }
      if base == "es" { return "es-MX" }
      if base == "pt", parts.count >= 2, parts[1].caseInsensitiveCompare("BR") == .orderedSame {
        return "pt-BR"
      }
      if bundledCodes.contains(base) { return base }
    }
    return "en"
  }

  private static func loadCatalog(code: String) -> [String: String]? {
    guard let url = InstallerResources.json(code, in: subdirectory),
      let data = try? Data(contentsOf: url),
      let decoded = try? JSONDecoder().decode([String: String].self, from: data)
    else { return nil }
    return decoded
  }

  /// Looks up `key`, falling back to English and then `englishDefaults`, and
  /// fills `%1`, `%2`, … positional placeholders as upstream `t()` does.
  func text(_ key: String, _ args: String...) -> String {
    var result = table[key] ?? fallback[key] ?? Self.englishDefaults[key] ?? key
    for (index, arg) in args.enumerated() {
      result = result.replacingOccurrences(of: "%\(index + 1)", with: arg)
    }
    return result
  }

  var greeterTagline: String { text("greeter.tagline") }
  var greeterHint: String { text("greeter.hint") }
  var back: String { text("common.back") }
  var changeIt: String { text("common.change") }
  var summaryField: String { text("summary.field") }
  var summaryValue: String { text("summary.value") }
  var summaryPrompt: String { text("summary.prompt") }
  var installYes: String { text("install.yes") }
  var diskIntro: String { text("disk.intro") }
  var finishTitle: String { text("finish.title") }
  var finishReboot: String { text("finish.reboot") }

  func finishTitle(duration: String) -> String { text("finish.titleWithTime", duration) }

  func tipLine(at elapsedSeconds: Int) -> String {
    let index = max(0, elapsedSeconds / 8) % Self.tipKeys.count
    return text("progress.tipLine", text(Self.tipKeys[index]))
  }
}
