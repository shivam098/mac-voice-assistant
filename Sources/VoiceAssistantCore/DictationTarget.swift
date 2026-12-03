import ThumbFreeCore

/// The focused box as dictation's smart formatting sees it (ThumbFree's `FieldInfo` and the text before the cursor).
public struct DictationTarget: Equatable, Sendable {
    /// The box takes line breaks: emails and lists are laid out only where it does, and elsewhere a line break becomes
    /// a space. Nil when the box doesn't say, and then it's taken to, as ThumbFree does.
    public var multiLine: Bool?

    /// A search box: no trailing full stop, and no layout.
    public var search: Bool

    /// The text before the cursor; nil when it can't be read. It decides whether the dictation continues a sentence,
    /// needs a space, and starts the box (email layout needs that).
    public var textBefore: String?

    /// An email app, or webmail in a browser (`DictationTargets.isEmail`): a greeting or a sign-off alone is enough for
    /// email layout there.
    public var email: Bool

    /// A chat app, or one in a browser (`DictationTargets.isChat`): a message ends without a full stop in casual style.
    public var chat: Bool

    /// A code editor, a terminal or the GitHub Copilot app (`DictationTargets.isCode`): "camel case user name" types
    /// "userName" (`CodeCasing`).
    public var code: Bool

    public init(
        multiLine: Bool?, search: Bool = false, textBefore: String? = nil, email: Bool = false, chat: Bool = false,
        code: Bool = false
    ) {
        self.multiLine = multiLine
        self.search = search
        self.textBefore = textBefore
        self.email = email
        self.chat = chat
        self.code = code
    }
}

/// Which windows get email layout, as ThumbFree for Mac decides it (thumbfree-mac `FieldRules`, from thumbfree-windows'
/// `FocusInspector`): an email app by its bundle identifier, or a browser whose window title names a webmail.
public enum DictationTargets {
    /// Mail, Outlook, Spark (classic and current), Thunderbird and eM Client.
    static let emailApps: Set<String> = [
        "com.apple.mail", "com.microsoft.outlook", "com.readdle.smartemail-mac", "com.readdle.sparkdesktop",
        "org.mozilla.thunderbird", "com.emclient.mail.client",
    ]

    static let webmailTitles = [
        "Gmail", "Outlook", "Proton Mail", "Yahoo Mail", "Zoho Mail", "Fastmail", "Superhuman", "Thunderbird", "Spark",
    ]

    public static func isEmail(_ window: WindowInfo?, _ platform: BrainPlatform) -> Bool {
        isApp(window, platform, emailApps, webmailTitles)
    }

    /// Messages, Slack, WhatsApp, Teams, Discord, Telegram, Signal and Messenger.
    static let chatApps: Set<String> = [
        "com.apple.mobilesms", "com.tinyspeck.slackmacgap", "net.whatsapp.whatsapp", "desktop.whatsapp",
        "com.microsoft.teams2", "com.microsoft.teams", "com.hnc.discord", "ru.keepcoder.telegram",
        "org.telegram.desktop", "org.whispersystems.signal-desktop", "com.facebook.archon",
    ]

    static let webChatTitles = [
        "WhatsApp", "Slack", "Microsoft Teams", "Discord", "Messenger", "Telegram", "Google Chat",
    ]

    /// A chat app, or a browser whose window title names a chat site.
    public static func isChat(_ window: WindowInfo?, _ platform: BrainPlatform) -> Bool {
        isApp(window, platform, chatApps, webChatTitles)
    }

    /// Code editors (VS Code, Cursor, Windsurf, Xcode, Zed, Sublime Text, Nova, BBEdit, JetBrains' and Android
    /// Studio), terminals, and the GitHub Copilot app.
    static let codeApps: Set<String> = [
        "com.microsoft.vscode", "com.microsoft.vscodeinsiders", "com.visualstudio.code.oss",
        "com.todesktop.230313mzl4w4u92", "com.exafunction.windsurf", "com.apple.dt.xcode", "dev.zed.zed",
        "dev.zed.zed-preview", "com.sublimetext.4", "com.sublimetext.3", "com.panic.nova", "com.barebones.bbedit",
        "com.google.android.studio", "com.apple.terminal", "com.googlecode.iterm2", "dev.warp.warp-stable",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "com.github.githubapp",
    ]

    public static func isCode(_ window: WindowInfo?) -> Bool {
        guard let id = window?.processName.lowercased() else { return false }
        return codeApps.contains(id) || id.hasPrefix("com.jetbrains.")
    }

    /// The app by its bundle identifier, or a browser whose window title names one of `titles`.
    private static func isApp(
        _ window: WindowInfo?, _ platform: BrainPlatform, _ apps: Set<String>, _ titles: [String]
    ) -> Bool {
        guard let window else { return false }
        if apps.contains(window.processName.lowercased()) {
            return true
        }

        guard platform.isBrowser(window.processName) else { return false }
        return titles.contains { DotNet.contains(window.title, $0) }
    }
}
