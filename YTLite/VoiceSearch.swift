import Foundation
import Speech
import AVFoundation

/// 音声検索（公式のマイクボタン相当）。Speech フレームワークで日本語認識。
@MainActor
final class VoiceSearchController: ObservableObject {
    @Published var isRecording = false
    @Published var transcript = ""
    @Published var errorMessage: String?

    /// 認識言語は表示言語に追随（英語設定ではen-US）
    private var recognizer: SFSpeechRecognizer? {
        SFSpeechRecognizer(locale: Locale(
            identifier: Settings.isEnglish ? "en-US" : "ja-JP"))
    }
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private let audioEngine = AVAudioEngine()

    func toggle(onFinish: @escaping (String) -> Void) {
        if isRecording {
            stop()
            if !transcript.isEmpty { onFinish(transcript) }
        } else {
            start(onFinish: onFinish)
        }
    }

    private func start(onFinish: @escaping (String) -> Void) {
        errorMessage = nil
        transcript = ""
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self else { return }
                guard status == .authorized else {
                    self.errorMessage = L("音声認識が許可されていません。設定から許可してください。")
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        guard granted else {
                            self.errorMessage = L("マイクが許可されていません。設定から許可してください。")
                            return
                        }
                        self.beginRecording(onFinish: onFinish)
                    }
                }
            }
        }
    }

    private func beginRecording(onFinish: @escaping (String) -> Void) {
        guard let recognizer, recognizer.isAvailable else {
            errorMessage = L("音声認識を利用できません。")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            errorMessage = L("マイクを開始できませんでした。")
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        self.request = request
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            request.append(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            errorMessage = L("マイクを開始できませんでした。")
            cleanup()
            return
        }
        isRecording = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let result {
                    self.transcript = result.bestTranscription.formattedString
                    if result.isFinal {
                        let text = self.transcript
                        self.stop()
                        if !text.isEmpty { onFinish(text) }
                    }
                }
                if error != nil, self.isRecording {
                    let text = self.transcript
                    self.stop()
                    if !text.isEmpty { onFinish(text) }
                }
            }
        }
    }

    func stop() {
        cleanup()
        isRecording = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func cleanup() {
        if audioEngine.isRunning {
            audioEngine.stop()
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}
