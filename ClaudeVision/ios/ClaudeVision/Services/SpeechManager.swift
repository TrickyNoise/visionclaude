import Foundation
import Speech
import AVFoundation

// MARK: - ElevenLabs Voice Directory

struct ElevenLabsVoice: Identifiable, Codable, Hashable {
    let id: String
    let name: String
    let description: String
    let gender: String

    var icon: String {
        gender == "female" ? "person.crop.circle.fill" : "person.crop.circle"
    }

    static let allVoices: [ElevenLabsVoice] = [
        ElevenLabsVoice(id: "21m00Tcm4TlvDq8ikWAM", name: "Rachel", description: "Calm & warm", gender: "female"),
        ElevenLabsVoice(id: "29vD33N1CtxCmqQRPOHJ", name: "Drew", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "2EiwWnXFnvU5JabPnv8n", name: "Clyde", description: "Deep & strong", gender: "male"),
        ElevenLabsVoice(id: "5Q0t7uMcjvnagumLfvZi", name: "Paul", description: "Ground news", gender: "male"),
        ElevenLabsVoice(id: "AZnzlk1XvdvUeBnXmlld", name: "Domi", description: "Assertive", gender: "female"),
        ElevenLabsVoice(id: "CYw3kZ02Hs0563khs1Fj", name: "Dave", description: "British conversational", gender: "male"),
        ElevenLabsVoice(id: "D38z5RcWu1voky8WS1ja", name: "Fin", description: "Irish", gender: "male"),
        ElevenLabsVoice(id: "EXAVITQu4vr4xnSDxMaL", name: "Sarah", description: "Soft & young", gender: "female"),
        ElevenLabsVoice(id: "ErXwobaYiN019PkySvjV", name: "Antoni", description: "Well-rounded", gender: "male"),
        ElevenLabsVoice(id: "MF3mGyEYCl7XYWbV9V6O", name: "Elli", description: "Young & emotional", gender: "female"),
    ]

    static func voice(for id: String) -> ElevenLabsVoice {
        allVoices.first { $0.id == id } ?? allVoices[0]
    }
}

// MARK: - ElevenLabs REST TTS Client (no package dependency)

class ElevenLabsTTSClient {
    private let apiKey: String
    private let session = URLSession.shared

    init(apiKey: String) {
        self.apiKey = apiKey
    }

    /// Synthesize with optimized latency settings
    func synthesize(text: String, voiceId: String) async throws -> Data {
        // Use streaming endpoint for lower time-to-first-byte
        let url = URL(string: "https://api.elevenlabs.io/v1/text-to-speech/\(voiceId)/stream")!
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("audio/mpeg", forHTTPHeaderField: "Accept")
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.timeoutInterval = 15

        let body: [String: Any] = [
            "text": text,
            // Flash model — ~75% faster than multilingual_v2, still high quality
            "model_id": "eleven_flash_v2_5",
            "voice_settings": [
                "stability": 0.5,
                "similarity_boost": 0.75,
                "style": 0.0,
                "use_speaker_boost": true
            ],
            // Optimize for low latency
            "optimize_streaming_latency": 3
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await session.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            let statusCode = (response as? HTTPURLResponse)?.statusCode ?? 0
            let errorBody = String(data: data, encoding: .utf8) ?? "unknown"
            throw NSError(domain: "ElevenLabs", code: statusCode,
                         userInfo: [NSLocalizedDescriptionKey: "ElevenLabs API error \(statusCode): \(errorBody)"])
        }

        return data
    }
}

// MARK: - Audio Player for MP3 data

class AudioDataPlayer: NSObject, AVAudioPlayerDelegate {
    static let shared = AudioDataPlayer()
    static var keepRecordingSession = false
    private var player: AVAudioPlayer?
    private var completion: (() -> Void)?

    func play(data: Data, completion: @escaping () -> Void) {
        self.completion = completion

        do {
            let session = AVAudioSession.sharedInstance()
            // Hands-free mode keeps the mic session alive so iOS doesn't suspend the app
            if !(AudioDataPlayer.keepRecordingSession && session.category == .playAndRecord) {
                try session.setCategory(.playback, mode: .spokenAudio, options: [.duckOthers])
            }
            try session.setActive(true)

            player = try AVAudioPlayer(data: data)
            player?.delegate = self
            player?.play()
        } catch {
            print("[AudioPlayer] Error: \(error)")
            completion()
        }
    }

    func stop() {
        player?.stop()
        player = nil
        completion?()
        completion = nil
    }

    func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in
            self.completion?()
            self.completion = nil
        }
    }
}

// MARK: - Speech Manager

@MainActor
class SpeechManager: NSObject, ObservableObject {
    // STT state
    @Published var transcribedText: String = ""
    @Published var isListening: Bool = false
    @Published var isSpeaking: Bool = false

    // STT
    private let speechRecognizer: SFSpeechRecognizer? = SpeechManager.makeRecognizer()

    /// Prefer Argentine / Latin American Spanish when the device supports it, else Spain.
    static func makeRecognizer() -> SFSpeechRecognizer? {
        let supported = Set(SFSpeechRecognizer.supportedLocales().map { $0.identifier.replacingOccurrences(of: "_", with: "-") })
        for id in ["es-AR", "es-419", "es-US", "es-MX", "es-ES"] where supported.contains(id) {
            print("[Speech] Using recognizer locale \(id)")
            return SFSpeechRecognizer(locale: Locale(identifier: id))
        }
        return SFSpeechRecognizer(locale: Locale(identifier: "es-ES"))
    }

    /// Words the user says often, so the recognizer prefers them.
    static let customVocabulary: [String] = [
        "Claude", "Claude, escucha", "chequeá", "chequear", "fijate", "decime", "commit", "push", "deploy",
        "Vitácora", "Vitácora Familiar", "Higgsfield", "Tricky Noise", "TikTok", "skill", "skills",
        "UGC", "Superpowers", "Remotion", "ElevenLabs", "Claude Code", "prompt", "GitHub", "Instagram",
        "reels", "Bookmundo", "Sendrop", "TIZA", "AUTOMASON", "Kling", "Seedance", "Sideloadly", "VisionClaude"
    ]
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()

    // TTS — ElevenLabs (direct REST, no package)
    private var elevenLabsClient: ElevenLabsTTSClient?
    private var elevenLabsVoiceId: String = "21m00Tcm4TlvDq8ikWAM" // Rachel default

    // Fallback TTS — Apple (if no ElevenLabs key)
    private let appleSynthesizer = AVSpeechSynthesizer()

    // Pause detection
    private var silenceTimer: Timer?
    private var pauseThreshold: TimeInterval = 1.5
    var onSpeechPause: ((String) -> Void)?
    var onSpeechFinished: (() -> Void)?

    // Hands-free wake phrase ("Claude, escucha")
    var wakeWordEnabled: Bool = false {
        didSet { AudioDataPlayer.keepRecordingSession = wakeWordEnabled }
    }
    var onWakeWord: (() -> Void)?
    private(set) var isWakeMode = false
    private var wakeRestartTimer: Timer?
    private var noSpeechTimer: Timer?
    private var engineRunning = false
    private var recognitionGeneration = 0
    private var engineObserverAdded = false

    override init() {
        super.init()
        appleSynthesizer.delegate = self
    }

    // MARK: - Configuration

    func configureElevenLabs(apiKey: String, voiceId: String? = nil) {
        if !apiKey.isEmpty {
            elevenLabsClient = ElevenLabsTTSClient(apiKey: apiKey)
            if let voiceId { elevenLabsVoiceId = voiceId }
            let voice = ElevenLabsVoice.voice(for: elevenLabsVoiceId)
            print("[Speech] ElevenLabs TTS configured (voice: \(voice.name))")
        } else {
            elevenLabsClient = nil
            print("[Speech] No ElevenLabs key — using Apple TTS fallback")
        }
    }

    func setVoice(_ voiceId: String) {
        elevenLabsVoiceId = voiceId
        let voice = ElevenLabsVoice.voice(for: voiceId)
        print("[Speech] Voice changed to: \(voice.name)")
    }

    // MARK: - Authorization

    func requestAuthorization() async -> Bool {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
        return status == .authorized
    }

    // MARK: - STT (Apple Speech — on-device)

    func startListening() throws {
        // Stop any current speech first, then wait for audio session to settle
        if isSpeaking {
            stopSpeaking()
            Thread.sleep(forTimeInterval: 0.15)
        }
        endRecognition()
        try ensureEngine()
        isWakeMode = false
        wakeRestartTimer?.invalidate()
        beginRecognition(wake: false)
        isListening = true
        transcribedText = ""
        committedText = ""
        lastPartial = ""

        // If nothing is said, give up and go back to waiting for the wake phrase
        noSpeechTimer?.invalidate()
        noSpeechTimer = Timer.scheduledTimer(withTimeInterval: 8.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isListening,
                      self.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
                self.stopListening()
            }
        }
    }

    /// Ends the current command. In hands-free mode the mic keeps running, waiting for the wake phrase.
    func stopListening() {
        silenceTimer?.invalidate()
        silenceTimer = nil
        noSpeechTimer?.invalidate()
        noSpeechTimer = nil
        endRecognition()
        isListening = false
        if wakeWordEnabled {
            startWakeListening()
        } else {
            stopEngine()
        }
    }

    /// Fully stops the mic (disconnect, interruptions, hands-free turned off).
    func stopAll() {
        silenceTimer?.invalidate()
        noSpeechTimer?.invalidate()
        wakeRestartTimer?.invalidate()
        isWakeMode = false
        endRecognition()
        isListening = false
        stopEngine()
    }

    func startWakeListening() {
        guard wakeWordEnabled else { return }
        endRecognition()
        do {
            try ensureEngine()
        } catch {
            print("[Speech] Wake: mic not ready (\(error.localizedDescription)) — retrying")
            wakeRestartTimer?.invalidate()
            wakeRestartTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { [weak self] _ in
                Task { @MainActor in self?.startWakeListening() }
            }
            return
        }
        isWakeMode = true
        beginRecognition(wake: true)
        // Apple speech tasks are time-limited: restart regularly
        wakeRestartTimer?.invalidate()
        wakeRestartTimer = Timer.scheduledTimer(withTimeInterval: 50.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.isWakeMode else { return }
                self.startWakeListening()
            }
        }
        print("[Speech] Waiting for wake phrase")
    }

    static func containsWakePhrase(_ text: String) -> Bool {
        let t = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "es")).lowercased()
        guard t.contains("escuch") else { return false }
        let names = ["claude", "claud", "cloud", "clod", "clau", "klod", "glod"]
        return names.contains { t.contains($0) }
    }

    private func ensureEngine() throws {
        if engineRunning && audioEngine.isRunning { return }

        if !engineObserverAdded {
            engineObserverAdded = true
            NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: .main) { [weak self] _ in
                Task { @MainActor in
                    guard let self else { return }
                    print("[Speech] Audio route changed — restarting mic")
                    self.engineRunning = false
                    if self.isWakeMode { self.startWakeListening() }
                }
            }
        }

        try? AudioSessionManager.shared.configureForVoiceChat()
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.reset()

        let inputNode = audioEngine.inputNode
        // Use the node's ACTUAL output format (iPhone mic = 48kHz, Bluetooth HFP = 16kHz)
        let recordingFormat = inputNode.outputFormat(forBus: 0)
        guard recordingFormat.channelCount > 0, recordingFormat.sampleRate > 0 else {
            throw NSError(domain: "SpeechManager", code: -1,
                         userInfo: [NSLocalizedDescriptionKey: "Audio input not ready — try again"])
        }

        inputNode.installTap(onBus: 0, bufferSize: 4096, format: recordingFormat) { [weak self] buffer, _ in
            self?.recognitionRequest?.append(buffer)
        }

        audioEngine.prepare()
        try audioEngine.start()
        engineRunning = true
    }

    private func stopEngine() {
        audioEngine.stop()
        audioEngine.inputNode.removeTap(onBus: 0)
        engineRunning = false
    }

    private func endRecognition() {
        recognitionGeneration += 1
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func beginRecognition(wake: Bool) {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = !wake
        request.contextualStrings = SpeechManager.customVocabulary
        // Wake listening runs all the time: keep it on-device. Commands use Apple's server model (more accurate).
        if wake, speechRecognizer?.supportsOnDeviceRecognition == true {
            request.requiresOnDeviceRecognition = true
        } else {
            request.requiresOnDeviceRecognition = false
            request.taskHint = .dictation
        }
        recognitionRequest = request
        let generation = recognitionGeneration

        recognitionTask = speechRecognizer?.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor in
                guard let self, generation == self.recognitionGeneration else { return }
                if wake {
                    if let result, SpeechManager.containsWakePhrase(result.bestTranscription.formattedString) {
                        print("[Speech] Wake phrase detected")
                        self.endRecognition()
                        self.isWakeMode = false
                        self.wakeRestartTimer?.invalidate()
                        self.onWakeWord?()
                        return
                    }
                    if error != nil || result?.isFinal == true {
                        // Task ended on its own — keep waiting
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                            guard let self, self.isWakeMode, generation == self.recognitionGeneration else { return }
                            self.startWakeListening()
                        }
                    }
                } else {
                    // Long speech: Apple may end or reset the transcription mid-sentence.
                    // Keep what was said so far and continue; only the silence timer sends the message.
                    if let result {
                        let current = result.bestTranscription.formattedString
                        if !self.lastPartial.isEmpty, current.count < self.lastPartial.count / 2,
                           !self.lastPartial.hasPrefix(current) {
                            self.committedText = SpeechManager.join(self.committedText, self.lastPartial)
                        }
                        self.lastPartial = current
                        self.transcribedText = SpeechManager.join(self.committedText, current)
                        self.resetSilenceTimer()
                        if result.isFinal { self.continueCommand() }
                    } else if error != nil, self.isListening {
                        if self.transcribedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            self.stopListening()
                        } else {
                            self.continueCommand()
                        }
                    }
                }
            }
        }
    }

    /// Text already transcribed in earlier segments of the current command.
    private var committedText = ""
    private var lastPartial = ""

    static func join(_ a: String, _ b: String) -> String {
        let a = a.trimmingCharacters(in: .whitespaces), b = b.trimmingCharacters(in: .whitespaces)
        if a.isEmpty { return b }
        if b.isEmpty { return a }
        return a + " " + b
    }

    /// The recognizer ended a segment while the user may still be talking: start a new one, keep the text.
    private func continueCommand() {
        guard isListening else { return }
        committedText = transcribedText
        lastPartial = ""
        endRecognition()
        beginRecognition(wake: false)
        resetSilenceTimer()
    }

    private func resetSilenceTimer() {
        silenceTimer?.invalidate()
        silenceTimer = Timer.scheduledTimer(withTimeInterval: pauseThreshold, repeats: false) { [weak self] _ in
            Task { @MainActor in self?.handleSpeechPause() }
        }
    }

    private func handleSpeechPause() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    private func handleFinalResult() {
        let text = transcribedText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        stopListening()
        onSpeechPause?(text)
    }

    // MARK: - TTS

    func speak(_ text: String) {
        isSpeaking = true

        if let client = elevenLabsClient {
            speakWithElevenLabs(client, text: text)
        } else {
            speakWithApple(text)
        }
    }

    func stopSpeaking() {
        AudioDataPlayer.shared.stop()
        appleSynthesizer.stopSpeaking(at: .immediate)
        isSpeaking = false
    }

    /// Play TTS audio from a remote URL (used in channel mode where server generates TTS)
    func playRemoteAudio(url: URL, completion: @escaping () -> Void) {
        isSpeaking = true
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                    print("[Speech] Remote audio fetch failed")
                    await MainActor.run { self.isSpeaking = false }
                    completion()
                    return
                }
                print("[Speech] Playing remote audio: \(data.count) bytes from \(url.lastPathComponent)")
                AudioDataPlayer.shared.play(data: data) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        print("[Speech] Remote audio playback finished")
                    }
                    completion()
                }
            } catch {
                print("[Speech] Remote audio error: \(error)")
                await MainActor.run { self.isSpeaking = false }
                completion()
            }
        }
    }

    private func speakWithElevenLabs(_ client: ElevenLabsTTSClient, text: String) {
        Task {
            do {
                let voiceName = ElevenLabsVoice.voice(for: elevenLabsVoiceId).name
                print("[Speech] ElevenLabs: synthesizing (voice: \(voiceName))...")
                let audioData = try await client.synthesize(text: text, voiceId: elevenLabsVoiceId)
                print("[Speech] ElevenLabs: received \(audioData.count) bytes, playing...")

                AudioDataPlayer.shared.play(data: audioData) { [weak self] in
                    Task { @MainActor in
                        self?.isSpeaking = false
                        self?.onSpeechFinished?()
                        print("[Speech] ElevenLabs playback finished")
                    }
                }
            } catch {
                print("[Speech] ElevenLabs error: \(error.localizedDescription)")
                print("[Speech] Falling back to Apple TTS...")
                speakWithApple(text)
            }
        }
    }

    private func speakWithApple(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "es-ES")
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate

        if let premiumVoice = AVSpeechSynthesisVoice.speechVoices().first(where: {
            $0.language == "es-ES" && $0.quality == .enhanced
        }) {
            utterance.voice = premiumVoice
        }

        appleSynthesizer.speak(utterance)
    }

    func setPauseThreshold(_ threshold: TimeInterval) {
        pauseThreshold = threshold
    }
}

// MARK: - AVSpeechSynthesizerDelegate (Apple TTS fallback)

extension SpeechManager: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in
            self.isSpeaking = false
            self.onSpeechFinished?()
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in self.isSpeaking = false }
    }
}
