import AppKit
import DaybookCaptions
import DaybookCore
import DaybookDesign
import DaybookKit
import DaybookUI
import SwiftUI
import UniformTypeIdentifiers

/// The list column: conversations in the selected place, the Trash, or search results.
struct ConversationList: View {
    @Bindable var state: AppState
    @State private var isDropTargeted = false
    @State private var tagging: ConversationIDs?
    /// Matches in saved live captions, which the results list and the subtitle's count share.
    @State private var captionHits: [LibraryCaptionSearch.Hit] = []
    /// The column is wide enough for two lines of gist (`ConversationRowView.twoLineGistWidth`).
    @State private var isWide = false
    @Environment(\.undoManager) private var undoManager

    private var selection: Binding<Set<UUID>> {
        Binding(get: {
            !state.window.selection.isEmpty ? state.window.selection : Set(state.window.openID.map { [$0] } ?? [])
        }, set: { ids in
            if ids.count > 1 { state.window.selection = ids }
            else { state.window.selection = []; state.window.openID = ids.first }
        })
    }

    var body: some View {
        Group {
            if state.window.isSearching { SearchResults(state: state, captionHits: $captionHits) }
            else if state.window.place.isTrash { MacTrashList(state: state) }
            else { browsing }
        }
        .navigationTitle(title)
        // The subtitle follows the queue and a download's percent without redrawing the list.
        .modifier(ListSubtitle { MacListSubtitle.countdown(state) } text: {
            MacListSubtitle.text(state, results: state.searchHits.count + captionHits.count, at: $0)
        })
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                SyncAttention(state: state)
                LibraryNotice(state: state)
            }
        }
        .overlay { if isDropTargeted { DropOutline(label: "Import Audio") } }
        .dropDestination(for: URL.self) { urls, _ in importAudio(urls) } isTargeted: { isDropTargeted = $0 }
        .onDeleteCommand { if !state.window.place.isTrash { state.window.confirmingTrash = Array(selection.wrappedValue) } }
        .sheet(item: $tagging) { request in
            ConversationTagsChooser(library: state.library, ids: request.ids) { tagging = nil }
        }
    }

    // MARK: Browsing

    private var browsing: some View {
        let meetings = state.visibleMeetings
        let selected = selection.wrappedValue
        return ScrollViewReader { proxy in
        List(selection: selection) {
            ForEach(DateGroup.groups(for: meetings)) { group in
                Section(group.title) {
                    ForEach(group.meetings) { meeting in
                        // Each row draws in a view of its own, and only the row being processed reads the job's progress
                        // (`processingStatus(for:)`): a progress report, or a summary's countdown, redraws that row alone.
                        ActivityReader {
                            ConversationRowView(meeting: meeting, status: MacRowStatus.make(state, meeting),
                                                timeLabel: RowDate.format(meeting.date, group: group.title),
                                                isSelected: selected.contains(meeting.id))
                        }
                        .tag(meeting.id)
                        .id(meeting.id)
                        .modifier(RowDrag(meeting: meeting, hidden: state.personalLock.hides(meeting)))
                        .listRowSeparator(.hidden)
                    }
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.inset)
        .softTopScrollEdge()
        // A wide column gives its rows two lines of gist, as Mail's two-line preview.
        .onGeometryChange(for: Bool.self) { $0.size.width >= ConversationRowView.twoLineGistWidth } action: { isWide = $0 }
        .environment(\.conversationListIsWide, isWide)
        // ⌘C copies the selection: inside Daybook the conversations, elsewhere their Markdown or their words.
        .copyable(state.meetings.filter { selection.wrappedValue.contains($0.id) && !state.personalLock.hides($0) }.map(ConversationTransfer.init))
        .daybookMotion(state.isReady ? DaybookMotion.state : .linear(duration: 0), value: meetings.map(\.id))
        .contextMenu(forSelectionType: UUID.self) { ids in
            RowMenu(state: state, ids: Array(ids), undoManager: undoManager) { tagging = ConversationIDs(ids: $0) }
        } primaryAction: { ids in
            if let id = ids.first { state.window.openID = id; state.focusTitle(id) }
        }
        // A conversation opened from elsewhere (Floating Notes, a notification, a search) comes into view; one already
        // in view doesn't move.
        // (A beat after the rows are laid out, so one far down the list is there to scroll to.)
        .task(id: state.window.openID) {
            guard let id = state.window.openID else { return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            withAnimation(DaybookMotion.scroll) { proxy.scrollTo(id) }
            // Rows below weren't measured yet, so the first scroll can fall short; again once they are.
            try? await Task.sleep(for: .milliseconds(450))
            guard !Task.isCancelled else { return }
            withAnimation(DaybookMotion.scroll) { proxy.scrollTo(id) }
        }
        .overlay {
            if meetings.isEmpty && state.isReady,
               let words = LibraryWords.emptyPlace(state.window.place, libraryIsEmpty: state.meetings.isEmpty, platform: .mac) {
                LibraryEmptyPlaceView(words, quiet: state.meetings.isEmpty)
            }
        }
        }
    }

    // MARK: Title and status

    private var title: String {
        switch state.window.place {
        case .section(let section): return section.rawValue
        case .folder(let id): return state.folders.first { $0.id == id }?.name ?? "Folder"
        case .device(let id): return state.devices.session(id)?.device.name ?? "Device"
        case .trash: return LibraryWords.trash
        }
    }

    private func importAudio(_ urls: [URL]) -> Bool {
        let audio = AppState.droppedRecordings(urls)
        guard !audio.isEmpty else { return false }
        Task { await state.importRecordings(audio) }
        return true
    }
}

/// Conversations an action is about, for a sheet.
struct ConversationIDs: Identifiable {
    let ids: [UUID]
    var id: [UUID] { ids }
}

/// What a row says on this Mac (`ConversationStatusPresentation.row`): its own recording, where its summary runs,
/// this Mac's queue, and what the library says; and the mint waveform while it plays.
@MainActor
enum MacRowStatus {
    static func make(_ state: AppState, _ meeting: Meeting, now: Date = Date()) -> ConversationRowStatus? {
        let inputs = ConversationStatusPresentation.Inputs(
            words: .mac(id: state.library.thisDevice.id), local: .mac(models: state.processor.queue.awaitingModels.contains(meeting.id) ? state.modelDownloadState : nil),
            isRecording: state.recordingID == meeting.id,
            placement: .init(planner: state.placements[meeting.id]),
            queuedMode: state.processor.queue.jobs.first { $0.meetingID == meeting.id }?.mode,
            isPlaying: state.playback.meetingID == meeting.id && state.playback.isPlaying)
        return ConversationStatusPresentation.row(state.processingStatus(for: meeting), meeting: meeting, inputs: inputs, now: now)
    }
}

/// What the list's subtitle says on this Mac. Only a search, a recording, and work happening give it words (a
/// selection's count is on the page): a search's count, the recording, then this Mac's queue in the words Floating
/// Notes' home uses for it, without the figure the running row shows (`QueueStatusWords.subtitle`): "Transcribing · 1
/// waiting", "Summarizing in 12 s", the step named as the page names it. Nothing in the Trash, where nothing works.
@MainActor
enum MacListSubtitle {
    static func text(_ state: AppState, results: Int, at now: Date = Date()) -> String {
        if state.window.isSearching { return results == 1 ? "1 result" : "\(results) results" }
        if state.window.place.isTrash { return "" }
        if state.isStoppingRecording { return "Saving recording…" }
        if state.isRecording { return "Recording" }
        return QueueStatusWords.subtitle(queue(state), now: now) ?? ""
    }

    /// When the running conversation's summary starts, while it counts down.
    static func countdown(_ state: AppState) -> Date? {
        state.processor.queue.runningID.flatMap { state.placements[$0]?.deadline }
    }

    /// This Mac's queue as the shared words take it, as Floating Notes' home reads it: the step the page and the
    /// claim say (`AppState.runningStage`), where the summary runs, what waits, and a download.
    static func queue(_ state: AppState) -> QueueStatusWords.Queue {
        var queue = QueueStatusWords.Queue(waiting: state.processor.queue.jobs.count)
        if let id = state.processor.queue.runningID, state.meetings.contains(where: { $0.id == id }) {
            queue.running = state.runningStage
            switch state.placements[id]?.phase {
            case .countingDown(let place, let until)?:
                queue.countdown = until
                if case .cloud(let model) = place { queue.countdownCloudModel = model.name }
            case .started(.cloud(let model))?: queue.cloudModel = model.name
            default: break
            }
        }
        queue.models = state.modelDownloadState
        return queue
    }
}

/// The list's subtitle, redrawn by what `text` reads (the queue, a download's percent) on its own, and while the
/// running summary counts down, once a second on the countdown's own phase (`.countdown(to:)`), as its row ticks, so
/// the two never say different seconds.
private struct ListSubtitle: ViewModifier {
    let countdown: () -> Date?
    let text: (Date) -> String

    func body(content: Content) -> some View {
        let schedule: PeriodicTimelineSchedule = countdown().map { .countdown(to: $0) } ?? .periodic(from: .now, by: 3_600)
        TimelineView(schedule) { context in
            content.navigationSubtitle(text(context.date))
        }
    }
}

// MARK: - Dragging

/// A row travels as its conversation (`ConversationTransfer`): onto a place in the sidebar, or out of Daybook as
/// its Markdown. Each row is a drag source of its own, the path List rows have always taken; a place the row is
/// dropped on files the whole selection when the row is part of it (`ConversationDrop`).
private struct RowDrag: ViewModifier {
    let meeting: Meeting
    /// The Personal lock hides it: it stays where it is until it's unlocked, since a drag carries its words out.
    let hidden: Bool

    func body(content: Content) -> some View {
        if hidden { content } else { content.draggable(ConversationTransfer(meeting)) }
    }
}

/// What a drop on a sidebar place files.
enum ConversationDrop {
    /// The conversations dropped; and when one of them is part of a selection of several, the whole selection, as
    /// Finder takes every selected file along. In the library's order.
    static func filed(_ dropped: [UUID], selection: Set<UUID>, in meetings: [Meeting]) -> [UUID] {
        let carried = selection.count > 1 && dropped.contains(where: selection.contains) ? selection.union(dropped) : Set(dropped)
        return meetings.map(\.id).filter(carried.contains)
    }
}

// MARK: - Search

/// Search results: the library's matches, then matches in saved live captions the text search didn't find.
private struct SearchResults: View {
    @Bindable var state: AppState
    @Binding var captionHits: [LibraryCaptionSearch.Hit]

    private struct CaptionQuery: Equatable {
        var text: String
        var tokens: [SearchToken]
        var scope: SearchScope
        var revision: Int
    }

    var body: some View {
        let hits = state.searchHits
        let byID = Dictionary(state.meetings.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        List(selection: Binding(get: { state.window.openID }, set: { id in MacSearch.open(id, hits: hits, captionHits: captionHits, state: state) })) {
            SearchScopePicker(scope: Bindable(state.window).searchScope, folder: viewedFolder)
            .controlSize(.small)
            .frame(maxWidth: .infinity)
            .padding(.bottom, DaybookSpacing.s3)
            .selectionDisabled()
            .listRowSeparator(.hidden)
            // The control's edges line up with the result rows' highlight.
            .listRowInsets(EdgeInsets())
            .padding(.horizontal, -6.5)
            if let question = askRowQuestion {
                AskRowView(question: question, isOpen: state.ask.question == question) { state.ask.ask(question) }
                    .selectionDisabled()
                    .listRowSeparator(.hidden)
            }
            ForEach(hits) { hit in
                if let meeting = byID[hit.meetingID] {
                    SearchResultRowView(meeting: meeting, hit: hit).tag(hit.meetingID).listRowSeparator(.hidden)
                }
            }
            ForEach(captionHits.filter { state.personalLock.lists($0.meeting) }) { hit in
                CaptionHitRowView(meeting: hit.meeting, segment: hit.segment, query: state.window.searchText)
                    .tag(hit.meeting.id)
                    .listRowSeparator(.hidden)
            }
        }
        .listStyle(.inset)
        .softTopScrollEdge()
        .overlay { if hits.isEmpty && captionHits.isEmpty && askRowQuestion == nil { ContentUnavailableView.search(text: state.window.searchText) } }
        .task(id: CaptionQuery(text: state.window.searchText, tokens: state.window.searchTokens, scope: state.window.searchScope, revision: state.libraryRevision)) {
            // The conversations the search could list (its scope and tokens), less those the text search found.
            let scoped = Set(LibrarySearch.hits(in: state.meetings, text: "", tokens: state.window.searchTokens, scope: state.window.searchScope,
                                                 people: state.library.searchPeople).map(\.meetingID))
            let found = await LibraryCaptionSearch.hits(in: state.meetings.filter { scoped.contains($0.id) }, query: state.window.searchText,
                                                        excluding: Set(hits.map(\.meetingID)), libraryRoot: state.library.rootURL)
            guard !Task.isCancelled else { return }
            captionHits = found
        }
    }

    /// The question the first row asks: the typed text when it reads as a question, else the one that is open.
    private var askRowQuestion: String? {
        let typed = state.window.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return AskQuestion.readsAsQuestion(typed) ? typed : state.ask.question
    }

    /// The folder being viewed, which the scopes offer too.
    private var viewedFolder: LibraryFolder? {
        guard case .folder(let id) = state.window.place else { return nil }
        return state.folders.first { $0.id == id }
    }
}

/// Where a search result opens its conversation's page on this Mac.
@MainActor
enum MacSearch {
    /// Opens a result at what it found: a transcript passage, or a saved live caption, on the transcript's page, where
    /// both read until a newer transcript replaces the captions (`SavedCaptions`, as on the iPhone); a note at Your
    /// notes on the summary page (`LibraryWindowModel.showOnSummary`); the page's top for a title or a summary.
    static func open(_ id: UUID?, hits: [SearchHit], captionHits: [LibraryCaptionSearch.Hit], state: AppState) {
        state.ask.leavePage()
        state.window.selection = []
        state.window.openID = id
        if let caption = captionHits.first(where: { $0.meeting.id == id }) {
            state.window.turnPage(to: .transcript)
            state.window.pageScrollTarget = caption.segment.id
            return
        }
        guard let id, let hit = hits.first(where: { $0.meetingID == id }) else { return }
        if hit.field == .transcript, let segment = hit.segmentID {
            state.window.turnPage(to: .transcript)
            state.window.pageScrollTarget = segment
        } else {
            state.window.turnPage(to: .summary)
            state.window.pageScrollTarget = nil
            if hit.field == .notes { state.window.showOnSummary(SummaryBlockID.notes, in: id) }
        }
    }
}

// MARK: - The Trash

/// The Trash: what was moved there, newest first, each with Restore; the page beside it shows the one selected,
/// read only (`TrashDetail`).
private struct MacTrashList: View {
    @Bindable var state: AppState
    @State private var trashed: [Meeting] = []
    @State private var loaded = false
    /// What a Delete Now or Empty Trash is asking about: the conversations it will delete when confirmed.
    @State private var deleting: TrashDeleteRequest?

    var body: some View {
        let groups = DateGroup.groups(for: trashed)
        List(selection: Bindable(state.window).openID) {
            ForEach(groups) { group in
                Section {
                    ForEach(group.meetings) { meeting in
                        TrashRowView(meeting: meeting, restore: { MacTrash.restore([meeting.id], state: state) },
                                     timeLabel: RowDate.format(meeting.date, group: group.title), restoresOnDemand: true,
                                     isSelected: state.window.openID == meeting.id)
                            .tag(meeting.id)
                            .listRowSeparator(.hidden)
                    }
                } header: {
                    // Empty Trash… at the end of the list's first header, where it belongs to the list.
                    HStack {
                        Text(group.title)
                        if group.id == groups.first?.id {
                            Spacer()
                            Button(LibraryWords.emptyTrash) { ask(.all(trashed)) }
                                .buttonStyle(.daybookLink)
                        }
                    }
                }
                .listSectionSeparator(.hidden)
            }
        }
        .listStyle(.inset)
        .softTopScrollEdge()
        .contextMenu(forSelectionType: UUID.self) { ids in
            if !ids.isEmpty {
                Button { MacTrash.restore(Array(ids), state: state) } label: {
                    Label(TrashWords.restore, systemImage: TrashWords.restoreSymbol)
                }
                Button(LibraryWords.deleteNow, role: .destructive) { ask(.some(ids, in: trashed)) }
                Divider()
            }
            Button(LibraryWords.emptyTrash, role: .destructive) { ask(.all(trashed)) }
                .disabled(trashed.isEmpty)
        }
        .alert(deleting?.title(hidden: { state.personalLock.hides($0) }) ?? "", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
               presenting: deleting) { request in
            Button("Delete", role: .destructive) { Task { await state.deleteFromTrash(request.ids) } }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text(LibraryWords.deleteNowMessage)
        }
        // ⌘⌫ puts the selected one back, as Put Back does in Finder's Trash.
        .onKeyPress(.delete, phases: .down) { press in
            guard press.modifiers.contains(.command), let id = state.window.openID, trashed.contains(where: { $0.id == id }) else { return .ignored }
            MacTrash.restore([id], state: state)
            return .handled
        }
        .overlay {
            if loaded && trashed.isEmpty, let words = LibraryWords.emptyPlace(.trash, libraryIsEmpty: state.meetings.isEmpty, platform: .mac) {
                LibraryEmptyPlaceView(words)
            }
        }
        // Moving to the Trash and restoring change the library's conversations, so its revision.
        .task(id: state.libraryRevision) {
            let read = await state.library.trashedMeetings()
            guard !Task.isCancelled, MacTrash.adopt(read, state: state) else { return }
            trashed = read
            loaded = true
        }
    }

    /// Asks Delete Now's or Empty Trash's question, once the Personal lock hides none of what it would delete: a hidden
    /// one asks to unlock first.
    private func ask(_ request: TrashDeleteRequest) {
        guard !request.meetings.isEmpty else { return }
        Task {
            guard await state.personalLock.unlock(toActOn: request.meetings) else { return }
            deleting = request
        }
    }
}

/// The conversations a Delete Now or an Empty Trash will delete: the ones in the Trash when it was asked (so one put
/// back, or moved in, since isn't touched), and their titles for the question.
private struct TrashDeleteRequest: Identifiable {
    let meetings: [Meeting]
    let isEmptying: Bool
    var id: [UUID] { ids }
    var ids: [UUID] { meetings.map(\.id) }

    static func some(_ ids: Set<UUID>, in trashed: [Meeting]) -> TrashDeleteRequest {
        TrashDeleteRequest(meetings: trashed.filter { ids.contains($0.id) }, isEmptying: false)
    }

    static func all(_ trashed: [Meeting]) -> TrashDeleteRequest { TrashDeleteRequest(meetings: trashed, isEmptying: true) }

    func title(hidden: (Meeting) -> Bool) -> String {
        isEmptying ? LibraryWords.emptyTrashTitle(count: meetings.count) : LibraryWords.deleteNowTitle(meetings, hidden: hidden)
    }
}

/// The page beside the Trash: the selected conversation, read only, with Restore.
struct TrashDetail: View {
    let state: AppState
    @State private var meeting: Meeting?

    var body: some View {
        ZStack {
            if let meeting {
                TrashedConversationPage(
                    meeting: meeting,
                    mergedInto: LibraryWords.mergedInto(meeting, in: state.meetings, hidden: { state.personalLock.hides($0) }).map { survivor in
                        (ConversationRowView.title(survivor), { state.showConversation(survivor.id) })
                    }) { MacTrash.restore([meeting.id], state: state) }
            } else {
                DaybookPalette.paper
            }
        }
        .task(id: [state.window.openID, state.libraryRevision] as [AnyHashable?]) {
            guard let id = state.window.openID else { meeting = nil; return }
            meeting = await state.library.trashedMeeting(id)
        }
    }
}

@MainActor
enum MacTrash {
    /// Takes what the Trash read, selecting the first when the one selected isn't in it. Not once the person has
    /// left the Trash, or is searching, while it read: the selection belongs to what they're looking at now.
    /// Whether it took it.
    static func adopt(_ read: [Meeting], state: AppState) -> Bool {
        guard state.window.place.isTrash, !state.window.isSearching else { return false }
        if !read.contains(where: { $0.id == state.window.openID }) { state.window.openID = read.first?.id }
        return true
    }

    /// Puts conversations back from the Trash, each saying so with Show, which opens it.
    static func restore(_ ids: [UUID], state: AppState) {
        Task {
            for id in ids {
                do {
                    let meeting = try await state.library.restoreFromTrash(id)
                    state.post(LibraryWords.restored(meeting), action: LibraryNoticeAction(title: "Show") {
                        state.window.place = .section(.all)
                        state.window.selection = []
                        state.window.openID = meeting.id
                    })
                } catch {
                    state.report("Couldn’t Restore", "Try again.", error)
                }
            }
        }
    }
}

// MARK: - Actions

/// Actions for one or more selected rows, from `ConversationActions`, in its one order: Share first, then what it
/// lists; what doesn't apply now is dimmed. Filing can be undone.
private struct RowMenu: View {
    let state: AppState
    let ids: [UUID]
    let undoManager: UndoManager?
    let tag: ([UUID]) -> Void

    var body: some View {
        let meetings = state.meetings.filter { ids.contains($0.id) }
        if let only = meetings.first, meetings.count == 1, state.personalLock.hides(only) {
            // Locked: nothing that shows or shares it until the person unlocks.
            Button(PersonalLockWords.unlock) { state.window.openID = only.id }
        } else if let only = meetings.first, meetings.count == 1 {
            ShareLink(item: ConversationShareItem(only), preview: SharePreview(ConversationRowView.title(only))) {
                Label("Share…", systemImage: "square.and.arrow.up")
            }
            // Share… above is the row's share: the More menu's Share ▸ needs the window's picker, so it isn't repeated.
            let groups = ConversationActions.actions(for: only, context: MacActions.context(state, only)).map { group in
                var group = group
                group.actions.removeAll { $0.id == .share }
                return group
            }
            ConversationActionMenuItems(groups, platform: .mac,
                                        perform: { MacActions.perform($0, on: [only.id], state: state, undoManager: undoManager, window: window) },
                                        custom: { MacActions.custom($0, ids: [only.id], state: state) })
        } else if !meetings.isEmpty {
            ConversationActionMenuItems(ConversationActions.batch(ids, in: state.meetings, context: .init(platform: .mac),
                                                                  each: { MeetingInspector.context(state, $0) }, merging: state.library.mergingIDs), platform: .mac,
                                        perform: { MacActions.perform($0, on: ids, state: state, undoManager: undoManager, window: window) },
                                        custom: { MacActions.custom($0, ids: ids, state: state) })
        }
    }

    /// Tags… opens the chooser over the list.
    private func window(_ id: ConversationAction.ID, _ ids: [UUID]) {
        if id == .tags { tag(ids) }
    }
}

/// Several conversations selected, on the page: what can be done to all of them, from `ConversationActions.batch`
/// (Summarize Again, Move to Folder, Tags…, Work or Personal, Merge…, the Trash), as buttons.
struct BatchActionButtons: View {
    let state: AppState
    let ids: [UUID]
    @State private var tagging: ConversationIDs?
    @Environment(\.undoManager) private var undoManager

    var body: some View {
        let groups = ConversationActions.batch(ids, in: state.meetings, context: .init(platform: .mac),
                                              each: { MeetingInspector.context(state, $0) }, merging: state.library.mergingIDs)
        let actions = groups.flatMap(\.actions)
        VStack(spacing: DaybookSpacing.s3) {
            // One row per group (reprocess, filing), so the buttons read as sets rather than one undivided line.
            ForEach(groups.filter { group in group.actions.contains { $0.role != .destructive } }, id: \.id) { group in
                FlowLayout(spacing: DaybookSpacing.s2, lineSpacing: DaybookSpacing.s2) {
                    ForEach(group.actions.filter { $0.role != .destructive }) { action in
                        if let custom = MacActions.custom(action, ids: ids, state: state) {
                            custom.fixedSize()
                        } else {
                            Button(action.title) { perform(action.id) }.disabled(!action.isAvailable)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            // Words alone, as the buttons beside it.
            .labelStyle(.titleOnly)
            // Red is reserved for recording; destructive text takes the error ink.
            ForEach(actions.filter { $0.role == .destructive }) { action in
                Button(action.title, role: .destructive) { perform(action.id) }
                    .buttonStyle(.plain)
                    .foregroundStyle(DaybookPalette.Ink.error)
                    .disabled(!action.isAvailable)
            }
        }
        .sheet(item: $tagging) { request in
            ConversationTagsChooser(library: state.library, ids: request.ids) { tagging = nil }
        }
    }

    private func perform(_ id: ConversationAction.ID) {
        MacActions.perform(id, on: ids, state: state, undoManager: undoManager) { action, ids in
            if action == .tags { tagging = ConversationIDs(ids: ids) }
        }
    }
}

/// What the Mac does for each of `ConversationActions`, from a row's menu, the selection's buttons, and the toolbar's
/// More alike: the library's actions through DaybookUI's `ConversationActionPerformer`, as the iPhone does them, and
/// the Mac's own here.
@MainActor
enum MacActions {
    /// What the Mac knows about a conversation for its actions: recording here, or being processed here.
    static func context(_ state: AppState, _ meeting: Meeting) -> ConversationActions.Context {
        let recording = state.recordingID == meeting.id && (state.isRecording || state.isStartingRecording || state.isStoppingRecording)
        return ConversationActions.Context(platform: .mac, isRecording: recording, isProcessingHere: state.processor.queue.runningID == meeting.id,
                                           status: state.processingStatus(for: meeting),
                                           summarizeChoices: state.summarizeAgainChoices(for: meeting),
                                           mergeCandidates: ConversationActions.mergeCandidates(
                                               for: meeting, in: state.meetings, context: { MeetingInspector.context(state, $0) },
                                               merging: state.library.mergingIDs,
                                               hidden: { state.personalLock.hides($0) || !state.personalLock.lists($0) }),
                                           isMerging: state.library.mergingIDs.contains(meeting.id), speakerCounts: state.speakerCountsOffered)
    }

    /// How the Mac processes a conversation in a mode, from its menus and its status alike: its queue.
    static func process(_ id: UUID, _ mode: ProcessingRequest.Mode, state: AppState) {
        state.processor.enqueue(id, mode: mode)
    }

    /// Carries out `id` on the conversations `ids`. `window` answers what needs the window: Tags… (the chooser over the
    /// list, or from More the inspector) and Share ▸ (the sharing picker under More).
    static func perform(_ id: ConversationAction.ID, on ids: [UUID], state: AppState, undoManager: UndoManager?,
                        window: @escaping (ConversationAction.ID, [UUID]) -> Void) {
        let performer = ConversationActionPerformer(
            library: state.library,
            // A menu in the toolbar acts on the key window, the library's.
            undoManager: undoManager ?? NSApp.keyWindow?.undoManager,
            process: { process($0, $1, state: state) },
            show: { request in
                switch request {
                case .tags(let ids): window(.tags, ids)
                case .versionHistory(let id):
                    state.window.openID = id
                    state.window.sheet = .versionHistory
                case .moveToFolder: break // A menu of the folders (`custom`).
                case .moveToTrash(let ids): state.window.confirmingTrash = ids
                case .merge(let ids): if ids.count > 1 { state.window.confirmingMerge = ids }
                }
            },
            copy: { LocalPasteboard.copy($0) },
            confirm: { state.window.confirmation = $0 },
            summarizeAgain: { state.summarizeAgain($0, as: $1) },
            identifySpeakers: { state.processor.enqueue($0, mode: .speakerRefresh, speakers: $1) })
        performer.perform(id, on: ids) { meetings in
            guard let first = meetings.first else { return }
            switch id {
            case .exportMarkdown: state.export(first.id)
            case .exportJSON: state.export(first.id, json: true)
            case .showFloatingNotes: state.showNotes(for: first.id)
            case .addPhotos: state.chooseAddPhoto(to: first.id)
            case .addRecordingFromFile: state.chooseImport(attachTo: first.id)
            case .rename:
                state.window.openID = first.id
                state.focusTitle(first.id)
            case .showInFinder: state.showInFinder(first.id)
            case .shareMarkdown, .shareAudio: window(id, meetings.map(\.id))
            case .export, .share, .addRecording, .reprocess, .mergeMenu:
                break // Menus.
            case .shareJSON, .takePhoto:
                break // The iPhone's.
            case .play, .adjustTiming, .showOriginalTranscript, .compressRecording, .moveToNewConversation, .removeRecording:
                break // A recording's, in the inspector.
            case .copySummary, .process, .summarizeAgain, .identifySpeakers, .versionHistory, .moveToFolder, .tags, .moveTo, .merge, .mergeWith, .moveToTrash:
                break // The library's (`ConversationActionPerformer`).
            }
        }
    }

    /// The actions the Mac draws its own way: Move to Folder lists the folders (`FolderMenuItems`, as Conversation ›
    /// Move to Folder does), and Add Recording each recorder beside a file.
    static func custom(_ action: ConversationAction, ids: [UUID], state: AppState) -> AnyView? {
        switch action.id {
        case .moveToFolder:
            return AnyView(Menu { FolderMenuItems(state: state, meetingIDs: ids) } label: {
                Label(action.title, systemImage: action.symbol)
            }
            .disabled(!action.isAvailable))
        case .addRecording:
            guard let id = ids.first else { return nil }
            return AnyView(Menu {
                Button("From a File…") { state.chooseImport(attachTo: id) }
                AddRecordingFromDeviceItems(state: state)
            } label: {
                Label(action.title, systemImage: action.symbol)
            }
            .disabled(!action.isAvailable)
            .help({ if case .unavailable(let why) = action.availability { return why } else { return "" } }()))
        default:
            return nil
        }
    }
}

/// What the Mac does for what a conversation's status offers, from the page and the inspector's Now row alike: the
/// library's half through DaybookKit's `ConversationStatusActionHandler`, as the iPhone does it, with its work through
/// the queue its menus use (`MacActions.process`), and the Mac's own here: its queue's Pause, Resume, and Cancel, its
/// downloads, Settings, where the summary runs, and upgrades. Details is the status's own popover.
@MainActor
struct MacStatusActions: ConversationStatusActionHandler {
    let state: AppState
    let undoManager: UndoManager?
    /// Opens Settings on a pane (Models, Cloud).
    let openSettings: @MainActor (SettingsPane) -> Void

    var library: LibraryController { state.library }

    func process(_ id: UUID, _ mode: ProcessingRequest.Mode) { MacActions.process(id, mode, state: state) }

    func performHere(_ action: ConversationStatusPresentation.Action, on id: UUID) {
        switch action {
        case .details: break // The status's popover.
        case .useYourMac: process(id, .summaryOnly)
        case .pause, .stopSummary: state.pauseProcessing(id)
        case .resume:
            guard let meeting = library.meeting(id) else { return }
            process(id, state.defaultProcessingMode(for: meeting))
        case .cancel:
            if state.processor.queue.runningID == id || state.processor.queue.paused.contains(id) { state.cancelStarted(id) }
            else { state.cancelQueued(id) }
        case .cancelDownload: state.cancelDownload()
        case .downloadModels, .downloadSummaryModel:
            state.processor.enqueue(id)
            state.downloadModels(state.missingSelectedModels)
        case .chooseModels: openSettings(.models)
        case .cloudSettings: openSettings(.cloud)
        case .summarizeHere: state.summarizeHere(id)
        case .placement(let choice): state.chooseSummaryPlacement(choice, for: id)
        case .upgrade(let offer): state.acceptUpgrade(offer, for: id)
        case .dismissUpgrade(let offer): state.dismissUpgrade(offer, for: id)
        case .transcribe, .summarize, .tryAgain, .cancelRequest, .dontWait, .waitAgain, .dismiss:
            break // The library's (`ConversationStatusActionHandler.perform`).
        }
    }
}

// MARK: - Grouping and dates

// `DateGroup`, `RowDate`, and `RowPreview` live in DaybookKit, shared with the iPhone.

// MARK: - Sync, notices, and drop targets

/// One quiet line while sync needs the person, in the sentence Settings › Library says it with, and Open Sync
/// Settings….
private struct SyncAttention: View {
    let state: AppState
    @Environment(\.openWindow) private var openSettingsWindow

    private var text: String? {
        #if DEBUG
        // `--sync-demo <state>`: the list says what Settings › Library shows for it.
        if let demo = SyncAttentionDemo.status { return LibraryWords.syncAttention(demo, hasSynced: true) }
        #endif
        return LibraryWords.syncAttention(state.sync.status, hasSynced: state.sync.lastSync != nil)
    }

    var body: some View {
        if let text {
            LibrarySyncLine(text) {
                LaunchOptions.defaults.set(SettingsPane.library.rawValue, forKey: SettingsPane.storageKey)
                openSettingsWindow.settings()
                NSApp.activate()
            }
            .padding(10)
            .quietBox()
            .padding(.horizontal, 10).padding(.top, 6)
            .daybookTransition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

#if DEBUG
/// Debug only: `--sync-demo paused|account|signed-out|drive-off|waiting|folder-missing|folder-lost` puts the sync
/// state Settings › Library shows for it into the list's line too, for snapshots, without iCloud.
enum SyncAttentionDemo {
    static let status: SyncStatus? = {
        switch LaunchOptions.value(after: "--sync-demo") {
        case "paused"?: return .failure(details: "The operation couldn’t be completed. No space left on device.")
        case "account"?: return .accountChanged
        case "signed-out"?: return .signedOut
        case "drive-off"?: return .iCloudDriveOff
        case "waiting"?, "waiting-many"?: return .waitingForKey
        case "folder-missing"?: return .previousFolderMissing
        case "folder-lost"?: return .previousFolderAccessLost
        default: return nil
        }
    }()
}
#endif

/// One library-wide notice at the top of the list column, a line for each thing it says, newest last. The line its
/// one action came with ends with it as a text link (Undo, Show, Show in Finder: `AppState.post(_:action:)`).
private struct LibraryNotice: View {
    let state: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if state.notice != nil {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                // Information, not an action: the glyph stays quiet rather than taking the accent.
                Image(systemName: "info.circle.fill").symbolRenderingMode(.hierarchical).foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(state.noticeLines.enumerated()), id: \.offset) { _, line in
                        LibraryNoticeLine(text: line, action: state.noticeAction(on: line)) {
                            withAnimation(DaybookMotion.resolved(DaybookMotion.fade, reduceMotion: reduceMotion)) { state.performNoticeAction() }
                        }
                    }
                }
                Button { withAnimation(DaybookMotion.resolved(DaybookMotion.fade, reduceMotion: reduceMotion)) { state.notice = nil } } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Dismiss")
            }
            .padding(10)
            .quietBox()
            .padding(.horizontal, 10).padding(.vertical, 6)
            .daybookTransition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// One of the library notice's lines, ending with its action when it came with one.
private struct LibraryNoticeLine: View {
    let text: String
    let action: LibraryNoticeAction?
    let perform: () -> Void
    var body: some View {
        if let action {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    words.fixedSize()
                    noticeButton(action)
                }
                // The words take the full width and the link sits under them on their edge.
                VStack(alignment: .leading, spacing: 4) {
                    words
                    noticeButton(action)
                }
            }
            // Heard as one: the line, then what it offers.
            .accessibilityElement(children: .combine)
            .accessibilityAction(named: action.title, perform)
        } else {
            words
        }
    }

    private func noticeButton(_ action: LibraryNoticeAction) -> some View {
        Button(action.title, action: perform)
            .buttonStyle(.daybookLink)
            .font(DaybookFont.status.font(.window))
            .fixedSize()
    }

    /// The words take the room the link leaves, which keeps its own at the trailing edge. They wrap in that width;
    /// a fixed vertical size made the window's split view taller than the window once a line wrapped.
    private var words: some View {
        Text(text).font(DaybookFont.status.font(.window)).textSelection(.enabled).lineLimit(4)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DropOutline: View {
    let label: String
    @State private var shown = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(DaybookPalette.accent.opacity(0.06))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(DaybookPalette.accent, style: StrokeStyle(lineWidth: 2, dash: [7, 5])))
                .padding(6)
            VStack(spacing: 6) {
                Image(systemName: "tray.and.arrow.down").font(.system(size: 20)).foregroundStyle(DaybookPalette.accent)
                Text(label).font(.headline)
            }
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .scaleEffect(shown || reduceMotion ? 1 : 0.98)
        .opacity(shown ? 1 : 0)
        .onAppear { shown = true }
        .daybookMotion(.easeOut(duration: 0.15), value: shown)
        .allowsHitTesting(false)
    }
}

private extension View {
    /// A pinned section header blends into the toolbar's soft edge instead of drawing a second rule.
    @ViewBuilder
    func softTopScrollEdge() -> some View {
        if #available(macOS 26, *) { scrollEdgeEffectStyle(.soft, for: .top) } else { self }
    }
}

// MARK: - Ask

/// The search results' first row when the words read as a question, or one is open: Return asks it, and so does the row.
private struct AskRowView: View {
    let question: String
    /// Its page is the one open: the row wears the list's selection wash.
    let isOpen: Bool
    let ask: () -> Void

    var body: some View {
        Button(action: ask) {
            HStack(spacing: DaybookSpacing.s2) {
                Image(systemName: "text.bubble").foregroundStyle(DaybookPalette.accent).accessibilityHidden(true)
                Text(AskPageWords.askRow(question)).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .daybookFont(.rowTitle)
            .foregroundStyle(DaybookPalette.Ink.title)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, DaybookSpacing.s1)
        .padding(.horizontal, 4)
        .background(isOpen ? DaybookPalette.accentWash : Color.clear, in: DaybookRadius.shape(DaybookRadius.row))
        .padding(.horizontal, -4)
    }
}
