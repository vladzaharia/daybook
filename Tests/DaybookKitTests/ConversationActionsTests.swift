import DaybookCore
import Foundation
import XCTest
@testable import DaybookKit

/// One list of what can be done to a conversation, in one order, for every menu on both apps.
final class ConversationActionsTests: XCTestCase {
    private func meeting(transcribed: Bool = true, summary: Bool = true, revisions: Bool = true) -> Meeting {
        let track = RecordingTrack(source: .microphone, relativePath: "Originals/a.m4a", fileName: "a.m4a", duration: 60)
        var meeting = Meeting(title: "Weekly product sync", tracks: [track])
        if transcribed {
            let segment = TranscriptSegment(trackID: track.id, start: 0, end: 4, text: "Ship it")
            meeting.transcripts = [TrackTranscript(trackID: track.id, segments: [segment])]
            meeting.unifiedTranscript = [segment]
        }
        if summary { meeting.summary = MeetingSummary(overview: "Shipping") }
        if revisions { meeting.revisions = [MeetingRevision(field: "notes", oldValue: "", newValue: "Hi")] }
        return meeting
    }

    private func ids(_ groups: [ConversationActionGroup]) -> [[ConversationAction.ID]] { groups.map { $0.actions.map(\.id) } }

    func testBehaviorBothAppsListTheSameGroupsInTheSameOrder() {
        let mac = ConversationActions.actions(for: meeting(), context: .init(platform: .mac))
        let phone = ConversationActions.actions(for: meeting(), context: .init(platform: .iPhone, canTakePhoto: true))
        XCTAssertEqual(mac.map(\.id), [.share, .add, .reprocess, .history, .filing, .trash])
        XCTAssertEqual(phone.map(\.id), mac.map(\.id))
        XCTAssertEqual(ids(mac), [[.copySummary, .share, .export], [.showFloatingNotes, .addPhotos, .addRecording], [.reprocess, .compressRecording],
                                  [.versionHistory], [.rename, .moveToFolder, .tags, .mergeMenu, .moveTo(.personal), .showInFinder], [.moveToTrash]])
        XCTAssertEqual(ids(phone), [[.copySummary, .share], [.takePhoto, .addPhotos, .addRecordingFromFile], [.reprocess], [.versionHistory],
                                    [.moveToFolder, .tags, .mergeMenu, .moveTo(.personal)], [.moveToTrash]])
        // The filing the Mac's menu lacked, and the recording the iPhone's lacked, are on both now; so is Share.
        XCTAssertEqual(phone[0].actions[1].title, "Share")
        XCTAssertEqual(phone[0].actions[1].children.map(\.id), [.shareMarkdown, .shareJSON, .shareAudio])
        XCTAssertEqual(mac[0].actions[1].title, "Share")
        XCTAssertEqual(mac[0].actions[1].children.map(\.title), ["Markdown…", "Audio…"], "the Mac's sharing picker asks where")
        XCTAssertEqual(mac[0].actions[2].title, "Export")
        XCTAssertEqual(mac[0].actions[2].children.map(\.title), ["Markdown…", "Full Data (JSON)…"])
        XCTAssertEqual(mac[1].actions.map(\.title), ["Show Floating Notes", "Add Photos…", "Add Recording"])
        XCTAssertEqual(mac[1].actions[2].children.map(\.title), ["From a File…"])
        XCTAssertEqual(phone[1].actions.map(\.title), ["Take Photo", "Add Photos…", "Add Recording…"], "Files, with no recorders to list")
        XCTAssertEqual(phone[3].actions.map(\.title), ["Version History…"], "the same ellipsis on both")
        XCTAssertEqual(mac[5].actions.first?.role, .destructive)
    }

    func testBehaviorAudioIsSharedOnlyWhenThereIsSome() {
        let notes = Meeting(title: "Notes")
        for platform in [ConversationAction.Platform.mac, .iPhone] {
            let share = ConversationActions.actions(for: notes, context: .init(platform: platform))[0].actions[1]
            XCTAssertEqual(share.children.last?.id, .shareAudio)
            XCTAssertEqual(share.children.last?.availability, .unavailable("No recording yet"))
            XCTAssertTrue(share.children[0].isAvailable, "a conversation's words share without a recording")
        }
    }

    func testBehaviorReprocessSaysAgainNotWhereAndListsWhatApplies() {
        let reprocess = ConversationActions.actions(for: meeting(), context: .init(platform: .iPhone))[2].actions[0]
        XCTAssertEqual(reprocess.title, "Reprocess")
        XCTAssertEqual(reprocess.symbol, "arrow.triangle.2.circlepath", "it may run here, on a Mac, or in the cloud")
        XCTAssertEqual(reprocess.children.map(\.title), ["Summarize Again", "Identify Speakers Again", "Transcribe Everything Again"])
        let recorded = ConversationActions.actions(for: meeting(transcribed: false, summary: false), context: .init(platform: .mac))[2].actions[0]
        XCTAssertEqual(recorded.children.map(\.title), ["Transcribe", "Summarize Again", "Identify Speakers Again", "Transcribe Everything Again"])
        XCTAssertEqual(recorded.children[1].availability, .unavailable("No transcript yet"), "dimmed on a Mac, left out on an iPhone")
        XCTAssertEqual(recorded.children[2].availability, .unavailable("Not transcribed yet"))
    }

    func testBehaviorIdentifySpeakersAgainAsksHowManyPeopleSpokeOnlyWhereTheModelTakesACount() {
        func identify(_ context: ConversationActions.Context) -> ConversationAction {
            ConversationActions.actions(for: meeting(), context: context)[2].actions[0].children.first { $0.id == .process(.speakerRefresh) }!
        }
        XCTAssertTrue(identify(.init(platform: .mac)).children.isEmpty, "a model with no count leaves it a plain action")
        let asking = identify(.init(platform: .mac, speakerCounts: true))
        XCTAssertEqual(asking.children.map(\.title), ["Automatic", "2 People", "3 People", "4 People", "5 People", "6 People", "7 People", "8 People"])
        XCTAssertEqual(asking.children.first?.id, .identifySpeakers(.init()))
        XCTAssertEqual(asking.children[2].id, .identifySpeakers(.init(count: 3)))
        XCTAssertEqual(identify(.init(platform: .iPhone, speakerCounts: true)).children.count, 8)
        let notYet = ConversationActions.actions(for: meeting(transcribed: false), context: .init(platform: .mac, speakerCounts: true))[2].actions[0]
            .children.first { $0.id == .process(.speakerRefresh) }!
        XCTAssertEqual(notYet.availability, .unavailable("Not transcribed yet"), "the counts wait for a transcript like the action")
    }

    func testBehaviorWhatCantBeDoneNowSaysWhy() {
        let bare = ConversationActions.actions(for: meeting(transcribed: false, summary: false, revisions: false), context: .init(platform: .mac))
        XCTAssertEqual(bare[0].actions[0].availability, .unavailable("No summary yet"))
        XCTAssertEqual(bare[3].actions[0].availability, .unavailable("No changes yet"))
        let recording = ConversationActions.actions(for: meeting(), context: .init(platform: .mac, isRecording: true))
        XCTAssertEqual(recording[2].actions[0].availability, .unavailable("Recording now"))
        XCTAssertEqual(recording[5].actions[0].availability, .unavailable("Recording now"))
        XCTAssertEqual(recording[1].actions[2].availability, .unavailable("Recording now"), "Add Recording waits too")
        let phoneRecording = ConversationActions.actions(for: meeting(), context: .init(platform: .iPhone, isRecording: true, canTakePhoto: true))
        XCTAssertEqual(phoneRecording[1].actions[2].availability, .unavailable("Recording now"))
        let pending = ConversationActions.actions(for: meeting(), context: .init(platform: .iPhone, status: .requested(.paused)))
        XCTAssertEqual(pending[2].actions[0].availability, .unavailable("Already asked for"))
        let notes = ConversationActions.actions(for: Meeting(title: "Notes"), context: .init(platform: .iPhone))
        XCTAssertEqual(notes[2].actions[0].availability, .unavailable("No recording yet"))
        let noCamera = ConversationActions.actions(for: meeting(), context: .init(platform: .iPhone, canTakePhoto: false))
        XCTAssertFalse(noCamera[1].actions[0].isAvailable)
    }

    func testBehaviorAPersonalConversationMovesToWork() {
        var personal = meeting()
        personal.placement = .personal
        let filing = ConversationActions.actions(for: personal, context: .init(platform: .iPhone))[4].actions
        XCTAssertEqual(filing.map(\.title), ["Move to Folder…", "Tags…", "Merge with", "Move to Work"])
        XCTAssertEqual(filing[3].symbol, "briefcase")
    }

    func testBehaviorSeveralSelectedAreFiledSummarizedOrTrashedTogether() {
        let a = meeting(), b = meeting(transcribed: false)
        let groups = ConversationActions.batch([a.id, b.id], in: [a, b], context: .init(platform: .mac))
        XCTAssertEqual(groups.map(\.id), [.reprocess, .filing, .trash])
        XCTAssertEqual(groups[0].actions.map(\.title), ["Summarize Again", "Compress Audio…"])
        XCTAssertEqual(groups[1].actions.map(\.title), ["Move to Folder", "Tags…", "Move to Personal", "Merge…"])
        XCTAssertEqual(groups[2].actions.map(\.title), ["Move 2 to Trash…"])
        XCTAssertEqual(ids(ConversationActions.batch([a.id], in: [a, b], context: .init(platform: .mac))),
                       ids(ConversationActions.actions(for: a, context: .init(platform: .mac))), "one selected is the conversation's own menu")
        XCTAssertTrue(ConversationActions.batch([], in: [a], context: .init(platform: .mac)).isEmpty)
        let none = ConversationActions.batch([b.id, Meeting(title: "Notes").id], in: [b], context: .init(platform: .iPhone))
        XCTAssertEqual(none.first?.id, .share, "a single match is its own menu")
    }

    func testBehaviorMergeIsOfferedForTwoOrMoreAndWaitsWhileAnyIsBusy() throws {
        let a = meeting(), b = meeting(transcribed: false)
        for platform in [ConversationAction.Platform.mac, .iPhone] {
            let one = ConversationActions.batch([a.id], in: [a, b], context: .init(platform: platform))
            XCTAssertFalse(one.flatMap(\.actions).contains { $0.id == .merge }, "one conversation has nothing to merge with")
            let two = ConversationActions.batch([a.id, b.id], in: [a, b], context: .init(platform: platform))
            let merge = try XCTUnwrap(two.flatMap(\.actions).first { $0.id == .merge })
            XCTAssertEqual(merge.title, "Merge…", "it asks first")
            XCTAssertTrue(merge.isAvailable)
            XCTAssertEqual(merge.symbol, "arrow.triangle.merge")
        }
        // What the app knows of each: one processing anywhere, waiting to, recording here, or waiting for a recording made
        // alongside it, and Merge… waits.
        let awaited = AwaitedRecording(deviceName: "Soundcore Work", deviceKind: "soundcore.work", since: Date())
        let busy: [(ConversationActions.Context, String)] = [
            (.init(platform: .mac, status: .processing(.init(stage: .transcribing, fraction: 0.5))), "Processing now"),
            (.init(platform: .iPhone, status: .requested(.device(ProcessingRequest(meetingID: b.id, mode: .newAudio,
                                                                                      requestedBy: .init(id: "phone", name: "iPhone"))))), "Waiting to process"),
            (.init(platform: .mac, isRecording: true), "Recording now"),
            (.init(platform: .mac, status: .awaitingRecordings([awaited])), "Waiting for a recording"),
        ]
        for (context, reason) in busy {
            let groups = ConversationActions.batch([a.id, b.id], in: [a, b], context: .init(platform: context.platform),
                                                   each: { $0.id == b.id ? context : .init(platform: context.platform) })
            XCTAssertEqual(groups.flatMap(\.actions).first { $0.id == .merge }?.availability, .unavailable(reason))
        }
        // Paused, or waiting for models: nothing works on it, so it can be merged.
        let paused = ConversationActions.batch([a.id, b.id], in: [a, b], context: .init(platform: .mac),
                                               each: { _ in .init(platform: .mac, status: .requested(.paused)) })
        XCTAssertEqual(paused.flatMap(\.actions).first { $0.id == .merge }?.isAvailable, true)
    }

    func testBehaviorARecordingCanBeMovedToItsOwnConversationOrRemoved() throws {
        var two = meeting()
        two.tracks.append(RecordingTrack(source: .soundcore, relativePath: "Originals/b.wav", fileName: "b.wav", duration: 60))
        let track = try XCTUnwrap(two.tracks.first)
        let mac = ConversationActions.track(track, in: two, context: .init(platform: .mac))
        XCTAssertEqual(ids(mac), [[.play], [.adjustTiming, .showOriginalTranscript, .compressRecording], [.moveToNewConversation, .showInFinder], [.removeRecording]])
        XCTAssertEqual(mac[2].actions[0].title, "Move to New Conversation")
        XCTAssertEqual(mac[3].actions[0].title, "Remove Recording…")
        XCTAssertEqual(mac[3].actions[0].role, .destructive)
        let phone = ConversationActions.track(track, in: two, context: .init(platform: .iPhone))
        XCTAssertEqual(ids(phone), [[.play], [.adjustTiming, .showOriginalTranscript], [.moveToNewConversation], [.removeRecording]])
        let one = ConversationActions.track(track, in: meeting(), context: .init(platform: .mac))
        XCTAssertEqual(one[1].actions[0].availability, .unavailable("The only recording"))
        XCTAssertEqual(one[2].actions[0].availability, .unavailable("The only recording"))
        let busy = ConversationActions.track(track, in: two, context: .init(platform: .mac, isProcessingHere: true))
        XCTAssertEqual(busy[3].actions[0].availability, .unavailable("Processing now"))
    }

    func testBehaviorTheMacConversationMenusOfferOneCommandForAllRecordings() {
        var conversation = meeting()
        conversation.status = .ready
        var context = ConversationActions.Context(platform: .mac, status: .done)
        func command() -> ConversationAction? {
            ConversationActions.actions(for: conversation, context: context).flatMap(\.actions).first { $0.id == .compressRecording }
        }
        XCTAssertEqual(command()?.title, "Compress Audio…")
        XCTAssertEqual(command()?.availability, .available)
        context.platform = .iPhone
        XCTAssertNil(command())
        context.platform = .mac
        context.compressionUnavailable = "Close the player first"
        XCTAssertEqual(command()?.availability, .unavailable("Close the player first"))
        context.compressionUnavailable = nil
        context.status = .transcribed
        XCTAssertEqual(command()?.availability, .unavailable("Finish processing first"))
        context.status = .done
        context.compressingTrackID = conversation.tracks[0].id
        XCTAssertEqual(command()?.title, "Compressing…")
        XCTAssertEqual(command()?.isAvailable, false)
        context.compressingTrackID = nil
        conversation.tracks[0].encoding = TrackEncoding(method: "aac-lc-64", sourceFormat: "PCM", previousSHA256: "old",
                                                        previousRelativePath: "Originals/a.caf", previousFileName: "a.caf", encodedAt: Date())
        XCTAssertEqual(command()?.availability, .unavailable("Already compressed"))
        conversation.tracks.append(RecordingTrack(source: .systemAudio, relativePath: "Originals/b.caf", fileName: "b.caf"))
        XCTAssertEqual(command()?.title, "Compress Audio…")
        XCTAssertEqual(command()?.availability, .available)
        conversation.tracks[0].removal = RecordingRemoval(removedAt: Date())
        XCTAssertEqual(command()?.title, "Compress Audio…")
        conversation.tracks[1].removal = RecordingRemoval(removedAt: Date())
        XCTAssertEqual(command()?.availability, .unavailable("No recording yet"))
    }

    func testBehaviorAMacSelectionOffersCompressionWhenAnyConversationIsReady() {
        var ready = meeting()
        ready.status = .ready
        let notes = Meeting(title: "Notes")
        func batch(_ platform: ConversationAction.Platform, busy: Bool = false) -> ConversationAction? {
            let context = ConversationActions.Context(platform: platform, status: .done, isDeviceRecording: busy)
            return ConversationActions.batch([notes.id, ready.id], in: [notes, ready], context: context)
                .flatMap(\.actions).first { $0.id == .compressRecording }
        }
        XCTAssertEqual(batch(.mac)?.availability, .available)
        XCTAssertNil(batch(.iPhone))
        XCTAssertEqual(batch(.mac, busy: true)?.isAvailable, false)
        ready.tracks[0].removal = RecordingRemoval(removedAt: Date())
        XCTAssertEqual(batch(.mac)?.isAvailable, false)
    }

    func testBehaviorCompressNowIsOnlyForAnIdleMacWithAnUncompressedRecording() throws {
        var ready = meeting()
        ready.status = .ready
        let track = try XCTUnwrap(ready.tracks.first)
        var context = ConversationActions.Context(platform: .mac, status: .done)
        func action(_ storage: RecordingCompressionEligibility.Storage? = .lossless) -> ConversationAction? {
            ConversationActions.track(ready.tracks[0], in: ready, context: context, storage: storage)
                .flatMap(\.actions).first { $0.id == .compressRecording }
        }
        XCTAssertEqual(action()?.title, "Compress Now…")
        XCTAssertEqual(action()?.availability, .available)
        XCTAssertEqual(action(nil)?.isAvailable, false)
        XCTAssertEqual(action(.lossy)?.availability, .unavailable("Already compressed"))
        XCTAssertEqual(action(.unsupported)?.isAvailable, false)
        context.platform = .iPhone
        XCTAssertNil(action())
        context.platform = .mac
        context.status = .transcribed
        XCTAssertEqual(action()?.isAvailable, false)
        context.status = .done
        context.isDeviceRecording = true
        XCTAssertEqual(action()?.isAvailable, false)
        context.isDeviceRecording = false
        context.compressingTrackID = track.id
        XCTAssertEqual(action()?.title, "Compressing…")
        XCTAssertEqual(action()?.isAvailable, false)
        context.compressingTrackID = nil
        ready.tracks[0].encoding = TrackEncoding(method: "aac-lc-64", sourceFormat: "PCM", previousSHA256: "old",
                                                 previousRelativePath: "Originals/a.caf", previousFileName: "a.caf", encodedAt: Date())
        XCTAssertEqual(action()?.availability, .unavailable("Already compressed"))
    }

    /// "The only recording" is the only one left in the conversation: one removed or moved out doesn't count, and a
    /// microphone and its echo-removed copy are one recording.
    func testBehaviorTheOnlyRecordingLeftCantBeMovedOutOrTimed() throws {
        var two = meeting()
        two.tracks.append(RecordingTrack(source: .soundcore, relativePath: "Originals/b.wav", fileName: "b.wav", duration: 60))
        two.tracks[0].removal = RecordingRemoval(removedAt: Date())
        let left = try XCTUnwrap(two.tracks.last)
        let groups = ConversationActions.track(left, in: two, context: .init(platform: .mac))
        XCTAssertEqual(groups[1].actions[0].id, .adjustTiming)
        XCTAssertEqual(groups[1].actions[0].availability, .unavailable("The only recording"))
        XCTAssertEqual(groups[2].actions[0].id, .moveToNewConversation)
        XCTAssertEqual(groups[2].actions[0].availability, .unavailable("The only recording"))

        var echo = meeting()
        let microphone = try XCTUnwrap(echo.tracks.first)
        echo.tracks.append(RecordingTrack(source: .microphone, relativePath: "Originals/a-clean.m4a", fileName: "a-clean.m4a", duration: 60,
                                          derivedFrom: microphone.id, processing: RecordingTrack.echoCancelledProcessing))
        for track in echo.tracks {
            let actions = ConversationActions.track(track, in: echo, context: .init(platform: .iPhone)).flatMap(\.actions)
            XCTAssertEqual(actions.first { $0.id == .moveToNewConversation }?.availability, .unavailable("The only recording"))
            XCTAssertEqual(actions.first { $0.id == .adjustTiming }?.availability, .unavailable("The only recording"))
        }
        echo.tracks.append(RecordingTrack(source: .soundcore, relativePath: "Originals/b.wav", fileName: "b.wav", duration: 60))
        let other = ConversationActions.track(microphone, in: echo, context: .init(platform: .iPhone)).flatMap(\.actions)
        XCTAssertEqual(other.first { $0.id == .moveToNewConversation }?.availability, .available, "a second recording")
    }

    /// A recording taken out of a conversation doesn't set its length, isn't played for its timeline, and isn't the audio
    /// Share sends; with none left, the conversation reads as one without a recording.
    func testBehaviorARecordingTakenOutIsntTheConversationsLengthPlaybackOrAudio() throws {
        let long = RecordingTrack(source: .soundcore, relativePath: "Originals/long.wav", fileName: "long.wav", duration: 3600, offset: 0)
        let call = RecordingTrack(source: .microphone, relativePath: "Originals/call.m4a", fileName: "call.m4a", duration: 300, offset: 0)
        var meeting = Meeting(title: "Five-minute call", tracks: [long, call])
        func shareAudio() -> ConversationAction.Availability? {
            ConversationActions.actions(for: meeting, context: .init(platform: .mac)).flatMap(\.actions)
                .first { $0.id == .share }?.children.first { $0.id == .shareAudio }?.availability
        }
        XCTAssertEqual(meeting.duration, 3600)
        XCTAssertEqual(PlaybackTarget.timeline(1200).resolve(in: meeting)?.track.id, long.id)

        meeting.tracks[0].removal = RecordingRemoval(removedAt: Date())
        XCTAssertEqual(meeting.duration, 300)
        XCTAssertEqual(MeetingPlaybackPosition.resolve(60, in: meeting)?.trackID, call.id)
        XCTAssertNil(MeetingPlaybackPosition.resolve(1200, in: meeting), "only the removed recording covered it")
        XCTAssertEqual(PlaybackTarget.timeline(1200).resolve(in: meeting)?.track.id, call.id)
        XCTAssertEqual(meeting.primaryRecording?.id, call.id)
        XCTAssertEqual(shareAudio(), .available)

        // The last one moved to a conversation of its own.
        meeting.tracks[1].removal = RecordingRemoval(removedAt: Date(), movedTo: UUID())
        XCTAssertNil(meeting.duration)
        XCTAssertNil(MeetingPlaybackPosition.resolve(60, in: meeting))
        XCTAssertNil(PlaybackTarget.timeline(60).resolve(in: meeting))
        XCTAssertNil(meeting.primaryRecording)
        XCTAssertEqual(shareAudio(), .unavailable("No recording yet"))
        XCTAssertEqual(ConversationActions.actions(for: meeting, context: .init(platform: .mac)).flatMap(\.actions)
            .first { $0.id == .reprocess }?.availability, .unavailable("No recording yet"))
        XCTAssertEqual(RowPreview.text(for: meeting), "No notes")
    }

    func testBehaviorARecordingStaysWhileAnotherDeviceProcessesIt() throws {
        var two = meeting()
        two.tracks.append(RecordingTrack(source: .soundcore, relativePath: "Originals/b.wav", fileName: "b.wav", duration: 60))
        let track = try XCTUnwrap(two.tracks.last)
        let mac = ProcessingRequest.Device(id: "mac", name: "Studio Mac")
        let request = ProcessingRequest(meetingID: two.id, mode: .newAudio, requestedBy: .init(id: "phone", name: "iPhone"))
        func availability(_ status: ProcessingStatus?, _ id: ConversationAction.ID) -> ConversationAction.Availability? {
            ConversationActions.track(track, in: two, context: .init(platform: .iPhone, status: status))
                .flatMap(\.actions).first { $0.id == id }?.availability
        }
        // The Mac would write to the recording as it leaves (its timing, its transcript).
        let processing = ProcessingStatus.processing(.init(stage: .transcribing, fraction: 0.4, device: mac))
        XCTAssertEqual(availability(processing, .removeRecording), .unavailable("Processing now"))
        XCTAssertEqual(availability(processing, .moveToNewConversation), .unavailable("Processing now"))
        XCTAssertEqual(availability(.requested(.device(request)), .removeRecording), .unavailable("Waiting to process"))
        XCTAssertEqual(availability(.requested(.device(request)), .moveToNewConversation), .unavailable("Waiting to process"))
        XCTAssertEqual(availability(processing, .play), .available, "it still plays")
        XCTAssertEqual(availability(.requested(.queued(position: 0, after: nil)), .removeRecording), .unavailable("Waiting to process"))
        XCTAssertEqual(availability(.requested(.paused), .removeRecording), .available, "paused waits for the person")
        XCTAssertEqual(availability(.requested(.models), .moveToNewConversation), .available, "nothing works on it until the models are here")
        XCTAssertEqual(availability(.recorded, .removeRecording), .available)
        XCTAssertEqual(availability(nil, .moveToNewConversation), .available)
    }

    func testBehaviorPlayWaitsWhileThisMacRecordsAnotherConversation() throws {
        var two = meeting()
        two.tracks.append(RecordingTrack(source: .soundcore, relativePath: "Originals/b.wav", fileName: "b.wav", duration: 60))
        let track = try XCTUnwrap(two.tracks.first)
        let elsewhere = ConversationActions.track(track, in: two, context: .init(platform: .mac, isDeviceRecording: true)).flatMap(\.actions)
        XCTAssertEqual(elsewhere.first { $0.id == .play }?.availability, .unavailable("Recording now"), "the Mac plays nothing while it records")
        XCTAssertEqual(elsewhere.first { $0.id == .removeRecording }?.availability, .available, "this conversation can still change")
        let here = ConversationActions.track(track, in: two, context: .init(platform: .mac, isRecording: true, isDeviceRecording: true))
        XCTAssertEqual(here.flatMap(\.actions).first { $0.id == .play }?.availability, .unavailable("Recording now"))
        let idle = ConversationActions.track(track, in: two, context: .init(platform: .mac))
        XCTAssertEqual(idle.flatMap(\.actions).first { $0.id == .play }?.availability, .available)
    }

    func testBehaviorEverySymbolIsOnTheOldestSystemThatShowsIt() throws {
        // SF Symbols' own record: the release each name arrived in, and each release's first system.
        let url = URL(fileURLWithPath: "/System/Library/CoreServices/CoreGlyphs.bundle/Contents/Resources/name_availability.plist")
        guard let data = try? Data(contentsOf: url),
              let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let symbols = plist["symbols"] as? [String: String],
              let releases = plist["year_to_release"] as? [String: [String: String]] else {
            throw XCTSkip("This system has no record of SF Symbols' releases")
        }
        func version(_ text: String) -> [Int] { Array((text.split(separator: ".").map { Int($0) ?? 0 } + [0, 0, 0]).prefix(3)) }
        // Package.swift and both apps' projects: macOS 15, iOS 26.
        let oldest: [(platform: ConversationAction.Platform, key: String, minimum: String)] = [(.mac, "macOS", "15.0"), (.iPhone, "iOS", "26.0")]
        func check(_ symbol: String, title: String, on platforms: Set<ConversationAction.Platform>) throws {
            let release = try XCTUnwrap(symbols[symbol], "\(title): “\(symbol)” isn't a symbol")
            for (platform, key, minimum) in oldest where platforms.contains(platform) {
                let first = try XCTUnwrap(releases[release]?[key], "\(release) has no \(key) release")
                XCTAssertFalse(version(minimum).lexicographicallyPrecedes(version(first)), "\(title): “\(symbol)” first shipped in \(key) \(first)")
            }
        }

        var two = meeting(transcribed: false)
        two.tracks.append(RecordingTrack(source: .soundcore, relativePath: "Originals/b.wav", fileName: "b.wav", duration: 60))
        var other = Meeting(title: "Notes")
        other.placement = .personal
        var groups: [ConversationActionGroup] = []
        for platform in [ConversationAction.Platform.mac, .iPhone] {
            let context = ConversationActions.Context(platform: platform, canTakePhoto: true)
            for conversation in [meeting(), two, other] { groups += ConversationActions.actions(for: conversation, context: context) }
            groups += ConversationActions.batch([two.id, other.id], in: [two, other], context: context)
            groups += ConversationActions.track(two.tracks[0], in: two, context: context)
        }
        func all(_ actions: [ConversationAction]) -> [ConversationAction] { actions.flatMap { [$0] + all($0.children) } }
        let actions = all(groups.flatMap(\.actions))
        XCTAssertTrue(actions.contains { $0.id == .process(.newAudio) } && actions.contains { $0.id == .moveTo(.work) })
        for action in actions {
            guard action.id != .showInFinder else {
                XCTAssertEqual(action.symbol, ConversationAction.showInFinderSymbol, "Finder's symbol goes through its check of the system")
                continue
            }
            try check(action.symbol, title: action.title, on: action.platforms)
        }
        // Finder's own symbol only where the system has it; macOS 15 gets one it has.
        try check(ConversationAction.finderFallbackSymbol, title: "Show in Finder", on: [.mac])
        XCTAssertEqual(releases[try XCTUnwrap(symbols[ConversationAction.finderSymbol])]?["macOS"], "26.0")
    }

    // MARK: Summarize Again's choices

    private let local = SummarizeAgainChoice(place: .thisDevice(model: "gemma/e4b"), title: "With Gemma 4 E4B")
    private let cloud = SummarizeAgainChoice(place: .cloud(modelID: "claude-sonnet-5-5"), title: "With Claude Sonnet 5.5")

    private func summarizeAgain(_ meeting: Meeting, _ choices: [SummarizeAgainChoice], platform: ConversationAction.Platform = .mac) -> ConversationAction? {
        let groups = ConversationActions.actions(for: meeting, context: .init(platform: platform, summarizeChoices: choices))
        return groups.flatMap(\.actions).first { $0.id == .reprocess }?.children.first { $0.id == .process(.summaryOnly) }
    }

    func testBehaviorSummarizeAgainIsAMenuOfItsChoicesWhereverReprocessIs() {
        for platform in [ConversationAction.Platform.mac, .iPhone] {
            let again = summarizeAgain(meeting(), [local, cloud], platform: platform)
            XCTAssertEqual(again?.children.map(\.title), ["With Gemma 4 E4B", "With Claude Sonnet 5.5"])
            XCTAssertEqual(again?.children.map(\.id), [.summarizeAgain(local), .summarizeAgain(cloud)])
        }
    }

    func testBehaviorOneChoiceOrNoneLeavesSummarizeAgainPlain() {
        XCTAssertEqual(summarizeAgain(meeting(), [local])?.children, [])
        XCTAssertEqual(summarizeAgain(meeting(), [])?.children, [])
    }

    func testBehaviorOnlyTheCloudRowHasAGlyphAndTheModelThatWroteTheSummaryIsChecked() {
        var written = meeting()
        written.summary = MeetingSummary(overview: "Shipping", modelID: "gemma/e4b")
        let rows = summarizeAgain(written, [local, cloud])?.children
        XCTAssertEqual(rows?.map(\.symbol), ["", "cloud"])
        XCTAssertEqual(rows?.map(\.isChosen), [true, false])
    }

    func testBehaviorTheChoicesFollowSummarizeAgainsAvailability() {
        let untranscribed = meeting(transcribed: false, summary: false)
        XCTAssertEqual(summarizeAgain(untranscribed, [local, cloud])?.children.map(\.availability),
                       [.unavailable("No transcript yet"), .unavailable("No transcript yet")])
    }

    func testBehaviorASelectionsSummarizeAgainStaysPlain() {
        let a = meeting(), b = meeting()
        let groups = ConversationActions.batch([a.id, b.id], in: [a, b], context: .init(platform: .mac, summarizeChoices: [local, cloud]))
        XCTAssertEqual(groups.first?.actions.first?.children, [])
    }

    func testBehaviorNotesAloneCanBeSummarizedAgainFromReprocess() {
        var notes = Meeting(title: "Notes")
        notes.notes = "Ship it on Friday"
        let reprocess = ConversationActions.actions(for: notes, context: .init(platform: .mac)).flatMap(\.actions).first { $0.id == .reprocess }
        XCTAssertEqual(reprocess?.isAvailable, true)
        XCTAssertEqual(reprocess?.children.map(\.availability), [.available, .unavailable("No recording yet"), .unavailable("No recording yet")])
    }

    // MARK: Merge with

    private func merging(_ meeting: Meeting, _ context: ConversationActions.Context) -> ConversationAction? {
        ConversationActions.actions(for: meeting, context: context).flatMap(\.actions).first { $0.id == .mergeMenu }
    }

    func testBehaviorMergeWithListsTheConversationsOfTheSameDayAndTheDayBefore() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        let noon = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 12))!
        var today = Meeting(title: "Standup"), sameDay = Meeting(title: "Planning"), yesterday = Meeting(title: "Retro"), earlier = Meeting(title: "Old")
        today.date = noon
        sameDay.date = noon.addingTimeInterval(3_600)
        yesterday.date = noon.addingTimeInterval(-86_400)
        earlier.date = noon.addingTimeInterval(-3 * 86_400)
        let candidates = ConversationActions.mergeCandidates(for: today, in: [today, sameDay, yesterday, earlier], calendar: calendar)
        XCTAssertEqual(candidates.map(\.title), ["Retro", "Planning"], "earliest first, never itself or an older day")

        let menu = merging(today, .init(platform: .mac, mergeCandidates: candidates))
        XCTAssertEqual(menu?.children.map(\.id), candidates.map { .mergeWith($0.id) })
        XCTAssertTrue(menu?.children[0].title.hasPrefix("Retro · ") == true, "with its day and time: \(menu?.children[0].title ?? "")")
        XCTAssertEqual(menu?.isAvailable, true)
        XCTAssertEqual(merging(today, .init(platform: .mac))?.availability, .unavailable("No other conversations that day"))
        XCTAssertEqual(merging(today, .init(platform: .mac, isRecording: true, mergeCandidates: candidates))?.availability,
                       .unavailable("Recording now"), "waits as Merge… does")
    }

    func testBehaviorMergeWithLeavesOutWhatThePersonalLockHidesAndWhatMergeWouldRefuse() {
        let calendar = Calendar(identifier: .gregorian)
        let noon = calendar.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 12))!
        var today = Meeting(title: "Standup"), locked = Meeting(title: "Therapy"), recording = Meeting(title: "Live"),
            merging = Meeting(title: "Joining"), fine = Meeting(title: "Planning"), onMac = Meeting(title: "On a Mac")
        today.date = noon; locked.date = noon; recording.date = noon; merging.date = noon; fine.date = noon; onMac.date = noon
        recording.status = .recording
        let all = [today, locked, recording, merging, fine, onMac]
        let candidates = ConversationActions.mergeCandidates(
            for: today, in: all, calendar: calendar,
            context: { ConversationActions.Context(platform: .iPhone, isRecording: $0.id == onMac.id) },
            merging: [merging.id], hidden: { $0.id == locked.id })
        XCTAssertEqual(Set(candidates.map(\.title)), ["Planning"], "never a hidden one, or one Merge… would wait for")
    }

    func testBehaviorMergeWithWaitsWhileTheConversationIsRecordingOrMerging() {
        var live = meeting()
        live.status = .recording
        let candidate = MergeCandidate(id: UUID(), title: "Planning", date: Date())
        XCTAssertEqual(merging(live, .init(platform: .mac, mergeCandidates: [candidate]))?.availability, .unavailable("Recording now"))
        XCTAssertEqual(merging(meeting(), .init(platform: .mac, mergeCandidates: [candidate], isMerging: true))?.availability,
                       .unavailable("Merging now"))
    }

    func testBehaviorAnUntitledConversationInMergeWithUsesTheUntitledWording() {
        let candidate = MergeCandidate(id: UUID(), title: "", date: Date())
        let menu = merging(meeting(), .init(platform: .mac, mergeCandidates: [candidate]))
        XCTAssertTrue(menu?.children[0].title.hasPrefix("Untitled Conversation · ") == true)
    }

    func testBehaviorIdentifySpeakersAgainNeedsARecording() {
        var notes = Meeting(title: "Notes")
        notes.notes = "Ship it"
        notes.transcripts = [TrackTranscript(trackID: UUID(), segments: [])]
        let modes = ConversationActions.actions(for: notes, context: .init(platform: .mac)).flatMap(\.actions).first { $0.id == .reprocess }?.children
        XCTAssertEqual(modes?.first { $0.id == .process(.speakerRefresh) }?.availability, .unavailable("No recording yet"))
    }
}
