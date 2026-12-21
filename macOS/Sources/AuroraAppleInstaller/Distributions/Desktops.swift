/// The desktops distributions share. A distribution lists the ones it offers.
extension DesktopDescriptor {
  /// The KDE Plasma screenshot is the KDE Community's, CC BY 4.0.
  public static let kde = DesktopDescriptor(
    .kde, title: "KDE Plasma", blurb: "Familiar and customizable", screenshot: "KDE-Desktop",
    illustration: .panel)
  /// The GNOME screenshot is the GNOME Project's, CC BY-SA 4.0.
  public static let gnome = DesktopDescriptor(
    .gnome, title: "GNOME", blurb: "Clean and focused", screenshot: "GNOME-Desktop",
    illustration: .topBar)
  public static let minimal = DesktopDescriptor(
    .minimal, title: "Minimal (shell)", blurb: "Lightweight shell", illustration: .shell)
  public static let hyprland = DesktopDescriptor(
    .hyprland, title: "Hyprland", blurb: "Omarchy’s tiling desktop", screenshot: "Omarchy-Desktop",
    illustration: .tiling)
}
