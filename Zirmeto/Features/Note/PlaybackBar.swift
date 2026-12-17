import SwiftUI
import ZirmetoEngine
import ZirmetoNotebook

/// The floating Read & listen player: the native position slider between its two times, then back
/// 10 s, play/pause and forward 10 s, with the speed menu and the bookmark button (iOS extras) at the sides.
///
/// Dragging the slider moves only the slider and the times; the player seeks once, when the drag ends. VoiceOver reads
/// the slider as "Position", "11:44 of 23:50", and swipes move it by 10 s. The bar is one accessibility group,
/// "Playback".
struct PlaybackBar: View {
    let note: Note
    /// Mark this moment at a position: the bookmark, and the section that lists it open.
    let markMoment: (TimeInterval) -> Void
    @Environment(PlaybackStore.self) private var playback

    private var ours: Bool { playback.owns(note.id) }
    private var position: TimeInterval { ours ? playback.state.position : note.playbackPosition }
    private var isPlaying: Bool { ours && playback.controls.isPlaying }

    var body: some View {
        VStack(spacing: 8) {
            PlaybackScrubber(note: note)
            controls
        }
        // Controls stop growing below accessibility sizes and show the Large Content Viewer instead.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge).accessibilityShowsLargeContentViewer()
        .padding(.horizontal, 18).padding(.vertical, 14)
        .meetingGlass(cornerRadius: 26)
        .meetingReadableWidth()
        .padding(.horizontal, 12).padding(.bottom, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Playback", tableName: "Playback"))
        .accessibilityIdentifier("playbackBar")
        #if DEBUG
        .overlay(alignment: .topLeading) {
            if let target = playback.seekProbe?.target {
                Text(verbatim: " ").font(.system(size: 1)).opacity(0.01).allowsHitTesting(false)
                    .accessibilityIdentifier("uiTestState-playbackSeekTarget")
                    .accessibilityValue(Text(verbatim: String(target)))
            }
        }
        #endif
    }

    private var controls: some View {
        ViewThatFits(in: .horizontal) {
            controlRow(spacing: 22)
            controlRow(spacing: 6)
            VStack(spacing: 8) {
                transport(spacing: 22)
                HStack { speed; Spacer(); bookmark }
            }
        }
        .foregroundStyle(Color.ink)
    }

    private func controlRow(spacing: CGFloat) -> some View {
        HStack(spacing: 0) {
            speed
            Spacer(minLength: 0)
            transport(spacing: spacing)
            Spacer(minLength: 0)
            bookmark
        }
    }

    private var speed: some View {
        Menu {
            ForEach([Float(0.75), 1, 1.25, 1.5, 2], id: \.self) { rate in
                Button { playback.rate = rate } label: { Text(verbatim: "\(rate.formatted())×") }
            }
        } label: {
            Text(verbatim: "\(playback.rate.formatted())×").font(.footnote.weight(.semibold)).monospacedDigit()
                .padding(.horizontal, 10).frame(minHeight: 30)
                .background(Color.ink.opacity(0.1), in: Capsule())
                .frame(minWidth: HitTarget.minimum, minHeight: HitTarget.minimum)
                .fixedSize(horizontal: true, vertical: false)
        }
        .accessibilityLabel(Text("Playback speed", tableName: "Playback"))
        .accessibilityIdentifier("playbackSpeed")
    }

    private func transport(spacing: CGFloat) -> some View {
        HStack(spacing: spacing) {
            Button { playback.skip(-PlaybackSkip.interval) } label: {
                Image(systemName: "gobackward.10").font(.system(size: 26)).frame(width: 48, height: 48)
            }
            .accessibilityLabel(Text("Back 10 seconds", tableName: "Playback"))
            Button { playback.togglePlayback() } label: {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill").font(.system(size: 20)).foregroundStyle(Color.onAccent)
                    .frame(width: 52, height: 52).background(Color.ink, in: Circle())
            }
            .accessibilityLabel(isPlaying ? Text("Pause", tableName: "Playback") : Text("Play", tableName: "Playback"))
            .accessibilityValue(isPlaying ? Text("Playing", tableName: "Playback") : Text("Paused", tableName: "Playback"))
            .accessibilityIdentifier("playButton")
            Button { playback.skip(PlaybackSkip.interval) } label: {
                Image(systemName: "goforward.10").font(.system(size: 26)).frame(width: 48, height: 48)
            }
            .accessibilityLabel(Text("Forward 10 seconds", tableName: "Playback"))
            .accessibilityIdentifier("skipForward")
        }
        .fixedSize()
    }

    private var bookmark: some View {
        Button {
            let markedAt = position
            markMoment(markedAt)
            AccessibilityNotification.Announcement(MeetingPhase1Copy.markedMomentAtA11y(TimeText.clock(markedAt))).post()
        } label: {
            Image(systemName: "bookmark").font(.system(size: 20)).frame(width: 44, height: 44)
        }
        .accessibilityLabel(MeetingPhase1Copy.markThisMoment)
    }

    /// "11:44 of 23:50".
    static func spokenPosition(_ position: TimeInterval, of duration: TimeInterval) -> String {
        let position = TimeText.clock(position), total = TimeText.clock(duration)
        return String(localized: "\(position) of \(total)", table: "Playback",
                      comment: "Accessibility value of the position slider: position of total duration, e.g. 11:44 of 23:50")
    }
}

/// Only the scrubber observes the playback clock. Transport controls and open speed menus retain their views.
private struct PlaybackScrubber: View {
    let note: Note
    @Environment(PlaybackStore.self) private var playback
    @State private var dragging: TimeInterval?
    private var ours: Bool { playback.owns(note.id) }
    private var duration: TimeInterval { ours && playback.controls.duration > 0 ? playback.controls.duration : note.duration }
    private var position: TimeInterval { dragging ?? (ours ? playback.state.position : note.playbackPosition) }

    var body: some View {
        HStack(spacing: 10) {
            Text(TimeText.clock(position)).fixedSize().accessibilityHidden(true)
            slider
            Text(TimeText.clock(duration)).fixedSize().accessibilityHidden(true)
        }
        .font(.caption.monospacedDigit()).foregroundStyle(Color.muted)
    }

    private var slider: some View {
        let range = 0...max(0.1, duration)
        return Slider(value: Binding(get: { min(position, range.upperBound) }, set: { dragging = $0 }), in: range) { editing in
            guard !editing, let target = dragging else { return }
            playback.seek(target)
            dragging = nil
        }
        .tint(.accent)
        .frame(height: 44)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text("Position", tableName: "Playback"))
        .accessibilityValue(Text(PlaybackBar.spokenPosition(position, of: duration)))
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: playback.seek(PlaybackSkip.step(from: position, forward: true, duration: duration))
            case .decrement: playback.seek(PlaybackSkip.step(from: position, forward: false, duration: duration))
            @unknown default: break
            }
        }
        .accessibilityIdentifier("playbackPosition")
    }

}
