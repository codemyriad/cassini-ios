import SwiftUI
import Testing
import ZirmetoNotebook
@testable import Zirmeto

/// WCAG 2.x contrast of the colour pairs the screens draw, resolved from the tokens in light and dark. Every text pair
/// reaches 4.5:1, every non-text pair (dots, bars, the decorative avatar initial) 3:1. A background given as layers is
/// composited bottom to top first, so a tone tint is checked on the paper or card it sits on.
// ports: ContrastTest#lightPairsMeetTheirMinimumAndTheTable (iOS tokens; no documented table to match)
// ports: ContrastTest#darkPairsMeetTheirMinimumAndTheTable
// ports: ContrastTest#recordingPairs
@MainActor @Suite struct ContrastTests {
    struct Pair: CustomStringConvertible {
        let label: String
        let minimum: Double
        let foreground: Color
        /// Bottom first; the first layer must be opaque.
        let background: [Color]
        var description: String { label }
    }

    static let text = 4.5
    static let nonText = 3.0

    static func text(_ label: String, _ foreground: Color, on background: Color...) -> Pair {
        Pair(label: label, minimum: text, foreground: foreground, background: background)
    }

    static func nonText(_ label: String, _ foreground: Color, on background: Color...) -> Pair {
        Pair(label: label, minimum: nonText, foreground: foreground, background: background)
    }

    static let groupedRow = Color(uiColor: .secondarySystemGroupedBackground)

    static let tones: [(String, Tone)] = [("ok", .ok), ("info", .info), ("warn", .warn), ("error", .error), ("plain", .plain)]
    static let surfaces: [(String, Color)] = [("paper", .paper), ("card", .card), ("meeting card", .cardRest)]

    /// One line per pair a screen draws.
    static let pairs: [Pair] = {
        var pairs: [Pair] = [
            text("ink on paper", .ink, on: .paper),
            text("ink on card", .ink, on: .card),
            text("ink on card", .ink, on: .card),
            text("muted on paper", .muted, on: .paper),
            text("muted on card", .muted, on: .card),
            text("muted on card", .muted, on: .card),
            text("ink on preview highlight", .highlightInk, on: .highlight),
            text("ink on search highlight", .highlightInk, on: .highlight),
            text("faint (draft words that may change) on paper", .faint, on: .paper),
            text("hero subtitle on paper", .faint, on: .paper),
            nonText("hero privacy shield on paper", .accent, on: .paper),
            text("accent on paper", .accentInk, on: .paper),
            text("accent on card", .accentInk, on: .card),
            text("ink on notice surface", .ink, on: .surface),
            text("processing on paper", .processing, on: .paper),
            text("paper on ink (selected filter)", .paper, on: .ink),
            text("active word ink on highlight", .highlightInk, on: .highlight),
            text("ink on a search match (warn 22 % on paper)", .ink, on: .paper, Color.highlight),
            text("snackbar text on snackbar", .snackbarText, on: .snackbarBackground),
            text("snackbar action on snackbar", .snackbarAction, on: .snackbarBackground),
            text("primary label on accent fill", .onAccent, on: .accentStrong),
            nonText("primary busy indicator on accent fill", .onAccent, on: .accentStrong),
            text("Record label on Record fill", .onRecord, on: .record),
            text("destructive filled label", .onRecord, on: .errorFill),
            text("success filled label", .onRecord, on: .successFill),
            text("recording badge", .recordInk, on: .recordTint),
            text("recording text on recording background", .recordingText, on: .recordingBackground),
            text("recording secondary on recording background", .recordingSecondary, on: .recordingBackground),
            text("recording secondary on recording control", .recordingSecondary, on: .recordingBackground, .recordingButtonWash),
            text("recording accent on recording background", .recordingAccent, on: .recordingBackground),
            text("label on recording finish", .onRecord, on: .recordingFinish),
            nonText("recording live dot on recording background", .recordingLive, on: .recordingBackground),
            nonText("progress fill on its track", .progress, on: .line),
            text("ink on sunken", .ink, on: .sunken),
            text("ink on Name a speaker notice pill", .ink, on: .sunken, Color.ink.opacity(0.1)),
            text("ink on Likely pill", .ink, on: .card, Color.ink.opacity(0.1)),
            text("ink on Cancel pill", .ink, on: .paper, Color.ink.opacity(0.1)),
            nonText("Name a speaker pulse ring on paper", .speaker0, on: .paper),
            nonText("Name a speaker pulse ring on sunken", .speaker0, on: .sunken),
            text("Live Activity caption on its card", RecordingActivityColors.secondary, on: RecordingActivityColors.background),
            text("Live Activity title on its card", .recordingText, on: RecordingActivityColors.background),
            text("Live Activity warning on its card", RecordingActivityColors.live, on: RecordingActivityColors.background),
            text("Live Activity Pause on its card", .recordingText, on: RecordingActivityColors.background, RecordingActivityColors.button),
            text("Live Activity Finish", .onRecord, on: RecordingActivityColors.finish),
            nonText("Live Activity live dot on its card", RecordingActivityColors.live, on: RecordingActivityColors.background),
            nonText("Live Activity paused ring on its card", RecordingActivityColors.secondary, on: RecordingActivityColors.background),
            // WP5 transcribing status strip, details sheet (sheetPresentationGround) and compact speaker suggestion (neutral tint).
            text("ink on sheet ground", .ink, on: .sheetGround),
            text("muted on sheet ground", .muted, on: .sheetGround),
            text("faint (upcoming or skipped step) on sheet ground", .faint, on: .sheetGround),
            text("warning on sheet ground", .toneWarn, on: .sheetGround),
            text("ink on sheet secondary button (ink 10 % on sheet ground)", .ink, on: .sheetGround, Color.ink.opacity(0.1)),
            text("ink on presentation sheet ground", .ink, on: .sheetPresentationGround),
            text("muted on presentation sheet ground", .muted, on: .sheetPresentationGround),
            text("faint (upcoming or skipped step) on presentation sheet ground", .faint, on: .sheetPresentationGround),
            text("warning on presentation sheet ground", .toneWarn, on: .sheetPresentationGround),
            text("ink on presentation sheet secondary button (ink 10 %)", .ink, on: .sheetPresentationGround, Color.ink.opacity(0.1)),
            text("ink on raised sheet card", .ink, on: .raised),
            text("muted on raised sheet card", .muted, on: .raised),
            text("faint on raised sheet card", .faint, on: .raised),
            text("warning on raised sheet card", .toneWarn, on: .raised),
            text("ink on raised sheet secondary button (ink 10 %)", .ink, on: .raised, Color.ink.opacity(0.1)),
            nonText("accent spinner on paper", .accent, on: .paper),
            nonText("accent spinner on presentation sheet ground", .accent, on: .sheetPresentationGround),
            nonText("accent spinner on presentation sheet secondary button", .accent, on: .sheetPresentationGround, Color.ink.opacity(0.1)),
            nonText("switch thumb on enabled track", .ground, on: .ink),
            nonText("selection tick on fill", .onAccent, on: .accentStrong),
            nonText("done step badge on presentation sheet ground", .accentStrong, on: .sheetPresentationGround),
            nonText("checkmark on done step badge", .onAccent, on: .accentStrong),
            text("ink on compact speaker suggestion (neutral tint)", .ink, on: .paper, .neutralTint),
            text("muted No on compact speaker suggestion (neutral tint)", .muted, on: .paper, .neutralTint),
            text("Yes on compact speaker suggestion (neutral tint)", .ink, on: .paper, .neutralTint),
        ]
        // Cover system rows, raised rows/cards inside dark sheets, and field fills.
        for (name, color) in [("ink", Color.ink), ("muted", .muted), ("accent", .accentInk), ("error", .toneError)] {
            pairs.append(text("\(name) on a grouped list row", color, on: Self.groupedRow))
            pairs.append(text("\(name) on a sheet row", color, on: .raised))
            pairs.append(text("\(name) on a sheet ground", color, on: .sheetGround))
            pairs.append(text("\(name) on a field", color, on: .field))
        }
        for (name, tone) in tones {
            for (surface, color) in surfaces {
                pairs.append(text("\(name) on \(name) tint over \(surface)", tone.color, on: color, tone.background))
                pairs.append(text("ink on \(name) tint over \(surface)", .ink, on: color, tone.background))
                pairs.append(text("muted on \(name) tint over \(surface)", .muted, on: color, tone.background))
                pairs.append(nonText("\(name) dot on \(name) tint over \(surface)", tone.color, on: color, tone.background))
            }
        }
        for (index, tint) in (Color.speakerTints + [Color.unnamedSpeakerTint]).enumerated() {
            for (surface, color) in surfaces {
                pairs.append(text("speaker tint \(index) on \(surface)", tint, on: color))
                let wash = (Color.speakerWashes + [Color.unnamedSpeakerWash])[index]
                pairs.append(text("speaker tint \(index) avatar over \(surface)", tint, on: color, wash))
            }
        }
        return pairs
    }()

    @Test(arguments: [ColorScheme.light, .dark])
    func everyPairMeetsItsMinimum(_ scheme: ColorScheme) {
        let failures = Self.pairs.compactMap { pair -> String? in
            let ratio = Self.contrast(pair.foreground, on: pair.background, scheme)
            return ratio < pair.minimum ? "\(pair.label): \(String(format: "%.2f", ratio)) < \(pair.minimum)" : nil
        }
        #expect(failures.isEmpty, "\(scheme): \(failures.joined(separator: "\n"))")
    }

    @Test func recordingBannersMeetContrastInDarkMode() {
        var darkPairs: [Pair] = [
            Self.text("filled banner action label on dark ink pill", .paper, on: .ink),
            Self.text("outlined banner action label on dark tint", .ink, on: .recordingBackground, Tone.error.background, .ink.opacity(0.1)),
        ]
        for (name, tone) in Self.tones {
            darkPairs.append(Self.text("\(name) banner title on recording", tone.color, on: .recordingBackground, tone.background))
            darkPairs.append(Self.text("ink on \(name) banner on recording", .ink, on: .recordingBackground, tone.background))
            darkPairs.append(Self.nonText("\(name) dot on \(name) banner on recording", tone.color, on: .recordingBackground, tone.background))
        }
        let failures = darkPairs.compactMap { pair -> String? in
            let ratio = Self.contrast(pair.foreground, on: pair.background, .dark)
            return ratio < pair.minimum ? "\(pair.label): \(String(format: "%.2f", ratio)) < \(pair.minimum)" : nil
        }
        #expect(failures.isEmpty, "dark recording banners: \(failures.joined(separator: "\n"))")
    }

    /// The resolution itself: white on black is 21:1, and a token resolves to its own value in each appearance.
    @Test func theResolutionReadsTheTokens() {
        #expect(abs(Self.contrast(.white, on: [.black], .light) - 21) < 0.01)
        #expect(Self.rgb(.paper, .dark) == Self.rgb(ZirmetoTokens.color(.ground), .dark))
        #expect(Self.rgb(.ink, .light) != Self.rgb(.ink, .dark))
        #expect(Self.rgb(Self.groupedRow, .light) != Self.rgb(Self.groupedRow, .dark), "a system colour follows the appearance")
    }

    // MARK: WCAG

    struct RGB: Equatable { var red: Double, green: Double, blue: Double }

    static func resolved(_ color: Color, _ scheme: ColorScheme) -> Color.Resolved {
        var environment = EnvironmentValues()
        environment.colorScheme = scheme
        return color.resolve(in: environment)
    }

    static func rgb(_ color: Color, _ scheme: ColorScheme) -> RGB {
        let value = resolved(color, scheme)
        return RGB(red: Double(value.red), green: Double(value.green), blue: Double(value.blue))
    }

    /// The layers composited bottom to top, then the foreground over them.
    static func contrast(_ foreground: Color, on layers: [Color], _ scheme: ColorScheme) -> Double {
        var base = rgb(layers[0], scheme)
        precondition(resolved(layers[0], scheme).opacity == 1, "the bottom layer must be opaque")
        for layer in layers.dropFirst() { base = over(layer, base, scheme) }
        return ratio(over(foreground, base, scheme), base)
    }

    /// Source-over in sRGB, as the screen blends.
    static func over(_ color: Color, _ base: RGB, _ scheme: ColorScheme) -> RGB {
        let top = resolved(color, scheme), alpha = Double(top.opacity)
        func mix(_ value: Float, _ under: Double) -> Double { Double(value) * alpha + under * (1 - alpha) }
        return RGB(red: mix(top.red, base.red), green: mix(top.green, base.green), blue: mix(top.blue, base.blue))
    }

    static func luminance(_ color: RGB) -> Double {
        func channel(_ value: Double) -> Double { value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4) }
        return 0.2126 * channel(color.red) + 0.7152 * channel(color.green) + 0.0722 * channel(color.blue)
    }

    static func ratio(_ a: RGB, _ b: RGB) -> Double {
        let la = luminance(a), lb = luminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }
}
