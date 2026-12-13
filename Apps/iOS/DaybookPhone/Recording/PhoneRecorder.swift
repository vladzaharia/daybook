import AVFoundation
import DaybookCore
import Foundation
import Observation

/// Everything the recorder needs from the system, injectable so tests drive it with synthetic audio,
/// a scripted session, and a manual clock instead of the microphone.
struct PhoneRecorderEnvironment {
    var session: any AudioSessionControlling
    var makeInput: @MainActor () -> any AudioInputSource
    var clock: any RecorderClock
    var format: RecordingFormat = .speech
    /// `AVAssetWriter` real-time mode. Tests that deliver audio faster than real time turn it off.
    var realTimeEncoding = true

    @MainActor static func live() -> PhoneRecorderEnvironment {
        PhoneRecorderEnvironment(session: LiveAudioSession(), makeInput: { EngineMicrophoneInput() }, clock: SystemRecorderClock())
    }

    /// Synthetic speech and no audio session, for simulator demos: nothing opens a microphone.
    @MainActor static func synthetic() -> PhoneRecorderEnvironment {
        let clock = SystemRecorderClock()
        return PhoneRecorderEnvironment(session: ScriptedAudioSession(),
                                        makeInput: { SyntheticAudioInput(signal: .speechLike, clock: clock, realTime: true) },
                                        clock: clock)
    }
}

/// Records the iPhone's microphone into a crash-safe, interruption-safe AAC recording, with timed
/// notes and bookmarks on the same clock. UI-agnostic: views observe it; intents and the Live
/// Activity drive it through the app model.
///
/// - Timeline: the conversation starts at the first sample. Elapsed time, note times, bookmarks,
///   and segment offsets are all measured on the continuous clock from there, so they agree with
///   each other and with the finished file.
/// - The person can pause it (`pauseByPerson`), the same way: input stops and the segment closes, so nothing is heard,
///   captioned, or kept until Resume, and the gap is silent in the joined file. Only the person resumes it: an
///   interruption that begins and ends meanwhile leaves it paused.
/// - Interruptions (a call, Siri, an alarm) pause: input stops and the current segment is finished,
///   so everything recorded so far is a complete file even if the app is then suspended and killed.
///   When the interruption ends the recorder resumes if the system recommends it, otherwise it
///   offers to (`canResume`). Each run is a segment; Stop joins them into one file with silence in
///   the gaps.
/// - Route changes (AirPods, a wired mic, the built-in mic) restart input on the new hardware
///   format; the writer converts and pads, and the journal notes the change. A headset coming or
///   going asks the session for the input the person's choice resolves to (`AudioInputPlan`), so
///   AirPods connecting mid-meeting don't take over from the built-in microphone; an input chosen in
///   the system's picker (`inputChosen`) is remembered for later recordings.
/// - Media-services resets rebuild the session and input and continue in a new segment.
/// - Stop has two steps: capture ends (input stops, every segment closes, the journal says `stopping`, and the
///   audio session is given back; `StopEvents.captureEnded`), then the segments are joined, by copying their
///   packets (`RecordingAssembler`). A recording iOS ends Daybook during is recovered as saved, not as cut short.
///   While the iPhone is locked the join waits for an unlock (`waitingCapture`): the parts are kept until unlock
///   (`StagingProtection`), so they can't be read back before.
/// - Hearing: the microphone isn't hearing after 5 s without a non-zero sample, or 20 s under −90 dBFS
///   (`HearingCheck`), rolling, so it's said whenever it happens and clears when sound comes back.
/// - Crash safety: segments are written as fragmented M4A (readable up to the last fragment the
///   audio passed: 2–4 s behind at the default interval) and the
///   journal sidecar records segments, timing, notes, and bookmarks. `recover(in:)` rebuilds a
///   recording from a folder a killed app left behind.
/// What a notebook page's strokes are (`PhoneRecorder.pageStrokes`).
enum PageStrokes: Equatable {
    case strokes(Data)
    /// No strokes: a page made during the recording, or one the conversation has no drawing for.
    case blank
    /// The conversation has strokes for it that aren't on this iPhone yet.
    case notLoaded
}

/// Why strokes weren't written to a page.
enum PageWriteError: LocalizedError, Equatable {
    /// The conversation's drawing isn't in hand: writing would replace it unseen.
    case drawingNotLoaded
    case unknownPage
    case fileNotWritten

    var errorDescription: String? {
        switch self {
        case .drawingNotLoaded: return "This page’s writing hasn’t downloaded yet."
        case .unknownPage: return "That page isn’t part of this recording."
        case .fileNotWritten: return "The page’s writing couldn’t be saved with the recording."
        }
    }
}

@MainActor
@Observable
final class PhoneRecorder {
    enum State: Equatable {
        case idle
        case starting
        case recording
        case paused(PauseReason)
        case stopping
    }

    enum PauseReason: Equatable {
        /// A call, Siri, an alarm, or another app took the audio session.
        case interruption
        /// The microphone couldn't restart after a route change or reset.
        case inputFailed
        /// The person paused it.
        case person
    }

    private(set) var state: State = .idle
    private(set) var level = AudioLevel.silent
    /// The microphone isn't hearing anything now (`HearingCheck`): muted, unplugged, blocked, or covered. Rolling: it
    /// clears as soon as it hears again.
    private(set) var isMicrophoneSilent = false
    /// When the microphone last heard something as loud as speech (`AudioLevelMeter.audibleThreshold`): following a Mac
    /// it can't reach, this iPhone stops only in a quiet room (`LeaderWatch`). Changes with every word, so unobserved.
    @ObservationIgnored private(set) var lastHeardSpeechAt: Date?
    /// The conversation being recorded.
    private(set) var captureID: UUID?
    /// This recording's own ID (one conversation can hold several of this iPhone's recordings).
    private(set) var recordingID: UUID?
    private(set) var title = ""
    /// The conversation's first sample on the wall clock, once audio arrives.
    private(set) var startedAt: Date?
    private(set) var notes = ""
    private(set) var timedNotes: [TimedNote] = []
    private(set) var highlights: [Highlight] = []
    /// Paragraphs and bookmarks a Mac recording along wrote, as that Mac files them (by ID).
    private(set) var sharedNotes: [UUID: TimedNote] = [:]
    private(set) var sharedBookmarks: [UUID: Highlight] = [:]
    /// Photos taken during this recording, kept in the staging folder.
    private(set) var photos: [CapturePhoto] = []
    /// Handwriting in this recording's notes: one paragraph of `notes` per block.
    private(set) var ink: [NoteInk] = []
    /// Notebook pages written, or loaded from the conversation, during this recording (`CapturePage`). Their strokes are
    /// files in the staging folder; they're filed with the recording (`PhoneLibrary.filePages`).
    private(set) var pages: [CapturePage] = []
    /// The recorder's clock as the notebook sampled it (`sampleClock`): filed with the recording's track.
    private(set) var pageClock: [RecordingClockSample] = []
    /// When the notebook's open pages changed during this recording (`logPageTurn`): filed with the conversation.
    private(set) var pageTurns: [PageTurn] = []
    private(set) var inputRoute: AudioInputRoute?
    /// The interruption ended; recording can continue.
    private(set) var canResume = false
    /// Why the recording is paused, in a sentence.
    private(set) var pauseMessage: String?
    /// Conversation seconds when the current pause began.
    private(set) var pausedAt: TimeInterval?
    /// The recorder's words for its last problem: a start, resume, or stop that failed, or one it
    /// reports while it keeps recording (`journalWarning`).
    private(set) var lastError: String?
    /// Why the last start, resume, or stop failed, when it was one of the recorder's own reasons: for
    /// callers to act on (a Mac told that the microphone isn't allowed), never to show.
    private(set) var lastFailure: PhoneRecorderError?
    /// Why the recording stopped by itself, when it did (`onUnexpectedStop`): storage that couldn't keep
    /// up (`PhoneRecorderError.diskBacklog`), or the encoder. Cleared when the next recording starts.
    private(set) var unexpectedStop: Error?
    /// The staging folder of the last recording Stop couldn't finish (`lastFailure` says why), kept for its
    /// notes and for recovery. Cleared when the next recording starts.
    private(set) var unfinishedFolder: URL?
    /// The last recording Stop ended while the iPhone was locked: whole on disk, its journal saying `stopping`, and
    /// still to be joined, which reads its parts back and so waits for an unlock (`StagingProtection`). Its caller
    /// finishes it (`finish(_:)`). Cleared when the next recording starts.
    private(set) var waitingCapture: StoppedCapture?
    /// Whether files kept until unlock can be read now (`PhoneAppEnvironment.protectedData`): when they can't, Stop
    /// ends the capture and leaves the join (`waitingCapture`).
    @ObservationIgnored var protectedDataAvailable: () -> Bool = { true }

    /// State, pauses, routes, and bookmarks changed (not levels).
    @ObservationIgnored var onChange: (() -> Void)?
    /// About fifteen times a second while recording.
    @ObservationIgnored var onLevel: ((AudioLevel) -> Void)?
    /// The encoder or storage failed: the recording is about to be finished as it stands (`onUnexpectedStop` says
    /// when it has been), so its caller can hold background time for it from now.
    @ObservationIgnored var onStoppingByItself: (() -> Void)?
    /// The encoder or storage failed; the recording was finished as it stood.
    @ObservationIgnored var onUnexpectedStop: ((PhoneRecording?) -> Void)?
    /// The interruption ended and iOS asked to continue, but recording couldn't (another app still
    /// holds the microphone, say): it stays paused, with Resume.
    @ObservationIgnored var onResumeFailed: ((Error) -> Void)?
    /// The recording is paused and won't go on by itself: an interruption ended without iOS asking to continue, or the
    /// microphone couldn't restart. Resume continues it.
    @ObservationIgnored var onNeedsResume: (() -> Void)?
    /// A copy of the live input for listeners such as live captions: each buffer after the writer has
    /// it, on the audio thread, with its host time. It must return at once and never throw; the
    /// recording doesn't wait for it or depend on it. Read when input starts (start, resume, restart).
    @ObservationIgnored var audioTap: (@Sendable (AVAudioPCMBuffer, TimeInterval) -> Void)?

    @ObservationIgnored private let environment: PhoneRecorderEnvironment
    @ObservationIgnored private var input: (any AudioInputSource)?
    @ObservationIgnored private var writer: PhoneTrackWriter?
    @ObservationIgnored private var inputGeneration = UUID()
    @ObservationIgnored private var journal: PhoneCaptureJournal?
    @ObservationIgnored private var directory: URL?
    /// The meter's and the journal's ticks while recording (`startTicks`).
    @ObservationIgnored private var ticks: [Task<Void, Never>] = []
    /// When the microphone last started listening (a start, a resume, a restart), on the host clock: the hearing check
    /// counts from there.
    @ObservationIgnored private var listeningSince: TimeInterval = 0
    @ObservationIgnored private var notesSave: Task<Void, Never>?
    /// Strokes the canvas changed that aren't in a file yet, by page, and the task that writes each after `pageDraftDelay`.
    @ObservationIgnored private var drafts: [UUID: Data] = [:]
    @ObservationIgnored private var draftWrites: [UUID: Task<Void, Never>] = [:]
    /// Pages of the conversation whose drawing this recording has in hand: it read it, or wrote strokes over it.
    @ObservationIgnored private var loadedDrawings: Set<UUID> = []
    /// Every write of a page's file goes through here, in order, so an older draft never lands over a newer commit.
    @ObservationIgnored private let pageQueue = DispatchQueue(label: "local.daybook.phone.pages", qos: .utility)
    /// How long after the canvas last changed its strokes are written to the staging folder (`saveDraft`).
    @ObservationIgnored var pageDraftDelay: Duration = .seconds(2)
    /// Reads a drawing of the conversation this recording loaded pages from (`loadPages`), for `pageDrawingData`.
    @ObservationIgnored var conversationDrawing: ((PageDrawing) -> Data?)?
    @ObservationIgnored private var cancelStart = false
    @ObservationIgnored private let journalQueue = DispatchQueue(label: "local.daybook.phone.journal", qos: .utility)
    /// Whether the last journal write failed, touched only on `journalQueue`: a failure is reported
    /// once, until a write succeeds again.
    @ObservationIgnored private let journalHealth = JournalHealth()

    /// Between level readings while recording (`onLevel`), for a meter someone sees.
    static let levelInterval: TimeInterval = 1.0 / 15
    /// Between level readings while no one sees a meter (Daybook out of sight, no Mac drawing this iPhone's level):
    /// enough for the hearing check, the Live Activity, and the widgets.
    static let backgroundLevelInterval: TimeInterval = 0.5
    /// Between level readings now: `levelInterval` or `backgroundLevelInterval`, as the app model sets it.
    @ObservationIgnored var meterInterval: TimeInterval = levelInterval
    /// Between journal writes while recording, besides those a change makes.
    static let journalInterval: TimeInterval = 5
    /// The pause message when iOS gives no reason (a call, Siri, an alarm).
    static let unspecifiedInterruption = "A call or another app interrupted the recording."
    /// `lastError` when the journal can't be written, before the system's reason.
    static let journalWarning = "Notes and bookmarks couldn’t be saved with the recording"

    init(environment: PhoneRecorderEnvironment) {
        self.environment = environment
    }

    var isActive: Bool { state != .idle }
    var isPaused: Bool { if case .paused = state { return true } else { return false } }
    /// Paused by the person (`pauseByPerson`), not by an interruption.
    var isPausedByPerson: Bool { state == .paused(.person) }
    /// Recording or paused: notes and bookmarks get conversation times.
    var isCapturing: Bool { state == .recording || state == .starting || isPaused }
    var bookmarkCount: Int { highlights.count }
    var stagingDirectory: URL? { directory }
    /// Whether Daybook may use the microphone, without asking.
    var microphonePermission: MicrophonePermission { environment.session.microphonePermission }

    /// Seconds into the conversation. Keeps counting through a pause, because the conversation does.
    var elapsedTime: TimeInterval {
        guard let anchor = writer?.anchor else { return 0 }
        return max(0, environment.clock.continuousTime() - anchor.continuousTime)
    }

    /// Waits, for at most about one and a half seconds, until the first sample has fixed the recording's
    /// start (`startedAt`), which a Mac recording along places its own by. It arrives within a few buffers.
    func waitForFirstSample() async {
        for _ in 0..<30 where isActive && startedAt == nil {
            try? await Task.sleep(for: .milliseconds(50))
            updateLevels()
        }
    }

    // MARK: Start, pause, resume, stop

    func start(in directory: URL, id: UUID = UUID(), recordingID: UUID = UUID(), title: String) async throws {
        guard state == .idle else { throw PhoneRecorderError.alreadyRecording }
        state = .starting
        cancelStart = false
        lastError = nil; lastFailure = nil; unexpectedStop = nil; unfinishedFolder = nil; waitingCapture = nil; canResume = false; pauseMessage = nil
        captureID = id; self.recordingID = recordingID; self.title = title; startedAt = nil
        notes = ""; timedNotes = []; ink = []; highlights = []; photos = []; sharedNotes = [:]; sharedBookmarks = [:]
        pages = []; pageClock = []; pageTurns = []; loadedDrawings = []; drafts = [:]; draftWrites.values.forEach { $0.cancel() }; draftWrites = [:]
        level = .silent; isMicrophoneSilent = false; lastHeardSpeechAt = nil
        do {
            guard !FileManager.default.fileExists(atPath: PhoneCaptureJournal.url(in: directory).path) else {
                throw PhoneRecorderError.directoryInUse
            }
            guard await environment.session.requestRecordPermission() else { throw PhoneRecorderError.microphoneDenied }
            try checkStartCancelled()
            // Kept until unlock (class B), and everything made in it with it: a locked iPhone keeps writing the parts
            // already open and can make new ones (`StagingProtection`).
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700, .protectionKey: StagingProtection.type])
            self.directory = directory
            environment.session.onEvent = { [weak self] event in self?.handle(event) }
            try environment.session.activate()
            inputRoute = environment.session.currentInput
            var journal = PhoneCaptureJournal(id: id, title: title, createdAt: environment.clock.now(), format: environment.format)
            journal.recordingID = recordingID
            journal.routes.append(CaptureRouteEvent(time: 0, input: inputRoute, reason: "start"))
            try journal.write(to: directory)
            self.journal = journal
            writer = makeWriter(in: directory)
            try startInput()
            try checkStartCancelled()
            state = .recording
            startTicks()
            onChange?()
        } catch {
            lastError = error.localizedDescription
            lastFailure = error as? PhoneRecorderError
            await abandonStart()
            throw error
        }
    }

    /// Continues after an interruption (or a failed input restart). When it can't, it stays paused
    /// with Resume, and says why (`lastFailure`); the caller says so to the person.
    func resume() async throws {
        guard isPaused else { throw PhoneRecorderError.notRecording }
        do {
            try environment.session.activate()
            inputRoute = environment.session.currentInput
            try startInput()
        } catch {
            lastFailure = error as? PhoneRecorderError
            onChange?()
            throw error
        }
        lastFailure = nil
        state = .recording
        if !pages.isEmpty { sampleClock() }
        canResume = false
        pauseMessage = nil
        pausedAt = nil
        if var journal, let last = journal.interruptions.indices.last {
            journal.interruptions[last].resumed = true
            if journal.interruptions[last].ended == nil { journal.interruptions[last].ended = elapsedTime }
            journal.state = .recording
            self.journal = journal
        }
        persistJournal()
        onChange?()
    }

    /// The person paused the recording: input stops and the open segment closes, so from now nothing is heard, given to
    /// `audioTap`, or written until `resume()`, and Stop joins the parts with silence in the gap. A crash while paused
    /// leaves only what was recorded before. It stays paused until the person resumes it. False when it isn't recording.
    @discardableResult
    func pauseByPerson() async -> Bool {
        guard state == .recording else { return false }
        await pause(.person, message: nil)
        return true
    }

    /// What Stop tells its caller as it goes, on the main actor.
    struct StopEvents {
        /// Capture has ended: input stopped, every segment closed, the journal says the recording is being saved, and
        /// the audio session is given back. What's left is joining the segments, and the caller's filing.
        var captureEnded: () -> Void = {}
        /// Joining will decode the segments and encode them again, which takes a while
        /// (`RecordingAssembler.expectsLongJoin`).
        var longJoin: () -> Void = {}
        /// How far that join has got, 0…1.
        var joinProgress: @MainActor @Sendable (Double) -> Void = { _ in }
    }

    /// Finishes the recording and returns it ready to file. Nil if nothing was recorded or the file
    /// couldn't be built (`lastFailure` says which); the staging folder then stays for recovery.
    @discardableResult
    func stop(_ events: StopEvents = StopEvents()) async -> PhoneRecording? {
        switch state {
        case .starting:
            cancelStart = true
            return nil
        case .recording, .paused:
            break
        case .idle, .stopping:
            return nil
        }
        state = .stopping
        inputGeneration = UUID()
        onChange?()
        stopTicks()
        notesSave?.cancel()
        writePendingDrafts()
        writer?.setAcceptingAudio(false)
        input?.stop()
        input = nil
        if let writer {
            await writer.waitUntilWritten()
            await writer.closeSegment()
        }
        // Capture has ended. The journal says so before the session goes: a recording iOS ends Daybook during from
        // here on (a Stop from the Lock Screen, Siri, or a Mac, in the background) is whole, and recovered as saved.
        var saving: PhoneCaptureJournal?
        if var journal, let directory {
            sync(&journal)
            journal.endedAt = environment.clock.now()
            journal.state = .stopping
            self.journal = journal
            // On the journal's queue, after the snapshots queued earlier (a pause, a segment opening): a late one would
            // overwrite this with a copy that's still recording.
            let stopping = journal
            await withCheckedContinuation { (written: CheckedContinuation<Void, Never>) in
                journalQueue.async {
                    try? stopping.write(to: directory)
                    written.resume()
                }
            }
            saving = journal
        }
        environment.session.deactivate()
        events.captureEnded()
        var recording: PhoneRecording?
        if let snapshot = saving, let directory, !protectedDataAvailable() {
            // Locked: the recording is whole on disk and its journal says so. Joining reads its parts back, which waits
            // for an unlock; the caller finishes it then.
            waitingCapture = StoppedCapture(directory: directory, journal: snapshot)
        } else if let snapshot = saving, let directory {
            let pieces = PhoneCaptureFinisher.pieces(snapshot, in: directory), format = snapshot.format
            let long = await Task.detached(priority: .userInitiated) { RecordingAssembler.expectsLongJoin(pieces, format: format) }.value
            if long { events.longJoin() }
            let report = events.joinProgress
            do {
                let finished = try await Task.detached(priority: .userInitiated) { () throws -> (PhoneCaptureJournal, PhoneRecording) in
                    var journal = snapshot
                    let recording = try await PhoneCaptureFinisher.finish(&journal, in: directory, recovery: nil, progress: { fraction in
                        Task { @MainActor in report(fraction) }
                    })
                    return (journal, recording)
                }.value
                self.journal = finished.0
                recording = finished.1
            } catch PhoneRecorderError.locked {
                // Locked as it joined: the journal still says `stopping`, and the join starts again once it's unlocked.
                waitingCapture = StoppedCapture(directory: directory, journal: snapshot)
            } catch {
                lastError = error.localizedDescription
                lastFailure = error as? PhoneRecorderError
                unfinishedFolder = directory
                // It stopped as it should have: the next launch joins and files it, as it finds it.
                var kept = snapshot
                kept.state = .stopped
                try? kept.write(to: directory)
            }
        }
        reset()
        onChange?()
        return recording
    }

    /// Waits until queued audio has reached the encoder and writes the journal now.
    func flush() async {
        await writer?.waitUntilWritten()
        notesSave?.cancel()
        writePendingDrafts()
        guard var journal, let directory else { return }
        sync(&journal)
        self.journal = journal
        writeJournalNow(journal, to: directory)
    }

    /// The app is being terminated: finish the open segment and journal so the next launch recovers
    /// a complete recording.
    func prepareForTermination() {
        guard isCapturing else { return }
        writePendingDrafts()
        writer?.setAcceptingAudio(false)
        input?.stop()
        input = nil
        writer?.closeSegmentNow()
        if var journal, let directory {
            sync(&journal)
            writeJournalNow(journal, to: directory)
        }
    }

    // MARK: Notes and bookmarks (exactly as the Mac)

    /// Replaces the notes. New paragraphs get the conversation time (none from Writing Tools' rewrite); edited ones keep theirs.
    func editNotes(_ text: String) {
        guard text != notes else { return }
        timedNotes = NoteTimeline.reconcile(previous: timedNotes, text: text,
                                            captureTime: NoteTimeline.captureTime(recording: isCapturing ? elapsedTime : nil))
        notes = text
        saveNotesSoon()
    }

    private func saveNotesSoon() {
        journal?.notes = notes
        journal?.timedNotes = timedNotes
        journal?.ink = ink.isEmpty ? nil : ink
        notesSave?.cancel()
        notesSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.persistJournal()
        }
    }

    /// The recording's notes as a conversation's, for the edits handwriting shares with one (`NoteInk.swift`).
    private func editingInk(_ change: (inout Meeting) -> Void) {
        var scratch = Meeting(title: title, notes: notes, timedNotes: timedNotes)
        scratch.ink = ink
        change(&scratch)
        notes = scratch.notes
        timedNotes = scratch.timedNotes ?? []
        ink = scratch.ink ?? []
        saveNotesSoon()
    }

    /// A new block of handwriting, as a new paragraph at this moment of the recording.
    func addInk(_ block: NoteInk, after index: Int?) {
        let time = isCapturing ? elapsedTime : nil
        editingInk { $0.addInk(block, after: index, time: time) }
    }

    /// New strokes, size, or words for a block.
    func updateInk(_ block: NoteInk) {
        editingInk { $0.updateInk(block) }
    }

    /// Takes a block out, its paragraph going or staying as typed words. Returns what puts it back.
    func removeInk(_ id: UUID, keepingWords: Bool) -> (() -> Void)? {
        var removal: InkRemoval?
        editingInk { removal = $0.removeInk(id, keepingWords: keepingWords) }
        return removal.map { removal in
            { [weak self] in self?.editingInk { $0.restoreInk(removal) } }
        }
    }

    /// Marks this moment, or the one `ago` seconds back (a bookmark from the watch, by its ID: one that arrives twice
    /// makes one). Nil when not recording, or for a moment before this recording began.
    @discardableResult
    func addBookmark(id: UUID = UUID(), ago: TimeInterval = 0) -> Highlight? {
        let time = elapsedTime - max(0, ago)
        guard isCapturing, state != .starting, time >= 0, !highlights.contains(where: { $0.id == id }) else { return nil }
        let mark = Highlight(id: id, time: time, text: "")
        highlights.append(mark)
        journal?.highlights = highlights
        persistJournal()
        onChange?()
        return mark
    }

    /// Keeps a photo with the recording, at the conversation time of its shutter (the camera's
    /// review step can take a while). Nil when the recording ended before the photo was saved; the
    /// caller then adds it to the filed conversation.
    @discardableResult
    func addPhoto(_ photo: CameraPhoto) async throws -> CapturePhoto? {
        guard isCapturing, state != .starting, let directory else { return nil }
        let lag = min(max(0, environment.clock.now().timeIntervalSince(photo.capturedAt)), Self.photoReviewLimit)
        let entry = CapturePhoto(fileName: "photo-\(UUID().uuidString).\(photo.fileExtension)", capturedAt: photo.capturedAt,
                                 time: max(0, elapsedTime - lag))
        let url = directory.appendingPathComponent(entry.fileName)
        let data = photo.data
        try await Task.detached(priority: .userInitiated) {
            try data.write(to: url, options: [.atomic, StagingProtection.writing])
        }.value
        guard self.directory == directory, isCapturing else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        photos.append(entry)
        journal?.photos = photos
        persistJournal()
        onChange?()
        return entry
    }

    // MARK: Notebook pages

    /// Takes the pages of the conversation this recording goes into (Keep Recording, or a recording into an existing
    /// conversation), each with the copy it was loaded as, so filing merges what was changed elsewhere meanwhile with what's
    /// written here. Pages already taken stay as they are.
    func loadPages(from meeting: Meeting?) {
        guard let meeting else { return }
        for page in meeting.pages ?? [] where !pages.contains(where: { $0.page.id == page.id }) {
            pages.append(CapturePage(page: page, base: page))
            // The copy it was loaded as is written once, to a file of its own: the journal, rewritten every few seconds, doesn't
            // carry it (`pagesForJournal`), and recovery reads it back (`CapturePage.restoringBases`).
            if let directory, let data = try? CapturePage.encodeBase(page) {
                let url = directory.appendingPathComponent(CapturePage.baseFileName(for: page.id))
                do { try pageQueue.sync { try Self.writeStaged(data, to: url) } } catch { journalWriteFailed(error.localizedDescription) }
            }
        }
        savePages()
    }

    /// A page made during this recording. Its strokes come with the first commit; one that never gets any isn't filed.
    func addPage(_ page: NotebookPage) {
        guard !pages.contains(where: { $0.page.id == page.id }) else { return }
        pages.append(CapturePage(page: page, base: nil))
        savePages()
    }

    /// What a page's strokes are, as last written: a draft not yet in its file, else the staging file, else the conversation's drawing
    /// (`conversationDrawing`). `blank` is a page with no strokes (made here, or the conversation's has none); `notLoaded` is a page
    /// whose drawing the conversation has but isn't on this iPhone (never fetched, or evicted): the caller fetches it first, or shows
    /// the page as not writable. Nothing is written over a page that isn't loaded (`PageWriteError`).
    func pageStrokes(_ pageID: UUID) -> PageStrokes {
        guard let entry = pages.first(where: { $0.page.id == pageID }) else { return .blank }
        if let pending = drafts[pageID] { return .strokes(pending) }
        if let directory {
            let url = directory.appendingPathComponent(CapturePage.fileName(for: pageID))
            if let data = pageQueue.sync(execute: { try? Data(contentsOf: url) }) { loadedDrawings.insert(pageID); return .strokes(data) }
        }
        guard let drawing = entry.page.drawing else { return .blank }
        guard let data = conversationDrawing?(drawing) else { return .notLoaded }
        loadedDrawings.insert(pageID)
        return .strokes(data)
    }

    /// Whether strokes may be written to the page: it's this recording's own, or its drawing is in hand, so what is written
    /// continues it instead of replacing it unseen.
    func canWritePage(_ pageID: UUID) -> Bool {
        guard let entry = pages.first(where: { $0.page.id == pageID }) else { return false }
        if entry.page.drawing == nil || loadedDrawings.contains(pageID) || drafts[pageID] != nil { return true }
        guard let directory else { return false }
        return FileManager.default.fileExists(atPath: directory.appendingPathComponent(CapturePage.fileName(for: pageID)).path)
    }

    /// The canvas changed: its strokes are written to the staging file `pageDraftDelay` after the last change, so a crash
    /// loses the last couple of seconds at most. Only the file: the journal isn't written, and what the file holds is the
    /// page's strokes whether or not a commit has said so.
    /// False when refused: the page isn't one of this recording's, or its drawing isn't in hand (`canWritePage`).
    @discardableResult
    func saveDraft(_ pageID: UUID, data: Data) -> Bool {
        guard directory != nil, canWritePage(pageID) else { return false }
        drafts[pageID] = data
        draftWrites[pageID]?.cancel()
        draftWrites[pageID] = Task { [weak self, delay = pageDraftDelay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            self?.writeDraft(pageID)
        }
        return true
    }

    /// The canvas settled (a page turn, Stop, idle, the notebook closing): its strokes are written to the staging file, and
    /// the journal says so. Returns the strokes' SHA-256, which a reading of them is checked against. Throws
    /// `PageWriteError.drawingNotLoaded` for a page whose drawing the conversation has and this recording hasn't in hand (so it
    /// is never replaced unseen: `pageStrokes` says `notLoaded`), `.unknownPage`, or `.fileNotWritten` (`lastError` says why).
    @discardableResult
    func commitPage(_ pageID: UUID, data: Data, strokeCount: Int, contentVersion: Int) throws -> String {
        guard let directory, let index = pages.firstIndex(where: { $0.page.id == pageID }) else { throw PageWriteError.unknownPage }
        guard canWritePage(pageID) else { throw PageWriteError.drawingNotLoaded }
        loadedDrawings.insert(pageID)
        drafts[pageID] = nil
        draftWrites.removeValue(forKey: pageID)?.cancel()
        let name = CapturePage.fileName(for: pageID)
        do { try pageQueue.sync { try Self.writeStaged(data, to: directory.appendingPathComponent(name)) } }
        catch { journalWriteFailed(error.localizedDescription); throw PageWriteError.fileNotWritten }
        let now = environment.clock.now()
        pages[index].drawingFile = name
        pages[index].drawingSHA256 = AudioDigest.sha256(data: data)
        pages[index].strokeCount = strokeCount
        pages[index].contentVersion = contentVersion
        pages[index].committedAt = now
        pages[index].page.updatedAt = now
        savePages()
        return AudioDigest.sha256(data: data)
    }

    /// What reading the page's strokes found, only when it read the strokes last committed (or, before a commit, the page's
    /// drawing as loaded): a result for strokes since replaced is dropped.
    func applyPageReading(_ pageID: UUID, _ reading: PageReading) {
        editPage(pageID) { $0.applyPageReading(pageID, reading: reading, now: environment.clock.now()) }
    }

    /// The person's own words for a passage.
    func correctPassage(pageID: UUID, passageID: UUID, text: String) {
        editPage(pageID) { $0.correctPassage(pageID: pageID, passageID: passageID, text: text, now: environment.clock.now()) }
    }

    /// Strokes taken out of a page since its last commit, with when they were made and erased (`ErasedStroke`); a page's erasures are
    /// filed with it, merged with those the conversation already held.
    func recordErasures(pageID: UUID, _ erased: [ErasedStroke]) {
        editPage(pageID) { $0.recordErasures(erased, on: pageID, now: environment.clock.now()) }
    }

    /// Deletes a page; its strokes stay in the file, and it can be put back.
    func removePage(_ pageID: UUID) {
        editPage(pageID) { $0.removePage(pageID, at: environment.clock.now()) }
    }

    /// Keeps a page out of the conversation's summaries, or lets them use it again.
    func setPageHiddenFromSummary(_ pageID: UUID, hidden: Bool) {
        editPage(pageID) { $0.setPageHiddenFromSummary(pageID, hidden: hidden, now: environment.clock.now()) }
    }

    func restorePage(_ pageID: UUID) {
        editPage(pageID) { $0.restorePage(pageID, at: environment.clock.now()) }
    }

    /// Samples the recorder's clock against the wall clock, as a stroke begins: it maps each passage's start to seconds into
    /// the recording (`RecordingClockMap`). Filed with the recording's track.
    func sampleClock() {
        guard isCapturing else { return }
        pageClock = RecordingClockMap.appending(RecordingClockSample(at: environment.clock.now(), elapsed: elapsedTime, running: state == .recording),
                                                to: pageClock)
        journal?.pageClock = RecordingClockMap.filed(pageClock)
    }

    /// The notebook's open pages changed (or it closed: no pages), `turn.time` in the recording's seconds. Oldest first, bounded
    /// as a conversation's turns are (`PageTurn.capacity`).
    func logPageTurn(_ turn: PageTurn) {
        var scratch = Meeting(title: title)
        scratch.pageTurns = pageTurns
        scratch.logPageTurn(turn)
        pageTurns = scratch.pageTurns ?? []
        savePages()
    }

    /// The pages as the journal holds them: without the copy each was loaded as, which is in a file of its own, written once.
    /// The journal also keeps the clock as it's filed (`RecordingClockMap.filed`: its ends, its changes of state and an anchor
    /// every few minutes), so what's rewritten every few seconds stays small however long the recording runs.
    private var pagesForJournal: [CapturePage] {
        pages.map { entry in
            var entry = entry
            if let directory, FileManager.default.fileExists(atPath: directory.appendingPathComponent(CapturePage.baseFileName(for: entry.page.id)).path) { entry.base = nil }
            return entry
        }
    }

    /// One page's record changed by a Core edit made on a stand-in conversation, so the rules (a reading for replaced
    /// strokes is dropped, a correction stands while the strokes do) are the conversation's. The stand-in's drawing names
    /// the strokes last committed, which a reading is checked against.
    private func editPage(_ pageID: UUID, _ change: (inout Meeting) -> Void) {
        guard let index = pages.firstIndex(where: { $0.page.id == pageID }) else { return }
        var page = pages[index].page
        let loaded = page.drawing
        if let sha = pages[index].drawingSHA256 {
            page.drawing = PageDrawing(relativePath: "", sha256: sha, byteCount: 0, strokeCount: pages[index].strokeCount ?? 0, editedAt: .distantPast)
        }
        var scratch = Meeting(title: title)
        scratch.pages = [page]
        change(&scratch)
        guard var edited = scratch.pages?.first, edited != page else { return }
        edited.drawing = loaded
        pages[index].page = edited
        savePages()
    }

    private func savePages() {
        journal?.pages = pages.isEmpty ? nil : pagesForJournal
        journal?.pageClock = pageClock.isEmpty ? nil : RecordingClockMap.filed(pageClock)
        journal?.pageTurns = pageTurns.isEmpty ? nil : pageTurns
        persistJournal()
        onChange?()
    }

    /// Hands a page's pending draft to the file queue.
    private func writeDraft(_ pageID: UUID) {
        draftWrites[pageID] = nil
        guard let data = drafts.removeValue(forKey: pageID), let directory else { return }
        let url = directory.appendingPathComponent(CapturePage.fileName(for: pageID))
        pageQueue.async { [weak self] in
            do { try Self.writeStaged(data, to: url) } catch {
                let message = error.localizedDescription
                Task { @MainActor in self?.journalWriteFailed(message) }
            }
        }
    }

    /// Every pending draft is written now, before the recording ends or the app does.
    private func writePendingDrafts() {
        for id in drafts.keys.sorted(by: { $0.uuidString < $1.uuidString }) {
            draftWrites[id]?.cancel()
            guard let data = drafts[id], let directory else { continue }
            let url = directory.appendingPathComponent(CapturePage.fileName(for: id))
            do { try pageQueue.sync { try Self.writeStaged(data, to: url) } } catch { journalWriteFailed(error.localizedDescription) }
        }
        drafts = [:]
        draftWrites = [:]
    }

    /// Owner-only, atomic, and kept until unlock, like the journal (`StagingProtection`).
    nonisolated private static func writeStaged(_ data: Data, to url: URL) throws {
        try data.write(to: url, options: [.atomic, StagingProtection.writing])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // MARK: Notes and bookmarks from a Mac recording along

    /// A paragraph a Mac wrote, edited, or deleted (by its ID), shown here at `localTime` on this
    /// recording and filed as the Mac files it (`filed`: its time on the conversation's timeline).
    func applySharedNote(_ note: SharedNote, localTime: TimeInterval?, filed: TimeInterval?) {
        guard isActive else { return }
        let applied = NoteTimeline.applying(SharedNote(id: note.id, text: note.text, time: localTime.map { max(0, $0) }, deleted: note.deleted),
                                            to: notes, anchors: timedNotes)
        if note.deleted { sharedNotes[note.id] = nil }
        else if let anchor = applied.anchors.first(where: { $0.id == note.id }) {
            sharedNotes[note.id] = TimedNote(id: note.id, time: filed ?? sharedNotes[note.id]?.time, text: anchor.text)
        }
        notes = applied.text
        timedNotes = applied.anchors
        journal?.notes = notes
        journal?.timedNotes = timedNotes
        journal?.sharedNotes = sharedNotes.isEmpty ? nil : sharedNotes.values.sorted { $0.id.uuidString < $1.id.uuidString }
        persistJournal()
        onChange?()
    }

    /// A bookmark a Mac made, shown here at `localTime` and filed as the Mac files it (`filed`).
    func addSharedBookmark(_ mark: Highlight, localTime: TimeInterval) {
        guard isActive, !highlights.contains(where: { $0.id == mark.id }) else { return }
        highlights.append(Highlight(id: mark.id, time: max(0, localTime), text: mark.text))
        sharedBookmarks[mark.id] = mark
        journal?.highlights = highlights
        journal?.sharedBookmarks = sharedBookmarks.values.sorted { $0.id.uuidString < $1.id.uuidString }
        persistJournal()
        onChange?()
    }

    /// A bookmark's label changed on a Mac, or it was deleted there.
    func applySharedBookmarkChange(id: UUID, label: String?, deleted: Bool) {
        guard isActive, let index = highlights.firstIndex(where: { $0.id == id }) else { return }
        if deleted {
            highlights.remove(at: index)
            sharedBookmarks[id] = nil
        } else if let label {
            highlights[index].text = label
            sharedBookmarks[id]?.text = label
        }
        journal?.highlights = highlights
        journal?.sharedBookmarks = sharedBookmarks.isEmpty ? nil : sharedBookmarks.values.sorted { $0.id.uuidString < $1.id.uuidString }
        persistJournal()
        onChange?()
    }

    /// The Macs this recording is made with, kept in the journal for recovery.
    func setMultipoint(_ multipoint: CaptureMultipoint?) {
        guard isActive, journal != nil, journal?.multipoint != multipoint else { return }
        journal?.multipoint = multipoint
        persistJournal()
    }

    /// A shutter moment further back than this is a clock problem, not a slow review.
    static let photoReviewLimit: TimeInterval = 600

    // MARK: Recovery

    /// Staging folders a previous run left behind (each holds a journal).
    nonisolated static func pendingCaptures(in staging: URL) -> [URL] {
        let folders = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return folders.filter { FileManager.default.fileExists(atPath: PhoneCaptureJournal.url(in: $0).path) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// Joins a recording Stop left while the iPhone was locked (`waitingCapture`), once it's unlocked, and returns it
    /// ready to file, as Stop would have. Throws `PhoneRecorderError.locked` while its parts can't be read yet, and
    /// `nothingRecorded` when none of them has audio.
    nonisolated static func finish(_ capture: StoppedCapture) async throws -> PhoneRecording {
        try await Task.detached(priority: .userInitiated) {
            var journal = capture.journal
            return try await PhoneCaptureFinisher.finish(&journal, in: capture.directory, recovery: nil)
        }.value
    }

    /// Rebuilds a recording from a folder that no recorder is writing: after a crash, after the app
    /// was killed while paused, or when filing failed after Stop. Throws `PhoneRecorderError.locked` when the folder
    /// can't be read until the iPhone is unlocked.
    nonisolated static func recover(in directory: URL) async throws -> PhoneRecording {
        try await Task.detached(priority: .utility) {
            var journal = try PhoneCaptureJournal.load(from: directory)
            let recovery: PhoneRecording.Recovery?
            // Paused by the person when iOS ended Daybook: whole up to the pause, so it's filed as if Stop ended it there.
            let pausedByPerson = journal.state == .paused && journal.interruptions.last.map { $0.byPerson == true && $0.resumed != true } == true
            switch journal.state {
            case .paused where pausedByPerson: recovery = nil
            case .recording, .paused: recovery = .quitWhileRecording
            case .stopping: recovery = .interruptedWhileSaving
            case .stopped: recovery = nil
            }
            Self.adoptOrphanSegments(&journal, in: directory)
            var recording = try await PhoneCaptureFinisher.finish(&journal, in: directory, recovery: recovery)
            // Cut short, it ended where its assembled audio does: counted frames can trail or lead what
            // reached the disk, and a segment the journal never heard of counts none.
            if recovery != nil || pausedByPerson, journal.endedAt == nil { recording.endedAt = recording.startedAt.addingTimeInterval(recording.duration) }
            return recording
        }.value
    }

    /// A segment file the journal never heard of (the app died right after opening it) is placed
    /// after the previous one.
    nonisolated private static func adoptOrphanSegments(_ journal: inout PhoneCaptureJournal, in directory: URL) {
        let known = Set(journal.segments.map(\.fileName))
        let files = ((try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? [])
            .compactMap { name in CaptureSegment.index(fromFileName: name).map { (index: $0, name: name) } }
            .filter { !known.contains($0.name) }
            .sorted { $0.index < $1.index }
        for (index, file) in files {
            let previousEnd = journal.segments.map { $0.startOffset + Double($0.frameCount) / journal.sampleRate }.max() ?? 0
            journal.segments.append(CaptureSegment(index: index, fileName: file, startOffset: previousEnd, frameCount: 0, closed: false,
                                                   firstSampleHostTime: 0, clockAnchors: [], notes: ["Placed after the previous part; its exact start wasn’t saved."]))
        }
    }

    // MARK: Events

    private func handle(_ event: AudioSessionEvent) {
        switch event {
        case .interruptionBegan(let reason):
            guard state == .recording else { return }
            Task { await pause(.interruption, message: reason ?? Self.unspecifiedInterruption) }
        case .interruptionEnded(let shouldResume):
            guard state == .paused(.interruption) else { return }
            if var journal, let last = journal.interruptions.indices.last, journal.interruptions[last].ended == nil {
                journal.interruptions[last].ended = elapsedTime
                self.journal = journal
            }
            canResume = true
            persistJournal()
            onChange?()
            guard shouldResume else {
                onNeedsResume?()
                return
            }
            Task {
                do { try await resume() } catch { onResumeFailed?(error) }
            }
        case .routeChanged(let reason, let route):
            inputRoute = route
            guard isCapturing else { return }
            journal?.routes.append(CaptureRouteEvent(time: elapsedTime, input: route, reason: reason))
            // A headset came or went: record from what the choice resolves to now, so AirPods connecting mid-meeting
            // don't take over from the built-in microphone, and a chosen headset coming back is used again.
            if reason == "new-device" || reason == "device-removed" {
                environment.session.applyInputChoice()
                noteInputChange(reason: "choice")
            }
            persistJournal()
            onChange?()
        case .mediaServicesReset:
            guard state == .recording || isPaused else { return }
            Task { await rebuildAfterMediaServicesReset() }
        }
    }

    /// The person chose an input in the system's input picker: it's remembered for the recordings after this one, and
    /// recorded from now (with far-field capture when it's AirPods that can hear the room).
    func inputChosen() {
        guard isCapturing else { return }
        environment.session.rememberCurrentInput()
        noteInputChange(reason: "chosen")
        persistJournal()
        onChange?()
    }

    /// The session moved to another input on its own account: said where the route events are.
    private func noteInputChange(reason: String) {
        let now = environment.session.currentInput
        guard now != inputRoute else { return }
        inputRoute = now
        journal?.routes.append(CaptureRouteEvent(time: elapsedTime, input: now, reason: reason))
    }

    private func pause(_ reason: PauseReason, message: String?) async {
        guard state == .recording else { return }
        inputGeneration = UUID()
        state = .paused(reason)
        if !pages.isEmpty { sampleClock() }
        pauseMessage = message
        // The person's own pause goes on whenever they say.
        if reason == .person { canResume = true }
        pausedAt = elapsedTime
        writer?.setAcceptingAudio(false)
        input?.stop()
        input = nil
        journal?.interruptions.append(CaptureInterruption(began: elapsedTime, reason: message, byPerson: reason == .person ? true : nil))
        journal?.state = .paused
        onChange?()
        // Finish the segment: what's recorded is now a complete file, even if the app is suspended
        // during the call and never comes back.
        if let writer {
            await writer.waitUntilWritten()
            await writer.closeSegment()
        }
        persistJournal()
    }

    private func rebuildAfterMediaServicesReset() async {
        guard state == .recording || isPaused else { return }
        let generation = UUID()
        inputGeneration = generation
        let wasRecording = state == .recording
        writer?.setAcceptingAudio(false)
        input?.stop()
        input = nil
        journal?.warnings.append("Audio services restarted during the recording; it continued in a new part.")
        if let writer {
            await writer.waitUntilWritten()
            guard inputGeneration == generation else { return }
            await writer.closeSegment()
        }
        guard inputGeneration == generation else { return }
        if wasRecording, state == .recording {
            do {
                try environment.session.activate()
                inputRoute = environment.session.currentInput
                try startInput()
            } catch {
                state = .paused(.inputFailed)
                pauseMessage = "The microphone stopped after audio services restarted."
                pausedAt = elapsedTime
                canResume = true
                journal?.interruptions.append(CaptureInterruption(began: elapsedTime, reason: pauseMessage))
            }
        }
        persistJournal()
        onChange?()
        if state == .paused(.inputFailed) { onNeedsResume?() }
    }

    private func inputEvent(_ event: AudioInputEvent) {
        switch event {
        case .restarted(let note):
            writer?.markDiscontinuity(note)
        case .failed(let reason):
            guard state == .recording else { return }
            Task {
                await pause(.inputFailed, message: reason)
                canResume = true
                onChange?()
                onNeedsResume?()
            }
        }
    }

    private func writerFailed(_ error: Error) {
        guard state == .recording || isPaused else { return }
        lastError = error.localizedDescription
        unexpectedStop = error
        journal?.warnings.append(error.localizedDescription)
        onStoppingByItself?()
        Task {
            let recording = await stop()
            onUnexpectedStop?(recording)
        }
    }

    // MARK: Plumbing

    private func makeWriter(in directory: URL) -> PhoneTrackWriter {
        PhoneTrackWriter(directory: directory, format: environment.format, clock: environment.clock,
                         realTime: environment.realTimeEncoding,
                         segmentOpened: { [weak self] in Task { @MainActor in self?.persistJournal() } },
                         failure: { [weak self] error in Task { @MainActor in self?.writerFailed(error) } })
    }

    private func startInput() throws {
        guard let writer else { throw PhoneRecorderError.notRecording }
        inputGeneration = UUID()
        let input = environment.makeInput()
        writer.setAcceptingAudio(true)
        listeningSince = environment.clock.hostTime()
        let tap = audioTap
        try input.start(onBuffer: { buffer, host in
                            // What an input hands over after it's told to stop (a pause) reaches nothing: not the
                            // file, and not captions.
                            guard writer.isAcceptingAudio else { return }
                            writer.append(buffer, hostTime: host)
                            tap?(buffer, host)
                        },
                        onEvent: { [weak self] event in Task { @MainActor in self?.inputEvent(event) } })
        self.input = input
    }

    private func checkStartCancelled() throws {
        if cancelStart { throw CancellationError() }
    }

    /// Undoes a start that failed. A folder with audio stays for recovery; an empty one goes.
    private func abandonStart() async {
        writer?.setAcceptingAudio(false)
        input?.stop()
        input = nil
        environment.session.deactivate()
        if let writer, writer.anchor != nil, var journal, let directory {
            await writer.closeSegment()
            sync(&journal)
            journal.state = .stopped
            try? journal.write(to: directory)
        } else if let directory {
            try? FileManager.default.removeItem(at: directory)
        }
        reset()
    }

    private func reset() {
        stopTicks()
        writer = nil
        input = nil
        journal = nil
        directory = nil
        captureID = nil
        recordingID = nil
        startedAt = nil
        canResume = false
        pauseMessage = nil
        pausedAt = nil
        level = .silent
        isMicrophoneSilent = false
        state = .idle
    }

    /// Copies the writer's segments and the first-sample anchor into the journal.
    private func sync(_ journal: inout PhoneCaptureJournal) {
        guard let writer else { return }
        journal.segments = writer.snapshot
        if journal.startedAt == nil, let anchor = writer.anchor {
            journal.startedAt = anchor.date
            journal.hostTimeSeconds = anchor.hostTime
            journal.continuousTimeSeconds = anchor.continuousTime
        }
    }

    private func persistJournal() {
        // Stopping, Stop writes the journal itself: a write queued now could land over the finished one.
        guard state != .stopping, var journal, let directory else { return }
        sync(&journal)
        self.journal = journal
        let snapshot = journal, health = journalHealth
        journalQueue.async { [weak self] in
            do {
                try snapshot.write(to: directory)
                health.failing = false
            } catch {
                guard !health.failing else { return }
                health.failing = true
                let message = error.localizedDescription
                Task { @MainActor in self?.journalWriteFailed(message) }
            }
        }
    }

    /// Flush and termination must finish after every queued snapshot, or an older one can overwrite this journal.
    private func writeJournalNow(_ journal: PhoneCaptureJournal, to directory: URL) {
        do { try journalQueue.sync { try journal.write(to: directory) } }
        catch { journalWriteFailed(error.localizedDescription) }
    }

    /// The recording's journal (its notes, bookmarks, and how to recover the audio) couldn't be
    /// written, usually because the iPhone is full. Said once, not every five seconds; the audio
    /// already written stays.
    private func journalWriteFailed(_ message: String) {
        let warning = "\(Self.journalWarning): \(message)"
        guard lastError != warning else { return }
        lastError = warning
        onChange?()
    }

    /// While recording: the meter reads every `meterInterval` (fifteen times a second while someone sees a meter, twice
    /// otherwise), and the journal is written every few seconds besides the writes a change makes. Each tick is a task
    /// on the main actor, stopped with the recording.
    private func startTicks() {
        stopTicks()
        ticks = [
            Self.repeating(every: { [weak self] in self?.meterInterval ?? Self.levelInterval }) { [weak self] in self?.updateLevels() != nil },
            Self.repeating(every: { Self.journalInterval }) { [weak self] in self?.persistJournal() != nil },
        ]
    }

    private func stopTicks() {
        for tick in ticks { tick.cancel() }
        ticks = []
    }

    /// Runs `tick` every `interval()` seconds until cancelled, or until it says the recorder is gone.
    private static func repeating(every interval: @escaping @MainActor () -> TimeInterval,
                                  _ tick: @escaping @MainActor () -> Bool) -> Task<Void, Never> {
        Task { @MainActor in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval()))
                guard !Task.isCancelled, tick() else { return }
            }
        }
    }

    /// Called by the meter's tick; internal so tests can sample without waiting on it.
    func updateLevels() {
        guard let writer else { return }
        if startedAt == nil, let anchor = writer.anchor {
            startedAt = anchor.date
            persistJournal()
            onChange?()
        }
        guard state == .recording else { return }
        let reading = writer.meter.read()
        if abs(reading.rms - level.rms) >= 0.5 || abs(reading.peak - level.peak) >= 0.5 { level = reading.level }
        if reading.rms >= AudioLevelMeter.audibleThreshold { lastHeardSpeechAt = Date() }
        let silent = HearingCheck.isNotHearing(reading, listeningSince: listeningSince, now: environment.clock.hostTime())
        if silent != isMicrophoneSilent { isMicrophoneSilent = silent }
        onLevel?(level)
    }
}

/// A recording whose capture Stop has ended (every part closed, the journal saying `stopping`) and that's still to be
/// joined: what Stop leaves while the iPhone is locked (`PhoneRecorder.waitingCapture`).
struct StoppedCapture: Equatable, Sendable {
    var directory: URL
    var journal: PhoneCaptureJournal

    var conversationID: UUID { journal.id }
    /// Where the recording ends, by its parts' counted frames.
    var duration: TimeInterval {
        journal.segments.map { $0.startOffset + Double($0.frameCount) / journal.sampleRate }.max() ?? 0
    }
}

/// Whether journal writes are failing; read and written only on the recorder's journal queue.
private final class JournalHealth: @unchecked Sendable {
    var failing = false
}
