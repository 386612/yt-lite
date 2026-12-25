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
    /// 許可確認中（録音開始前）。この間に再度押されても
    /// 二重に開始しない（タップの二重設置で落ちるため）
    private var isStarting = false
    /// 開始処理の世代。許可確認中に止められた場合、
    /// 後から届いた許可で録音を始めないため
    private var startGeneration = 0
    /// 自分で音声セッションを録音用に変えたか。
    /// 変えていない時のstopで他アプリの再生や
    /// 自アプリの再生用カテゴリを触らないため
    private var sessionChanged = false
    /// 自アプリが再生中か（呼び出し側が配線）。
    /// 再生中はセッションを有効化したまま戻し、
    /// そうでなければ無効化して他アプリへ再開を通知する
    var shouldKeepSessionActive: () -> Bool = { false }

    func toggle(onFinish: @escaping (String) -> Void) {
        if isRecording || isStarting {
            stop()
            if !transcript.isEmpty { onFinish(transcript) }
        } else {
            start(onFinish: onFinish)
        }
    }

    private func start(onFinish: @escaping (String) -> Void) {
        errorMessage = nil
        transcript = ""
        isStarting = true
        startGeneration += 1
        let generation = startGeneration
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            Task { @MainActor [weak self] in
                guard let self, generation == self.startGeneration
                else { return }
                guard status == .authorized else {
                    self.isStarting = false
                    self.errorMessage = L("音声認識が許可されていません。設定から許可してください。")
                    return
                }
                AVAudioSession.sharedInstance().requestRecordPermission { granted in
                    Task { @MainActor [weak self] in
                        guard let self,
                              generation == self.startGeneration
                        else { return }
                        guard granted else {
                            self.isStarting = false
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
        isStarting = false
        // 端末内認識が使えない環境では無効化する。
        // サーバー認識へは落とさない（音声を送らない）
        guard let recognizer, recognizer.isAvailable,
              recognizer.supportsOnDeviceRecognition else {
            errorMessage = L("音声認識を利用できません。")
            return
        }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .measurement, options: .duckOthers)
            sessionChanged = true
            try session.setActive(true)
        } catch {
            errorMessage = L("マイクを開始できませんでした。")
            // カテゴリだけ変わったまま残さない
            restoreAudioSession()
            return
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        // 端末内認識を強制し、サーバーへ音声を送らない
        // （使えない環境は上のガードで開始しない）
        request.requiresOnDeviceRecognition = true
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
            restoreAudioSession()
            return
        }
        isRecording = true
        task = recognizer.recognitionTask(with: request) { [weak self] result, error in
            Task { @MainActor [weak self] in
                guard let self, self.isRecording else { return }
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
        // 許可確認中の開始も取り消す
        startGeneration += 1
        isStarting = false
        cleanup()
        isRecording = false
        restoreAudioSession()
    }

    /// 録音用に変えた音声セッションを再生用へ戻す。
    /// 自分で変えていない場合は触らない（他アプリの再生や
    /// 自アプリの再生を止めないため）。
    /// 自アプリ再生中（ミニプレーヤー等）は有効化したまま戻す
    /// （無効化すると再生が止まる可能性があるため）。
    /// そうでなければ無効化し、録音で止めた他アプリの
    /// 再生が再開できるよう通知する
    private func restoreAudioSession() {
        guard sessionChanged else { return }
        sessionChanged = false
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(
            .playback, mode: .moviePlayback,
            options: Settings.mixWithOthers ? [.mixWithOthers] : [])
        if shouldKeepSessionActive() {
            try? session.setActive(true)
        } else {
            try? session.setActive(
                false, options: .notifyOthersOnDeactivation)
        }
    }

    private func cleanup() {
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        // エンジン開始に失敗した場合もタップは設置済みのため、
        // 実行中かどうかに関わらず外す（残ると次回開始時の
        // 二重設置で落ちる）
        audioEngine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        task?.cancel()
        request = nil
        task = nil
    }
}
