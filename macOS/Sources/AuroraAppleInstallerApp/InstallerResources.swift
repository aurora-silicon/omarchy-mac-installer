import Foundation

/// The app's bundled PNG resources.
@MainActor
enum InstallerResources {
  #if DEBUG
    /// Directories searched after the app bundle. A test process's main
    /// bundle is the test runner, so the screenshot tests point this at the
    /// source resource directories. Release builds have no such lookup.
    static var debugDirectories = [URL]()
  #endif

  /// `name.png` in the bundle's resources, or in `subdirectory` of them.
  static func png(_ name: String, in subdirectory: String? = nil) -> URL? {
    resource(name, extension: "png", in: subdirectory)
  }

  /// `name.json` in the bundle's resources, or in `subdirectory` of them.
  static func json(_ name: String, in subdirectory: String? = nil) -> URL? {
    resource(name, extension: "json", in: subdirectory)
  }

  private static func resource(
    _ name: String, extension ext: String, in subdirectory: String? = nil
  ) -> URL? {
    if let url = Bundle.main.url(
      forResource: name, withExtension: ext, subdirectory: subdirectory)
    {
      return url
    }
    #if DEBUG
      for directory in debugDirectories {
        var url = directory
        if let subdirectory { url = url.appendingPathComponent(subdirectory) }
        url = url.appendingPathComponent(name + "." + ext)
        if FileManager.default.fileExists(atPath: url.path) { return url }
      }
    #endif
    return nil
  }
}
