import SwiftUI

/// Matron's product palette, ported from matron-web's bubble-layout theme
/// (`res/css/matron/_matron.pcss` in the matron-web repo):
///   - timeline background: vertical cream gradient `#f2f0ea → #e8e5dc`
///   - bot bubble: white (`--cpd-color-bg-canvas-default`)
///   - own-message bubble: light cyan `#c4f5fb`
///   - bubble shadow: `0 1px 2px rgb(18,16,14 / 0.08)`
///
/// The web app is light-only; the dark variants keep the same
/// figure/ground relationship (bubbles slightly lighter than the timeline
/// behind them).
/// The soft dark palette, in 0–255 sRGB, used in dark mode on iPhone, iPad
/// and Mac alike.
public enum MatronDarkSurface {
    public static let page: (Double, Double, Double) = (34, 35, 39)         // #222327
    public static let card: (Double, Double, Double) = (46, 47, 54)         // #2e2f36
    public static let raised: (Double, Double, Double) = (58, 58, 66)       // #3a3a42
    public static let ownBubble: (Double, Double, Double) = (41, 66, 82)    // #294252
    public static let accent: (Double, Double, Double) = (134, 189, 226)    // #86bde2
    public static let label: (Double, Double, Double) = (227, 225, 224)     // #e3e1e0
    public static let secondaryLabel: (Double, Double, Double) = (165, 163, 168) // #a5a3a8

    static var cardCG: (CGFloat, CGFloat, CGFloat) { (CGFloat(card.0), CGFloat(card.1), CGFloat(card.2)) }
    static var ownBubbleCG: (CGFloat, CGFloat, CGFloat) {
        (CGFloat(ownBubble.0), CGFloat(ownBubble.1), CGFloat(ownBubble.2))
    }
}

public extension Color {
    static let matronTimelineTop = adaptive(
        light: (242, 240, 234), dark: MatronDarkSurface.page)               // #f2f0ea
    static let matronTimelineBottom = adaptive(
        light: (232, 229, 220), dark: MatronDarkSurface.page)               // #e8e5dc
    static let matronBubbleBot = adaptive(
        light: (255, 255, 255), dark: MatronDarkSurface.card)               // canvas white
    static let matronBubbleMe = adaptive(
        light: (196, 245, 251), dark: MatronDarkSurface.ownBubble)          // #c4f5fb
    /// `rgb(18,16,14 / 0.08)` — warm near-black at 8%.
    static let matronBubbleShadow = Color(
        red: 18 / 255, green: 16 / 255, blue: 14 / 255).opacity(0.08)

    /// Matron's brand accent for interactive chrome (answer chips, Send
    /// buttons): a teal from the own-bubble cyan family, replacing the
    /// system blue `Color.accentColor` that read foreign against the warm
    /// cream palette. Light: deep teal legible on the white card; dark:
    /// brightened cyan legible on the warm-dark surfaces.
    static let matronAccent = adaptive(
        light: (11, 110, 125), dark: MatronDarkSurface.accent)

    /// Secondary ink for small text (a chat row's snippet and time, a nav
    /// label, a usage reset time): matron-web's `--mj-color-text-secondary`.
    /// The system's secondary label is black at 50% in light, under 4:1 on
    /// every Matron surface; this keeps 4.5:1 on the sidebar, a selected
    /// row, the cards and both bubbles, light and dark.
    static let matronTextSecondary = adaptive(
        light: (107, 101, 92), dark: MatronDarkSurface.secondaryLabel)     // #6b655c

    /// Secondary ink on a selected row's grey fill, which is darker (light)
    /// or lighter (dark) than the panel around it: matron-web's
    /// `--mj-color-text-secondary-on-selected`.
    static let matronTextSecondaryOnSelected = adaptive(
        light: (96, 91, 83), dark: MatronDarkSurface.secondaryLabel)     // #605b53

    /// Secondary ink on the user's own bubble (a time, a file size). On
    /// iPhone in dark the secondary label is 4.2:1 on that blue; this is a
    /// step lighter, 4.8:1. On iPhone, in light with Increase Contrast on,
    /// it is the system's darker secondary label (see the `UIColor` twin).
    #if canImport(UIKit) && !os(macOS)
    static let matronTextSecondaryOnOwnBubble = Color(uiColor: .matronTextSecondaryOnOwnBubble)
    #else
    static let matronTextSecondaryOnOwnBubble = adaptive(
        light: (107, 101, 92), dark: (176, 174, 179))
    #endif

    /// A plain `List` row's background: the page colour, so rows sit flush
    /// with the header and section headers around them. A plain row with
    /// swipe actions otherwise draws the system's own cell colour, which
    /// the soft dark palette does not reach. Light: white, as the system's.
    static let matronPlainRow = adaptive(
        light: (255, 255, 255), dark: MatronDarkSurface.page)

    /// Builds a light/dark adaptive color from 0–255 sRGB components.
    private static func adaptive(
        light: (Double, Double, Double), dark: (Double, Double, Double)
    ) -> Color {
        #if canImport(UIKit) && !os(macOS)
        return Color(UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: 1)
        })
        #elseif os(macOS)
        return Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: 1)
        })
        #endif
    }
}

/// The chat timeline's cream backdrop — matron-web's
/// `--matron-room-timeline-background` gradient. Drop behind the whole
/// chat column (timeline + composer) so bubbles and the composer's
/// material both sit on the same warm ground.
public struct MatronTimelineBackground: View {
    public init() {}

    public var body: some View {
        LinearGradient(
            colors: [.matronTimelineTop, .matronTimelineBottom],
            startPoint: .top, endPoint: .bottom
        )
        .ignoresSafeArea()
    }
}

#if canImport(UIKit) && !os(macOS)
/// UIKit twins of the bubble palette for the UIKit chat timeline — the same
/// components as the `Color` statics above (`TextMessageCellTests` pins it).
public extension UIColor {
    /// `Color.matronTextSecondary` for UIKit: the palette's ink in light,
    /// the soft dark palette's secondary label in dark.
    static let matronTextSecondary = matronAdaptive(
        light: (107, 101, 92),
        dark: (CGFloat(MatronDarkSurface.secondaryLabel.0), CGFloat(MatronDarkSurface.secondaryLabel.1),
               CGFloat(MatronDarkSurface.secondaryLabel.2)))
    /// Secondary text on the user's own bubble. Dark: a step lighter than
    /// the secondary label, which is 4.2:1 on that blue; this is 4.7:1.
    /// Light with Increase Contrast on: the system's own secondary label,
    /// which is darker there than the palette's ink (about 5.3:1 on the
    /// own bubble, against 4.9:1).
    static let matronTextSecondaryOnOwnBubble: UIColor = {
        let palette = matronAdaptive(light: (107, 101, 92), dark: (176, 174, 179))
        return UIColor { traits in
            if traits.userInterfaceStyle != .dark, traits.accessibilityContrast == .high {
                return UIColor.secondaryLabel.resolvedColor(with: traits)
            }
            return palette.resolvedColor(with: traits)
        }
    }()
    /// A chip's label, on the chip's own fill, which darkens (light) or
    /// lightens (dark) the ground: on the user's own bubble the secondary
    /// label was 4.3:1 and 3.4:1 there. This is 4.6:1 or more.
    static let matronChipText = matronAdaptive(light: (96, 91, 83), dark: (192, 190, 195))
    static let matronBubbleBot = matronAdaptive(light: (255, 255, 255), dark: MatronDarkSurface.cardCG)
    static let matronBubbleMe = matronAdaptive(light: (196, 245, 251), dark: MatronDarkSurface.ownBubbleCG)
    /// `rgb(18,16,14 / 0.08)` — warm near-black at 8%.
    static let matronBubbleShadow = UIColor(red: 18 / 255, green: 16 / 255, blue: 14 / 255, alpha: 0.08)

    private static func matronAdaptive(light: (CGFloat, CGFloat, CGFloat),
                                       dark: (CGFloat, CGFloat, CGFloat)) -> UIColor {
        UIColor { traits in
            let c = traits.userInterfaceStyle == .dark ? dark : light
            return UIColor(red: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: 1)
        }
    }
}
#endif

#if os(macOS)
public extension NSColor {
    /// `Color.matronTextSecondary` for AppKit drawing. One object, so
    /// string caches keyed on the colour's identity hit.
    /// Named, so its description is the same in every process (the
    /// markdown fingerprint test prints it).
    static let matronTextSecondary = named("matronTextSecondary", light: (107, 101, 92), dark: (165, 163, 168))
    /// `Color.matronTextSecondaryOnOwnBubble` for AppKit: a time or size
    /// on the user's own bubble.
    static let matronTextSecondaryOnOwnBubble = named("matronTextSecondaryOnOwnBubble",
                                                      light: (107, 101, 92), dark: (176, 174, 179))
    static let matronTextSecondaryOnSelected = named("matronTextSecondaryOnSelected",
                                                     light: (96, 91, 83), dark: (165, 163, 168))
    /// A chip's label, on the chip's own fill: that fill darkens (light)
    /// or lightens (dark) the ground, most of all on the user's own bubble,
    /// where the secondary ink was 4.0:1 and 3.4:1. This is 4.6:1 there.
    static let matronChipText = named("matronChipText", light: (96, 91, 83), dark: (192, 190, 195))

    private static func named(_ name: String, light: (CGFloat, CGFloat, CGFloat),
                              dark: (CGFloat, CGFloat, CGFloat)) -> NSColor {
        NSColor(name: name) { appearance in
            let c = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: c.0 / 255, green: c.1 / 255, blue: c.2 / 255, alpha: 1)
        }
    }

    /// The system accent as text on a tint of itself (the selected nav
    /// entry's label, the "New" badge): darkened in light and lightened in
    /// dark until it reaches 4.5:1 there. The accent itself is about 3:1.
    static let matronAccentOnTint = NSColor(name: nil) { appearance in
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var accent = MatronContrast.RGB(0, 122, 255)
        appearance.performAsCurrentDrawingAppearance {
            if let c = NSColor.controlAccentColor.usingColorSpace(.sRGB) {
                accent = MatronContrast.RGB(Double(c.redComponent) * 255, Double(c.greenComponent) * 255,
                                            Double(c.blueComponent) * 255)
            }
        }
        let ink = MatronContrast.accentOnTint(accent: accent, isDark: isDark)
        return NSColor(srgbRed: ink.r / 255, green: ink.g / 255, blue: ink.b / 255, alpha: 1)
    }
}

public extension Color {
    static let matronAccentOnTint = Color(nsColor: .matronAccentOnTint)
}
#endif

/// Secondary text: `.foregroundStyle(.matronSecondary)` where the system's
/// `.secondary` would go. It is `matronTextSecondary`, which keeps 4.5:1 on
/// Matron's surfaces where the system colour in light (black at 50% on the
/// Mac, a 60% grey on iPhone) is under 4:1. On a selected row's accent
/// fill, or any other prominent background, it stays the system's style,
/// which turns light there; in the user's own bubble it is the own-bubble
/// ink.
public struct MatronSecondaryStyle: ShapeStyle {
    public init() {}

    public func resolve(in environment: EnvironmentValues) -> some ShapeStyle {
        if environment.backgroundProminence == .increased {
            return AnyShapeStyle(HierarchicalShapeStyle.secondary)
        }
        if environment.matronOnOwnBubble {
            return AnyShapeStyle(Color.matronTextSecondaryOnOwnBubble)
        }
        return AnyShapeStyle(Color.matronTextSecondary)
    }
}

public extension EnvironmentValues {
    /// True inside the user's own message bubble, whose blue leaves the
    /// secondary ink less room than the other surfaces: `matronSecondary`
    /// resolves to `matronTextSecondaryOnOwnBubble` there.
    @Entry var matronOnOwnBubble: Bool = false
}

public extension ShapeStyle where Self == MatronSecondaryStyle {
    static var matronSecondary: MatronSecondaryStyle { MatronSecondaryStyle() }
}

public extension Color {
    /// `matronSecondary` as a `Color`, for the places that need one (a
    /// ternary with another colour). It cannot follow a prominent
    /// background: prefer the style.
    static var matronSecondaryLabel: Color { .matronTextSecondary }
}

/// WCAG contrast maths for the palette's computed inks, in 0–255 sRGB.
public enum MatronContrast {
    public struct RGB: Equatable, Sendable {
        public var r, g, b: Double
        public init(_ r: Double, _ g: Double, _ b: Double) { self.r = r; self.g = g; self.b = b }

        func mixed(with other: RGB, _ t: Double) -> RGB {
            RGB(r + (other.r - r) * t, g + (other.g - g) * t, b + (other.b - b) * t)
        }
    }

    /// The surface an accent tint sits on: a selected sidebar row, the
    /// surface there that leaves the ink the least room in each appearance.
    static let tintGroundLight = RGB(236, 235, 230)   // #ecebe6
    static let tintGroundDark = RGB(49, 47, 45)       // #312f2d
    /// The strongest tint the apps draw behind accent text.
    static let tintOpacity = 0.18
    /// A little over the 4.5:1 minimum: the real ground is a material, not
    /// exactly the colours above.
    static let target = 4.7

    public static func luminance(_ c: RGB) -> Double {
        func linear(_ v: Double) -> Double {
            let s = v / 255
            return s <= 0.03928 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linear(c.r) + 0.7152 * linear(c.g) + 0.0722 * linear(c.b)
    }

    public static func ratio(_ a: RGB, _ b: RGB) -> Double {
        let (la, lb) = (luminance(a), luminance(b))
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// `accent` moved towards black (light) or white (dark), no further
    /// than it takes to read at `target` on its own tint.
    public static func accentOnTint(accent: RGB, isDark: Bool) -> RGB {
        let ground = (isDark ? tintGroundDark : tintGroundLight)
        let tint = ground.mixed(with: accent, tintOpacity)
        let end = isDark ? RGB(255, 255, 255) : RGB(0, 0, 0)
        var ink = accent
        for step in 0...20 {
            ink = accent.mixed(with: end, Double(step) / 20)
            if ratio(ink, tint) >= target { break }
        }
        return ink
    }
}
