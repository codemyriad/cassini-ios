import Foundation

/// Localized copy for local meeting summarization and optional GGUF title refinement (`Summary.xcstrings`).
enum SummaryCopy {
    static var title: String { String(localized: "summary.title", table: "Summary") }
    static var summarize: String { String(localized: "summary.summarize", table: "Summary") }
    static var regenerate: String { String(localized: "summary.regenerate", table: "Summary") }
    static var generating: String { String(localized: "summary.generating", table: "Summary") }
    static var generatingTitle: String { String(localized: "summary.generatingTitle", table: "Summary") }
    static var downloading: String { String(localized: "summary.downloading", table: "Summary") }
    static var insufficientRam: String { String(localized: "summary.insufficientRam", table: "Summary") }
    static var insufficientDisk: String { String(localized: "summary.insufficientDisk", table: "Summary") }
    static var copy: String { String(localized: "summary.copy", table: "Summary") }
    static var copied: String { String(localized: "summary.copied", table: "Summary") }
    static var modelUnavailable: String { String(localized: "summary.modelUnavailable", table: "Summary") }
    static var failed: String { String(localized: "summary.failed", table: "Summary") }
    static var pausedForPressure: String { String(localized: "summary.pausedForPressure", table: "Summary") }
    static var modelName: String { String(localized: "models.localLlm.name", table: "Summary") }
    static var modelDescriptionShort: String { String(localized: "models.localLlm.description.short", table: "Summary") }
}
