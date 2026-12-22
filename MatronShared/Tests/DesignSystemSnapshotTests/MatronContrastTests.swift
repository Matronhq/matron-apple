import XCTest
@testable import MatronDesignSystem

/// The palette's small-text inks keep WCAG AA's 4.5:1 on the surfaces they
/// are drawn on.
final class MatronContrastTests: XCTestCase {
    private typealias RGB = MatronContrast.RGB

    func test_ratio_matchesKnownPairs() {
        XCTAssertEqual(MatronContrast.ratio(RGB(0, 0, 0), RGB(255, 255, 255)), 21, accuracy: 0.01)
        XCTAssertEqual(MatronContrast.ratio(RGB(118, 118, 118), RGB(255, 255, 255)), 4.54, accuracy: 0.01)
    }

    func test_secondaryInk_reads_onEverySurfaceItSitsOn() {
        let light = RGB(107, 101, 92)
        for ground in [RGB(247, 245, 239), RGB(236, 235, 230), RGB(238, 236, 229), RGB(255, 255, 255),
                       RGB(196, 245, 251)] {
            XCTAssertGreaterThanOrEqual(MatronContrast.ratio(light, ground), 4.5, "light on \(ground)")
        }
        let dark = RGB(163, 158, 149)
        for ground in [RGB(43, 42, 39), RGB(49, 47, 45), RGB(29, 27, 24), RGB(38, 36, 33), RGB(18, 58, 65)] {
            XCTAssertGreaterThanOrEqual(MatronContrast.ratio(dark, ground), 4.5, "dark on \(ground)")
        }
    }

    /// Every accent macOS offers, on its own tint over either sidebar
    /// surface, light and dark.
    func test_accentOnTint_reads_forEverySystemAccent() {
        let accents: [(String, RGB)] = [
            ("blue", RGB(0, 122, 255)), ("purple", RGB(149, 61, 150)), ("pink", RGB(247, 79, 158)),
            ("red", RGB(224, 56, 62)), ("orange", RGB(247, 130, 27)), ("yellow", RGB(255, 199, 38)),
            ("green", RGB(98, 186, 70)), ("graphite", RGB(140, 140, 140)),
        ]
        let grounds: [(Bool, [RGB])] = [(false, [RGB(247, 245, 239), RGB(236, 235, 230)]),
                                        (true, [RGB(43, 42, 39), RGB(49, 47, 45)])]
        for (name, accent) in accents {
            for (isDark, surfaces) in grounds {
                let ink = MatronContrast.accentOnTint(accent: accent, isDark: isDark)
                for surface in surfaces {
                    for opacity in [0.15, 0.18] {
                        let tint = RGB(surface.r + (accent.r - surface.r) * opacity,
                                       surface.g + (accent.g - surface.g) * opacity,
                                       surface.b + (accent.b - surface.b) * opacity)
                        XCTAssertGreaterThanOrEqual(MatronContrast.ratio(ink, tint), 4.5,
                                                    "\(name), \(isDark ? "dark" : "light"), \(opacity)")
                    }
                }
            }
        }
    }

    func test_accentOnTint_movesNoFurtherThanItMust() {
        // Already readable: left as it is.
        XCTAssertEqual(MatronContrast.accentOnTint(accent: RGB(20, 20, 20), isDark: false), RGB(20, 20, 20))
        // The default blue stays recognisably blue.
        let blue = MatronContrast.accentOnTint(accent: RGB(0, 122, 255), isDark: false)
        XCTAssertGreaterThan(blue.b, 150)
    }
}
