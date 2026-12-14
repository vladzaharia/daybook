import DaybookCore
import DaybookIntelligence
import DaybookKit
import Foundation
import IOKit.ps

/// Compress Older Recordings on this Mac (docs/architecture.md, "Compressing older recordings"): at idle moments, on
/// power or a well-charged battery, a few conversations a pass, oldest first, stopping the moment recording, processing,
/// or playback starts. The first pass over an existing library finds most of it eligible, so each pass is small and the
/// next idle moment carries on. The iPhone never compresses.
extension AppState {
    enum CompressionActivity: Equatable {
        case scheduled
        case requested(meetingID: UUID, trackID: UUID, index: Int, total: Int)
    }

    /// Conversations compressed in one pass at most.
    static let compressionsPerPass = 3

    private var freeForCompression: Bool {
        freeForAudioChecks && !playback.isPlaying && library.mergingIDs.isEmpty
    }

    /// A request can run on battery, but it yields to the same work as an idle pass.
    var compressionIsIdle: Bool {
        freeForCompression && !library.isApplyingSync && library.lockWaiterCount == 0
    }

    var mayCompressRecordings: Bool { compressionIsIdle && environment.allowsBackgroundWork() }

    /// Saving a copy requests a sync. Let it finish before preparing the next recording. The upload
    /// can also bring back new settings or edits, so recheck the library and the selection afterwards.
    private func readyForNextRecording() async -> Bool {
        if library.isApplyingSync {
            do { try await library.acquireLockUnlessCancelled() } catch { return false }
            library.releaseLock()
        }
        return !Task.isCancelled && compressionIsIdle
    }

    /// The library this Mac's first-run week and clock are kept for: its sync ID, or `local` for one that doesn't sync;
    /// nil while it isn't known (sync connecting), and then nothing happens.
    func compressionLibrary() async -> String? {
        switch library.compressionSync {
        case .local: return "local"
        case .unknown: return nil
        case .connected: return await sync.libraryID()?.uuidString
        }
    }

    /// When this Mac may first compress in this library (a week after it first could: `RecordingCompressionSchedule`).
    func compressionStartDate(library id: String) -> Date {
        RecordingCompressionSchedule.startDate(in: preferences, key: Preference.compressionStartsAt, library: id)
    }

    /// A synced library where a device seen lately can't compress yet (it hasn't the version that does): nothing is
    /// compressed until it has. False for a library that doesn't sync.
    func compressionWaitsOnDevices() async -> Bool {
        guard library.compressionSync == .connected, let engine = sync.engine else { return false }
        return await !engine.everyRecentDeviceCompresses()
    }

    /// Starts a pass after an idle moment, unless one is waiting or under way.
    func compressOlderRecordingsWhenIdle() {
        // The week starts with the first idle moment in a library, whatever the power.
        if library.isLoaded {
            Task { [weak self] in
                guard let self, let id = await self.compressionLibrary() else { return }
                self.compressionStartsAt = self.compressionStartDate(library: id)
            }
        }
        guard compressionPass == nil, library.isLoaded, mayCompressRecordings else { return }
        compressionPass = Task(priority: .background) { [weak self, delay = compressionDelay] in
            do { try await Task.sleep(for: delay) } catch { return }
            await self?.compressOlderRecordings()
            self?.compressionPass = nil
        }
    }

    /// A conversation in use here: recorded into, processed, played, merged.
    func isInUse(_ id: UUID) -> Bool {
        recordingID == id || processor.queue.runningID == id || processor.queue.jobs.contains { $0.meetingID == id }
            || playback.meetingID == id || library.mergingIDs.contains(id)
    }

    /// This Mac's last pass in a library, for the clock check (`RecordingCompressionClock`): its wall-clock date, and,
    /// when it was in this boot, how long ago it was by the continuous clock.
    private func lastCompressionPass(_ id: String) -> (date: Date?, elapsed: TimeInterval?) {
        let date = preferences.object(forKey: "\(Preference.compressionLastPass).\(id)") as? Date
        guard let mark = preferences.dictionary(forKey: "\(Preference.compressionLastPassClock).\(id)"),
              let boot = mark["boot"] as? String, !boot.isEmpty, boot == ContinuousClockMark.boot,
              let then = mark["seconds"] as? Double else { return (date, nil) }
        return (date, ContinuousClockMark.seconds() - then)
    }

    private func rememberCompressionPass(_ id: String, at now: Date) {
        preferences.set(now, forKey: "\(Preference.compressionLastPass).\(id)")
        preferences.set(["boot": ContinuousClockMark.boot, "seconds": ContinuousClockMark.seconds()], forKey: "\(Preference.compressionLastPassClock).\(id)")
    }

    /// What the pass knows now (`RecordingCompressionPlanner.Inputs`), for the library `id` (read once per pass); `canListen`:
    /// the pass has the transcript bar's model.
    private func compressionInputs(now: Date, library id: String, canListen: Bool) async -> RecordingCompressionPlanner.Inputs? {
        let syncState = library.compressionSync
        guard syncState != .unknown else { return nil }
        let start = compressionStartDate(library: id)
        compressionStartsAt = start
        let devices = syncState == .local ? [] : await sync.knownDevices()
        let macs: [RecordingCompressionRunner.Mac]? = syncState == .local ? nil : devices.compactMap { device in
            guard device.deviceClass == .mac, !device.isCurrentDevice, let lastSeen = device.lastSeen else { return nil }
            return .init(id: device.id, lastSeen: lastSeen, isSuperseded: device.supersededBy != nil)
        }
        let engine = sync.engine
        // In a synced library, applied for the library this pass is for (`id`): a library switched mid-pass isn't.
        let settingsApplied = syncState == .local ? id == "local" : await library.settingsAreCurrent(library: UUID(uuidString: id) ?? UUID())
        // The Trash, and what was deleted from it for good, as its tombstones keep it.
        let lineage = await library.compressionLineage()
        let voices = await library.compressionVoices()
        // Never too while a voiceprint can't be read (`compressionPassAge`).
        return .init(now: now, age: library.compressionPassAge, startsAt: start, settingsApplied: settingsApplied,
                     everyDeviceCompresses: syncState == .local ? true : await engine?.everyRecentDeviceCompresses(now: now) ?? false,
                     clockLooksAhead: syncState == .local ? false : await engine?.compressionClockLooksAhead(now: now) ?? true,
                     thisDevice: sync.deviceID, macs: macs,
                     inUse: Set(library.meetings.map(\.id).filter(isInUse)), trashed: Set(library.trashedMeetingIDs()),
                     done: Set(library.meetings.filter { processingStatus(for: $0) == .done }.map(\.id)),
                     upgradeOffered: Set(library.meetings.filter { upgradeOffer(for: $0) != nil }.map(\.id)),
                     voiceprints: voices.holding, coveredForNames: voices.coveredForNames,
                     lineage: lineage, refused: library.compressionHeldBack(now: now), canListen: canListen)
    }

    /// The transcript quality bar's ears: the transcription model processing uses, when it's installed here; nil when it
    /// isn't (recordings with speech then wait for a pass that has it). Nothing is downloaded for it.
    func compressionListener() async -> RecordingCompressionListener? {
        let key = transcriptionModel
        guard !key.isEmpty, await runtime.installedModels().contains(key) else { return nil }
        let runtime = self.runtime, language = library.transcriptionLanguage
        // Parakeet transcribes the same audio the same way every time; Whisper and others don't (docs/validation.md).
        return RecordingCompressionListener(model: key, isDeterministic: key.hasPrefix("parakeet")) { url, spans in
            try await SpanTranscription.transcribe(url, spans: spans, inference: runtime, model: ModelReference(key), language: language)
        }
    }

    /// Steady since this Mac's last pass, and not far past every other device's.
    private func compressionClockIsSteady(_ id: String, now: Date) async -> Bool {
        let newestOther = library.compressionSync == .local ? nil
            : await sync.knownDevices().filter { !$0.isCurrentDevice }.compactMap(\.lastSeen).max()
        let last = lastCompressionPass(id)
        let steadyHere = RecordingCompressionClock.trusts(now: now, lastPass: last.date, elapsed: last.elapsed, newestOtherDevice: nil)
        let steady = steadyHere && RecordingCompressionClock.trusts(now: now, lastPass: nil, newestOtherDevice: newestOther)
        // A jump seen in this boot keeps the last pass as it was, so it stays seen until the Mac restarts.
        if steadyHere || last.elapsed == nil { rememberCompressionPass(id, at: now) }
        return steady
    }

    /// One pass: lets go of originals whose copies are in place (here or from another Mac), then compresses up to
    /// `compressionsPerPass` eligible conversations. The library's choice is read again before each conversation, and
    /// once more under the lock before each recording is replaced, with everything else the pass knows gathered again.
    func compressOlderRecordings(now: Date = Date()) async {
        guard compressionActivity == nil, mayCompressRecordings else { return }
        compressionActivity = .scheduled
        defer {
            compressionActivity = nil
            giveVoicesWhenIdle()
        }
        guard let id = await compressionLibrary(), await compressionClockIsSteady(id, now: now) else { return }
        // Recordings with speech are compressed only with the model to hear them; this pass's, read once.
        let listener = await compressionListener()
        guard let before = await compressionInputs(now: now, library: id, canListen: listener != nil),
              before.settingsApplied else { return }
        // Voice clips no profile needs any more go whatever the choice, once the library's settings are here.
        await library.reconcileVoiceClips(now: now, clock: VoiceClipClock(boot: ContinuousClockMark.boot, seconds: ContinuousClockMark.seconds()))
        guard before.age != .never, let start = before.startsAt else { return }
        if now < start {
            // This Mac hasn't started its automatic passes. Only a request made here can let an original go.
            await finishRequestedCompressions(in: id)
            return
        }
        // The speech voice profiles learned from, cut from originals that may be replaced or let go soon.
        await library.makeVoiceClips(olderThan: before.age.interval.map { now.addingTimeInterval(-$0) }, now: now, shouldContinue: { [weak self] in
            self?.mayCompressRecordings == true
        })
        guard mayCompressRecordings, let first = await compressionInputs(now: now, library: id, canListen: listener != nil),
              first.age != .never, first.settingsApplied else { return }
        await library.finishCompressions { [weak self] id in self?.isInUse(id) == false }
        // From here on, normal passes take care of any that are still waiting.
        preferences.removeObject(forKey: "\(Preference.requestedCompressions).\(id)")
        var passed = 0
        for candidate in RecordingCompressionPlanner.candidates(library.meetings, first) {
            guard passed < Self.compressionsPerPass, !Task.isCancelled, mayCompressRecordings,
                  library.compressionPassAge != .never, let meeting = library.meeting(candidate.meetingID) else { return }
            let files = await library.compressionFacts(for: meeting)
            guard mayCompressRecordings, let inputs = await compressionInputs(now: now, library: id, canListen: listener != nil),
                  inputs.age != .never,
                  let current = library.meeting(meeting.id) else { return }
            let mine = RecordingCompressionPlanner.tracks(current, among: library.meetings, inputs, files: files)
            guard !mine.isEmpty else { continue }
            passed += 1
            _ = await compress(mine, in: current, libraryID: id, inputs: inputs, listener: listener)
        }
    }

    /// Frozen when the person asks. Adding a recording, changing selection, or syncing a replacement can't
    /// extend a request to a file the person didn't choose.
    struct CompressionSelection: Equatable {
        let meetingID: UUID
        let tracks: [RecordingTrack]
    }

    private struct CompressionResult {
        var compressed = 0
        var savedBytes: Int64 = 0
        var refusal: RecordingCompressionEligibility.Refusal?
        var clipObstacle: LibraryController.VoiceClipObstacle?

        mutating func kept(_ reason: RecordingCompressionEligibility.Refusal) {
            if refusal == nil || refusal == .nothingToCompress { refusal = reason }
        }
    }

    /// One selection, one model and one result. Only one encoder runs at a time. Stop leaves the files
    /// already verified in place and cancels the current encode before it can replace anything.
    func compressAudioNow(_ selections: [CompressionSelection], listener supplied: RecordingCompressionListener? = nil) async {
        guard let first = selections.first, let track = first.tracks.first else { return explainCompression(.nothingToCompress) }
        guard compressionActivity == nil, compressionIsIdle else { return explainCompression(.busy) }
        guard library.compressionPassAge != .never else { return explainCompression(.off) }
        let total = selections.reduce(0) { $0 + $1.tracks.count }
        compressionActivity = .requested(meetingID: first.meetingID, trackID: track.id, index: 1, total: total)
        defer {
            compressionActivity = nil
            giveVoicesWhenIdle()
            listenToEarlierRecordingsWhenIdle()
        }
        // Classifying earlier recordings can rewrite the same tracks and transcript during the speech
        // check. Give the request priority, then resume that work at the next idle moment.
        backgroundListening?.cancel()
        await backgroundListening?.value
        guard !Task.isCancelled else { return }
        guard let id = await compressionLibrary() else { return explainCompression(.notStarted) }
        // A name given just before the request may still be waiting to teach its voice profile.
        await speakerProfileCoordinator.refresh(waitForCurrent: true)
        guard !Task.isCancelled else { return }
        guard !speakerProfileCoordinator.pendingVoiceWork.unsettled else { return explainCompression(.busy) }
        let listener: RecordingCompressionListener?
        if let supplied { listener = supplied } else { listener = await compressionListener() }
        guard await compressionClockIsSteady(id, now: Date()) else { return explainCompression(.clock) }

        var result = CompressionResult()
        var offset = 0
        for selection in selections {
            if Task.isCancelled { break }
            guard await readyForNextRecording() else { result.kept(.busy); break }
            guard library.compressionPassAge != .never else { result.kept(.off); break }
            guard await compressionLibrary() == id else { result.kept(.notStarted); break }
            await compressSelection(selection, in: id, listener: listener, offset: offset, total: total, result: &result)
            offset += selection.tracks.count
        }
        if result.compressed == 0, !Task.isCancelled {
            if let reason = result.refusal { return explainCompression(reason, clipObstacle: result.clipObstacle) }
            return report("Couldn’t Compress the Recording", "Daybook kept the original. Try again later.")
        }
        if total == 1 { return post([result.compressed == 1 ? "Recording compressed." : "Compression stopped."]) }
        var line = "\(result.compressed) of \(total) recordings compressed."
        if result.savedBytes > 0 { line += " Saved \(ByteCountFormatter.string(fromByteCount: result.savedBytes, countStyle: .file))." }
        if Task.isCancelled { line = "Stopped. " + line }
        post([line])
    }

    /// Check the whole set of originals together, as in an automatic pass. A copy made earlier in this
    /// group may still be uploading. Its original stays until that copy and any voice clips are safe.
    private func compressSelection(_ selection: CompressionSelection, in id: String, listener: RecordingCompressionListener?,
                                   offset: Int, total: Int, result: inout CompressionResult) async {
        let meetingID = selection.meetingID
        guard let meeting = library.meeting(meetingID), !personalLock.hides(meeting), !isInUse(meetingID) else {
            return result.kept(.busy)
        }
        let now = Date()
        guard let before = await compressionInputs(now: now, library: id, canListen: listener != nil) else { return result.kept(.notStarted) }
        let tracks = selection.tracks
        guard let first = tracks.first else { return }
        compressionActivity = .requested(meetingID: meetingID, trackID: first.id, index: offset + 1, total: total)
        switch RecordingCompressionPlanner.requested(first, in: meeting, among: meetings, before) {
        case .skip(.teachesVoiceProfile):
            await library.makeVoiceClips(olderThan: now, in: meetingID, now: now, limit: meeting.tracks.count,
                                         bytesAdded: { result.savedBytes -= $0 }) {
                // Saving one clip may start an upload. Each subsequent clip is rechecked under the
                // library lock, and the selection waits for that sync before it starts encoding.
                self.freeForCompression && !self.isInUse(meetingID) && !self.personalLock.hides(meetingID)
                    && self.library.compressionPassAge != .never
            }
        case .skip(.nothingToCompress), .skip(.heldBack), .skip(.needsModel), .compress: break
        case .skip(let reason): return result.kept(reason)
        }
        guard await readyForNextRecording(), let original = library.meeting(meetingID) else { return result.kept(.busy) }
        let files = await library.compressionFacts(for: original)
        guard let inputs = await compressionInputs(now: Date(), library: id, canListen: listener != nil) else { return result.kept(.notStarted) }
        // Only our own replacements can change this snapshot. A concurrent edit stops the rest of the group.
        var expected = original
        for (index, track) in tracks.enumerated() {
            guard await readyForNextRecording(), !isInUse(meetingID), !personalLock.hides(meetingID),
                  library.meeting(meetingID) == expected else { return result.kept(.busy) }
            guard library.compressionPassAge != .never else { return result.kept(.off) }
            compressionActivity = .requested(meetingID: meetingID, trackID: track.id, index: offset + index + 1, total: total)
            let decision = RecordingCompressionPlanner.requested(track, in: original, among: meetings, inputs, files: files)
            if case .skip(let reason) = decision {
                result.kept(reason)
                if reason == .teachesVoiceProfile {
                    // Voice protection covers the whole conversation. Check once for all its recordings.
                    let issue = await library.voiceClipObstacle(in: meetingID)
                    if result.clipObstacle == nil { result.clipObstacle = issue }
                    return
                }
                continue
            }
            let saved = await compress([track.id], in: expected, libraryID: id, inputs: inputs, listener: listener, requested: track)
            guard saved == [track.id] else {
                if library.compressionPassAge == .never { return result.kept(.off) }
                if library.compressionWasRefused(track) { result.kept(.heldBack) }
                continue
            }
            result.compressed += 1
            guard let position = expected.tracks.firstIndex(where: { $0.id == track.id }),
                  let copy = library.meeting(meetingID)?.tracks.first(where: { $0.id == track.id }),
                  let encoding = copy.encoding, encoding.previousSHA256 == track.sha256,
                  encoding.device == (id == "local" ? nil : inputs.thisDevice) else { return }
            RecordingCompression.File(copy).apply(toTrackAt: position, in: &expected)
            if let from = encoding.previousSize, let to = encoding.size { result.savedBytes += from - to }
            await finishRequestedCompressions(in: id, only: RequestedCopy(meetingID: meetingID, trackID: track.id, sha256: copy.sha256))
        }
    }

    private struct RequestedCopy: Codable, Hashable {
        let meetingID: UUID
        let trackID: UUID
        let sha256: String
    }

    /// The new file may still be uploading. Until normal passes start, remember exactly which copies this Mac
    /// made on request, so the next idle pass after sync can finish them even if the app quit between passes.
    private func finishRequestedCompressions(in id: String, only request: RequestedCopy? = nil) async {
        let key = "\(Preference.requestedCompressions).\(id)"
        var pending = preferences.data(forKey: key).flatMap { try? JSONDecoder().decode(Set<RequestedCopy>.self, from: $0) } ?? []
        if let request { pending.insert(request) }
        guard !pending.isEmpty else { return }
        for copy in pending where request == nil || request == copy {
            guard let track = library.meeting(copy.meetingID)?.tracks.first(where: { $0.id == copy.trackID }),
                  track.isCompressed, track.sha256 == copy.sha256 else { pending.remove(copy); continue }
            let removed = await library.finishCompressions(only: (copy.meetingID, copy.trackID, copy.sha256)) {
                self.compressionIsIdle && !self.isInUse($0)
            }
            if removed > 0 { pending.remove(copy) }
        }
        if pending.isEmpty { preferences.removeObject(forKey: key) }
        else if let data = try? JSONEncoder().encode(pending) { preferences.set(data, forKey: key) }
    }

    /// The same encoder, transcript check, and last decision under the library lock for both kinds of work.
    /// A request can't rely on age to catch an edit during the encode, so the checked conversation must still match.
    private func compress(_ tracks: [UUID], in checked: Meeting, libraryID: String, inputs: RecordingCompressionPlanner.Inputs,
                          listener: RecordingCompressionListener?, requested: RecordingTrack? = nil) async -> [UUID] {
        let device = library.compressionSync == .local ? nil : inputs.thisDevice
        func canContinue(checkingCopy: Bool = false) -> Bool {
            guard !isInUse(checked.id), library.compressionPassAge != .never else { return false }
            guard requested != nil else { return mayCompressRecordings }
            // An earlier copy may be uploading during a long encode. Only the read-only checks can
            // overlap sync. Replacement still waits for the lock and a fresh decision afterwards.
            let checkingDuringSync = checkingCopy && library.isApplyingSync && freeForCompression
            return !personalLock.hides(checked.id) && (compressionIsIdle || checkingDuringSync)
        }
        let work = Task {
            await library.compressRecordings(tracks, in: checked.id, device: device, now: inputs.now,
                                             listener: listener, mayCommit: { canContinue() }) { meeting in
                guard let fresh = await self.compressionInputs(now: Date(), library: libraryID, canListen: listener != nil),
                      canContinue() else { return false }
                if let requested {
                    return meeting == checked && self.library.meeting(checked.id) == checked
                        && RecordingCompressionPlanner.requested(requested, in: meeting, among: self.meetings, fresh) == .compress([requested.id])
                }
                return RecordingCompressionPlanner.stillAllowed(meeting, among: self.meetings, fresh)
            }
        }
        let watch = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                if !canContinue(checkingCopy: true) { work.cancel(); return }
            }
        }
        defer { watch.cancel() }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private func explainCompression(_ reason: RecordingCompressionEligibility.Refusal, clipObstacle: LibraryController.VoiceClipObstacle? = nil) {
        let message: String
        switch reason {
        case .off: message = "Check Compress Older Recordings in Settings › Library › Storage."
        case .notStarted, .notUploaded: message = "Wait for this Mac to finish syncing with iCloud."
        case .notEveryDevice: message = "Update Daybook on your other devices first."
        case .clock: message = "Check the date and time on your devices and sync again."
        case .trashed: message = "Restore the conversation from the Trash first."
        case .busy: message = "Try again when recording, playback, and processing have stopped."
        case .notDone: message = "This conversation is still processing."
        case .failed: message = "Processing failed. Try processing the conversation again."
        case .notTranscribed: message = "Daybook needs a transcript to check the compressed audio."
        case .noSummary: message = "Summarize this conversation first."
        case .openRequest: message = "A processing request is still active. Wait for it to finish syncing."
        case .noSpeakers: message = "Identify speakers in this conversation first."
        case .upgradeOffered: message = "Upgrade the conversation or dismiss the offer first."
        case .teachesVoiceProfile:
            switch clipObstacle {
            case .olderDevice: message = "Update Daybook on your other devices to keep voice clips."
            case .olderMac: message = "Update Daybook on your other Macs to keep clips for named speakers."
            case .missingSource: message = "Daybook couldn’t match a voice profile to its source recording."
            case .noCleanSpeech: message = "Daybook couldn’t find a passage where the speaker talks alone. The original is unchanged."
            case .verification, nil: message = "Daybook couldn’t save a verified voice clip. The original is unchanged."
            }
        case .newerFields: message = "Update Daybook to work with this conversation."
        case .notVerified: message = "Daybook couldn’t verify all the recordings in this conversation."
        case .needsModel: message = "Download the selected transcription model to check the compressed audio."
        case .heldBack: message = "Daybook couldn’t make a smaller copy that passed every check. The original is unchanged."
        case .nothingToCompress, .tooRecent: message = "No supported lossless audio remains to compress."
        }
        report("Couldn’t Compress the Recording", message)
    }
}

/// This Mac's continuous clock (`mach_continuous_time`: it counts through sleep, and nobody can set it) and the boot it
/// counts from (`kern.bootsessionuuid`; empty when it can't be read, and then nothing is compared across passes).
enum ContinuousClockMark {
    static func seconds() -> TimeInterval {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return Double(mach_continuous_time()) * Double(info.numer) / Double(info.denom) / 1e9
    }

    static let boot: String = {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 0 else { return "" }
        var bytes = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &bytes, &size, nil, 0) == 0 else { return "" }
        return String(cString: bytes)
    }()
}

/// Whether the Mac's power allows background work that can wait: on power, or on a battery at least half charged,
/// outside Low Power Mode and while it isn't running hot.
enum MacPower {
    static let batteryThreshold = 0.5

    static func allowsBackgroundWork() -> Bool {
        let process = ProcessInfo.processInfo
        if process.isLowPowerModeEnabled { return false }
        if process.thermalState == .serious || process.thermalState == .critical { return false }
        guard let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue() else { return true }
        if let providing = IOPSGetProvidingPowerSourceType(info)?.takeUnretainedValue() as String?, providing == kIOPMACPowerKey { return true }
        guard let sources = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef] else { return true }
        for source in sources {
            guard let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                  description[kIOPSTypeKey] as? String == kIOPSInternalBatteryType,
                  let current = description[kIOPSCurrentCapacityKey] as? Double, let maximum = description[kIOPSMaxCapacityKey] as? Double,
                  maximum > 0 else { continue }
            return current / maximum >= batteryThreshold
        }
        return true
    }
}
