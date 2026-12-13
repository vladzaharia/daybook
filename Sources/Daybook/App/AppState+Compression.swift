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
        case requested(meetingID: UUID, trackID: UUID)
    }

    /// Conversations compressed in one pass at most.
    static let compressionsPerPass = 3

    /// A request can run on battery, but it yields to the same work as an idle pass.
    var compressionIsIdle: Bool {
        mayListenToEarlierRecordings && !playback.isPlaying && library.mergingIDs.isEmpty && library.lockWaiterCount == 0
    }

    var mayCompressRecordings: Bool { compressionIsIdle && environment.allowsBackgroundWork() }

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
        // Never too while a voiceprint can't be read (`compressionPassAge`).
        return .init(now: now, age: library.compressionPassAge, startsAt: start, settingsApplied: settingsApplied,
                     everyDeviceCompresses: syncState == .local ? true : await engine?.everyRecentDeviceCompresses(now: now) ?? false,
                     clockLooksAhead: syncState == .local ? false : await engine?.compressionClockLooksAhead(now: now) ?? true,
                     thisDevice: sync.deviceID, macs: macs,
                     inUse: Set(library.meetings.map(\.id).filter(isInUse)), trashed: Set(library.trashedMeetingIDs()),
                     done: Set(library.meetings.filter { processingStatus(for: $0) == .done }.map(\.id)),
                     upgradeOffered: Set(library.meetings.filter { upgradeOffer(for: $0) != nil }.map(\.id)),
                     // A voiceprint holds its recording back until a clip here covers it.
                     voiceprints: await library.holdingBackVoiceprints(),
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
        defer { compressionActivity = nil }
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
        await library.makeVoiceClips(olderThan: before.age.interval.map { now.addingTimeInterval(-$0) }, now: now) { [weak self] in
            self?.mayCompressRecordings == true
        }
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

    /// Info › Audio › Compress Now. The track is the one in the confirmation, even if the selection changes.
    /// A new recording can need voice clips that the idle pass hasn't had reason to make yet.
    func compressRecordingNow(_ track: RecordingTrack, in meetingID: UUID, listener supplied: RecordingCompressionListener? = nil) async {
        guard compressionActivity == nil, compressionIsIdle, !isInUse(meetingID) else { return explainCompression(.busy) }
        guard library.compressionPassAge != .never else { return explainCompression(.off) }
        compressionActivity = .requested(meetingID: meetingID, trackID: track.id)
        defer {
            compressionActivity = nil
            compressOlderRecordingsWhenIdle()
        }
        guard let id = await compressionLibrary() else { return explainCompression(.notStarted) }
        // A name given just before the request may still be waiting to teach its voice profile.
        await speakerProfileCoordinator.refresh()
        guard !speakerProfileCoordinator.pendingVoiceWork.unsettled else { return explainCompression(.busy) }
        let listener: RecordingCompressionListener?
        if let supplied { listener = supplied } else { listener = await compressionListener() }
        let now = Date()
        guard await compressionClockIsSteady(id, now: now) else { return explainCompression(.clock) }
        guard let before = await compressionInputs(now: now, library: id, canListen: listener != nil),
              let meeting = library.meeting(meetingID) else { return explainCompression(.notStarted) }
        switch RecordingCompressionPlanner.requested(track, in: meeting, among: meetings, before) {
        case .skip(.teachesVoiceProfile):
            await library.makeVoiceClips(olderThan: now, in: meetingID, now: now, limit: meeting.tracks.count) {
                self.compressionIsIdle && !self.isInUse(meetingID) && self.library.compressionPassAge != .never
            }
        case .skip(let reason): return explainCompression(reason)
        case .compress: break
        }
        guard !Task.isCancelled, compressionIsIdle, let current = library.meeting(meetingID) else { return explainCompression(.busy) }
        let files = await library.compressionFacts(for: current)
        guard let inputs = await compressionInputs(now: Date(), library: id, canListen: listener != nil) else {
            return explainCompression(.notStarted)
        }
        guard !Task.isCancelled, compressionIsIdle, library.meeting(meetingID) == current else { return explainCompression(.busy) }
        let decision = RecordingCompressionPlanner.requested(track, in: current, among: meetings, inputs, files: files)
        if case .skip(let reason) = decision { return explainCompression(reason) }
        let result = await compress([track.id], in: current, libraryID: id, inputs: inputs, listener: listener, requested: track)
        guard result == [track.id] else {
            if library.compressionPassAge == .never { return explainCompression(.off) }
            if library.compressionWasRefused(track) { return explainCompression(.heldBack) }
            return report("Couldn’t Compress the Recording", "Daybook kept the original. Try again later.")
        }
        if let copy = library.meeting(meetingID)?.tracks.first(where: { $0.id == track.id }),
           let encoding = copy.encoding, encoding.previousSHA256 == track.sha256,
           encoding.device == (id == "local" ? nil : inputs.thisDevice) {
            await finishRequestedCompressions(in: id, only: RequestedCopy(meetingID: meetingID, trackID: track.id, sha256: copy.sha256))
        }
        post(["Recording compressed."])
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
        func canContinue() -> Bool {
            (requested == nil ? mayCompressRecordings : compressionIsIdle) && !isInUse(checked.id) && library.compressionPassAge != .never
        }
        let work = Task {
            await library.compressRecordings(tracks, in: checked.id, device: device, now: inputs.now,
                                             listener: listener, mayCommit: canContinue) { meeting in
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
                if !canContinue() { work.cancel(); return }
            }
        }
        defer { watch.cancel() }
        return await withTaskCancellationHandler { await work.value } onCancel: { work.cancel() }
    }

    private func explainCompression(_ reason: RecordingCompressionEligibility.Refusal) {
        let message: String
        switch reason {
        case .off: message = "Check Compress Older Recordings in Settings › Storage."
        case .notStarted, .notUploaded: message = "Wait for this Mac to finish syncing with iCloud."
        case .notEveryDevice: message = "Update Daybook on your other devices first."
        case .clock: message = "Check the date and time on your devices and sync again."
        case .trashed: message = "Restore the conversation from the Trash first."
        case .busy: message = "Try again when recording, playback, and processing have stopped."
        case .notDone, .failed, .notTranscribed, .noSummary, .openRequest: message = "Finish processing the conversation first."
        case .noSpeakers: message = "Identify speakers in this conversation first."
        case .upgradeOffered: message = "Upgrade the conversation or dismiss the offer first."
        case .teachesVoiceProfile: message = "A voice profile still needs the original recording."
        case .newerFields: message = "Update Daybook to work with this conversation."
        case .notVerified: message = "Daybook couldn’t verify all the recordings in this conversation."
        case .needsModel: message = "Download the selected transcription model to check the compressed audio."
        case .heldBack: message = "Daybook couldn’t make a smaller copy that passed every check. The original is unchanged."
        case .nothingToCompress, .tooRecent: message = "This recording can’t be compressed."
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
