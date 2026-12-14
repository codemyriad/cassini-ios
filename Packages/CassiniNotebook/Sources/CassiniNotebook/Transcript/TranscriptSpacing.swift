import Foundation

/// Display-only word spacing for transcript paragraphs, search text, and previews.
///
/// Chinese and Japanese are written without spaces, and mixed-script Cohere runs time individual Han/kana
/// units as separate words. Adjacent CJK/kana units join without an ASCII space (preserving any attached
/// punctuation) while Latin words, numbers, and inline reply chips keep their spaces.
public enum TranscriptSpacing {
    /// True for Han ideographs and Japanese kana (including the prolonged sound mark U+30FC),
    /// matching `transcribe.cpp`'s `is_cjk_or_kana`.
    public static func isCJKOrKana(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, // Hiragana & Katakana (includes U+30FC)
             0x3400...0x4DBF, // CJK Unified Ideographs Extension A
             0x4E00...0x9FFF, // CJK Unified Ideographs
             0xF900...0xFAFF, // CJK Compatibility Ideographs
             0x20000...0x2FA1F: // CJK Unified Ideographs Extensions B–F & Compatibility Supplement
            return true
        default:
            return false
        }
    }

    private static func isLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .uppercaseLetter, .lowercaseLetter, .titlecaseLetter, .modifierLetter, .otherLetter,
             .decimalNumber, .letterNumber, .otherNumber:
            return true
        default:
            return false
        }
    }

    private static func attachesToPreviousASCII(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x2C, 0x2E, 0x3B, 0x3A, 0x21, 0x3F, 0x29: // , . ; : ! ? )
            return true
        default:
            return false
        }
    }

    private static func attachesToPreviousCJK(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3002, 0xFF0C, 0x3001, 0xFF01, 0xFF1F, 0xFF1B, 0xFF1A, 0x300D, 0x300F, 0x300B, 0xFF09:
            // 。 ， 、 ！ ？ ； ： 」 』 》 ）
            return true
        default:
            return false
        }
    }

    /// The separator to place between `left` and `right` in display text: empty when `right` attaches
    /// directly to `left` (punctuation or consecutive CJK/kana units), otherwise a single ASCII space.
    /// O(length(left) + length(right)) scalar scan with no regexes.
    public static func separator(between left: String, and right: String) -> String {
        guard !left.isEmpty, let firstScalar = right.unicodeScalars.first else { return "" }
        if attachesToPreviousASCII(firstScalar) { return "" }
        let leftIsCJK: Bool
        if let lastLetter = left.unicodeScalars.reversed().first(where: isLetterOrDigit) {
            leftIsCJK = isCJKOrKana(lastLetter)
        } else if let lastScalar = left.unicodeScalars.last {
            leftIsCJK = attachesToPreviousCJK(lastScalar)
        } else {
            leftIsCJK = false
        }
        guard leftIsCJK else { return " " }
        if let firstLetter = right.unicodeScalars.first(where: isLetterOrDigit) {
            return isCJKOrKana(firstLetter) ? "" : " "
        }
        return attachesToPreviousCJK(firstScalar) ? "" : " "
    }

    /// Joins non-empty trimmed pieces using `separator(between:and:)`.
    public static func join(_ parts: [String]) -> String {
        var result = ""
        var previous: String?
        for raw in parts {
            let part = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !part.isEmpty else { continue }
            if let previous {
                result += separator(between: previous, and: part)
            }
            result += part
            previous = part
        }
        return result
    }
}
