import Foundation

/// Everything the installer knows about one distribution, as data. The
/// chooser, the masthead, logs and the backend read these values; none of
/// them names a distribution. Adding one is a file in this folder and an
/// entry in `DistributionRegistry.all` (see docs/adding-a-distribution.md).
public struct DistributionDescriptor: Identifiable, Hashable, Sendable {
  /// Who sees the distribution in the chooser.
  public enum Availability: Hashable, Sendable {
    /// Every user.
    case everyone
    /// Developer mode only: it has no signed catalog for everyone yet.
    case developerOnly
    /// Not offered and not installable in this build. Its names still
    /// recognize earlier installations.
    case hidden
  }

  /// What the backend and the pages need to know, instead of the id.
  public struct Capabilities: OptionSet, Hashable, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    /// The chooser shows a Desktop section and the plan names the desktop.
    public static let desktopChoice = Self(rawValue: 1 << 0)
    /// Installation moves Boot to another GPT slot, so payload preflight
    /// requires a GRUB that finds Boot by filesystem UUID.
    public static let requiresPortableGRUB = Self(rawValue: 1 << 1)
  }

  /// A signed payload layout this distribution's metadata may name, and
  /// the filesystem its root partitions use.
  public struct PayloadLayout: Hashable, Sendable {
    public let kind: String
    public let filesystem: String
    public init(_ kind: String, filesystem: String) {
      self.kind = kind
      self.filesystem = filesystem
    }
  }

  /// The stable id: persisted selections, profile ids and catalogs use it.
  public let distribution: AuroraDistribution
  /// The installation's full name: plan, masthead, logs, payload names and
  /// known-installation matching use it. New startup volumes are named
  /// `startupName`.
  public let title: String
  /// The name on the chooser's tile, which names the base distribution.
  public let shortTitle: String
  /// The desktops in the order the chooser shows them.
  public let desktops: [DesktopDescriptor]
  /// The desktop preselected for a new installation.
  public let defaultDesktop: AuroraDesktop
  /// What the distribution's trademark terms ask a modified release to say.
  /// Markdown; the chooser shows it under the choices.
  public let noticeMarkdown: String
  /// Names earlier installers gave these installations, so Erase Linux and
  /// reinstall still recognize them.
  public let legacyTitles: [String]
  public let payloadLayouts: [PayloadLayout]
  public let capabilities: Capabilities
  public let availability: Availability
  /// A few words under the name in the chooser's list ("Rolling, hands
  /// on"), or nil.
  public let summary: String?
  /// One or two sentences when the chooser features this entry as its hero
  /// card, or nil.
  public let pitch: String?
  /// Whether the Encryption option starts on. Every entry but Omarchy
  /// starts off.
  public let encryptsByDefault: Bool
  /// A PNG under `Resources/DistributionLogos/` (`<logo>.png` and
  /// `<logo>@2x.png`), used only where the project's terms allow it and
  /// recorded in the brand manifest; nil draws the monogram. A
  /// `<logo>-dark.png` beside it is the variant those terms ask for on dark
  /// backgrounds and replaces it in the dark appearance.
  public let logo: String?
  /// The new startup volume's name in Startup Options. Unless an entry sets
  /// it: Aurora, then the distribution as the chooser names it ("Aurora
  /// Debian Testing"). No desktop, so every flavour of one distribution
  /// reads the same.
  public let startupName: String

  /// `defaultDesktop` nil takes the first desktop. `desktops` must not be
  /// empty; the registry tests check every entry.
  public init(
    distribution: AuroraDistribution, title: String, shortTitle: String,
    desktops: [DesktopDescriptor],
    defaultDesktop: AuroraDesktop? = nil, noticeMarkdown: String,
    legacyTitles: [String] = [], payloadLayouts: [PayloadLayout] = [],
    capabilities: Capabilities = [.desktopChoice], availability: Availability,
    summary: String? = nil, pitch: String? = nil, encryptsByDefault: Bool = false,
    logo: String? = nil, startupName: String? = nil
  ) {
    self.distribution = distribution
    self.title = title
    self.shortTitle = shortTitle
    self.desktops = desktops
    self.defaultDesktop = defaultDesktop ?? desktops[0].desktop
    self.noticeMarkdown = noticeMarkdown
    self.legacyTitles = legacyTitles
    self.payloadLayouts = payloadLayouts
    self.capabilities = capabilities
    self.availability = availability
    self.summary = summary
    self.pitch = pitch
    self.encryptsByDefault = encryptsByDefault
    self.logo = logo
    self.startupName = startupName ?? "Aurora " + shortTitle
  }

  public var id: String { distribution.rawValue }
  public var supportsDesktop: Bool { capabilities.contains(.desktopChoice) }
  /// The tile's lettermark, drawn when `logo` is nil.
  public var monogram: String { String(shortTitle.prefix(1)) }
  /// One signed profile per desktop: `<distribution>-<desktop>`.
  public var profileIDs: [String] {
    desktops.map { AuroraInstallationSelection.profileID(distribution, $0.desktop) }
  }
  public func desktop(_ desktop: AuroraDesktop) -> DesktopDescriptor? {
    desktops.first { $0.desktop == desktop }
  }
}

/// A desktop as one distribution offers it.
public struct DesktopDescriptor: Identifiable, Hashable, Sendable {
  public let desktop: AuroraDesktop
  public let title: String
  /// A few words under the title on the desktop card.
  public let blurb: String
  /// A PNG in Resources/ with a BrandSources/manifest.json entry, or nil to
  /// draw `illustration`. A missing file also falls back to the drawing.
  public let screenshot: String?
  public let illustration: DesktopIllustration

  public init(
    _ desktop: AuroraDesktop, title: String, blurb: String, screenshot: String? = nil,
    illustration: DesktopIllustration
  ) {
    self.desktop = desktop
    self.title = title
    self.blurb = blurb
    self.screenshot = screenshot
    self.illustration = illustration
  }

  public var id: AuroraDesktop { desktop }
}

/// The drawn previews the app can show for a desktop without a screenshot.
public enum DesktopIllustration: Hashable, Sendable {
  /// A floating bottom panel: launcher, task icons and a clock.
  case panel
  /// A top bar and a centred dock.
  case topBar
  /// A terminal on a plain background.
  case shell
  /// Tiled windows under Omarchy's bar.
  case tiling
}
