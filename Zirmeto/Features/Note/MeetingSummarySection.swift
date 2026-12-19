import SwiftUI
import UIKit
import ZirmetoEngine
import ZirmetoNotebook

/// Meeting screen Summary card: shows the persisted verified summary (rendered safely as untrusted text),
/// Summarize / Regenerate / Copy / Cancel controls, progress indicator, and device-cap / model messaging.
struct MeetingSummarySection: View {
    let note: Note
    let state: SummaryState
    let isDownloadingModel: Bool
    let summarize: () -> Void
    let cancel: () -> Void

    @State private var copied = false

    private var summary: NoteSummary? { note.currentSummary }

    private var isWorking: Bool {
        switch state {
        case .generating, .generatingTitle: true
        case .idle, .failed: false
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 8) {
                Text(SummaryCopy.title)
                    .font(.headline)
                    .foregroundStyle(Color.ink)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 8)
                controls
            }

            if isDownloadingModel {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(SummaryCopy.downloading)
                        .font(.subheadline)
                        .foregroundStyle(Color.muted)
                }
                .accessibilityIdentifier("summaryDownloadingStatus")
            } else if isWorking {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(state == .generatingTitle ? SummaryCopy.generatingTitle : SummaryCopy.generating)
                        .font(.subheadline)
                        .foregroundStyle(Color.muted)
                }
                .accessibilityIdentifier("summaryGeneratingStatus")
            }

            if case .failed(let failure) = state, !isWorking {
                Text(errorText(for: failure))
                    .font(.subheadline)
                    .foregroundStyle(Color.muted)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityIdentifier("summaryErrorText")
            }

            if let summary {
                SummaryMarkdownText(markdown: summary.markdown)
                    .accessibilityIdentifier("summaryBodyText")
            }
        }
        .padding(16)
        .background(Color.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.line, lineWidth: 1)
        )
        .accessibilityIdentifier("meetingSummarySection")
    }

    @ViewBuilder private var controls: some View {
        if isWorking {
            Button(SettingsPhase2Copy.cancel, role: .cancel, action: cancel)
                .font(.subheadline.weight(.medium))
                .frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum)
                .contentShape(Rectangle())
                .accessibilityIdentifier("summaryCancelButton")
        } else if let summary {
            HStack(spacing: 12) {
                Button(copied ? SummaryCopy.copied : SummaryCopy.copy) {
                    UIPasteboard.general.string = summary.markdown
                    copied = true
                    Task {
                        try? await Task.sleep(for: .seconds(2))
                        copied = false
                    }
                }
                .font(.subheadline.weight(.medium))
                .frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum)
                .contentShape(Rectangle())
                .accessibilityIdentifier("summaryCopyButton")

                Button(SummaryCopy.regenerate, action: summarize)
                    .font(.subheadline.weight(.medium))
                    .frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum)
                    .contentShape(Rectangle())
                    .accessibilityIdentifier("summaryRegenerateButton")
            }
        } else {
            Button(SummaryCopy.summarize, action: summarize)
                .font(.subheadline.weight(.medium))
                .frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum)
                .contentShape(Rectangle())
                .accessibilityIdentifier("summaryGenerateButton")
        }
    }

    private func errorText(for failure: SummaryFailure) -> String {
        switch failure {
        case .insufficientRam: SummaryCopy.insufficientRam
        case .insufficientDisk: SummaryCopy.insufficientDisk
        case .modelNotInstalled, .runtimeUnavailable: SummaryCopy.modelUnavailable
        case .pressure: SummaryCopy.pausedForPressure
        case .emptyTranscript, .failed: SummaryCopy.failed
        }
    }
}

/// Renders verified summary Markdown as untrusted plain/styled text without HTML execution or remote loads (D123).
private struct SummaryMarkdownText: View {
    let markdown: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(markdown.components(separatedBy: .newlines).enumerated()), id: \.offset) { _, line in
                let trimmed = line.trimmingCharacters(in: .whitespaces)
                if trimmed.isEmpty {
                    Spacer().frame(height: 2)
                } else if trimmed.hasPrefix("## ") {
                    Text(verbatim: String(trimmed.dropFirst(3)))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color.ink)
                        .padding(.top, 4)
                } else if trimmed.hasPrefix("# ") {
                    Text(verbatim: String(trimmed.dropFirst(2)))
                        .font(.headline)
                        .foregroundStyle(Color.ink)
                } else {
                    Text(verbatim: trimmed)
                        .font(.subheadline)
                        .foregroundStyle(Color.ink)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .textSelection(.enabled)
    }
}
