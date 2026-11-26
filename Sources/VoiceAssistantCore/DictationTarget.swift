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

    public init(multiLine: Bool?, search: Bool = false, textBefore: String? = nil, email: Bool = false) {
        self.multiLine = multiLine
        self.search = search
        self.textBefore = textBefore
        self.email = email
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
        guard let window else { return false }
        if emailApps.contains(window.processName.lowercased()) {
            return true
        }

        guard platform.isBrowser(window.processName) else { return false }
        return webmailTitles.contains { DotNet.contains(window.title, $0) }
    }
}
