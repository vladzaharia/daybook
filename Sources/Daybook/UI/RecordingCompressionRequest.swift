import DaybookKit
import DaybookUI
import SwiftUI

/// The same action in the toolbar and Conversation menu, whether the page shows one conversation or several.
struct CompressAudioButton: View {
    let state: AppState
    let meeting: Meeting?
    let selection: Set<UUID>?

    private var action: ConversationAction? {
        if let selection {
            return MacActions.batch(Array(selection), state: state).flatMap(\.actions).first { $0.id == .compressRecording }
        }
        return meeting.map { ConversationActions.compressAudio($0, context: MeetingInspector.context(state, $0)) }
    }

    var body: some View {
        let command = action
        let title = command?.title ?? "Compress Audio…"
        Button {
            let ids = selection.map(Array.init) ?? meeting.map { [$0.id] } ?? []
            MacActions.perform(.compressRecording, on: ids, state: state, undoManager: nil) { _, _ in }
        } label: {
            Label(title, systemImage: command?.symbol ?? "arrow.down.right.and.arrow.up.left")
        }
        .disabled(command?.isAvailable != true)
        .help(help(command))
    }

    private func help(_ command: ConversationAction?) -> String {
        guard let command else { return "Compress Audio" }
        if case .unavailable(let reason) = command.availability { return "Compress Audio • \(reason)" }
        if let selection { return "Compress Audio in \(selection.count) Conversations" }
        return "Compress Audio"
    }
}

/// The confirmation belongs to the window. A right-click can act on another row, with the inspector closed.
struct RecordingCompressionRequest {
    let title: String
    let selections: [AppState.CompressionSelection]
}

extension AppState {
    func recordingStorage(_ track: RecordingTrack, in meetingID: UUID) async -> RecordingCompressionEligibility.Storage {
        guard let url = try? await library.audioURL(for: track, in: meetingID) else { return .unsupported }
        return await Task.detached(priority: .utility) { AudioCompressor.storage(of: url) }.value
    }

    /// The inspector chooses one track. The other menus choose every present recording in the selection.
    func askToCompress(_ selected: [Meeting], only track: RecordingTrack? = nil) {
        guard !selected.isEmpty, window.confirmingCompression == nil, requestedCompression == nil else { return }
        let groups = selected.compactMap { meeting -> CompressionSelection? in
            guard !personalLock.hides(meeting) else { return nil }
            let tracks = meeting.presentTracks.filter { !$0.isCompressed && (track == nil || $0.id == track?.id) }
            return tracks.isEmpty ? nil : CompressionSelection(meetingID: meeting.id, tracks: tracks)
        }
        guard !groups.isEmpty else { return }
        if preferences.object(forKey: Preference.confirmCompression) as? Bool == false {
            startCompression(groups)
            return
        }
        let title: String
        if let track, let meeting = selected.first {
            title = "Compress “\(recordingName(track, in: meeting))” now?"
        } else if groups.count == 1, let meeting = library.meeting(groups[0].meetingID) {
            title = "Compress audio in “\(ConversationRowView.title(meeting))”?"
        } else {
            title = "Compress audio in \(groups.count) conversations?"
        }
        window.confirmingCompression = RecordingCompressionRequest(title: title, selections: groups)
    }

    func startCompression(_ selections: [CompressionSelection]) {
        guard requestedCompression == nil else { return }
        requestedCompression = Task {
            defer { requestedCompression = nil }
            await compressAudioNow(selections)
        }
    }
}

/// A separate presenter keeps the suppression checkbox off other alerts in the library window.
struct MacCompressionConfirmation: View {
    let state: AppState
    @State private var skipNext = false

    var body: some View {
        let request = state.window.confirmingCompression
        Color.clear.frame(width: 0, height: 0)
            .alert(request?.title ?? "",
                   isPresented: Binding(get: { state.window.confirmingCompression != nil },
                                        set: { if !$0 { state.window.confirmingCompression = nil } }),
                   presenting: request) { request in
                Button("Compress Now", role: .destructive) {
                    if skipNext { state.preferences.set(false, forKey: AppState.Preference.confirmCompression) }
                    state.startCompression(request.selections)
                }
                Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            } message: { request in
                if request.selections.count == 1 && request.selections.first?.tracks.count == 1 {
                    Text("Daybook will replace this recording with a smaller copy. You can’t restore the original quality.")
                } else {
                    Text("Daybook will replace eligible recordings with smaller copies. You can’t restore the original quality.")
                }
            }
            .dialogSuppressionToggle("Don’t ask again on this Mac", isSuppressed: $skipNext)
            .onChange(of: request == nil) { _, dismissed in if dismissed { skipNext = false } }
    }
}

/// One progress line for the selection. The current recording's Play button also shows progress.
struct CompressionProgressLine: View {
    let state: AppState

    var body: some View {
        if case .requested(_, _, let index, let total) = state.compressionActivity {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(total == 1 ? "Compressing audio…" : "Compressing \(index) of \(total)…").monospacedDigit()
                Spacer(minLength: 0)
                Button("Stop") { state.requestedCompression?.cancel() }.buttonStyle(.daybookLink)
            }
            .padding(10)
            .quietBox()
            .padding(.horizontal, 10).padding(.top, 6)
        }
    }
}
