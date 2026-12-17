import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Settings row for the optional on-device local LLM GGUF model (`qwen3.5-0.8b-q4_k_m`):
/// shows download/installed size, status, Download / Cancel / Remove controls, and error state.
struct LocalLLMModelRowView: View {
    let store: LocalLLMModelStore
    let onRemove: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        let row = HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(SummaryCopy.modelName)
                    .foregroundStyle(Color.ink)
                Text(SummaryCopy.modelDescriptionShort)
                    .font(.subheadline)
                    .foregroundStyle(Color.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(SizeCopy.text(
                    store.isInstalled ? ModelCatalog.titleRefinementInstalledBytes : ModelCatalog.titleRefinementBytes,
                    locale: locale
                ))
                .font(.caption)
                .foregroundStyle(Color.muted)
                .accessibilityIdentifier("localLLMModelSize")
                if store.isInstalled {
                    Text(ModelRowStatus.ready.label)
                        .font(.caption)
                        .foregroundStyle(ModelRowStatus.ready.tone.color)
                        .accessibilityIdentifier("localLLMModelStatus")
                } else if store.isDownloading || store.isVerifying {
                    Text(store.rowStatus.label)
                        .font(.caption)
                        .foregroundStyle(store.rowStatus.tone.color)
                        .accessibilityIdentifier("localLLMModelStatus")
                }
                if let error = store.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(Tone.error.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("localLLMModelError")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if store.canRemove {
                Menu {
                    Button(SettingsPhase2Copy.removeModel, action: onRemove)
                        .accessibilityIdentifier("removeModelAction-localLLM")
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(Color.muted)
                        .frame(width: HitTarget.minimum, height: HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(SettingsPhase2Copy.removeModel)
                .accessibilityIdentifier("removeModelOptions-localLLM")
            } else if store.canCancel {
                Button(Wave6Copy.commonCancel) { store.cancelDownload() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("cancelLocalLLM")
            } else if store.canDownload {
                Button(SettingsPhase2Copy.download) { store.download() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("downloadLocalLLM")
            }
        }
        .padding(.vertical, 6)

        if store.canRemove {
            row
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(SettingsPhase2Copy.removeModel, action: onRemove)
                        .tint(Color.muted)
                }
                .contextMenu {
                    Button(SettingsPhase2Copy.removeModel, action: onRemove)
                }
        } else {
            row
        }
    }
}
