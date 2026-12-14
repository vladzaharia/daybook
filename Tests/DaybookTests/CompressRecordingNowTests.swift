import AVFoundation
import DaybookCore
@testable import DaybookKit
import DaybookTestSupport
import Foundation
import XCTest
@testable import Daybook

@MainActor
final class CompressRecordingNowTests: XCTestCase {
    private let listener = RecordingCompressionListener(model: "parakeet/test", isDeterministic: true) { _, spans in
        spans.map { _ in "We agreed on the date." }
    }

    /// A just-processed conversation with two distinct PCM recordings. Only recognition is faked.
    private func fixture(allowsBackgroundWork: Bool = true) async throws -> (AppState, Meeting) {
        let root = makeTemporaryFolder("DaybookCompressNow")
        var environment = MacEnvironment.inert
        environment.allowsBackgroundWork = { allowsBackgroundWork }
        let state = AppState(libraryURL: root, defaults: makeTestDefaults(), environment: environment)
        await state.initialize()
        return (state, try await addConversation(to: state, title: "Planning"))
    }

    private func addConversation(to state: AppState, title: String) async throws -> Meeting {
        let duration = Double(8 + 2 * state.meetings.count)
        let id = state.newMeeting(title: title)
        for (index, source) in [AudioSource.microphone, .systemAudio].enumerated() {
            let url = state.library.rootURL.appendingPathComponent("\(id)-\(index).caf")
            try SyntheticAudio.write(SyntheticAudio.syllables(level: -18, seconds: duration + Double(index)), to: url)
            await state.library.acquireLock()
            defer { state.library.releaseLock() }
            _ = try await state.library.ingest(url, into: id, provenance: .file(source: source))
        }
        state.update(id) { meeting in
            meeting.transcripts = meeting.tracks.map { track in
                let segment = TranscriptSegment(trackID: track.id, start: 0, end: 4, text: "We agreed on the date.", speakerID: "s1")
                return TrackTranscript(trackID: track.id, segments: [segment])
            }
            meeting.unifiedTranscript = meeting.transcripts.flatMap(\.segments)
            meeting.speakers = [Speaker(id: "s1", name: "Speaker 1")]
            meeting.summary = MeetingSummary(overview: "A date was set.")
            meeting.status = .ready
        }
        try await state.library.flushDurably()
        let meeting = try XCTUnwrap(state.library.meeting(id))
        XCTAssertEqual(meeting.tracks.count, 2)
        XCTAssertEqual(state.processingStatus(for: meeting), .done)
        return meeting
    }

    func testBehaviorTheMacsIdentityAloneDoesNotMeanALibraryHasSynced() async throws {
        let root = makeTemporaryFolder("DaybookLocalCompression")
        let state = AppState(libraryURL: root, defaults: makeTestDefaults())
        await state.initialize()
        XCTAssertNotNil(ReplicaIdentity.read(in: root))
        XCTAssertEqual(state.library.compressionSync, .local)
        let checkpoint = root.appendingPathComponent("Sync/\(UUID().uuidString)-\(state.sync.deviceID).json")
        try Data("{}".utf8).write(to: checkpoint)
        XCTAssertEqual(state.library.compressionSync, .unknown, "a disconnected library still waits for sync")
    }

    func testBehaviorCompressNowReplacesOnlyTheChosenTrackDuringTheFirstWeek() async throws {
        let (state, meeting) = try await fixture(allowsBackgroundWork: false)
        XCTAssertFalse(state.mayCompressRecordings, "automatic work would wait for power")
        let library = state.library, track = meeting.tracks[1]
        library.setRecordingCompression(.after90Days)
        let start = state.compressionStartDate(library: "local")
        let original = try await library.audioURL(for: track, in: meeting.id)
        let sibling = try await library.audioURL(for: meeting.tracks[0], in: meeting.id)
        let context = MeetingInspector.context(state, meeting)
        let item = ConversationActions.track(track, in: meeting, context: context, storage: AudioCompressor.storage(of: original))
            .flatMap(\.actions).first { $0.id == .compressRecording }
        XCTAssertEqual(item?.availability, .available)
        state.askToCompress([meeting], only: track)
        let request = try XCTUnwrap(state.window.confirmingCompression)
        XCTAssertEqual(request.selections, [.init(meetingID: meeting.id, tracks: [track])])
        state.window.confirmingCompression = nil
        await state.compressAudioNow(request.selections, listener: listener)
        XCTAssertNil(state.problem)
        XCTAssertNil(state.compressionActivity)
        let after = try XCTUnwrap(library.meeting(meeting.id))
        let copy = after.tracks[1]
        let encoding = try XCTUnwrap(copy.encoding)
        XCTAssertEqual(encoding.previousSHA256, track.sha256)
        XCTAssertEqual(encoding.previousRelativePath, track.relativePath)
        XCTAssertEqual(encoding.transcriptCheck?.model, listener.model)
        XCTAssertEqual(encoding.transcriptCheck?.ran, true)
        XCTAssertLessThan(try XCTUnwrap(encoding.size), try XCTUnwrap(encoding.previousSize))
        let file = try await library.audioURL(for: copy, in: meeting.id)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: file), copy.sha256)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(after.tracks[0], meeting.tracks[0])
        XCTAssertEqual(try AudioDigest.sha256(fileURL: sibling), meeting.tracks[0].sha256)
        XCTAssertEqual(after.updatedAt, meeting.updatedAt)
        XCTAssertEqual(after.transcripts, meeting.transcripts)
        XCTAssertEqual(after.unifiedTranscript, meeting.unifiedTranscript)
        XCTAssertEqual(after.summary, meeting.summary)
        XCTAssertEqual(library.recordingCompression, .after90Days)
        XCTAssertEqual(state.compressionStartDate(library: "local"), start)
        let reopened = LibraryController(rootURL: library.rootURL, sync: nil)
        try await reopened.load()
        XCTAssertEqual(reopened.meeting(meeting.id)?.tracks, after.tracks)
    }

    func testBehaviorTheMenuCompressesTheClickedRowWithItsWarningAndCompletedRequestIntact() async throws {
        let (state, meeting) = try await fixture(allowsBackgroundWork: false)
        let warning = "The summary model omitted a section."
        let request = ProcessingRequest(meetingID: meeting.id, mode: .summaryOnly, requestedBy: .init(id: "phone", name: "Phone"),
                                        createdAt: meeting.date.addingTimeInterval(-1))
        state.update(meeting.id) {
            $0.errorMessage = warning
            $0.processingRequests = [request]
        }
        try await state.library.flushDurably()
        let clicked = try XCTUnwrap(state.library.meeting(meeting.id))
        XCTAssertEqual(state.processingStatus(for: clicked), .done)
        let other = state.newMeeting(title: "Open conversation")
        state.window.openID = other
        let action = ConversationActions.compressAudio(clicked, context: MacActions.context(state, clicked))
        XCTAssertTrue(action.isAvailable)
        MacActions.perform(action.id, on: [clicked.id], state: state, undoManager: UndoManager()) { _, _ in XCTFail() }
        let selected = try XCTUnwrap(state.window.confirmingCompression)
        XCTAssertEqual(selected.selections, [.init(meetingID: clicked.id, tracks: clicked.presentTracks)])
        XCTAssertEqual(state.window.openID, other)
        XCTAssertEqual(state.library.meeting(clicked.id)?.tracks, clicked.tracks, "confirmation still pending")
        state.window.confirmingCompression = nil
        await state.compressAudioNow(selected.selections, listener: listener)
        XCTAssertNil(state.problem)
        let stored = try XCTUnwrap(state.library.meeting(clicked.id))
        XCTAssertEqual(stored.tracks.map(\.isCompressed), [true, true])
        XCTAssertEqual(stored.tracks.map { $0.encoding?.previousSHA256 }, clicked.tracks.map { Optional($0.sha256) })
        XCTAssertEqual(stored.errorMessage, warning)
        XCTAssertEqual(stored.processingRequests, [request])
        XCTAssertEqual(state.window.openID, other)
    }

    func testBehaviorBulkCompressionUsesOneSelectionAndLeavesExistingCopiesAlone() async throws {
        let (state, first) = try await fixture(allowsBackgroundWork: false)
        let second = try await addConversation(to: state, title: "Review")
        let third = try await addConversation(to: state, title: "Other")
        await state.compressAudioNow([.init(meetingID: first.id, tracks: [first.tracks[0]])], listener: listener)
        let existing = try XCTUnwrap(state.library.meeting(first.id)?.tracks[0])
        XCTAssertTrue(existing.isCompressed)
        state.window.selection = [first.id, second.id]
        MacActions.perform(.compressRecording, on: Array(state.window.selection), state: state, undoManager: UndoManager()) { _, _ in XCTFail() }
        let request = try XCTUnwrap(state.window.confirmingCompression)
        XCTAssertEqual(request.title, "Compress audio in 2 conversations?")
        XCTAssertEqual(request.selections.first(where: { $0.meetingID == first.id })?.tracks, [first.tracks[1]])
        XCTAssertEqual(request.selections.first(where: { $0.meetingID == second.id })?.tracks, second.tracks)
        state.window.confirmingCompression = nil
        state.window.selection = [third.id]
        await state.compressAudioNow(request.selections, listener: listener)
        XCTAssertNil(state.problem)
        XCTAssertNil(state.compressionActivity)
        let copies = try XCTUnwrap(state.library.meeting(second.id)?.tracks) + [try XCTUnwrap(state.library.meeting(first.id)?.tracks[1])]
        let savings = try copies.reduce(Int64(0)) { try $0 + XCTUnwrap($1.encoding?.previousSize) - XCTUnwrap($1.encoding?.size) }
        XCTAssertTrue(state.noticeLines.contains("3 of 3 recordings compressed. Saved \(ByteCountFormatter.string(fromByteCount: savings, countStyle: .file))."))
        XCTAssertEqual(state.library.meeting(first.id)?.tracks[0], existing)
        XCTAssertEqual(state.library.meeting(first.id)?.tracks[1].encoding?.previousSHA256, first.tracks[1].sha256)
        XCTAssertEqual(state.library.meeting(second.id)?.tracks.map(\.isCompressed), [true, true])
        XCTAssertEqual(state.library.meeting(third.id)?.tracks, third.tracks)
        let reopened = LibraryController(rootURL: state.library.rootURL, sync: nil)
        try await reopened.load()
        for id in [first.id, second.id, third.id] {
            XCTAssertEqual(reopened.meeting(id)?.tracks, state.library.meeting(id)?.tracks)
        }
    }

    func testBehaviorBulkCompressionSkipsUnfinishedWorkAndContinuesWithReadyConversations() async throws {
        let (state, first) = try await fixture(allowsBackgroundWork: false)
        let second = try await addConversation(to: state, title: "Ready")
        state.askToCompress([first, second])
        let request = try XCTUnwrap(state.window.confirmingCompression)
        state.window.confirmingCompression = nil
        // A request arrived from another device after the confirmation was shown.
        let processing = ProcessingRequest(meetingID: first.id, mode: .summaryOnly, requestedBy: .init(id: "phone", name: "Phone"))
        state.update(first.id) { $0.processingRequests = [processing] }
        await state.compressAudioNow(request.selections, listener: listener)
        XCTAssertNil(state.problem)
        XCTAssertEqual(state.library.meeting(first.id)?.processingRequests, [processing])
        XCTAssertEqual(state.library.meeting(first.id)?.tracks, first.tracks)
        XCTAssertEqual(state.library.meeting(second.id)?.tracks.map(\.isCompressed), [true, true])
        XCTAssertTrue(state.noticeLines.contains { $0.hasPrefix("2 of 4 recordings compressed.") })
    }

    func testBehaviorStoppingDuringTheSecondRecordingKeepsThatOriginalAndSkipsTheRest() async throws {
        let (state, first) = try await fixture(allowsBackgroundWork: false)
        let second = try await addConversation(to: state, title: "Review")
        state.askToCompress([first, second])
        let request = try XCTUnwrap(state.window.confirmingCompression)
        state.window.confirmingCompression = nil
        state.library.compressionFault = { [unowned state] step in
            guard step == .listened else { return }
            MainActor.assumeIsolated {
                if state.compressionActivity == .requested(meetingID: first.id, trackID: first.tracks[1].id, index: 2, total: 4) {
                    state.requestedCompression?.cancel()
                }
            }
        }
        let work = Task { await state.compressAudioNow(request.selections, listener: listener) }
        state.requestedCompression = work
        await work.value
        state.requestedCompression = nil
        XCTAssertTrue(work.isCancelled)
        XCTAssertNil(state.problem)
        XCTAssertNil(state.compressionActivity)
        XCTAssertTrue(state.noticeLines.contains { $0.hasPrefix("Stopped. 1 of 4 recordings compressed.") })
        XCTAssertEqual(state.library.meeting(first.id)?.tracks[0].encoding?.previousSHA256, first.tracks[0].sha256)
        XCTAssertEqual(state.library.meeting(first.id)?.tracks[1], first.tracks[1])
        XCTAssertEqual(state.library.meeting(second.id)?.tracks, second.tracks)
        let retained = try await state.library.audioURL(for: first.tracks[1], in: first.id)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: retained), first.tracks[1].sha256)
        XCTAssertEqual(state.library.compressionAttempts(), [:])
    }

    func testBehaviorBothOriginalsWaitForTheirOwnUploadedCopiesInASyncedLibrary() async throws {
        let (state, meeting) = try await fixture()
        let cloud = makeTemporaryFolder("DaybookBulkCompressionSync")
        state.sync.syncDebounce = nil
        try state.sync.connect(to: cloud, monitorChanges: false)
        defer { state.sync.disconnect() }
        await state.synchronizeLibrary()
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: meeting.tracks)], listener: listener)
        XCTAssertNil(state.problem)
        let copies = try XCTUnwrap(state.library.meeting(meeting.id)?.tracks)
        XCTAssertEqual(copies.map(\.isCompressed), [true, true])
        for track in meeting.tracks {
            let url = try await state.library.audioURL(for: track, in: meeting.id)
            XCTAssertEqual(try AudioDigest.sha256(fileURL: url), track.sha256)
        }
        await state.synchronizeLibrary()
        await state.compressOlderRecordings()
        for (original, copy) in zip(meeting.tracks, copies) {
            let url = try await state.library.audioURL(for: original, in: meeting.id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
            let uploaded = cloud.appendingPathComponent("Blobs/\(copy.sha256)")
            XCTAssertEqual(try AudioDigest.sha256(fileURL: uploaded), copy.sha256)
        }
    }

    func testBehaviorUploadingTheFirstCopyDuringABatchDoesNotStopTheSecondRecording() async throws {
        let (state, meeting) = try await fixture(allowsBackgroundWork: false)
        let cloud = makeTemporaryFolder("DaybookCompressionDuringSync")
        state.sync.syncDebounce = nil
        try state.sync.connect(to: cloud, monitorChanges: false)
        defer { state.sync.disconnect() }
        await state.synchronizeLibrary()
        // Start the upload requested by each save immediately, so the first overlaps the next track.
        state.sync.syncDebounce = .zero
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: meeting.tracks)], listener: listener)
        await state.sync.awaitIdle()
        XCTAssertNil(state.problem)
        let after = try XCTUnwrap(state.library.meeting(meeting.id))
        XCTAssertEqual(after.tracks.map(\.isCompressed), [true, true])
        XCTAssertEqual(after.transcripts, meeting.transcripts)
        for track in after.tracks {
            let file = cloud.appendingPathComponent("Blobs/\(track.sha256)")
            XCTAssertEqual(try AudioDigest.sha256(fileURL: file), track.sha256)
        }
    }

    func testBehaviorRecoveryStillPlaysTheSelectedRecordingAfterCompression() async throws {
        let (state, meeting) = try await fixture(allowsBackgroundWork: false)
        let track = meeting.tracks[1], library = state.library
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        let copy = try XCTUnwrap(library.meeting(meeting.id)?.tracks[1])
        XCTAssertEqual(copy.encoding?.previousSHA256, track.sha256)
        let original = try await library.audioURL(for: track, in: meeting.id)
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))

        // Lose the primary before the next edit. The previous snapshot still needs playable audio.
        let primary = library.rootURL.appendingPathComponent("Meetings/\(meeting.id.uuidString)/meeting.json")
        try Data("{".utf8).write(to: primary, options: .atomic)
        let reopened = LibraryController(rootURL: library.rootURL, sync: nil)
        try await reopened.load()
        let recovered = try XCTUnwrap(reopened.meeting(meeting.id))
        XCTAssertEqual(recovered.tracks[0], meeting.tracks[0])
        XCTAssertEqual(recovered.tracks[1], copy)
        XCTAssertEqual(recovered.transcripts, meeting.transcripts)
        let audio = try await reopened.audioURL(for: recovered.tracks[1], in: meeting.id)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: audio), copy.sha256)
        let file = try AVAudioFile(forReading: audio)
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 1_024))
        try file.read(into: buffer)
        XCTAssertGreaterThan(buffer.frameLength, 0)
    }

    func testBehaviorNeverAndMissingSpeechModelKeepTheOriginalAndSayWhy() async throws {
        let (state, meeting) = try await fixture()
        let track = meeting.tracks[0]
        state.library.setRecordingCompression(.never)
        XCTAssertNotNil(MeetingInspector.context(state, meeting).compressionUnavailable)
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        XCTAssertTrue(state.problem?.message.contains("Settings") == true)
        state.dismissProblem()
        state.library.setRecordingCompression(.after30Days)
        // Choosing one click skips only the question. The speech check still applies.
        state.preferences.set(false, forKey: AppState.Preference.confirmCompression)
        state.askToCompress([meeting])
        XCTAssertNil(state.window.confirmingCompression)
        let job = try XCTUnwrap(state.requestedCompression)
        await job.value
        XCTAssertNil(state.requestedCompression)
        XCTAssertTrue(state.problem?.message.contains("transcription model") == true)
        XCTAssertEqual(state.library.meeting(meeting.id)?.tracks, meeting.tracks)
        XCTAssertNil(state.compressionActivity)
        XCTAssertEqual(state.library.compressionAttempts(), [:])
    }

    func testBehaviorAnIdleSoundAnalysisCannotRewriteTheTranscriptDuringCompression() async throws {
        let (state, meeting) = try await fixture(allowsBackgroundWork: false)
        state.backgroundListeningDelay = .seconds(3_600)
        state.listenToEarlierRecordingsWhenIdle()
        let idle = try XCTUnwrap(state.backgroundListening)
        defer { state.backgroundListening?.cancel() }
        state.library.compressionFault = { [unowned state] step in
            guard step == .listened else { return }
            MainActor.assumeIsolated {
                XCTAssertTrue(idle.isCancelled)
                XCTAssertFalse(state.mayListenToEarlierRecordings)
            }
        }
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: meeting.tracks)], listener: listener)
        XCTAssertEqual(state.library.meeting(meeting.id)?.tracks.map(\.isCompressed), [true, true])
        XCTAssertTrue(state.mayListenToEarlierRecordings)
        XCTAssertFalse(try XCTUnwrap(state.backgroundListening).isCancelled)
    }

    func testBehaviorAnEditWhileCheckingTheCopyStopsAnImmediateRequest() async throws {
        let (state, meeting) = try await fixture()
        let track = meeting.tracks[0]
        state.library.compressionFault = { [unowned state] step in
            guard step == .listened else { return }
            MainActor.assumeIsolated {
                XCTAssertEqual(MeetingInspector.context(state, meeting).compressingTrackID, track.id)
                state.update(meeting.id) { $0.title = "Changed during compression" }
            }
        }
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        let after = try XCTUnwrap(state.library.meeting(meeting.id))
        XCTAssertEqual(after.title, "Changed during compression")
        XCTAssertEqual(after.tracks, meeting.tracks)
        XCTAssertNotNil(state.problem)
        XCTAssertNil(state.compressionActivity)
        XCTAssertEqual(state.library.compressionAttempts(), [:])
    }

    func testBehaviorAnEditWhileInstallingTheCopyKeepsTheOriginal() async throws {
        let (state, meeting) = try await fixture()
        let track = meeting.tracks[0]
        let original = try await state.library.audioURL(for: track, in: meeting.id)
        state.library.compressionFault = { [unowned state] step in
            guard step == .renamed else { return }
            MainActor.assumeIsolated {
                state.update(meeting.id) { $0.title = "Changed at the last moment" }
            }
        }
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        let after = try XCTUnwrap(state.library.meeting(meeting.id))
        XCTAssertEqual(after.title, "Changed at the last moment")
        XCTAssertFalse(after.tracks[0].isCompressed)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: original), track.sha256)
        XCTAssertNotNil(state.problem)
    }

    func testBehaviorRecordingStartsWhileInstallingTheCopy() async throws {
        let (state, meeting) = try await fixture()
        let track = meeting.tracks[0]
        let original = try await state.library.audioURL(for: track, in: meeting.id)
        state.library.compressionFault = { [unowned state] step in
            guard step == .renamed else { return }
            MainActor.assumeIsolated { state.isStartingRecording = true }
        }
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        XCTAssertTrue(state.isStartingRecording)
        XCTAssertEqual(state.library.meeting(meeting.id)?.tracks, meeting.tracks)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: original), track.sha256)
        XCTAssertNotNil(state.problem)
    }

    func testBehaviorANameGivenBeforeVoiceAnalysisKeepsItsSpeechAndLetsBothRecordingsCompress() async throws {
        let (state, meeting) = try await fixture()
        let library = state.library, track = meeting.tracks[0]
        state.speakerProfileCoordinator.delay = .seconds(3_600)
        defer { state.speakerProfileCoordinator.stop() }
        library.update(meeting.id) { conversation in
            conversation.speakers = [Speaker(id: "s1", name: "Speaker 1", sourceTrackID: track.id)]
            conversation.transcripts[0].segments[0].start = 1
            conversation.transcripts[0].segments[0].end = 7
            conversation.transcripts[1].segments = []
            conversation.unifiedTranscript = conversation.transcripts[0].segments
        }
        library.renameSpeaker("s1", to: "Maya", in: meeting.id)
        let original = try await library.audioURL(for: track, in: meeting.id)
        let reference = try await VoiceClipAudio.extract(from: original, spans: [.init(start: 1, end: 7)], into: library.rootURL)
        defer { try? FileManager.default.removeItem(at: reference.url) }
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: meeting.tracks)], listener: listener)
        let after = try XCTUnwrap(library.meeting(meeting.id))
        XCTAssertNil(state.problem)
        XCTAssertTrue(after.tracks.allSatisfy(\.isCompressed))
        XCTAssertTrue(after.awaitsVoiceForNamedSpeaker)
        XCTAssertTrue((library.metadata.voiceprints ?? []).isEmpty)
        let clip = try XCTUnwrap(after.voiceClips?.first)
        XCTAssertEqual(clip.sha256, reference.sha256)
        XCTAssertEqual(clip.originalSHA256, track.sha256)
        let net = try after.tracks.reduce(-clip.size) { try $0 + XCTUnwrap($1.encoding?.previousSize) - XCTUnwrap($1.encoding?.size) }
        let savings = net > 0 ? " Saved \(ByteCountFormatter.string(fromByteCount: net, countStyle: .file))." : ""
        XCTAssertTrue(state.noticeLines.contains("2 of 2 recordings compressed." + savings))
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        let now = Date()
        await library.reconcileVoiceClips(now: now)
        await library.reconcileVoiceClips(now: now.addingTimeInterval(2 * VoiceClips.orphanGrace))
        let kept = try XCTUnwrap(library.meeting(meeting.id)?.voiceClips?.first)
        let file = try XCTUnwrap(kept.fileURL(in: meeting.id, root: library.rootURL))
        XCTAssertEqual(try AudioDigest.sha256(fileURL: file), reference.sha256)
        // The speaker model arrives later. The only audio it should hear is this clip, never the AAC.
        let inference = FakeInference()
        state.sources.inference = inference
        try inference.voice(file, [1, 0])
        let key = try XCTUnwrap(ModelRouting.withDefaultVoiceEmbedder(state.modelSelections, catalog: state.modelCatalog,
                                                                      engines: state.runtime.engines)[.speakerEmbedding])
        state.installedModels.insert(key)
        XCTAssertNotNil(state.voiceProfileModel)
        state.giveVoicesWhenIdle()
        await state.voicingTask?.value
        XCTAssertEqual(inference.embedded, [kept.sha256])
        XCTAssertEqual(library.meeting(meeting.id)?.speakers.first?.embedding, [1, 0])
        await state.speakerProfileCoordinator.refresh(waitForCurrent: true)
        XCTAssertEqual(library.speakerProfiles.map(\.name), ["Maya"])
        let print = try XCTUnwrap(library.metadata.voiceprints?.compactMap(\.value).first)
        let sample = await library.voiceSample(for: print)
        XCTAssertEqual(sample?.url, file)
        XCTAssertEqual(sample?.spans, [VoiceClipSpan(start: 0, end: 6)])
        XCTAssertEqual(library.meeting(meeting.id)?.voiceClips, [kept])
    }

    func testBehaviorAPartialVoicePassWaitsForADamagedClipAndUsesItWhenRestored() async throws {
        let (state, meeting) = try await fixture()
        let library = state.library, track = meeting.tracks[0]
        state.speakerProfileCoordinator.delay = .seconds(3_600)
        defer { state.speakerProfileCoordinator.stop() }
        library.update(meeting.id) { conversation in
            conversation.speakers.append(Speaker(id: "s2", name: "Speaker 2", sourceTrackID: track.id))
            conversation.transcripts[0].segments.append(TranscriptSegment(trackID: track.id, start: 5, end: 7, text: "Good.", speakerID: "s2"))
            conversation.transcripts[1].segments = []
            conversation.unifiedTranscript = conversation.transcripts[0].segments
            conversation.giveVoices(["s2": [0, 1]], space: FakeInference.voiceSpace, model: "test")
        }
        library.renameSpeaker("s1", to: "Maya", in: meeting.id)
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        let after = try XCTUnwrap(library.meeting(meeting.id))
        XCTAssertTrue(after.tracks[0].isCompressed)
        let clip = try XCTUnwrap(after.voiceClips?.first)
        let file = try XCTUnwrap(clip.fileURL(in: meeting.id, root: library.rootURL))
        let original = try Data(contentsOf: file)
        let inference = FakeInference()
        state.sources.inference = inference
        try inference.voice(file, [1, 0])
        let key = try XCTUnwrap(ModelRouting.withDefaultVoiceEmbedder(state.modelSelections, catalog: state.modelCatalog,
                                                                      engines: state.runtime.engines)[.speakerEmbedding])
        state.installedModels.insert(key)
        try Data("damaged".utf8).write(to: file, options: .atomic)
        state.giveVoicesWhenIdle()
        await state.voicingTask?.value
        XCTAssertNil(library.meeting(meeting.id)?.speakers.first?.embedding)
        XCTAssertTrue(inference.embedded.isEmpty, "Neither the damaged clip nor the compressed recording can teach Maya")
        XCTAssertNil(state.voicingID, "Wait for the file to change before trying again")
        try original.write(to: file, options: .atomic)
        state.giveVoicesWhenIdle()
        await state.voicingTask?.value
        XCTAssertEqual(inference.embedded, [clip.sha256])
        XCTAssertEqual(library.meeting(meeting.id)?.speakers.map(\.embedding), [[1, 0], [0, 1]])
    }

    func testBehaviorAClipFailureKeepsTheOriginalAndAManualRetryCanRecoverImmediately() async throws {
        let (state, meeting) = try await fixture()
        let library = state.library, track = meeting.tracks[0]
        let url = try await library.audioURL(for: track, in: meeting.id)
        library.update(meeting.id) { conversation in
            conversation.speakers = [Speaker(id: "s1", name: "Speaker 1", sourceTrackID: track.id)]
            conversation.transcripts[1].segments = []
            conversation.unifiedTranscript = conversation.transcripts[0].segments
        }
        library.renameSpeaker("s1", to: "Sam", in: meeting.id)
        library.voiceClipFault = { step in if step == .placed { throw CocoaError(.fileWriteOutOfSpace) } }
        let selection = AppState.CompressionSelection(meetingID: meeting.id, tracks: [track])
        await state.compressAudioNow([selection], listener: listener)
        XCTAssertEqual(state.problem?.message, "Daybook couldn’t save a verified voice clip. The original is unchanged.")
        XCTAssertNil(library.meeting(meeting.id)?.voiceClips)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: url), track.sha256)
        library.voiceClipFault = nil
        state.problem = nil
        let background = await library.makeVoiceClips(olderThan: .distantFuture)
        XCTAssertEqual(background, 0, "Only an explicit retry bypasses the wait")
        await state.compressAudioNow([selection], listener: listener)
        XCTAssertNil(state.problem)
        XCTAssertEqual(library.meeting(meeting.id)?.voiceClips?.first?.originalSHA256, track.sha256)
        XCTAssertEqual(library.meeting(meeting.id)?.tracks.first?.isCompressed, true)
    }

    func testBehaviorNoCleanPassageExplainsTheHoldAndDoesNotTeachOverlappingVoices() async throws {
        let (state, meeting) = try await fixture()
        let library = state.library, track = meeting.tracks[0]
        library.update(meeting.id) { conversation in
            conversation.speakers = [Speaker(id: "s1", name: "Speaker 1", sourceTrackID: track.id)]
            conversation.transcripts[0].segments.append(TranscriptSegment(trackID: track.id, start: 0, end: 5, text: "Overlapping"))
            conversation.transcripts[1].segments = []
            conversation.unifiedTranscript = conversation.transcripts[0].segments
        }
        library.renameSpeaker("s1", to: "Sam", in: meeting.id)
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: meeting.tracks)], listener: listener)
        XCTAssertEqual(state.problem?.message, "Daybook couldn’t find a passage where the speaker talks alone. The original is unchanged.")
        XCTAssertNil(library.meeting(meeting.id)?.voiceClips)
        XCTAssertEqual(library.meeting(meeting.id)?.tracks, meeting.tracks)
    }

    func testBehaviorANameJustGivenGetsALosslessClipBeforeTheOriginalGoes() async throws {
        let (state, meeting) = try await fixture()
        let library = state.library, track = meeting.tracks[0]
        // Give the name and immediately ask for compression, before the scheduled reconciliation.
        state.speakerProfileCoordinator.delay = .seconds(3_600)
        defer { state.speakerProfileCoordinator.stop() }
        library.update(meeting.id) { conversation in
            conversation.speakers = [Speaker(id: "s1", name: "Speaker 1", sourceTrackID: track.id,
                                             embedding: [1, 0], embeddingModelID: "space")]
            conversation.transcripts[0].segments[0].end = 7
            conversation.transcripts[1].segments = []
            conversation.unifiedTranscript = conversation.transcripts[0].segments
        }
        library.renameSpeaker("s1", to: "Maya", in: meeting.id)
        XCTAssertTrue(state.speakerProfileCoordinator.pendingVoiceWork.unsettled)
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        let after = try XCTUnwrap(library.meeting(meeting.id))
        XCTAssertNil(state.problem)
        XCTAssertTrue(after.tracks[0].isCompressed)
        let clip = try XCTUnwrap(after.voiceClips?.first)
        XCTAssertEqual(clip.originalSHA256, track.sha256)
        XCTAssertEqual(clip.trackID, track.id)
        XCTAssertEqual(clip.speakerID, "s1")
        let held = await library.holdingBackVoiceprints()
        XCTAssertTrue(held.isEmpty)
    }

    func testBehaviorRequestDuringAScheduledVoiceRefreshWaitsForThatRefresh() async throws {
        let (state, meeting) = try await fixture(allowsBackgroundWork: false)
        let coordinator = state.speakerProfileCoordinator
        coordinator.delay = .seconds(3_600)
        defer { coordinator.stop() }
        // As on launch, a scheduled refresh is reading its snapshot when the user clicks.
        await withCheckedContinuation { ready in
            Task {
                ready.resume()
                await coordinator.refresh()
            }
        }
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [meeting.tracks[0]])], listener: listener)
        XCTAssertNil(state.problem)
        XCTAssertEqual(state.library.meeting(meeting.id)?.tracks.first?.encoding?.previousSHA256, meeting.tracks[0].sha256)
    }

    func testBehaviorEarlyCleanupWaitsForUploadAndTouchesOnlyTheRequestedRecording() async throws {
        let (state, meeting) = try await fixture()
        let cloud = makeTemporaryFolder("DaybookCompressionSync")
        state.sync.syncDebounce = nil
        try state.sync.connect(to: cloud, monitorChanges: false)
        defer { state.sync.disconnect() }
        let library = state.library, track = meeting.tracks[0], sibling = meeting.tracks[1]
        let original = try await library.audioURL(for: track, in: meeting.id)
        let other = try await library.audioURL(for: sibling, in: meeting.id)
        await state.synchronizeLibrary()
        let libraryID = await state.compressionLibrary()
        let start = state.compressionStartDate(library: try XCTUnwrap(libraryID))
        // A different compression already has both files here. Its original must wait for a normal pass.
        await state.speakerProfileCoordinator.refresh()
        XCTAssertFalse(state.speakerProfileCoordinator.pendingVoiceWork.unsettled)
        let done = await library.compressRecordings([sibling.id], in: meeting.id, device: state.sync.deviceID, listener: listener)
        XCTAssertEqual(done, [sibling.id])
        await state.synchronizeLibrary()
        await state.compressAudioNow([.init(meetingID: meeting.id, tracks: [track])], listener: listener)
        XCTAssertNil(state.problem)
        let copy = try XCTUnwrap(library.meeting(meeting.id)?.tracks.first { $0.id == track.id })
        XCTAssertTrue(copy.isCompressed)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: original), track.sha256)
        await state.synchronizeLibrary()
        XCTAssertTrue(FileManager.default.fileExists(atPath: cloud.appendingPathComponent("Blobs/\(copy.sha256)").path))
        library.setRecordingCompression(.never)
        await state.compressOlderRecordings()
        XCTAssertTrue(FileManager.default.fileExists(atPath: original.path))
        library.setRecordingCompression(.after30Days)
        await state.compressOlderRecordings()
        XCTAssertFalse(FileManager.default.fileExists(atPath: original.path))
        XCTAssertEqual(try AudioDigest.sha256(fileURL: other), sibling.sha256)
        XCTAssertEqual(state.compressionStartsAt, start)
    }
}
