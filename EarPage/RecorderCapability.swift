import AVFoundation
import Foundation

/// Native voice capture. Audio stays in the app's caches and is played back by
/// the host; the page only receives descriptive metadata.
final class RecorderCapability: NSObject, AVAudioRecorderDelegate, AVAudioPlayerDelegate {
    private struct RecordingResult {
        let sessionId: String
        let url: URL
        let durationMs: Int
        let mimeType: String

        var json: [String: Any] {
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return [
                "sessionId": sessionId,
                "uri": url.absoluteString,
                "durationMs": durationMs,
                "mimeType": mimeType,
                "sizeBytes": size,
            ]
        }
    }

    /// Audio session configuration for captures and for take playback.
    private struct SessionConfiguration {
        let category: AVAudioSession.Category
        let mode: AVAudioSession.Mode
        let options: AVAudioSession.CategoryOptions

        static var recording: SessionConfiguration {
            SessionConfiguration(category: .playAndRecord, mode: .default, options: [.defaultToSpeaker])
        }

        static var playback: SessionConfiguration {
            SessionConfiguration(category: .playback, mode: .default, options: [])
        }
    }

    private let bridge: BridgeHost
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var sessionId: String?
    private var fileURL: URL?
    private var startedAt: Date?
    private var levelTimer: Timer?
    private var maxDurationWorkItem: DispatchWorkItem?
    private var lastRecording: RecordingResult?
    private var pendingStop: BridgeHost.Completion?
    private var isRequestingPermission = false
    private var isStarting = false
    private var startGeneration = 0
    private var playGeneration = 0

    init(bridge: BridgeHost) {
        self.bridge = bridge
    }

    // MARK: - Bridge

    func register() {
        registerValue("recorder.isAvailable", fallback: [String: Any]()) { $0.availability() }
        registerValue("recorder.cancel", fallback: ["cancelled": true]) { $0.cancel() }
        registerValue("recorder.stopPlayback", fallback: ["stopped": true]) { $0.stopPlayback() }
        registerAsync("recorder.requestPermission", unavailable: "Recorder") { recorder, _, complete in
            recorder.requestPermission(complete)
        }
        registerAsync("recorder.start", unavailable: "Recorder") { recorder, params, complete in
            recorder.start(params, completion: complete)
        }
        registerAsync("recorder.stop", unavailable: "Recorder") { recorder, params, complete in
            recorder.stop(params, complete: complete)
        }
        registerAsync("recorder.play", unavailable: "Player") { recorder, params, complete in
            recorder.play(params, completion: complete)
        }
    }

    private func registerValue(
        _ method: String,
        fallback: Any,
        _ handler: @escaping (RecorderCapability) -> Any
    ) {
        bridge.register(method) { [weak self] _ in
            guard let self else { return fallback }
            return handler(self)
        }
    }

    private func registerAsync(
        _ method: String,
        unavailable subject: String,
        _ handler: @escaping (RecorderCapability, Any?, @escaping BridgeHost.Completion) -> Void
    ) {
        bridge.registerAsync(method) { [weak self] params, complete in
            guard let self else {
                complete(nil, Failure.unavailable(subject))
                return
            }
            handler(self, params, complete)
        }
    }

    private static func parameter(from params: Any?, _ key: String) -> Any? {
        (params as? [String: Any])?[key]
    }

    // MARK: - Permission

    private var hasRecordPermission: Bool {
        AVAudioApplication.shared.recordPermission == .granted
    }

    private func availability() -> [String: Any] {
        ["available": true, "permission": permissionName()]
    }

    private func permissionName() -> String {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return "granted"
        case .denied: return "denied"
        case .undetermined: return "undetermined"
        @unknown default: return "denied"
        }
    }

    private static func permissionPayload(_ granted: Bool) -> [String: Any] {
        ["permission": granted ? "granted" : "denied"]
    }

    private func requestPermission(_ complete: @escaping BridgeHost.Completion) {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            complete(Self.permissionPayload(true), nil)
        case .denied:
            complete(Self.permissionPayload(false), nil)
        case .undetermined:
            guard !isRequestingPermission else {
                complete(nil, Failure.permissionRequestInProgress)
                return
            }
            isRequestingPermission = true
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    self?.isRequestingPermission = false
                    complete(Self.permissionPayload(granted), nil)
                }
            }
        @unknown default:
            complete(Self.permissionPayload(false), nil)
        }
    }

    // MARK: - Recording

    private func start(_ params: Any?, completion: @escaping BridgeHost.Completion) {
        guard hasRecordPermission else {
            completion(nil, Failure.permissionDenied)
            return
        }
        guard recorder == nil, !isStarting else {
            completion(nil, Failure.recordingActive)
            return
        }

        let requested = Self.parameter(from: params, "maxDurationMs") as? Double ?? 30_000
        let durationMs = min(max(requested, 1_000), 300_000)
        let sessionId = UUID().uuidString

        startGeneration += 1
        let generation = startGeneration
        isStarting = true

        // Configuring the category and activating the session block while the
        // audio session is in use, so both run off the main thread. The
        // recorder is created only after the session is ready.
        Task { @MainActor in
            do {
                try await Self.activateSession(.recording)
            } catch {
                guard self.startIsCurrent(generation, reportingTo: completion) else { return }
                self.isStarting = false
                completion(nil, Failure.recordFailed(error))
                return
            }
            guard self.startIsCurrent(generation, reportingTo: completion) else { return }
            self.isStarting = false

            do {
                let url = try Self.makeRecordingURL(sessionId: sessionId)
                let settings: [String: Any] = [
                    AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
                    AVSampleRateKey: 44_100,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
                ]

                let recorder = try AVAudioRecorder(url: url, settings: settings)
                recorder.isMeteringEnabled = true
                recorder.delegate = self

                // record() starts the audio hardware synchronously, so it runs
                // on the audio queue; the take is kept only if the start was
                // not cancelled while it was beginning.
                let started = await Self.performOnAudioQueue { recorder.record() }
                guard started else { throw Failure.recordingNotStarted }
                guard self.startGeneration == generation else {
                    await Self.performOnAudioQueue { recorder.stop() }
                    try? FileManager.default.removeItem(at: url)
                    completion(nil, Failure.startCancelled)
                    return
                }

                self.recorder = recorder
                self.sessionId = sessionId
                self.fileURL = url
                self.startedAt = Date()
                self.lastRecording = nil
                self.scheduleMaxDuration(durationMs: durationMs)
                self.startLevelUpdates(sessionId: sessionId)
                NSLog("EARPAGE recording started id=%@ max=%.0fms", sessionId, durationMs)
                completion(["sessionId": sessionId], nil)
            } catch let failure as BridgeFailure {
                completion(nil, failure)
            } catch {
                completion(nil, Failure.recordFailed(error))
            }
        }
    }

    /// Answers whether `generation` is still the newest start, reporting the
    /// cancellation to the caller when a newer start or a cancel superseded it.
    private func startIsCurrent(_ generation: Int, reportingTo completion: @escaping BridgeHost.Completion) -> Bool {
        guard startGeneration == generation else {
            completion(nil, Failure.startCancelled)
            return false
        }
        return true
    }

    private func scheduleMaxDuration(durationMs: Double) {
        let limit = DispatchWorkItem { [weak self] in
            self?.finishAtMaxDuration()
        }
        maxDurationWorkItem = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + durationMs / 1_000, execute: limit)
    }

    /// Stops the level updates and the max-duration guard.
    private func stopUpdates() {
        levelTimer?.invalidate()
        levelTimer = nil
        maxDurationWorkItem?.cancel()
        maxDurationWorkItem = nil
    }

    private func stop(_ params: Any?, complete: @escaping BridgeHost.Completion) {
        guard let recorder else {
            if let lastRecording {
                complete(lastRecording.json, nil)
            } else {
                complete(nil, Failure.noActiveRecording)
            }
            return
        }

        let wanted = Self.parameter(from: params, "sessionId") as? String ?? ""
        if !wanted.isEmpty, wanted != sessionId {
            complete(nil, Failure.unknownRecording(wanted))
            return
        }
        guard pendingStop == nil else {
            complete(nil, Failure.stopInProgress)
            return
        }

        maxDurationWorkItem?.cancel()
        maxDurationWorkItem = nil
        pendingStop = complete
        recorder.stop()
    }

    private func finishAtMaxDuration() {
        guard recorder != nil, pendingStop == nil else { return }
        NSLog("EARPAGE recording reached max duration")
        recorder?.stop()
    }

    private func cancel() -> [String: Any] {
        // A start or playback waiting for the audio session must not begin
        // after this.
        startGeneration += 1
        isStarting = false
        _ = stopPlayback()
        stopUpdates()
        recorder?.stop()
        recorder = nil
        if let pendingStop {
            self.pendingStop = nil
            pendingStop(nil, Failure.recordingCancelled)
        }
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
        sessionId = nil
        lastRecording = nil
        NSLog("EARPAGE recording cancelled")
        return ["cancelled": true]
    }

    // MARK: - Take access

    /// The completed take for a session, for the assessment capability. The
    /// page only names the session; it never receives this file URL.
    func recording(for sessionId: String) -> (url: URL, durationMs: Int)? {
        guard let recording = lastRecording, recording.sessionId == sessionId else { return nil }
        guard FileManager.default.fileExists(atPath: recording.url.path) else { return nil }
        return (recording.url, recording.durationMs)
    }

    // MARK: - Playback

    private func play(_ params: Any?, completion: @escaping BridgeHost.Completion) {
        guard let recording = lastRecording else {
            completion(nil, Failure.noRecording)
            return
        }
        let wanted = Self.parameter(from: params, "sessionId") as? String ?? ""
        if !wanted.isEmpty, wanted != recording.sessionId {
            completion(nil, Failure.unknownTake(wanted))
            return
        }

        _ = stopPlayback()
        playGeneration += 1
        let generation = playGeneration

        // Off-main-thread activation keeps the UI responsive; playback starts
        // after the session is ready instead of after blocking category and
        // activation calls. A newer play or a stop invalidates this generation.
        Task { @MainActor in
            do {
                try await Self.activateSession(.playback)
            } catch {
                guard self.playbackIsCurrent(generation, reportingTo: completion) else { return }
                completion(nil, Failure.playbackFailed(error))
                return
            }
            guard self.playbackIsCurrent(generation, reportingTo: completion) else { return }

            let player: AVAudioPlayer
            do {
                player = try AVAudioPlayer(contentsOf: recording.url)
            } catch {
                completion(nil, Failure.playbackFailed(error))
                return
            }
            player.delegate = self
            self.player = player

            // play() starts the audio hardware synchronously, so it runs on
            // the audio queue; the result is applied back here.
            let started = await Self.performOnAudioQueue { player.play() }

            if self.playGeneration != generation {
                await Self.performOnAudioQueue { player.stop() }
                completion(nil, Failure.playbackReplaced)
                return
            }
            guard started else {
                if self.player === player { self.player = nil }
                completion(nil, Failure.playbackNotStarted)
                return
            }
            completion(["playing": true, "sessionId": recording.sessionId], nil)
        }
    }

    /// Answers whether `generation` is still the newest playback, reporting the
    /// replacement to the caller when a newer play or a stop superseded it.
    private func playbackIsCurrent(_ generation: Int, reportingTo completion: @escaping BridgeHost.Completion) -> Bool {
        guard playGeneration == generation else {
            completion(nil, Failure.playbackReplaced)
            return false
        }
        return true
    }

    private func stopPlayback() -> [String: Any] {
        // Invalidate any activation that has not finished yet.
        playGeneration += 1
        player?.stop()
        player = nil
        return ["stopped": true]
    }

    // MARK: - Audio session

    private static let audioSessionQueue = DispatchQueue(
        label: "com.deeplex.earpage.audioSession",
        qos: .userInitiated
    )

    /// Configuring the category and activating the session block while the
    /// audio session is in use, so both run serially off the main thread; the
    /// async activation suspends instead of stalling the caller.
    private static func activateSession(_ configuration: SessionConfiguration) async throws {
        let session = AVAudioSession.sharedInstance()
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            audioSessionQueue.async {
                do {
                    try session.setCategory(
                        configuration.category,
                        mode: configuration.mode,
                        options: configuration.options
                    )
                } catch {
                    continuation.resume(throwing: error)
                    return
                }
                session.activate(options: []) { _, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
        }
    }

    /// Starting a capture or a playback starts the audio hardware synchronously,
    /// so those calls run here instead of on the main thread.
    private static func performOnAudioQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            audioSessionQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    /// Creates the recordings directory and answers the file for a new take.
    private static func makeRecordingURL(sessionId: String) throws -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("\(sessionId).m4a")
    }

    // MARK: - Level updates

    private func startLevelUpdates(sessionId: String) {
        levelTimer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            guard let self, let recorder = self.recorder else { return }
            recorder.updateMeters()
            let power = recorder.averagePower(forChannel: 0)
            let rms = max(0, min(1, pow(10, power / 20)))
            self.bridge.emit("recorder.level", data: ["sessionId": sessionId, "rms": rms])
        }
        RunLoop.main.add(timer, forMode: .common)
        levelTimer = timer
    }

    // MARK: - AVAudioRecorderDelegate

    func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        stopUpdates()
        self.recorder = nil

        let id = sessionId
        let url = fileURL
        let durationMs = Int(Date().timeIntervalSince(startedAt ?? Date()) * 1_000)

        let pending = pendingStop
        pendingStop = nil

        guard flag, let id, let url, FileManager.default.fileExists(atPath: url.path) else {
            if let url { try? FileManager.default.removeItem(at: url) }
            fileURL = nil
            sessionId = nil
            pending?(nil, Failure.noAudio)
            return
        }

        let result = RecordingResult(
            sessionId: id,
            url: url,
            durationMs: durationMs,
            mimeType: "audio/mp4"
        )
        lastRecording = result
        NSLog("EARPAGE recording stopped id=%@ duration=%dms", id, durationMs)

        if let pending {
            pending(result.json, nil)
        } else {
            bridge.emit("recorder.finished", data: result.json)
        }
    }

    // MARK: - AVAudioPlayerDelegate

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        if let recording = lastRecording {
            bridge.emit("recorder.playback.ended", data: ["sessionId": recording.sessionId])
        }
        self.player = nil
    }

    // MARK: - Failures

    /// Failures reported to the page, shared so codes and messages stay stable.
    private enum Failure {
        static let permissionDenied = BridgeFailure(code: "PERMISSION_DENIED", message: "Microphone permission has not been granted")
        static let permissionRequestInProgress = BridgeFailure(code: "PERMISSION_REQUEST_IN_PROGRESS", message: "A permission request is already pending")
        static let recordingActive = BridgeFailure(code: "RECORDING_ACTIVE", message: "A recording is already in progress")
        static let startCancelled = BridgeFailure(code: "CANCELLED", message: "The recording start was cancelled")
        static let recordingCancelled = BridgeFailure(code: "CANCELLED", message: "The recording was cancelled")
        static let recordingNotStarted = BridgeFailure(code: "RECORD_FAILED", message: "Could not start recording")
        static let noAudio = BridgeFailure(code: "RECORD_FAILED", message: "The recording produced no audio")
        static let noActiveRecording = BridgeFailure(code: "NO_ACTIVE_RECORDING", message: "No recording is in progress")
        static let stopInProgress = BridgeFailure(code: "STOP_IN_PROGRESS", message: "The recording is already stopping")
        static let noRecording = BridgeFailure(code: "NO_RECORDING", message: "There is no completed recording to play")
        static let playbackReplaced = BridgeFailure(code: "PLAYBACK_FAILED", message: "Playback was replaced")
        static let playbackNotStarted = BridgeFailure(code: "PLAYBACK_FAILED", message: "Could not play the recording")

        static func unavailable(_ subject: String) -> BridgeFailure {
            BridgeFailure(code: "INTERNAL", message: "\(subject) unavailable")
        }

        static func recordFailed(_ error: Error) -> BridgeFailure {
            BridgeFailure(code: "RECORD_FAILED", message: error.localizedDescription)
        }

        static func playbackFailed(_ error: Error) -> BridgeFailure {
            BridgeFailure(code: "PLAYBACK_FAILED", message: error.localizedDescription)
        }

        static func unknownRecording(_ sessionId: String) -> BridgeFailure {
            BridgeFailure(code: "NO_ACTIVE_RECORDING", message: "No recording with sessionId \(sessionId)")
        }

        static func unknownTake(_ sessionId: String) -> BridgeFailure {
            BridgeFailure(code: "NO_RECORDING", message: "No recording with sessionId \(sessionId)")
        }
    }
}
