import DaybookCore
import Foundation

/// What can be done to a conversation, in one order on both apps (docs/interface.md): share, add, reprocess,
/// history, filing, then the Trash. Each app draws these in its toolbar's More menu, a row's context menu, and (on
/// the iPhone) a row's swipe actions; none writes its own list. An action that doesn't apply now says why
/// (`unavailable`): a Mac's menu shows it dimmed, an iPhone's leaves it out, as each platform's guidelines ask. An
/// action only one app has is tagged with it (Show in Finder, Floating Notes, Take Photo).
public struct ConversationAction: Equatable, Identifiable, Sendable {
    public enum ID: Hashable, Sendable {
        // Share
        case copySummary
        /// A menu: the conversation as Markdown, its full data (on the iPhone), and its audio, each through the
        /// system's share sheet (the Mac's sharing picker).
        case share
        case shareMarkdown, shareJSON, shareAudio
        /// The Mac's menu: Markdown or Full Data (JSON), saved where the person chooses.
        case export
        case exportMarkdown, exportJSON
        // Add
        case showFloatingNotes
        case takePhoto
        case addPhotos
        /// The Mac's menu: From a File…, then each recorder's recordings.
        case addRecording
        /// From a File… on the Mac; Add Recording… on the iPhone, which has no recorders to list there.
        case addRecordingFromFile
        // Reprocess
        /// A menu of the modes that apply.
        case reprocess
        case process(ProcessingRequest.Mode)
        /// A row of Summarize Again's menu: one way to summarize now (`SummarizeAgainChoices`).
        case summarizeAgain(SummarizeAgainChoice)
        /// A row of Identify Speakers Again's menu: how many people spoke (`SpeakerAsk.count`; nil is Automatic).
        case identifySpeakers(ProcessingRequest.SpeakerAsk)
        // History
        case versionHistory
        // Filing
        case rename
        case moveToFolder
        case tags
        case moveTo(LibraryPlacement)
        case showInFinder
        /// Several selected: they become one conversation (`LibraryController.mergeConversations`).
        case merge
        /// A menu: the conversations it can be merged with.
        case mergeMenu
        /// Merge with ▸ a row: this conversation and that one, asked about as a selection of two is.
        case mergeWith(UUID)
        // The Trash
        case moveToTrash
        // A recording (Info › Audio)
        case play
        case adjustTiming
        case showOriginalTranscript
        case compressRecording
        case moveToNewConversation
        case removeRecording
    }

    public enum Role: Equatable, Sendable { case normal, destructive }

    /// Whether it can be done now; when it can't, why, in a few words.
    public enum Availability: Equatable, Sendable {
        case available
        case unavailable(String)
        public var isAvailable: Bool { self == .available }
    }

    public enum Platform: Hashable, Sendable { case mac, iPhone }

    public var id: ID
    public var title: String
    public var symbol: String
    public var role: Role = .normal
    public var availability: Availability = .available
    /// Where it appears; both apps unless it's one platform's own.
    public var platforms: Set<Platform> = [.mac, .iPhone]
    /// A menu's items.
    public var children: [ConversationAction] = []
    /// A menu's row that is the current choice (the model that wrote the summary), checked.
    public var isChosen = false

    public init(id: ID, title: String, symbol: String, role: Role = .normal, availability: Availability = .available,
                platforms: Set<Platform> = [.mac, .iPhone], children: [ConversationAction] = [], isChosen: Bool = false) {
        self.id = id; self.title = title; self.symbol = symbol; self.role = role; self.availability = availability
        self.platforms = platforms; self.children = children; self.isChosen = isChosen
    }

    public var isAvailable: Bool { availability.isAvailable }

    /// Show in Finder's symbol: Finder's own where the system has it (SF Symbols 7, macOS 26), and on macOS 15 an
    /// arrow out to another app. Every other action's symbol is on both apps' oldest systems.
    public static var showInFinderSymbol: String {
        if #available(macOS 26, iOS 26, *) { return finderSymbol }
        return finderFallbackSymbol
    }
    static let finderSymbol = "finder"
    static let finderFallbackSymbol = "arrow.up.forward.app"
}

/// The actions of one group, between dividers.
public struct ConversationActionGroup: Equatable, Identifiable, Sendable {
    public enum ID: String, CaseIterable, Sendable { case playback, share, add, reprocess, history, filing, trash }
    public var id: ID
    public var actions: [ConversationAction]
    public init(id: ID, actions: [ConversationAction]) { self.id = id; self.actions = actions }
}

/// Another conversation Merge with ▸ lists.
public struct MergeCandidate: Equatable, Sendable {
    public var id: UUID
    public var title: String
    public var date: Date
    public init(id: UUID, title: String, date: Date) { self.id = id; self.title = title; self.date = date }
}

public enum ConversationActions {
    /// Why `meeting` can't be merged now, when it can't: merging already, recording (as another device's sync says too), or
    /// what its `context` says (`Context.mergeBusy`). The one rule for Merge… and Merge with ▸.
    static func mergeBusy(_ meeting: Meeting, context: Context, merging: Set<UUID>) -> String? {
        if merging.contains(meeting.id) { return "Merging now" }
        return meeting.status == .recording ? "Recording now" : context.mergeBusy
    }

    /// The conversations Merge with ▸ lists for `meeting`: those of its day and the day before, earliest first, that Merge…
    /// would take now (`mergeBusy`, with `context` what the app knows of each) and that the Personal lock doesn't hide (`hidden`:
    /// the lock hides it, or the Focus leaves it out of the lists).
    public static func mergeCandidates(for meeting: Meeting, in meetings: [Meeting], calendar: Calendar = .current,
                                       context: (Meeting) -> Context = { _ in Context(platform: .mac) }, merging: Set<UUID> = [],
                                       hidden: (Meeting) -> Bool = { _ in false }) -> [MergeCandidate] {
        let day = calendar.startOfDay(for: meeting.date)
        guard let before = calendar.date(byAdding: .day, value: -1, to: day) else { return [] }
        return meetings.filter {
            $0.id != meeting.id && calendar.startOfDay(for: $0.date) >= before && calendar.startOfDay(for: $0.date) <= day
                && !hidden($0) && mergeBusy($0, context: context($0), merging: merging) == nil
        }
        .sorted { $0.date < $1.date }
        .map { MergeCandidate(id: $0.id, title: $0.title.trimmingCharacters(in: .whitespacesAndNewlines), date: $0.date) }
    }

    /// What the app knows besides the conversation.
    public struct Context: Equatable, Sendable {
        public var platform: ConversationAction.Platform
        /// This conversation is recording, starting, or saving here.
        public var isRecording: Bool
        /// This device is processing it now, or it's in this device's queue.
        public var isProcessingHere: Bool
        /// Its processing status: asked for or under way somewhere, Reprocess waits.
        public var status: ProcessingStatus?
        /// A camera is here to take a photo.
        public var canTakePhoto: Bool
        /// This device is recording, this conversation or another, so it plays nothing until it stops.
        public var isDeviceRecording: Bool
        /// Every way to summarize again now (`SummarizeAgainChoices`); with more than one, Summarize Again is a menu of them.
        public var summarizeChoices: [SummarizeAgainChoice]
        /// The conversations of its day and the day before, for Merge with ▸ (`ConversationActions.mergeCandidates`).
        public var mergeCandidates: [MergeCandidate]
        /// A merge of this conversation is running here (`LibraryController.mergingIDs`).
        public var isMerging: Bool
        /// The speaker model takes a number of speakers, so Identify Speakers Again asks how many people spoke.
        public var speakerCounts: Bool
        /// The Mac's conversation menus and Info › Audio. Compression runs one request at a time.
        public var compressingTrackID: UUID?
        public var compressionUnavailable: String?

        public init(platform: ConversationAction.Platform, isRecording: Bool = false, isProcessingHere: Bool = false,
                    status: ProcessingStatus? = nil, canTakePhoto: Bool = false, isDeviceRecording: Bool = false,
                    summarizeChoices: [SummarizeAgainChoice] = [], mergeCandidates: [MergeCandidate] = [], isMerging: Bool = false,
                    speakerCounts: Bool = false) {
            self.platform = platform; self.isRecording = isRecording; self.isProcessingHere = isProcessingHere
            self.status = status; self.canTakePhoto = canTakePhoto; self.isDeviceRecording = isDeviceRecording
            self.summarizeChoices = summarizeChoices; self.mergeCandidates = mergeCandidates; self.isMerging = isMerging
            self.speakerCounts = speakerCounts
        }

        /// Why it can't change now, when it can't.
        var busy: String? {
            if isRecording { return "Recording now" }
            if isProcessingHere { return "Processing now" }
            return nil
        }

        /// Why a recording can't come out of the conversation now, when it can't: besides `busy`, its processing is
        /// asked for or under way on another device, which would write to the recording as it leaves. One that waits
        /// here for the person (paused) or for models can: nothing works on it until then.
        var recordingBusy: String? {
            if let busy { return busy }
            switch status {
            case .processing?: return "Processing now"
            case .requested(.device)?, .requested(.queued)?: return "Waiting to process"
            default: return nil
            }
        }

        /// Why it can't be merged now, when it can't: what keeps a recording in it (`recordingBusy`), or a recording made
        /// alongside it that hasn't arrived yet, which would land on a timeline the merge moved.
        public var mergeBusy: String? {
            if isMerging { return "Merging now" }
            if let busy = recordingBusy { return busy }
            if case .awaitingRecordings? = status { return "Waiting for a recording" }
            return nil
        }
    }

    /// The conversation's actions, grouped in order, with what this platform doesn't show left out.
    public static func actions(for meeting: Meeting, context: Context) -> [ConversationActionGroup] {
        let mac = context.platform == .mac
        let locked: ConversationAction.Availability = context.busy.map { .unavailable($0) } ?? .available
        let share: [ConversationAction] = [
            ConversationAction(id: .copySummary, title: "Copy Summary", symbol: "doc.on.doc",
                               availability: meeting.summary == nil ? .unavailable("No summary yet") : .available),
            Self.share(meeting, mac: mac),
            // The Mac also saves a file where the person chooses.
            ConversationAction(id: .export, title: "Export", symbol: "square.and.arrow.down.on.square", platforms: [.mac], children: [
                ConversationAction(id: .exportMarkdown, title: "Markdown…", symbol: "doc.richtext", platforms: [.mac]),
                ConversationAction(id: .exportJSON, title: "Full Data (JSON)…", symbol: "curlybraces", platforms: [.mac]),
            ]),
        ]

        let add: [ConversationAction] = [
            ConversationAction(id: .showFloatingNotes, title: "Show Floating Notes", symbol: "note.text", platforms: [.mac]),
            ConversationAction(id: .takePhoto, title: "Take Photo", symbol: "camera",
                               availability: context.canTakePhoto ? .available : .unavailable("No camera"), platforms: [.iPhone]),
            ConversationAction(id: .addPhotos, title: "Add Photos…", symbol: "photo.badge.plus"),
            // The Mac lists each recorder's recordings beside a file; the iPhone opens Files.
            ConversationAction(id: .addRecording, title: "Add Recording", symbol: "waveform.badge.plus", availability: locked, platforms: [.mac],
                               children: [ConversationAction(id: .addRecordingFromFile, title: "From a File…", symbol: "doc", platforms: [.mac])]),
            ConversationAction(id: .addRecordingFromFile, title: "Add Recording…", symbol: "waveform.badge.plus", availability: locked,
                               platforms: [.iPhone]),
        ]

        let history = [ConversationAction(id: .versionHistory, title: "Version History…", symbol: "clock.arrow.circlepath",
                                          availability: meeting.revisions.isEmpty ? .unavailable("No changes yet") : .available)]

        let personal = meeting.effectivePlacement == .personal
        var filing: [ConversationAction] = []
        if mac { filing.append(ConversationAction(id: .rename, title: "Rename", symbol: "pencil", platforms: [.mac])) }
        filing += [
            // A Mac's menu lists the folders; an iPhone's opens a sheet.
            ConversationAction(id: .moveToFolder, title: mac ? "Move to Folder" : "Move to Folder…", symbol: "folder"),
            ConversationAction(id: .tags, title: "Tags…", symbol: "tag"),
            mergeWith(meeting, context),
            placement(personal),
            ConversationAction(id: .showInFinder, title: "Show in Finder", symbol: ConversationAction.showInFinderSymbol, platforms: [.mac]),
        ]

        let trash = [ConversationAction(id: .moveToTrash, title: "Move to Trash…", symbol: "trash", role: .destructive, availability: locked)]

        let groups = [ConversationActionGroup(id: .share, actions: share),
                      ConversationActionGroup(id: .add, actions: add),
                      ConversationActionGroup(id: .reprocess, actions: [reprocess(meeting, context: context), compressAudio(meeting, context: context)]),
                      ConversationActionGroup(id: .history, actions: history),
                      ConversationActionGroup(id: .filing, actions: filing),
                      ConversationActionGroup(id: .trash, actions: trash)]
        return groups.compactMap { only($0, on: context.platform) }
    }

    /// Share ▸ the conversation as Markdown, its full data (on the iPhone, which has no Export), and its audio. Each
    /// opens the system's share sheet, on the Mac a picker of where to send it, so there it ends in an ellipsis.
    static func share(_ meeting: Meeting, mac: Bool) -> ConversationAction {
        let more = mac ? "…" : ""
        return ConversationAction(id: .share, title: "Share", symbol: "square.and.arrow.up", children: [
            ConversationAction(id: .shareMarkdown, title: "Markdown" + more, symbol: "doc.richtext"),
            ConversationAction(id: .shareJSON, title: "Full Data (JSON)", symbol: "curlybraces", platforms: [.iPhone]),
            ConversationAction(id: .shareAudio, title: "Audio" + more, symbol: "waveform",
                               availability: meeting.primaryRecording == nil ? .unavailable("No recording yet") : .available),
        ])
    }

    /// Reprocess ▸ with the modes that apply: Transcribe (audio without a transcript), Summarize Again, Identify
    /// Speakers Again, and Transcribe Everything Again. It runs wherever the work goes (this device, a Mac, the
    /// cloud for a summary), so its glyph says "again", not where.
    static func reprocess(_ meeting: Meeting, context: Context) -> ConversationAction {
        // Notes alone can be summarized again, so Reprocess is there for them; the modes that need a recording say so.
        var availability: ConversationAction.Availability = .available
        let recorded = !meeting.presentTracks.isEmpty
        if !recorded && !meeting.hasSummarizableContent { availability = .unavailable("No recording yet") }
        else if let busy = context.busy { availability = .unavailable(busy) }
        else if context.status?.isPending == true { availability = .unavailable("Already asked for") }
        var modes: [ConversationAction] = []
        if meeting.hasUntranscribedAudio {
            modes.append(ConversationAction(id: .process(.newAudio), title: ProcessingWords.title(.newAudio), symbol: "waveform"))
        }
        let summarizable: ConversationAction.Availability = meeting.hasSummarizableContent ? .available : .unavailable("No transcript yet")
        // With more than one way to summarize, Summarize Again is a menu of them, the same wherever Reprocess is.
        let choices = context.summarizeChoices.map { choice in
            ConversationAction(id: .summarizeAgain(choice), title: choice.title, symbol: choice.symbol ?? "", availability: summarizable,
                               isChosen: choice.wrote(meeting.summary))
        }
        modes += [
            ConversationAction(id: .process(.summaryOnly), title: ProcessingWords.title(.summaryOnly), symbol: "text.alignleft",
                               availability: summarizable, children: choices.count > 1 ? choices : []),
            ConversationAction(id: .process(.speakerRefresh), title: ProcessingWords.title(.speakerRefresh), symbol: "person.2",
                               availability: !recorded ? .unavailable("No recording yet")
                                   : meeting.transcripts.isEmpty ? .unavailable("Not transcribed yet") : .available,
                               children: context.speakerCounts ? speakerCounts : []),
            ConversationAction(id: .process(.fullRetranscription), title: ProcessingWords.title(.fullRetranscription), symbol: "arrow.clockwise",
                               availability: recorded ? .available : .unavailable("No recording yet")),
        ]
        return ConversationAction(id: .reprocess, title: "Reprocess", symbol: "arrow.triangle.2.circlepath", availability: availability, children: modes)
    }

    /// Identify Speakers Again ▸ how many people spoke: Automatic, then 2 to 8 (what Settings › Models › Speakers offers).
    static let speakerCounts: [ConversationAction] = ([nil] + (2...8).map { Optional($0) }).map { count in
        ConversationAction(id: .identifySpeakers(.init(count: count)), title: ProcessingWords.speakerCount(count), symbol: "")
    }

    /// Merge with ▸ the conversations of its day and the day before; each asks the question a selection's Merge… does.
    static func mergeWith(_ meeting: Meeting, _ context: Context) -> ConversationAction {
        let availability: ConversationAction.Availability = mergeBusy(meeting, context: context, merging: []).map { .unavailable($0) }
            ?? (context.mergeCandidates.isEmpty ? .unavailable("No other conversations that day") : .available)
        let children = context.mergeCandidates.map {
            // The day and time tell two of the same name apart.
            ConversationAction(id: .mergeWith($0.id), title: "\($0.title.isEmpty ? LibraryWords.untitled : $0.title) · "
                               + $0.date.formatted(.dateTime.weekday(.abbreviated).day().month(.abbreviated).hour().minute()),
                               symbol: "arrow.triangle.merge")
        }
        return ConversationAction(id: .mergeMenu, title: "Merge with", symbol: "arrow.triangle.merge", availability: availability, children: children)
    }

    /// Move to Work, or Move to Personal for one that isn't there yet.
    static func placement(_ personal: Bool) -> ConversationAction {
        ConversationAction(id: .moveTo(personal ? .work : .personal), title: personal ? "Move to Work" : "Move to Personal",
                           symbol: personal ? "briefcase" : "house")
    }

    /// Several conversations selected: filing, merging, compressing their audio, summarizing those with something to summarize again, and
    /// the Trash. `each` is what the app knows about each one (recording, processing): Merge… waits while any of them is
    /// busy (`Context.mergeBusy`), recording as another device's sync says (`Meeting.status`), or in a merge that's running
    /// (`merging`, `LibraryController.mergingIDs`).
    public static func batch(_ ids: [UUID], in meetings: [Meeting], context: Context, each: ((Meeting) -> Context)? = nil,
                             merging: Set<UUID> = []) -> [ConversationActionGroup] {
        let selection = Set(ids)
        let selected = meetings.filter { selection.contains($0.id) }
        guard !selected.isEmpty else { return [] }
        if selected.count == 1, let meeting = selected.first { return actions(for: meeting, context: each?(meeting) ?? context) }
        let mac = context.platform == .mac
        let personal = selected.allSatisfy { $0.effectivePlacement == .personal }
        let summarizable = selected.contains { $0.hasSummarizableContent }
        let mergeBusy = context.busy ?? selected.lazy.compactMap { Self.mergeBusy($0, context: each?($0) ?? context, merging: merging) }.first
        var processing = [ConversationAction(id: .process(.summaryOnly), title: ProcessingWords.title(.summaryOnly), symbol: "text.alignleft",
                                             availability: context.busy.map { .unavailable($0) } ?? (summarizable ? .available : .unavailable("No transcript yet")))]
        if mac {
            let choices = selected.lazy.map { compressAudio($0, context: each?($0) ?? context) }
            if let command = choices.first(where: \.isAvailable) ?? choices.first { processing.append(command) }
        }
        let groups = [
            ConversationActionGroup(id: .reprocess, actions: processing),
            ConversationActionGroup(id: .filing, actions: [
                ConversationAction(id: .moveToFolder, title: mac ? "Move to Folder" : "Move to Folder…", symbol: "folder"),
                ConversationAction(id: .tags, title: "Tags…", symbol: "tag"),
                placement(personal),
                // It asks first: it can't be undone.
                ConversationAction(id: .merge, title: "Merge…", symbol: "arrow.triangle.merge",
                                   availability: mergeBusy.map { .unavailable($0) } ?? .available),
            ]),
            ConversationActionGroup(id: .trash, actions: [
                ConversationAction(id: .moveToTrash, title: "Move \(selected.count) to Trash…", symbol: "trash", role: .destructive,
                                   availability: context.busy.map { .unavailable($0) } ?? .available),
            ]),
        ]
        return groups.compactMap { only($0, on: context.platform) }
    }

    /// More, the row menu and Conversation on the Mac. The inspector already knows the format.
    /// A conversation command checks every selected file off the main actor when it runs.
    public static func compressAudio(_ meeting: Meeting, context: Context) -> ConversationAction {
        let tracks = meeting.presentTracks
        let title = context.compressingTrackID != nil ? "Compressing…" : "Compress Audio…"
        let availability: ConversationAction.Availability
        if tracks.isEmpty { availability = .unavailable("No recording yet") }
        else if tracks.allSatisfy(\.isCompressed) { availability = .unavailable("Already compressed") }
        else { availability = compressionAvailability(meeting, context) }
        return ConversationAction(id: .compressRecording, title: title, symbol: "arrow.down.right.and.arrow.up.left",
                                  availability: availability, platforms: [.mac])
    }

    private static func compressionAvailability(_ meeting: Meeting, _ context: Context) -> ConversationAction.Availability {
        if let reason = context.recordingBusy ?? context.compressionUnavailable { return .unavailable(reason) }
        if context.compressingTrackID != nil { return .unavailable("Compressing now") }
        if context.isDeviceRecording { return .unavailable("Recording now") }
        if context.isMerging { return .unavailable("Merging now") }
        if context.status != .done || meeting.status != .ready { return .unavailable("Finish processing first") }
        return .available
    }

    /// One recording's actions (the inspector's Audio, the iPhone's Info › Audio): play it, its timing and original
    /// transcript, compress it on a Mac, move it into a conversation of its own, and remove it.
    public static func track(_ track: RecordingTrack, in meeting: Meeting, context: Context,
                             storage: RecordingCompressionEligibility.Storage? = nil) -> [ConversationActionGroup] {
        // The only recording still in the conversation, counting the copies that share its audio as one: it's moved and
        // removed with them, and its timing is theirs.
        let present = meeting.presentTracks
        let only = Set(present.map { Set(meeting.recordingGroup(of: $0.id).map(\.id)) }).count < 2
        let compressing = context.compressingTrackID == track.id
        let locked = context.recordingBusy ?? (compressing ? "Compressing now" : nil)
        var compression = compressionAvailability(meeting, context)
        if track.isCompressed || storage == .lossy { compression = .unavailable("Already compressed") }
        else if compression.isAvailable, storage == nil { compression = .unavailable("Checking the recording…") }
        else if compression.isAvailable, storage != .lossless { compression = .unavailable("Unsupported audio format") }
        let groups = [
            ConversationActionGroup(id: .playback, actions: [
                ConversationAction(id: .play, title: "Play", symbol: "play.fill",
                                   availability: context.isRecording || context.isDeviceRecording ? .unavailable("Recording now")
                                    : compressing ? .unavailable("Compressing now") : .available),
            ]),
            ConversationActionGroup(id: .history, actions: [
                ConversationAction(id: .adjustTiming, title: "Adjust Timing…", symbol: "slider.horizontal.below.rectangle",
                                   availability: only ? .unavailable("The only recording") : .available),
                ConversationAction(id: .showOriginalTranscript, title: "Show Original Transcript…", symbol: "text.quote",
                                   availability: meeting.transcripts.contains { $0.trackID == track.id } ? .available : .unavailable("Not transcribed yet")),
                ConversationAction(id: .compressRecording, title: compressing ? "Compressing…" : "Compress Now…",
                                   symbol: "arrow.down.right.and.arrow.up.left", availability: compression, platforms: [.mac]),
            ]),
            ConversationActionGroup(id: .filing, actions: [
                ConversationAction(id: .moveToNewConversation, title: "Move to New Conversation", symbol: "rectangle.portrait.and.arrow.right",
                                   availability: locked.map { .unavailable($0) } ?? (only ? .unavailable("The only recording") : .available)),
                ConversationAction(id: .showInFinder, title: "Show in Finder", symbol: ConversationAction.showInFinderSymbol, platforms: [.mac]),
            ]),
            ConversationActionGroup(id: .trash, actions: [
                ConversationAction(id: .removeRecording, title: "Remove Recording…", symbol: "trash", role: .destructive,
                                   availability: locked.map { .unavailable($0) } ?? .available),
            ]),
        ]
        return groups.compactMap { Self.only($0, on: context.platform) }
    }

    /// The group as `platform` shows it: its own actions only, and none of its menus left empty.
    static func only(_ group: ConversationActionGroup, on platform: ConversationAction.Platform) -> ConversationActionGroup? {
        func keep(_ action: ConversationAction) -> ConversationAction? {
            guard action.platforms.contains(platform) else { return nil }
            var action = action
            action.children = action.children.compactMap(keep)
            return action
        }
        let actions = group.actions.compactMap(keep)
        return actions.isEmpty ? nil : ConversationActionGroup(id: group.id, actions: actions)
    }
}
