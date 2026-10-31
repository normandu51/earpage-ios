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

    init(bridge: BridgeHost) {
        self.bridge = bridge
    }

    func register() {
        bridge.register("recorder.isAvailable") { [weak self] _ in
            self?.availability() ?? [:]
        }
        bridge.registerAsync("recorder.requestPermission") { [weak self] _, complete in
            self?.requestPermission(complete)
        }
        bridge.register("recorder.start") { [weak self] params in
            guard let self else { throw BridgeFailure(code: "INTERNAL", message: "Recorder unavailable") }
            return try self.start(params)
        }
        bridge.registerAsync("recorder.stop") { [weak self] params, complete in
            guard let self else {
                complete(nil, BridgeFailure(code: "INTERNAL", message: "Recorder unavailable"))
                return
            }
            self.stop(params, complete: complete)
        }
        bridge.register("recorder.cancel") { [weak self] _ in
            self?.cancel() ?? ["cancelled": true]
        }
        bridge.register("recorder.play") { [weak self] params in
            guard let self else { throw BridgeFailure(code: "INTERNAL", message: "Player unavailable") }
            return try self.play(params)
        }
        bridge.register("recorder.stopPlayback") { [weak self] _ in
            self?.stopPlayback() ?? ["stopped": true]
        }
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

    private func requestPermission(_ complete: @escaping BridgeHost.Completion) {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            complete(["permission": "granted"], nil)
        case .denied:
            complete(["permission": "denied"], nil)
        case .undetermined:
            guard !isRequestingPermission else {
                complete(nil, BridgeFailure(code: "PERMISSION_REQUEST_IN_PROGRESS", message: "A permission request is already pending"))
                return
            }
            isRequestingPermission = true
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                DispatchQueue.main.async {
                    self?.isRequestingPermission = false
                    complete(["permission": granted ? "granted" : "denied"], nil)
                }
            }
        @unknown default:
            complete(["permission": "denied"], nil)
        }
    }

    private func start(_ params: Any?) throws -> [String: Any] {
        guard AVAudioApplication.shared.recordPermission == .granted else {
            throw BridgeFailure(code: "PERMISSION_DENIED", message: "Microphone permission has not been granted")
        }
        guard recorder == nil else {
            throw BridgeFailure(code: "RECORDING_ACTIVE", message: "A recording is already in progress")
        }

        let sessionId = UUID().uuidString
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("recordings", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("\(sessionId).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 44_100,
            AVNumberOfChannelsKey: 1,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
        ]

        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
        try audioSession.setActive(true)

        let recorder = try AVAudioRecorder(url: url, settings: settings)
        recorder.isMeteringEnabled = true
        recorder.delegate = self

        let requested = (params as? [String: Any])?["maxDurationMs"] as? Double ?? 30_000
        let durationMs = min(max(requested, 1_000), 300_000)
        guard recorder.record() else {
            throw BridgeFailure(code: "RECORD_FAILED", message: "Could not start recording")
        }
        let limit = DispatchWorkItem { [weak self] in
            self?.finishAtMaxDuration()
        }
        maxDurationWorkItem = limit
        DispatchQueue.main.asyncAfter(deadline: .now() + durationMs / 1_000, execute: limit)

        self.recorder = recorder
        self.sessionId = sessionId
        self.fileURL = url
        self.startedAt = Date()
        self.lastRecording = nil
        startLevelUpdates(sessionId: sessionId)
        NSLog("EARPAGE recording started id=%@ max=%.0fms", sessionId, durationMs)
        return ["sessionId": sessionId]
    }

    private func stop(_ params: Any?, complete: @escaping BridgeHost.Completion) {
        guard let recorder else {
            if let lastRecording {
                complete(lastRecording.json, nil)
            } else {
                complete(nil, BridgeFailure(code: "NO_ACTIVE_RECORDING", message: "No recording is in progress"))
            }
            return
        }

        let wanted = (params as? [String: Any])?["sessionId"] as? String ?? ""
        if !wanted.isEmpty, wanted != sessionId {
            complete(nil, BridgeFailure(code: "NO_ACTIVE_RECORDING", message: "No recording with sessionId \(wanted)"))
            return
        }
        guard pendingStop == nil else {
            complete(nil, BridgeFailure(code: "STOP_IN_PROGRESS", message: "The recording is already stopping"))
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
        levelTimer?.invalidate()
        levelTimer = nil
        maxDurationWorkItem?.cancel()
        maxDurationWorkItem = nil
        recorder?.stop()
        recorder = nil
        if let pendingStop {
            self.pendingStop = nil
            pendingStop(nil, BridgeFailure(code: "CANCELLED", message: "The recording was cancelled"))
        }
        if let fileURL { try? FileManager.default.removeItem(at: fileURL) }
        fileURL = nil
        sessionId = nil
        lastRecording = nil
        NSLog("EARPAGE recording cancelled")
        return ["cancelled": true]
    }

    private func play(_ params: Any?) throws -> [String: Any] {
        guard let recording = lastRecording else {
            throw BridgeFailure(code: "NO_RECORDING", message: "There is no completed recording to play")
        }
        let wanted = (params as? [String: Any])?["sessionId"] as? String ?? ""
        if !wanted.isEmpty, wanted != recording.sessionId {
            throw BridgeFailure(code: "NO_RECORDING", message: "No recording with sessionId \(wanted)")
        }

        stopPlayback()
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.playback, mode: .default)
        try audioSession.setActive(true)

        let player = try AVAudioPlayer(contentsOf: recording.url)
        player.delegate = self
        guard player.play() else {
            throw BridgeFailure(code: "PLAYBACK_FAILED", message: "Could not play the recording")
        }
        self.player = player
        return ["playing": true, "sessionId": recording.sessionId]
    }

    private func stopPlayback() -> [String: Any] {
        player?.stop()
        player = nil
        return ["stopped": true]
    }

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
        levelTimer?.invalidate()
        levelTimer = nil
        maxDurationWorkItem?.cancel()
        maxDurationWorkItem = nil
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
            if let pending {
                pending(nil, BridgeFailure(code: "RECORD_FAILED", message: "The recording produced no audio"))
            }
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
}
