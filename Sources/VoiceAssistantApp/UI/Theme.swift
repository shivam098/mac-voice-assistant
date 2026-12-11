import AppKit
import SwiftUI
import ThumbFreeMac
import VoiceAssistantBoard

/// A colour as the Windows app writes it: #RRGGBB and an opacity (ThumbFree's pill colour, ThumbFreeMac `Pill.Colour`).
public typealias Colour = Pill.Colour

/// The app's colours, cards, headings and buttons (windows-voice-assistant `Theme`). The `Colour` values are Windows',
/// so the pages' models name colours as Windows does. The window draws them as the Mac's own (`adaptive`): it follows
/// Light and Dark appearance and Increase Contrast, with the system's text styles and controls, as Apple's Human
/// Interface Guidelines ask of a Mac app (Windows' window is light only). The floating reminder cards and the balloon
/// keep Windows' light look (`appearance`).
public enum Theme {
    public static let background = Colour(0xF3F3F3)
    public static let sidebar = Colour(0xEBEBEB)
    public static let card = Colour(0xFFFFFF)
    public static let border = Colour(0xE0E0E0)
    public static let text = Colour(0x1B1B1B)
    public static let muted = Colour(0x5F6368)
    public static let accent = Colour(0x5B4BDB)
    public static let accentSoft = Colour(0xECEAFD)
    public static let danger = Colour(0xC42B1C)
    /// A warning line in Home's recent activity.
    public static let warning = Colour(0x8A5A00)

    /// The window's cards: continuous corners, as the system's grouped content has.
    public static let cornerRadius: CGFloat = 12

    /// The light appearance the floating panels have (the reminder cards, the balloon, the pill).
    @MainActor
    public static var appearance: NSAppearance? { NSAppearance(named: .aqua) }

    /// The window's colour for one of the theme's or the status colours: the system colour with that meaning, which
    /// follows Light and Dark appearance and Increase Contrast. Others (the board's notes) are drawn as they are.
    public static func adaptive(_ colour: Colour) -> Color {
        switch colour {
        case text: return .primary
        case muted: return .secondary
        case danger, Colour(0xEA4335): return Color(nsColor: .systemRed)
        case warning: return Color(nsColor: .systemOrange)
        case accent: return .accentColor
        case border: return Color(nsColor: .separatorColor)
        case background: return Color(nsColor: .windowBackgroundColor)
        case card: return cardFill
        case Colour(0x34A853): return Color(nsColor: .systemGreen)
        case Colour(0x4C8DF6): return Color(nsColor: .systemBlue)
        case Colour(0x9AA0A6): return Color(nsColor: .systemGray)
        default: return Color(colour)
        }
    }

    /// A card's fill: white on Light appearance's grey window, a little lighter than the window on Dark.
    public static let cardFill = Color(
        nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
                ? NSColor(white: 1, alpha: 0.06) : NSColor.controlBackgroundColor
        })

    /// The colour of each list's sticky notes on the idea board (Windows' `ListColours`).
    public static func listColour(_ list: BoardList) -> Colour {
        switch list {
        case .ideas: return Colour(0xFFF4B8)
        case .brainstorm: return Colour(0xD9F2FF)
        case .todo: return Colour(0xDDF5E3)
        case .reminders: return Colour(0xFFE1E1)
        }
    }

    /// A list's name as the board shows it.
    public static func listName(_ list: BoardList) -> String {
        switch list {
        case .ideas: return "Ideas"
        case .brainstorm: return "Brainstorm"
        case .todo: return "To-do"
        case .reminders: return "Reminders"
        }
    }

    /// A page's title: the system's large title, bold (24 is Windows' size, so another `size` is that size), with 12
    /// below it.
    @MainActor
    public static func heading(_ text: String, size: CGFloat = 24) -> some View {
        Text(text)
            .font(size == 24 ? Font.largeTitle.weight(.bold) : Font.system(size: size, weight: .bold))
            .foregroundStyle(.primary)
            .padding(.bottom, 12)
    }

    /// A card's title: the system's title 3, semibold.
    @MainActor
    public static func title(_ text: String) -> some View {
        Text(verbatim: text).font(.title3.weight(.semibold)).foregroundStyle(.primary)
    }

    /// A line of text in the system's text style for Windows' `size` (13 body, 12 callout, 11 subheadline) and the
    /// system colour for `colour`. It wraps; with `wrap` false it stays on one line, cut short with "…".
    @MainActor
    public static func label(_ text: String, size: CGFloat = 13, colour: Colour = Theme.text, wrap: Bool = true)
        -> some View
    {
        Text(text)
            .font(textStyle(size))
            .foregroundStyle(adaptive(colour))
            .lineLimit(wrap ? nil : 1)
            .truncationMode(.tail)
            .fixedSize(horizontal: false, vertical: wrap)
    }

    /// The system text style that matches one of Windows' sizes.
    static func textStyle(_ size: CGFloat) -> Font {
        switch size {
        case 13: return .body
        case 12: return .callout
        case 11: return .subheadline
        default: return .system(size: size)
        }
    }
}

/// A card in the window, as the system draws grouped content: its fill, continuous corners and a hairline that's
/// stronger with Increase Contrast. As tall as its row lets it be with `fillsHeight`.
struct CardStyle: ViewModifier {
    var fill: Color = Theme.cardFill
    var padding: CGFloat = 16
    var fillsHeight = false
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Theme.cornerRadius, style: .continuous)
        let increased = contrast == .increased
        let edge: Color = increased ? Color.primary.opacity(0.5) : Color(nsColor: .separatorColor)
        content
            .padding(padding)
            .frame(maxWidth: .infinity, maxHeight: fillsHeight ? .infinity : nil, alignment: .topLeading)
            .background(shape.fill(fill))
            .overlay(shape.strokeBorder(edge, lineWidth: increased ? 1 : 0.5))
    }
}

extension View {
    /// A card (Windows' `Theme.CardOf`) as the Mac draws one (`CardStyle`), its contents `padding` in, and 12 below
    /// it. `background` other than the card's is drawn as `Theme.adaptive` says.
    public func themeCard(_ background: Colour = Theme.card, padding: CGFloat = 16) -> some View {
        let fill: Color = background == Theme.card ? Theme.cardFill : Theme.adaptive(background)
        return modifier(CardStyle(fill: fill, padding: padding)).padding(.bottom, 12)
    }

    /// A card in the window, without the space below that `themeCard` leaves (the page spaces its cards).
    func card(padding: CGFloat = 16, fillsHeight: Bool = false) -> some View {
        modifier(CardStyle(padding: padding, fillsHeight: fillsHeight))
    }
}

/// The theme's button (Windows' `Theme.Button` and `Theme.Animate`): flat, rounded 6, 13-point text, its background
/// easing to the hover colour while the mouse is over it (140 ms) and to the pressed colour while it's held (60 ms,
/// and 120 ms back). Half transparent when disabled. The window's sidebar items are the same button without a border,
/// larger and as wide as the sidebar, whose resting colour eases to show the page that's open (`SetRestColor`).
public struct ThemeButtonStyle: ButtonStyle {
    public var normal: Colour
    public var hover: Colour
    public var pressed: Colour
    public var foreground: Colour
    /// Nil: no border.
    public var border: Colour?
    public var fontSize: CGFloat = 13
    public var weight: Font.Weight = .regular
    /// Inside the border, as Windows' Padding.
    public var padding = EdgeInsets(top: 6, leading: 14, bottom: 6, trailing: 14)
    /// As wide as it may be, its text on the left.
    public var fillsWidth = false

    public init(normal: Colour, hover: Colour, pressed: Colour, foreground: Colour, border: Colour?) {
        self.normal = normal
        self.hover = hover
        self.pressed = pressed
        self.foreground = foreground
        self.border = border
    }

    /// The main action: white on the accent colour.
    public static let primary = ThemeButtonStyle(
        normal: Colour(0x5B4BDB), hover: Colour(0x4C3DC7), pressed: Colour(0x3F31B0), foreground: .white,
        border: Theme.accent)

    /// Any other action: dark text on white.
    public static let standard = ThemeButtonStyle(
        normal: Colour(0xFFFFFF), hover: Colour(0xF3F3F3), pressed: Colour(0xE6E6E6), foreground: Theme.text,
        border: Theme.border)

    public func makeBody(configuration: Configuration) -> some View {
        ThemeButton(style: self, configuration: configuration)
    }
}

/// A themed button's look, which follows the mouse.
private struct ThemeButton: View {
    let style: ThemeButtonStyle
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        // Each value on its own, so the chain below stays quick to type-check.
        let fill: Colour = configuration.isPressed ? style.pressed : hovering ? style.hover : style.normal
        // Windows' border is outside its padding; SwiftUI draws the border inside the padding.
        let edge: CGFloat = style.border == nil ? 0 : 1
        let border: Colour = style.border ?? Colour(0xFFFFFF, alpha: 0)
        let padding = EdgeInsets(
            top: style.padding.top + edge, leading: style.padding.leading + edge, bottom: style.padding.bottom + edge,
            trailing: style.padding.trailing + edge)
        let width: CGFloat? = style.fillsWidth ? CGFloat.infinity : nil
        let press: Int = configuration.isPressed ? 60 : 120
        let opacity: Double = isEnabled ? 1 : 0.5
        let shape = RoundedRectangle(cornerRadius: 6)
        configuration.label
            .font(.system(size: style.fontSize, weight: style.weight))
            .foregroundStyle(Color(style.foreground))
            .padding(padding)
            .frame(maxWidth: width, alignment: .leading)
            .background(shape.fill(Color(fill)))
            .overlay(shape.strokeBorder(Color(border), lineWidth: edge))
            .contentShape(shape)
            .background(HoverTracker { hovering = $0 })
            .animation(Motion.animation(press), value: configuration.isPressed)
            .animation(Motion.animation(140), value: hovering)
            .animation(Motion.animation(140), value: style.normal)
            .opacity(opacity)
    }
}

extension Color {
    /// A theme or pill colour.
    public init(_ colour: Colour) {
        self.init(
            .sRGB,
            red: Double((colour.rgb >> 16) & 0xFF) / 255,
            green: Double((colour.rgb >> 8) & 0xFF) / 255,
            blue: Double(colour.rgb & 0xFF) / 255,
            opacity: colour.alpha)
    }
}

extension Pill.Colour {
    /// The colour for Core Graphics.
    var cgColor: CGColor {
        CGColor(
            srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255,
            blue: CGFloat(rgb & 0xFF) / 255, alpha: CGFloat(alpha))
    }
}
