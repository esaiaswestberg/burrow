/// Whether Burrow should appear in the Dock and Cmd-Tab switcher.
///
/// Burrow is a menu bar agent: it hides from the Dock unless one of its
/// windows (main window, settings, prompts) is visible.
public enum DockPolicy: Equatable, Sendable {
    /// Menu bar only. No Dock icon, no main menu.
    case accessory
    /// Regular app with a Dock icon and main menu.
    case regular

    public static func policy(visibleWindowCount: Int) -> DockPolicy {
        visibleWindowCount > 0 ? .regular : .accessory
    }
}
