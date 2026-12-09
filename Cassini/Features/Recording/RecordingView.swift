import SwiftUI
import CassiniEngine
import CassiniNotebook

/// The Recording screen, always dark on the night ground (L-08): the pinned header (back to all meetings, status,
/// format), the title, the banner, the timer, waveform, hint and Mark a moment in a scrolling middle, then the pinned
/// controls: All meetings on the left, Stop in the centre and Pause or Resume on the right (L-48, L-49). Before
/// the capture runs and while it is saved, the caption says why and Stop, Pause and Mark a moment are disabled.
struct RecordingView: View {
    @Environment(RecordingStore.self) private var recording
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var bookmarkFeedback = 0
    @State private var follow = DraftFollow()
    @State private var scrollPosition = ScrollPosition(edge: .top)

    private var screen: RecordingScreenModel { recording.screen }
    private var capturing: Bool { screen.phase == .recording || screen.phase == .paused }
    private static let liveEndID = "recordingLiveTranscriptEnd"

    var body: some View {
        VStack(spacing: 0) {
            RecordingHeader(phase: screen.phase, minimise: screen.minimise)
                .padding(.horizontal, 16).padding(.top, 6)
            GeometryReader { geometry in
                // Title, banner, meter, and live transcript scroll together, so the header and the controls stay
                // reachable in short windows and at large text sizes; on a tall screen with no live transcript yet,
                // the meter stays centred in the free height.
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            RecordingTitleField(title: Binding(get: { screen.title }, set: { screen.setTitle($0) }))
                                .padding(.top, 18)
                            if let banner = screen.banner {
                                Banner(spec: banner, onAction: { screen.perform($0) })
                                .padding(.top, 8)
                            }
                            Spacer(minLength: 16)
                            VStack(spacing: 24) {
                                RecordingTimer(screen: screen)
                                LiveRecordingWaveform(screen: screen)
                                RecordingCaption(screen: screen)
                            }
                            Spacer(minLength: 16)
                            Button {
                                let markedAt = screen.elapsed
                                recording.addBookmark(); bookmarkFeedback += 1
                                AccessibilityNotification.Announcement(MeetingPhase1Copy.markedMomentAtA11y(TimeText.clock(markedAt))).post()
                            } label: {
                                Label { Text(MeetingPhase1Copy.markDuringRecording) } icon: { Image(systemName: "bookmark") }
                                    .font(.subheadline).padding(.horizontal, 20).padding(.vertical, 12)
                                    .background(Color.recordingButtonWash, in: Capsule())
                            }
                            .disabled(!capturing).sensoryFeedback(.success, trigger: bookmarkFeedback)
                            .padding(.bottom, 8)
                            if !screen.liveTranscript.transcript.isEmpty {
                                RecordingLiveTranscriptSection(transcript: screen.liveTranscript.transcript)
                                    .padding(.top, 16)
                                    .padding(.bottom, 12)
                                Color.canvasClear.frame(height: 1)
                                    .id(Self.liveEndID)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 16)
                        .frame(maxWidth: ReadableWidth.content, minHeight: geometry.size.height)
                        .frame(maxWidth: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollPosition($scrollPosition)
                    .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { old, new in
                        guard !screen.liveTranscript.transcript.isEmpty, old > 0, new > old, follow.followsNewText else { return }
                        withAnimation(reduceMotion ? nil : .default) {
                            if #available(iOS 26.0, *) {
                                scrollPosition.scrollTo(edge: .bottom)
                            } else {
                                proxy.scrollTo(Self.liveEndID, anchor: .bottom)
                            }
                        }
                    }
                    .onScrollPhaseChange { old, new, context in
                        if new == .interacting { follow.scrollBegan() }
                        if new == .idle, old == .interacting || old == .decelerating {
                            let geo = context.geometry
                            follow.scrollEnded(atEnd: DraftFollow.isAtEnd(
                                offset: geo.contentOffset.y + geo.contentInsets.top,
                                visibleHeight: geo.containerSize.height - geo.contentInsets.top - geo.contentInsets.bottom,
                                contentHeight: geo.contentSize.height
                            ))
                        }
                    }
                }
            }
            RecordingControls(isPaused: screen.phase == .paused, capturing: capturing,
                              allMeetings: screen.minimise, pauseOrResume: screen.pauseOrResume, stop: screen.finish)
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 28)
            .frame(maxWidth: ReadableWidth.content)
        }
        .frame(maxWidth: .infinity)
        .background(Color.recordingBackground.ignoresSafeArea())
        .foregroundStyle(Color.recordingText)
        .preferredColorScheme(.dark)
        .onAppear { screen.appeared() }
        .onChange(of: screen.phase) { old, new in
            guard old != new, new == .recording || new == .paused else { return }
            AccessibilityNotification.Announcement(new == .paused ? RecordingCopy.status(paused: true) : RecordingCopy.status(paused: false)).post()
        }
    }

}

private struct RecordingCaption: View {
    let screen: RecordingScreenModel
    var body: some View {
        let lines = captionLines
        if !lines.isEmpty {
            VStack(spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.subheadline)
                        .foregroundStyle(Color.recordingSecondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private var captionLines: [String] {
        switch screen.phase {
        case .needsPermission: []
        case .starting: [String(localized: "Starting the microphone…", table: "Recording")]
        case .stopping: [String(localized: "Saving the recording…", table: "Recording")]
        case .recording, .paused: RecordingCopy.hintLines(screen.space)
        }
    }
}

private struct RecordingHeader: View {
    let phase: RecordingPhase
    let minimise: () -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    var body: some View {
        if dynamicType.isAccessibilitySize {
            VStack(spacing: 8) {
                HStack { minimiseButton; Spacer() }
                if phase == .recording || phase == .paused { RecordingStatus(isPaused: phase == .paused) }
            }
        } else {
            ZStack {
                HStack {
                    minimiseButton
                    Spacer()
                }
                if phase == .recording || phase == .paused { RecordingStatus(isPaused: phase == .paused) }
            }
            .frame(minHeight: 48)
        }
    }

    private var minimiseButton: some View {
        Button(action: minimise) {
            Image(systemName: "chevron.down").font(.headline)
                .frame(width: HitTarget.minimum, height: HitTarget.minimum)
                .background(Color.recordingButtonWash, in: Circle())
        }
        .accessibilityLabel(MeetingPhase1Copy.backToAllMeetings)
        .accessibilityHint(Text("The recording continues.", tableName: "Recording"))
    }
}

/// The live dot (a hollow ring while paused) and "Recording" or "Paused".
private struct RecordingStatus: View {
    let isPaused: Bool

    var body: some View {
        HStack(spacing: 8) {
            Group {
                if isPaused { Circle().strokeBorder(Color.recordingSecondary, lineWidth: 1.5) } else { Circle().fill(Color.recordingLive) }
            }
            .frame(width: 10, height: 10)
            Text(RecordingCopy.status(paused: isPaused)).font(.subheadline.weight(.semibold))
                .foregroundStyle(isPaused ? Color.recordingSecondary : Color.recordingAccent)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityAddTraits(.isStaticText)
        .accessibilityLabel(Text("Recording status", tableName: "Recording"))
        .accessibilityValue(RecordingCopy.status(paused: isPaused))
    }
}

private struct RecordingTitleField: View {
    @Binding var title: String
    // Keep the native edit even when the model's clamped title is unchanged, so the cut reaches the field.
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        // L-48: no visible "Title" caption; the field keeps it as its spoken label.
        HStack(spacing: 8) {
                // Wraps rather than cutting a long title at large text sizes.
            TextField(String(localized: "Title", table: "Recording"), text: $text.handingEdits(to: edited),
                      prompt: Text("Title", tableName: "Recording").foregroundStyle(Color.ink3), axis: .vertical)
                .lineLimit(1...3).font(.title3).focused($focused).submitLabel(.done)
                .textInputAutocapitalization(.sentences).onSubmit { focused = false }
                .onAppear { text = title }
                .onChange(of: text) { _, typed in edited(typed) }
                .onChange(of: title) { _, updated in
                    // Follow the default title when capture starts, without interrupting an edit's deferred cut.
                    if updated != String(text.prefix(Limits.titleMaxLength)) { text = updated }
                }
                .accessibilityLabel(Text("Title", tableName: "Recording"))
                .accessibilityIdentifier("recordingTitle")
            Image(systemName: "pencil").foregroundStyle(Color.recordingSecondary).accessibilityHidden(true)
        }
        .frame(minHeight: HitTarget.minimum)
        .padding(.horizontal, 4).padding(.bottom, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(Color.recordingLine).frame(height: 1) }
    }

    private func edited(_ typed: String) {
        let shortened = String(typed.prefix(Limits.titleMaxLength))
        title = shortened
        if typed != shortened {
            // As in RenameSheet, finish the native edit before putting the shortened text back.
            DispatchQueue.main.async {
                guard text == typed else { return }
                text = shortened
            }
        }
    }
}

private struct RecordingTimer: View {
    let screen: RecordingScreenModel
    @ScaledMetric(relativeTo: .largeTitle) private var size: CGFloat = 56

    var body: some View {
        let elapsed = screen.elapsed
        // System sans with tabular figures, as Android's 56 sp timer (WP4).
        Text(TimeText.clock(elapsed))
            .font(.system(size: size, weight: .medium)).monospacedDigit().tracking(-0.02 * size)
            .minimumScaleFactor(0.5).lineLimit(1)
            .accessibilityLabel(Text("Recording duration", tableName: "Recording"))
            .accessibilityValue(RecordingCopy.spoken(elapsed))
            .accessibilityIdentifier("recordingTimer")
    }
}

/// All meetings on the left, the red Stop pill in the centre and Pause or Resume on the right (L-49). Stop sends the
/// existing finish; it and Pause or Resume are disabled until the capture runs and while it is saved, and All meetings
/// always works.
private struct RecordingControls: View {
    let isPaused: Bool
    let capturing: Bool
    let allMeetings: () -> Void
    let pauseOrResume: () -> Void
    let stop: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            SideControl(label: Text(MeetingPhase1Copy.allMeetings), action: allMeetings) {
                Image(systemName: "list.bullet").font(.title3)
            }
            .accessibilityIdentifier("recordingAllMeetings")
            .frame(maxWidth: .infinity)
            Button(action: stop) {
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3).fill(Color.onRecord).frame(width: 14, height: 14)
                    Text(MeetingPhase1Copy.stop).font(.headline)
                }
                .foregroundStyle(Color.onRecord)
                .padding(.horizontal, 24).frame(minHeight: StopPill.height)
                .background(Color.recordingFinish, in: Capsule())
                .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!capturing).opacity(capturing ? 1 : 0.38)
            .accessibilityIdentifier("stopRecording")
            .layoutPriority(1)
            SideControl(label: Text(isPaused ? MeetingPhase1Copy.resume : MeetingPhase1Copy.pause), action: pauseOrResume) {
                if isPaused { Circle().fill(Color.recordingLive).frame(width: 18, height: 18) }
                else { Image(systemName: "pause.fill").font(.title3) }
            }
            .disabled(!capturing).opacity(capturing ? 1 : 0.38)
            .accessibilityLabel(isPaused ? Text("Resume recording", tableName: "Recording") : Text("Pause recording", tableName: "Recording"))
            .accessibilityIdentifier("pauseResumeRecording")
            .frame(maxWidth: .infinity)
        }
    }
}

/// The Stop pill's height: the drawn 48 pt, growing with the text.
private enum StopPill { static let height: CGFloat = 48 }

/// A 52 pt outlined circle with its label below, as Android's side controls.
private struct SideControl<Glyph: View>: View {
    let label: Text
    let action: () -> Void
    @ViewBuilder let glyph: () -> Glyph

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                glyph().frame(width: 52, height: 52)
                    .overlay(Circle().strokeBorder(Color.recordingLine, lineWidth: 1))
                label.font(.footnote).foregroundStyle(Color.recordingSecondary).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Live "Transcript so far" section shown below recording controls when closed-segment words arrive during recording.
private struct RecordingLiveTranscriptSection: View {
    let transcript: NoteTranscript

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Rectangle().fill(Color.recordingLine).frame(height: 1)
                .accessibilityHidden(true)
            Text(MeetingPhase1Copy.transcriptSoFar)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.recordingSecondary)
                .accessibilityAddTraits(.isHeader)
            TranscriptList(transcript: transcript, style: .draft, renamable: false)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("recordingLiveTranscript")
    }
}
