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
        let id = state.newMeeting(title: "Planning")
        for (index, source) in [AudioSource.microphone, .systemAudio].enumerated() {
            let url = root.appendingPathComponent("recording-\(index).caf")
            try SyntheticAudio.write(SyntheticAudio.syllables(level: -18, seconds: 8 + Double(index)), to: url)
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
        return (state, meeting)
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
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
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

    func testBehaviorRecoveryStillPlaysTheSelectedRecordingAfterCompression() async throws {
        let (state, meeting) = try await fixture(allowsBackgroundWork: false)
        let track = meeting.tracks[1], library = state.library
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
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
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
        XCTAssertTrue(state.problem?.message.contains("Settings") == true)
        state.dismissProblem()
        state.library.setRecordingCompression(.after30Days)
        await state.compressRecordingNow(track, in: meeting.id)
        XCTAssertTrue(state.problem?.message.contains("transcription model") == true)
        XCTAssertEqual(state.library.meeting(meeting.id)?.tracks, meeting.tracks)
        XCTAssertNil(state.compressionActivity)
        XCTAssertEqual(state.library.compressionAttempts(), [:])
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
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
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
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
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
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
        XCTAssertTrue(state.isStartingRecording)
        XCTAssertEqual(state.library.meeting(meeting.id)?.tracks, meeting.tracks)
        XCTAssertEqual(try AudioDigest.sha256(fileURL: original), track.sha256)
        XCTAssertNotNil(state.problem)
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
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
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
        await state.compressRecordingNow(track, in: meeting.id, listener: listener)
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
