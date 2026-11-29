/// The window's pages (windows-voice-assistant `AppPage`): Home, Live avatar, the idea board, Settings and "What you
/// can say", and the Mac's History.
public enum AppPage: CaseIterable, Sendable {
    case home
    case avatar
    case ideas
    case history
    case settings
    case help
}
