import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// Settings row for an optional on-device local LLM GGUF model (title refinement or pinned summary model):
/// shows download/installed size, status, Download / Cancel / Remove controls, and error state.
struct LocalLLMModelRowView: View {
    let store: LocalLLMModelStore
    var title: String = SummaryCopy.modelName
    var subtitle: String = SummaryCopy.modelDescriptionShort
    var idPrefix: String = "localLLM"
    let onRemove: () -> Void
    @Environment(\.locale) private var locale

    var body: some View {
        let row = HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .foregroundStyle(Color.ink)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(Color.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Text(SizeCopy.text(
                    store.isInstalled ? store.model.artifactBytes : store.model.downloadBytes,
                    locale: locale
                ))
                .font(.caption)
                .foregroundStyle(Color.muted)
                .accessibilityIdentifier("\(idPrefix)ModelSize")
                if store.isInstalled {
                    Text(ModelRowStatus.ready.label)
                        .font(.caption)
                        .foregroundStyle(ModelRowStatus.ready.tone.color)
                        .accessibilityIdentifier("\(idPrefix)ModelStatus")
                } else if store.isDownloading || store.isVerifying {
                    Text(store.rowStatus.label)
                        .font(.caption)
                        .foregroundStyle(store.rowStatus.tone.color)
                        .accessibilityIdentifier("\(idPrefix)ModelStatus")
                }
                if let error = store.errorMessage {
                    Text(error)
                        .font(.caption)
                        .foregroundStyle(Tone.error.color)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("\(idPrefix)ModelError")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if store.canRemove {
                Menu {
                    Button(SettingsPhase2Copy.removeModel, action: onRemove)
                        .accessibilityIdentifier("removeModelAction-\(idPrefix)")
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(Color.muted)
                        .frame(width: HitTarget.minimum, height: HitTarget.minimum)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(SettingsPhase2Copy.removeModel)
                .accessibilityIdentifier("removeModelOptions-\(idPrefix)")
            } else if store.canCancel {
                Button(Wave6Copy.commonCancel) { store.cancelDownload() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("cancel-\(idPrefix)")
            } else if store.canDownload {
                Button(SettingsPhase2Copy.download) { store.download() }
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .accessibilityIdentifier("download-\(idPrefix)")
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
