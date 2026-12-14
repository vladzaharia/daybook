import DaybookCore
import DaybookIntelligence
import DaybookKit
import Foundation

/// Speaker profiles on the Mac (docs/architecture.md, "Speakers and profiles"): names given on any
/// device teach profiles, and profiles label speakers in every conversation, with the voice-matching
/// thresholds from Settings › Models.
extension AppState {
    /// Labels and suggestions use Voice Matching's thresholds, when Match Voices Across Recordings is on.
    var speakerProfileOptions: SpeakerProfileOptions {
        let preferences = processingPreferences
        return SpeakerProfileOptions(matching: SpeakerProfileMatching(labelSimilarity: preferences.speakerMatchThreshold,
                                                                      margin: preferences.speakerMatchMargin),
                                     recognizes: preferences.matchSpeakersAcrossSources)
    }

    /// Conversations being recorded or processed are reconciled when that's done.
    func makeSpeakerProfileCoordinator() -> SpeakerProfileCoordinator {
        let coordinator = SpeakerProfileCoordinator(library: library,
                                                    options: { [weak self] in self?.speakerProfileOptions ?? SpeakerProfileOptions(recognizes: false) },
                                                    skipping: { [weak self] in Set([self?.processor.queue.runningID, self?.recordingID, self?.voicingID].compactMap { $0 }) })
        coordinator.didRefresh = { [weak self] in self?.giveVoicesWhenIdle() }
        return coordinator
    }

    /// Before a conversation is summarized, its speakers are labelled, so the summary has their names.
    func labelSpeakers(before id: UUID) async {
        await library.reconcileSpeakerProfiles(options: speakerProfileOptions, skipping: Set([recordingID].compactMap { $0 }).subtracting([id]))
    }

    /// Whether the speaker model gives voice profiles, itself or through the voice-profile model.
    var makesVoiceProfiles: Bool {
        ModelRouting.makesVoiceProfiles(diarizer: processingPreferences.speakerModelID, selections: modelSelections,
                                        catalog: modelCatalog, engines: runtime.engines)
    }

    // MARK: Voices for speakers found without them

    /// The model that gives speakers their voices (the voice-profile model, which comes with the speaker model; Community-1
    /// unless another was chosen), when it's on this Mac. Nil otherwise: nothing is downloaded for it.
    var voiceProfileModel: ModelReference? {
        let selections = ModelRouting.withDefaultVoiceEmbedder(modelSelections, catalog: modelCatalog, engines: runtime.engines)
        guard let key = selections[.speakerEmbedding], let model = modelCatalog.model(key), model.serves(.speakerEmbedding),
              model.capabilities.voiceEmbeddings != nil, installedModels.contains(key) else { return nil }
        return ModelReference(key, revision: installedRevisions[key])
    }

    /// The next conversation with speakers found without voice embeddings (`Meeting.runsWithoutVoices`),
    /// newest first, that this Mac can give voices now: its audio is here, and it isn't being recorded,
    /// processed, or waiting to be.
    func nextConversationWithoutVoices() -> (id: UUID, runs: [(track: RecordingTrack, run: TrackTranscript)])? {
        let busy = Set([recordingID, processor.queue.runningID].compactMap { $0 } + processor.queue.queuedIDs)
        let hasProfiles = !library.speakerProfiles.isEmpty
        for meeting in meetings.sorted(by: { $0.date > $1.date }) where !busy.contains(meeting.id) {
            // The first profile can be learned from a clip saved before the model was installed.
            guard hasProfiles || meeting.voiceClips?.isEmpty == false else { continue }
            let named = hasProfiles ? [] : meeting.pendingVoiceClipSources.filter { meeting.voiceClip(for: $0) != nil }
            let runs = meeting.runsWithoutVoices.filter { item in
                guard hasProfiles || named.contains(where: { $0.trackID == item.track.id }) else { return false }
                guard let tried = voicedRuns[item.run.id] else { return true }
                return tried != library.voiceClipFiles(in: meeting, trackID: item.track.id)
            }
            if !runs.isEmpty { return (meeting.id, runs.map { ($0.track, $0.run) }) }
        }
        return nil
    }

    /// Speakers found without voice embeddings (Sortformer runs from before voice profiles, or a
    /// voice-profile model that couldn't run) can't be recognized. While the library has profiles
    /// or a named speaker's clip and this Mac is idle, they get voices from their saved turns, one
    /// conversation at a time, newest first (`InferenceProcessingEngine.voices`): the voice step of
    /// Identify Speakers Again without finding the speakers again, so names, identities, the
    /// transcript, and the summary stay. Profiles then label and learn from them as from any other.
    /// Real work comes first: queuing a job stops it, and it starts again when the queue is idle.
    /// Audio that isn't on this Mac is left for later, and nothing is downloaded for it.
    func giveVoicesWhenIdle() {
        guard library.isLoaded, isReady, !library.isApplyingSync, compressionActivity == nil, voicingID == nil, processor.queue.task == nil, processor.queue.jobs.isEmpty,
              processor.queue.downloadingID == nil, readingPhotoID == nil, recordingID == nil, !isStartingRecording, detectSpeakers,
              let model = voiceProfileModel, let next = nextConversationWithoutVoices() else { return }
        let id = next.id
        let configuration = InferenceProcessingEngine.Configuration(
            transcriptionModel: "", summaryModel: "", detectSpeakers: true, speakerModel: "", voiceEmbeddingModel: model,
            speakerOptions: .init(), fingerprint: "voices", speakerMatchThreshold: 0, speakerMatchMargin: 0)
        let engine = InferenceProcessingEngine(inference: sources.inference ?? runtime, configuration: configuration)
        voicingID = id
        voicingTask = Task(priority: .background) { [weak self] in
            guard let self else { return }
            var again = true
            defer {
                self.voicingID = nil
                self.voicingTask = nil
                self.processor.runQueue()
                self.startPendingDownload()
                self.readNextPhotosWhenIdle()
                if again { self.giveVoicesWhenIdle() }
                self.listenToEarlierRecordingsWhenIdle()
            }
            for (track, run) in next.runs {
                guard !Task.isCancelled, let meeting = self.meetings.first(where: { $0.id == id }),
                      meeting.transcripts.contains(where: { $0.id == run.id }) else { return }
                let files = self.library.voiceClipFiles(in: meeting, trackID: track.id)
                do {
                    try await self.giveVoices(in: meeting, track: track, run: run, engine: engine, model: model)
                    self.voicedRuns[run.id] = files
                } catch is CancellationError {
                    return
                } catch LocalIntelligenceError.busy {
                    // Another reading holds the models: tried again on the next look.
                    again = false
                    return
                } catch {
                    if Task.isCancelled { return }
                    self.voicedRuns[run.id] = files
                }
            }
        }
    }

    /// A saved clip has its own timeline. Give only that speaker its embedding, and recheck the
    /// clip after inference so a concurrent edit or damaged file can't teach a profile.
    private func giveVoices(in meeting: Meeting, track: RecordingTrack, run: TrackTranscript,
                            engine: InferenceProcessingEngine, model: ModelReference) async throws {
        let id = meeting.id
        let sources = meeting.pendingVoiceClipSources.filter { $0.trackID == track.id && meeting.voiceClip(for: $0) != nil }
        if !sources.isEmpty { await library.verifyVoiceClips(in: id) }
        let fromClips = Set(sources.map(\.speakerID))
        for source in sources {
            try Task.checkCancellation()
            guard let sample = library.voiceClipSample(for: source) else { continue }
            let turns = sample.spans.map { SpeakerTurn(speakerID: source.speakerID, start: $0.start, end: $0.end, confidence: 1) }
            let analysis = try await engine.inference.embedVoices(url: sample.url, analysis: SpeakerAnalysis(turns: turns, embeddings: [:]),
                                                                model: model, progress: { _ in })
            try Task.checkCancellation()
            guard let space = analysis.embeddingModelID, let embedding = analysis.embeddings[source.speakerID],
                  library.voiceClipSample(for: source) == sample, let current = library.meeting(id),
                  current.transcripts.contains(run), current.pendingVoiceClipSources.contains(source) else { continue }
            update(id) { $0.giveVoices([source.speakerID: embedding], space: space, model: model.id) }
        }
        // A stale or unavailable clip must never fall back to the lossy recording. Other speakers
        // in this run still get the original recognition pass.
        let missing = Set(meeting.speakers.filter { $0.embedding == nil }.map(\.id)).subtracting(fromClips)
        guard run.segments.contains(where: { $0.speakerID.map(missing.contains) == true }),
              let url = try? await library.audioURL(for: track, in: id), FileManager.default.fileExists(atPath: url.path) else { return }
        try Task.checkCancellation()
        let named = Set(meeting.speakers.filter { meeting.handRename(of: $0.id) != nil }.map(\.id))
        let input = TrackProcessingInput(meetingID: id, track: track, audioURL: url, mode: .speakerRefresh, previousTranscript: run)
        let analysis = try await engine.voices(input, run: run, protectedSpeakers: named, progress: { _ in })
        try Task.checkCancellation()
        guard let analysis, let space = analysis.embeddingModelID, let current = library.meeting(id),
              current.transcripts.contains(run), current.tracks.contains(track) else { return }
        let embeddings = analysis.embeddings.filter { missing.contains($0.key) }
        if !embeddings.isEmpty { update(id) { $0.giveVoices(embeddings, space: space, model: model.id) } }
    }

    var speakerProfiles: [SpeakerProfile] { library.speakerProfiles }
    func confirmSpeakerProfile(_ speakerID: String, in id: UUID) { library.confirmSpeakerProfile(speakerID, in: id) }
    func rejectSpeakerProfile(_ speakerID: String, in id: UUID) { library.rejectSpeakerProfile(speakerID, in: id) }
}
