import Foundation
import Speech

/// On-device speech assessment for a completed sentence take.
///
/// The page names a take by its recording session; this capability asks the
/// recorder for that file and runs `SFSpeechRecognizer` over it with
/// `requiresOnDeviceRecognition`. Only the transcript and timing cross the
/// bridge — the audio never leaves the device and the page never sees a URL.
final class AssessmentCapability {
    private let bridge: BridgeHost
    private let recordingProvider: (String) -> (url: URL, durationMs: Int)?
    private let defaultLanguage = "en-US"

    /// The simulator can report on-device support while its Siri Understanding
    /// asset is missing, so it is not treated as an assessment device.
    private var isSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return false
        #endif
    }

    private var recognizer: SFSpeechRecognizer?
    private var task: SFSpeechRecognitionTask?
    private var pendingCompletion: BridgeHost.Completion?
    private var timeoutWorkItem: DispatchWorkItem?
    private var requestGeneration = 0
    private var isRequestingPermission = false

    init(
        bridge: BridgeHost,
        recordingProvider: @escaping (String) -> (url: URL, durationMs: Int)?
    ) {
        self.bridge = bridge
        self.recordingProvider = recordingProvider
    }

    func register() {
        bridge.register("assessment.isAvailable") { [weak self] params in
            self?.availability(params) ?? [:]
        }
        bridge.registerAsync("assessment.requestPermission") { [weak self] _, complete in
            guard let self else {
                complete(nil, BridgeFailure(code: "INTERNAL", message: "Assessment unavailable"))
                return
            }
            self.requestPermission(complete)
        }
        bridge.registerAsync("assessment.transcribe") { [weak self] params, complete in
            guard let self else {
                complete(nil, BridgeFailure(code: "INTERNAL", message: "Assessment unavailable"))
                return
            }
            self.transcribe(params, complete: complete)
        }
    }

    // MARK: - Availability

    private func availability(_ params: Any?) -> [String: Any] {
        let language = language(from: params)

        // The simulator can report `supportsOnDeviceRecognition` while the
        // Siri Understanding asset is absent, which fails only when recognition
        // starts ("Failed to initialize recognizer", kLSRErrorDomain 300). It
        // is not a supported assessment device, so report that before recording.
        if isSimulator {
            return [
                "available": false,
                "onDevice": false,
                "engine": "ios-speech",
                "language": language,
                "permission": permissionName(),
                "reason": "simulator_unsupported",
            ]
        }

        let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language))
        let onDevice = recognizer?.supportsOnDeviceRecognition ?? false
        var reason: String?
        if recognizer == nil {
            reason = "unsupported_language"
        } else if !onDevice {
            reason = "no_on_device_model"
        }

        var payload: [String: Any] = [
            "available": recognizer != nil && onDevice,
            "onDevice": onDevice,
            "engine": "ios-speech",
            "language": language,
            "permission": permissionName(),
        ]
        if let reason {
            payload["reason"] = reason
        }
        return payload
    }

    private func permissionName() -> String {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return "granted"
        case .notDetermined:
            return "undetermined"
        case .denied, .restricted:
            return "denied"
        @unknown default:
            return "denied"
        }
    }

    // MARK: - Permission

    private func requestPermission(_ complete: @escaping BridgeHost.Completion) {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            complete(["permission": "granted"], nil)
        case .denied, .restricted:
            complete(["permission": "denied"], nil)
        case .notDetermined:
            guard !isRequestingPermission else {
                complete(
                    nil,
                    BridgeFailure(
                        code: "PERMISSION_REQUEST_IN_PROGRESS",
                        message: "A speech-recognition permission request is already pending"
                    )
                )
                return
            }
            isRequestingPermission = true
            SFSpeechRecognizer.requestAuthorization { [weak self] status in
                Task { @MainActor in
                    self?.isRequestingPermission = false
                    complete(
                        ["permission": status == .authorized ? "granted" : "denied"],
                        nil
                    )
                }
            }
        @unknown default:
            complete(["permission": "denied"], nil)
        }
    }

    // MARK: - Transcription

    private func transcribe(_ params: Any?, complete: @escaping BridgeHost.Completion) {
        guard let dictionary = params as? [String: Any],
              let sessionId = dictionary["sessionId"] as? String,
              !sessionId.isEmpty
        else {
            complete(
                nil,
                BridgeFailure(code: "INVALID_REQUEST", message: "A recording sessionId is required")
            )
            return
        }
        guard let text = dictionary["text"] as? String,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else {
            complete(
                nil,
                BridgeFailure(code: "INVALID_REQUEST", message: "The expected sentence text is required")
            )
            return
        }
        if isSimulator {
            complete(
                nil,
                BridgeFailure(
                    code: "ASSESSMENT_UNSUPPORTED",
                    message: "On-device speech recognition is unavailable in the iOS Simulator"
                )
            )
            return
        }

        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            complete(
                nil,
                BridgeFailure(
                    code: "SPEECH_PERMISSION_DENIED",
                    message: "Speech-recognition permission has not been granted"
                )
            )
            return
        }
        guard let recording = recordingProvider(sessionId) else {
            complete(
                nil,
                BridgeFailure(
                    code: "NO_COMPLETED_RECORDING",
                    message: "There is no completed take for session \(sessionId)"
                )
            )
            return
        }

        let language = language(from: params)
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: language)),
              recognizer.supportsOnDeviceRecognition
        else {
            complete(
                nil,
                BridgeFailure(
                    code: "ASSESSMENT_UNSUPPORTED",
                    message: "On-device speech recognition is not available for \(language)"
                )
            )
            return
        }

        resetForNewRequest()
        let generation = requestGeneration
        let request = SFSpeechURLRecognitionRequest(url: recording.url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        request.taskHint = .dictation
        request.addsPunctuation = false

        self.recognizer = recognizer
        pendingCompletion = complete

        let timeout = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.requestGeneration == generation else { return }
                self.settlePending(
                    BridgeFailure(code: "RECOGNITION_FAILED", message: "Speech recognition timed out")
                )
                self.cancelTask()
            }
        }
        timeoutWorkItem = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + 55, execute: timeout)

        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, self.requestGeneration == generation else { return }
                if let result, result.isFinal {
                    self.finish(with: result, durationMs: recording.durationMs)
                    return
                }
                guard let error else { return }
                if self.isNoSpeech(error) {
                    // Silence is a valid recognition outcome, not an assessment
                    // failure: the rating policy turns an empty transcript into
                    // the lowest rating.
                    self.finish(with: nil, durationMs: recording.durationMs)
                } else if self.isRecognizerUnavailable(error) {
                    // A device can advertise on-device support while its speech
                    // asset is missing or corrupt. That is an unsupported
                    // device, not a failed take.
                    self.settlePending(
                        BridgeFailure(
                            code: "ASSESSMENT_UNSUPPORTED",
                            message: "On-device speech recognition could not be initialized: \(error.localizedDescription)"
                        )
                    )
                    self.cancelTask()
                } else {
                    self.settlePending(
                        BridgeFailure(
                            code: "RECOGNITION_FAILED",
                            message: error.localizedDescription
                        )
                    )
                    self.cancelTask()
                }
            }
        }
    }

    private func finish(with result: SFSpeechRecognitionResult?, durationMs: Int) {
        var words: [[String: Any]] = []
        var speechStartMs: Int?
        var speechEndMs: Int?
        var confidences: [Double] = []
        let transcript: String

        if let result {
            let transcription = result.bestTranscription
            transcript = transcription.formattedString
            for segment in transcription.segments {
                let startMs = Int((segment.timestamp * 1_000).rounded())
                let endMs = Int(((segment.timestamp + segment.duration) * 1_000).rounded())
                words.append([
                    "text": segment.substring,
                    "startMs": startMs,
                    "endMs": endMs,
                    "confidence": Double(segment.confidence),
                ])
                speechStartMs = min(speechStartMs ?? startMs, startMs)
                speechEndMs = max(speechEndMs ?? endMs, endMs)
                confidences.append(Double(segment.confidence))
            }
        } else {
            transcript = ""
        }

        var payload: [String: Any] = [
            "transcript": transcript,
            "audioDurationMs": durationMs,
            "onDevice": true,
            "engine": "ios-speech",
        ]
        if !words.isEmpty {
            payload["words"] = words
        }
        if let speechStartMs, let speechEndMs {
            payload["speechStartMs"] = speechStartMs
            payload["speechEndMs"] = speechEndMs
        }
        if !confidences.isEmpty {
            payload["confidence"] = confidences.reduce(0, +) / Double(confidences.count)
        }

        guard let completion = pendingCompletion else { return }
        pendingCompletion = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        completion(payload, nil)
        cancelTask()
    }

    /// Errors the Speech framework reports when it heard no usable speech.
    private func isNoSpeech(_ error: Error) -> Bool {
        let nsError = error as NSError
        guard nsError.domain == "kAFAssistantErrorDomain" else { return false }
        return [203, 1_101, 1_110].contains(nsError.code)
    }

    /// `kLSRErrorDomain` 300 is "Failed to initialize recognizer": the local
    /// speech asset could not be loaded, so the device cannot assess at all.
    private func isRecognizerUnavailable(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == "kLSRErrorDomain" && nsError.code == 300 { return true }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == "kLSRErrorDomain",
           underlying.code == 300 {
            return true
        }
        return false
    }

    private func resetForNewRequest() {
        requestGeneration += 1
        if let completion = pendingCompletion {
            pendingCompletion = nil
            completion(
                nil,
                BridgeFailure(code: "RECOGNITION_CANCELLED", message: "A new assessment replaced this one")
            )
        }
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        task?.cancel()
        task = nil
        recognizer = nil
    }

    private func settlePending(_ failure: BridgeFailure) {
        guard let completion = pendingCompletion else { return }
        pendingCompletion = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        completion(nil, failure)
    }

    private func cancelTask() {
        task?.cancel()
        task = nil
        recognizer = nil
    }

    private func language(from params: Any?) -> String {
        guard let dictionary = params as? [String: Any],
              let requested = dictionary["language"] as? String,
              !requested.isEmpty
        else {
            return defaultLanguage
        }
        return requested
    }
}
