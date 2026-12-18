// Generated from shared UX revision e4808a183ad8fa726d0002183a73678c8fe73a67; do not edit.
import Foundation
import ZirmetoNotebook

/// Shared Cohere Transcribe 2 Nano copy, resolved using the current app language.
enum CohereNanoCopy {
    static var descriptionShort: String {
        String(localized: "models.cohereNano.description.short", table: "CohereNano")
    }
    static var name: String {
        String(localized: "models.cohereNano.name", table: "CohereNano")
    }
    static var nowDefault: String {
        String(localized: "models.cohereNano.nowDefault", table: "CohereNano")
    }
    static var tradeoffNote: String {
        String(localized: "models.cohereNano.tradeoffNote", table: "CohereNano")
    }
    static var transcriptStyle: String {
        String(localized: "settings.transcriptStyle", table: "CohereNano")
    }
    static var clean: String {
        String(localized: "settings.transcriptStyle.clean", table: "CohereNano")
    }
    static var styleHelp: String {
        String(localized: "settings.transcriptStyle.help", table: "CohereNano")
    }
    static var styleUpgrade: String {
        String(localized: "settings.transcriptStyle.upgrade", table: "CohereNano")
    }
    static var verbatim: String {
        String(localized: "settings.transcriptStyle.verbatim", table: "CohereNano")
    }

    static func template(_ key: String, language: String = DefaultLabels.appLanguage, bundle: Bundle = .main) -> String {
        let locale = Locale(identifier: language)
        let selected = Bundle.preferredLocalizations(from: bundle.localizations,
            forPreferences: [language.replacingOccurrences(of: "_", with: "-")]).first ?? "en"
        let localized = bundle.path(forResource: selected, ofType: "lproj").flatMap(Bundle.init(path:)) ?? bundle
        switch key {
        case "models.cohereNano.description.short":
            return String(localized: "models.cohereNano.description.short", table: "CohereNano", bundle: localized, locale: locale)
        case "models.cohereNano.name":
            return String(localized: "models.cohereNano.name", table: "CohereNano", bundle: localized, locale: locale)
        case "models.cohereNano.nowDefault":
            return String(localized: "models.cohereNano.nowDefault", table: "CohereNano", bundle: localized, locale: locale)
        case "models.cohereNano.tradeoffNote":
            return String(localized: "models.cohereNano.tradeoffNote", table: "CohereNano", bundle: localized, locale: locale)
        case "settings.transcriptStyle":
            return String(localized: "settings.transcriptStyle", table: "CohereNano", bundle: localized, locale: locale)
        case "settings.transcriptStyle.clean":
            return String(localized: "settings.transcriptStyle.clean", table: "CohereNano", bundle: localized, locale: locale)
        case "settings.transcriptStyle.help":
            return String(localized: "settings.transcriptStyle.help", table: "CohereNano", bundle: localized, locale: locale)
        case "settings.transcriptStyle.upgrade":
            return String(localized: "settings.transcriptStyle.upgrade", table: "CohereNano", bundle: localized, locale: locale)
        case "settings.transcriptStyle.verbatim":
            return String(localized: "settings.transcriptStyle.verbatim", table: "CohereNano", bundle: localized, locale: locale)
        default:
            preconditionFailure("Unknown shared Cohere Nano key: \(key)")
        }
    }
}
