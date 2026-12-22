import AppKit
import AVFoundation
import SuitCore
import Speech

/// Push-to-talk: microphone → on-device speech recognition (when the Mac supports it).
@MainActor
final class SpeechInput {
    var onPartial: ((String) -> Void)?
    private(set) var isListening = false
    private(set) var transcript = ""

    private let engine = AVAudioEngine()
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var finished: CheckedContinuation<Void, Never>?

    func authorize() async -> String? {
        let speech = await withCheckedContinuation { c in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
        guard speech == .authorized else { return "Speech recognition is off for Wingsuit (System Settings ▸ Privacy & Security ▸ Speech Recognition)." }
        let mic = await AVCaptureDevice.requestAccess(for: .audio)
        guard mic else { return "Microphone access is off for Wingsuit (System Settings ▸ Privacy & Security ▸ Microphone)." }
        return nil
    }

    func start() throws {
        guard !isListening else { return }
        guard let recognizer, recognizer.isAvailable else { throw SuitError("speech recognition isn't available right now") }
        transcript = ""
        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.addsPunctuation = true
        if recognizer.supportsOnDeviceRecognition { req.requiresOnDeviceRecognition = true }
        req.contextualStrings = NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }.compactMap(\.localizedName)
        request = req
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak req] buf, _ in req?.append(buf) }
        engine.prepare()
        try engine.start()
        isListening = true
        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            let text = result?.bestTranscription.formattedString
            let final = result?.isFinal == true || error != nil
            DispatchQueue.main.async {
                guard let self else { return }
                if let text { self.transcript = text; self.onPartial?(text) }
                if final { self.finished?.resume(); self.finished = nil }
            }
        }
    }

    /// Stops listening and returns the final transcript (waits briefly for the recognizer).
    func stop() async -> String {
        guard isListening else { return transcript }
        isListening = false
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            finished = c
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                self?.finished?.resume()
                self?.finished = nil
            }
        }
        task?.cancel()
        task = nil
        request = nil
        return transcript.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Reads answers aloud.
@MainActor
final class Speaker {
    private let synth = AVSpeechSynthesizer()

    func speak(_ markdown: String) {
        let plain = markdown
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: "▸", with: ", ")
            .replacingOccurrences(of: "⌘", with: "Command ")
            .replacingOccurrences(of: "⌥", with: "Option ")
            .replacingOccurrences(of: "⇧", with: "Shift ")
            .replacingOccurrences(of: "⌃", with: "Control ")
        let u = AVSpeechUtterance(string: plain)
        let voices = AVSpeechSynthesisVoice.speechVoices().filter { $0.language == "en-US" }
        u.voice = voices.first { $0.quality == .premium } ?? voices.first { $0.quality == .enhanced } ?? AVSpeechSynthesisVoice(language: "en-US")
        u.rate = 0.52
        synth.stopSpeaking(at: .immediate)
        synth.speak(u)
    }

    func stop() { synth.stopSpeaking(at: .immediate) }
}
