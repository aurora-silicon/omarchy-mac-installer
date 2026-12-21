import AuroraAppleInstallerTrustCore

/// Initial choices for the live app. Arguments select registered profiles and
/// channel names only. The signed descriptor still determines every URL.
struct InstallerLaunchSelection {
  enum UsageError: Error, Equatable, CustomStringConvertible {
    case invalidChannel
    case invalidProfile
    case restrictedBuild
    case missingDescriptor

    var description: String {
      switch self {
      case .invalidChannel:
        "Specify --channel once with stable, beta, nightly or edge."
      case .invalidProfile:
        "Specify --profile once with a distribution and desktop offered by this app."
      case .restrictedBuild:
        "This build does not support release selection at launch."
      case .missingDescriptor:
        "This app could not load the selected profile’s release descriptor."
      }
    }
  }

  let channel: ReleaseChannel?
  let profile: AuroraInstallationSelection?

  init(
    arguments: [String], allowsSelection: Bool, offered: [DistributionDescriptor],
    checkDescriptor: (AuroraInstallationSelection) throws -> Void
  ) throws {
    var chosenChannel: ReleaseChannel?
    var chosenProfile: AuroraInstallationSelection?
    var remaining = arguments.makeIterator()
    while let argument = remaining.next() {
      let parts = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
      guard let name = parts.first, name == "--channel" || name == "--profile" else { continue }
      guard allowsSelection else { throw UsageError.restrictedBuild }
      let value = parts.count == 2 ? String(parts[1]) : remaining.next()
      if name == "--channel" {
        guard chosenChannel == nil, let value else { throw UsageError.invalidChannel }
        switch value.lowercased() {
        case "stable": chosenChannel = .stable
        case "beta", "rc": chosenChannel = .rc
        case "nightly", "testing": chosenChannel = .testing
        case "edge": chosenChannel = .edge
        default: throw UsageError.invalidChannel
        }
      } else {
        guard chosenProfile == nil, let value else { throw UsageError.invalidProfile }
        for distribution in offered where distribution.availability == .everyone {
          for desktop in distribution.desktops {
            let selection = AuroraInstallationSelection(distribution, desktop: desktop.desktop)
            if selection.profileID == value {
              chosenProfile = selection
            }
          }
        }
        guard let chosenProfile else { throw UsageError.invalidProfile }
        try chosenProfile.requireMatchingProfile(value)
      }
    }

    if let chosenProfile {
      do {
        try checkDescriptor(chosenProfile)
      } catch {
        throw UsageError.missingDescriptor
      }
    }
    channel = chosenChannel
    profile = chosenProfile
  }
}
