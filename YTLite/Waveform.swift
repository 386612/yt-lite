import SwiftUI
import AVFoundation
import Accelerate
import MediaToolbox
import Metal
import MetalKit
import QuartzCore
import UIKit

/// Music再生画面の円形波形表示の種類。
/// 歌詞提供元チップと同じ位置のチップでいつでも切り替えられる
enum MusicWaveformStyle: Int, CaseIterable {
    case off = 0
    /// 円の周りに棒（NCS風）
    case bars = 1
    /// 膜みたいな波打つ円
    case membrane = 2

    var label: String {
        switch self {
        case .off: return L("オフ")
        case .bars: return L("棒")
        case .membrane: return L("膜")
        }
    }
}

/// 膜に対するアートワークの重なり順。波形チップで
/// 切り替えられ、端末に保存して次回も使う。
/// 初期値は従来通り最後面（粒も輪もアートワークの上）
enum WaveformArtworkPosition: Int, CaseIterable {
    /// 粒も輪もアートワークの後ろ
    case front = 0
    /// アートワークは粒の前・輪（ぼかしの発光）の後ろ。
    /// 膜の最終合成で円内の粒だけ消し、輪は残す
    case middle = 1
    /// 粒も輪もアートワークの上（従来）
    case back = 2

    var label: String {
        switch self {
        case .front: return L("最前面")
        case .middle: return L("粒の前・輪の後ろ")
        case .back: return L("最後面")
        }
    }
}

/// 膜の粒子数（1辺）。段階を下げるごとに粒子総数が
/// 約半分になり、粒子計算とドット描画の負荷が下がる。
/// 初期値はNCS4JSデフォルトの322
enum MembraneParticleLevel: Int, CaseIterable {
    case high = 322
    case medium = 228
    case low = 161
    case lowest = 114

    var label: String { "\(rawValue)×\(rawValue)" }
}

/// 膜のドット／ぼかしの内部解像度上限。段階を下げる
/// ごとにぼかし・合成の画素数が減る。初期値は1024
enum MembraneResolutionLevel: Int, CaseIterable {
    case high = 1024
    case medium = 768
    case low = 512
    case lowest = 384

    var label: String { "\(rawValue)px" }
}

/// 膜の描画fps。段階を下げるごとに1秒あたりの描画
/// 回数が減る。初期値は60
enum MembraneFPSLevel: Int, CaseIterable {
    case high = 60
    case medium = 45
    case low = 30
    case lowest = 20

    var label: String { "\(rawValue)fps" }
}

/// 再生中の音声をMTAudioProcessingTapで横取りし、vDSPのFFTで
/// 64帯域のレベルに変換する。音声自体はそのまま通す。
/// 解析は512サンプルごと（約86〜94回/秒、1024点FFTを
/// 半分重ねる）。ただし音声タップのコールバックは塊で
/// 届くため、表示への通知は実効約20回/秒しか来ず、その
/// まま描くと体感20fpsになる（実機報告）。表示側で
/// 前回値から最新値へ補間して描き直し滑らかに見せる
/// （棒は30fps、膜は設定fps）。
/// FFT自体は軽く、常時回しても負荷は小さい
/// （実機未実測）。ただし解析は波形が見えている時だけ
/// 行い、見えていない間はタップのコールバックを素通り
/// させる。タップ自体は波形がオンの間付けっぱなしに
/// する。再生中にaudioMixを付け外しすると音声経路が
/// 再構成されて一瞬無音になるため（ミニ化・歌詞表示の
/// たびに曲が一瞬止まる実機報告、#198）、可視性の変化
/// ではaudioMixに一切触らない
/// HLS再生ではタップにサンプルが来ないことがあり、その場合は
/// 波形が平らなままになる（Musicの音声のみ形式と
/// プレイリスト曲キャッシュはファイル形式なので取れる想定）
final class WaveformAnalyzer: ObservableObject {
    static let shared = WaveformAnalyzer()
    static let bandCount = 64
    private static let fftSize = 1024
    /// 解析の進み幅。fftSizeの半分にして60fps表示に足りる
    /// 頻度で解析する
    private static let hopSize = 512
    private static let log2n: vDSP_Length = 10

    /// 帯域ごとのレベル0〜1（低音→高音）。解析結果の
    /// 最新値で、表示はinterpolatedLevels(at:)の補間値を使う
    // 購読通知は出さない。棒はTimelineView、膜は
    // MTKView自走で最新値を読むため通知は不要で、
    // 出すと解析のたび画面が再評価される
    private(set) var levels: [Float] =
        Array(repeating: 0, count: bandCount)

    // 表示補間用（メインスレッドでのみ触る）。新しい解析値が
    // 来たら、その時点の表示値から最新値へ、直前の更新間隔
    // （約46ms想定）をかけて線形に移す
    private var displayFrom: [Float] =
        Array(repeating: 0, count: bandCount)
    private var displayTo: [Float] =
        Array(repeating: 0, count: bandCount)
    private var displayStart: Date?
    private var displayDuration: TimeInterval = 0.05
    private var lastPublishAt: Date?

    /// FFT解析を実行するか。波形が見えている時だけtrue。
    /// オーディオスレッドのprocessが読むためlockで守る
    private var isAnalyzing = false
    /// タップを付け済み／付け処理中のアイテム。クロス
    /// フェードの待機側は再生開始前にタップを付けておき、
    /// 昇格時にaudioMixを再設定しない（再生中の付け替えは
    /// 音声経路の再構成で一瞬無音になる）。本線と待機側の
    /// 両方にタップが付くため、アイテム単位で覚える
    private final class TappedItem {
        weak var item: AVPlayerItem?
        var tap: MTAudioProcessingTap?
        init(item: AVPlayerItem) { self.item = item }
    }
    private var tappedItems: [ObjectIdentifier: TappedItem] = [:]
    /// タップごとの文脈。本線と待機側でタップが2つ同時に
    /// 生きるため、どのアイテムのサンプルかと、その形式を
    /// タップ側に持たせる（形式を解析器で共有すると、
    /// 待機側のprepareが本線の解析を壊す）
    private final class TapContext {
        weak var analyzer: WaveformAnalyzer?
        let itemID: ObjectIdentifier
        var sampleRate: Double = 44100
        var channels: Int = 2
        var isFloat = true
        /// 整数PCMの場合のビット数（16/32のみ解析対象。
        /// Float前提だけだと整数形式の経路で波形が平らになる）
        var integerBits = 0
        var isInterleaved = true
        /// イコライザのフィルター状態（アイテム単位）
        let equalizerState = EqualizerState()
        init(analyzer: WaveformAnalyzer,
             itemID: ObjectIdentifier) {
            self.analyzer = analyzer
            self.itemID = itemID
        }
    }
    /// 解析対象にするアイテム（本線）。待機側タップの
    /// サンプルはフェード中もここが本線の間は捨てるので、
    /// 波形に次曲が混ざらない。昇格で切り替える。
    /// オーディオスレッドのprocessが読むためlockで守る
    private var activeItemID: ObjectIdentifier?

    private let lock = NSLock()
    private var sampleRate: Double = 44100
    private var pending: [Float] = []
    /// 解析用スクラッチ（オーディオスレッドで確保しない）
    private var scratchWindowed = [Float](
        repeating: 0, count: WaveformAnalyzer.fftSize)
    private var scratchReal = [Float](
        repeating: 0, count: WaveformAnalyzer.fftSize / 2)
    private var scratchImag = [Float](
        repeating: 0, count: WaveformAnalyzer.fftSize / 2)
    private var scratchMagnitudes = [Float](
        repeating: 0, count: WaveformAnalyzer.fftSize / 2)
    /// 帯域→bin範囲の事前計算（sampleRateが変わったら作り直す）
    private var bandBins: [(low: Int, high: Int)] = []
    private var bandBinsSampleRate: Double = 0
    private var smoothed: [Float] =
        Array(repeating: 0, count: bandCount)
    private var lastPublish = Date.distantPast
    private var decayTask: Task<Void, Never>?
    /// 一時停止の畳み込み中か（lockで守る）。解析サンプルが
    /// 再び届いたらprocess側で落とし、decayが解析結果を
    /// 上書きし続けないようにする
    private var decayActive = false
    /// FFT入力用スクラッチ（オーディオスレッドで
    /// Array(pending.prefix)を確保しない）
    private var scratchBlock = [Float](
        repeating: 0, count: WaveformAnalyzer.fftSize)

    private let fftSetup = vDSP_create_fftsetup(
        WaveformAnalyzer.log2n, FFTRadix(kFFTRadix2))
    private var window: [Float] = {
        var w = [Float](repeating: 0,
                        count: WaveformAnalyzer.fftSize)
        vDSP_hann_window(&w, vDSP_Length(WaveformAnalyzer.fftSize),
                         Int32(vDSP_HANN_NORM))
        return w
    }()

    private init() {}

    /// 解析結果を公開し、表示補間の目標にする（メイン
    /// スレッドから呼ぶ）。補間時間は直前の更新間隔に
    /// 合わせるので、次が来る頃にちょうど最新値へ届く。
    /// 間隔が極端な時は16〜80msに丸める
    private func publishLevels(_ newLevels: [Float]) {
        let now = Date()
        displayFrom = interpolatedLevels(at: now)
        if let lastPublishAt {
            displayDuration = min(
                max(now.timeIntervalSince(lastPublishAt),
                    1.0 / 60.0),
                0.08)
        }
        displayTo = newLevels
        displayStart = now
        lastPublishAt = now
        levels = newLevels
    }

    /// 指定時刻の表示用レベル。前回値→最新値を線形補間する。
    /// 補間が終わっていれば最新値をそのまま返す
    func interpolatedLevels(at date: Date) -> [Float] {
        guard let displayStart else { return displayTo }
        let progress = date.timeIntervalSince(displayStart)
            / displayDuration
        guard progress < 1 else { return displayTo }
        let fraction = Float(max(progress, 0))
        return zip(displayFrom, displayTo).map {
            $0 + ($1 - $0) * fraction
        }
    }

    /// 波形のオン／オフと解析の可否を受ける。タップ自体は
    /// Musicの音声のみアイテムへ常時付けっぱなしにし、
    /// 棒→オフでも外さない（再生中にaudioMixを付け外し
    /// すると一瞬無音になるため）。FFT解析だけを波形が
    /// 見えている時に限り、それ以外はタップのコールバックを
    /// 素通りさせる
    func setEnabled(_ waveformOn: Bool, analyzing: Bool,
                    currentItem: AVPlayerItem?) {
        let shouldAnalyze = waveformOn && analyzing
        lock.lock()
        let wasAnalyzing = isAnalyzing
        isAnalyzing = shouldAnalyze
        if wasAnalyzing != shouldAnalyze {
            // 解析再開・停止のどちらでも、進行中の畳み込みが
            // 後から表示値を上書きしないよう止める
            decayActive = false
        }
        if wasAnalyzing, !shouldAnalyze {
            // 古いサンプルを持ち越さない。次に解析を再開
            // した時は0から立ち上がる
            pending.removeAll()
            smoothed = Array(repeating: 0,
                             count: Self.bandCount)
        }
        lock.unlock()
        if wasAnalyzing != shouldAnalyze {
            decayTask?.cancel()
            decayTask = nil
        }
        if wasAnalyzing, !shouldAnalyze {
            publishLevels(
                Array(repeating: 0,
                      count: Self.bandCount))
        }
        if let currentItem { itemChanged(currentItem) }
    }

    /// 再生アイテムが変わった時にPlayerControllerから呼ばれる
    /// （Musicの音声のみ再生の時だけ）。波形のオン／オフや
    /// ミニ・歌詞表示に関わらず常時付ける。解析対象も
    /// このアイテムへ切り替える。クロスフェード昇格時は
    /// 待機側へ先付け済みのためaudioMixには触らず、
    /// 解析対象の切り替えだけになる（再生中の付け替えで
    /// 出る一瞬の無音を避ける）
    func itemChanged(_ item: AVPlayerItem) {
        lock.lock()
        if activeItemID != ObjectIdentifier(item) {
            activeItemID = ObjectIdentifier(item)
            // 前曲のサンプルを持ち越さない
            pending.removeAll(keepingCapacity: true)
        }
        lock.unlock()
        attach(to: item)
    }

    /// クロスフェード／ギャップレスの待機側アイテムへ、
    /// 再生開始前（一時停止・音量0の間）にタップだけ
    /// 先付けする。解析対象は本線のままなので、フェード中に
    /// 次曲のサンプルが波形へ混ざることはない
    func prepareStandbyItem(_ item: AVPlayerItem) {
        attach(to: item)
    }

    private func attach(to item: AVPlayerItem) {
        // 消えたアイテムの記録を掃除する（本線＋待機側の
        // 数件しか溜まらない）
        tappedItems = tappedItems.filter { $0.value.item != nil }
        let id = ObjectIdentifier(item)
        // 付け済み・付け処理中ならaudioMixに触らない
        if tappedItems[id] != nil { return }
        let entry = TappedItem(item: item)
        tappedItems[id] = entry
        Task { @MainActor [weak self] in
            guard let self else { return }
            let tracks = try? await item.asset.loadTracks(
                withMediaType: .audio)
            guard let track = tracks?.first,
                  let tap = self.makeTap(itemID: id) else {
                // 失敗時は記録を消して次回再試行できるようにする
                if self.tappedItems[id] === entry {
                    self.tappedItems[id] = nil
                }
                return
            }
            entry.tap = tap
            let params = AVMutableAudioMixInputParameters(
                track: track)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            item.audioMix = mix
        }
    }

    /// 一時停止時はタップにサンプルが来なくなるため、
    /// 波形が固まったままにならないよう滑らかに畳む
    func decayToZero() {
        decayTask?.cancel()
        lock.lock()
        decayActive = true
        lock.unlock()
        decayTask = Task { @MainActor [weak self] in
            for _ in 0..<24 {
                try? await Task.sleep(nanoseconds: 16_700_000)
                guard let self, !Task.isCancelled else { return }
                self.lock.lock()
                // 解析が再開していたら畳み込みをやめる
                // （process側がdecayActiveを落とす）
                guard self.decayActive else {
                    self.lock.unlock()
                    return
                }
                for index in self.smoothed.indices {
                    self.smoothed[index] *= 0.82
                }
                let current = self.smoothed
                self.lock.unlock()
                self.publishLevels(current)
            }
            guard let self else { return }
            self.lock.lock()
            self.decayActive = false
            self.lock.unlock()
        }
    }

    private func makeTap(itemID: ObjectIdentifier)
        -> MTAudioProcessingTap? {
        let context = TapContext(analyzer: self, itemID: itemID)
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            // 文脈はタップの寿命まで保持し、finalizeで解放する
            clientInfo: Unmanaged.passRetained(context).toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { tap in
                let storage = MTAudioProcessingTapGetStorage(tap)
                Unmanaged<TapContext>.fromOpaque(storage).release()
            },
            prepare: { tap, _, format in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let context = Unmanaged<TapContext>
                    .fromOpaque(storage).takeUnretainedValue()
                context.analyzer?.prepare(
                    format: format.pointee, context: context)
            },
            unprepare: { _ in },
            process: { tap, numberFrames, _,
                       bufferListInOut, numberFramesOut,
                       flagsOut in
                var outFlags: MTAudioProcessingTapFlags = 0
                var timeRange = CMTimeRange()
                var framesOut: CMItemCount = 0
                let status = MTAudioProcessingTapGetSourceAudio(
                    tap, numberFrames, bufferListInOut,
                    &outFlags, &timeRange, &framesOut)
                numberFramesOut.pointee = framesOut
                flagsOut.pointee = outFlags
                guard status == noErr, framesOut > 0 else { return }
                let storage = MTAudioProcessingTapGetStorage(tap)
                let context = Unmanaged<TapContext>
                    .fromOpaque(storage).takeUnretainedValue()
                context.analyzer?.process(
                    bufferList: bufferListInOut,
                    frames: Int(framesOut), context: context)
            })
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        guard status == noErr, let tap else {
            // 生成失敗時はfinalizeが呼ばれないためここで解放する
            Unmanaged.passUnretained(context).release()
            return nil
        }
        return tap
    }

    private func prepare(format: AudioStreamBasicDescription,
                         context: TapContext) {
        context.sampleRate = format.mSampleRate > 0
            ? format.mSampleRate : 44100
        context.channels = max(1, Int(format.mChannelsPerFrame))
        context.isFloat = format.mFormatFlags
            & kAudioFormatFlagIsFloat != 0
        context.integerBits = !context.isFloat
            && format.mFormatFlags
                & kAudioFormatFlagIsSignedInteger != 0
            ? Int(format.mBitsPerChannel) : 0
        context.isInterleaved = format.mFormatFlags
            & kAudioFormatFlagIsNonInterleaved == 0
        lock.lock()
        // 待機側のprepareで本線の溜め込みを消さない
        if activeItemID == context.itemID {
            pending.removeAll(keepingCapacity: true)
            if pending.capacity < Self.fftSize * 4 {
                pending.reserveCapacity(Self.fftSize * 4)
            }
        }
        lock.unlock()
    }

    /// オーディオスレッドから呼ばれる。モノラル化して
    /// 1024サンプル溜まるごとにFFTし、512サンプル進める
    private func process(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frames: Int, context: TapContext) {
        // イコライザは解析対象・可視性に関わらず掛ける
        // （クロスフェードの待機側・波形オフでも効く）。
        // 解析lockの外でやるので、解析が詰まっても
        // 音声処理は止まらない
        EqualizerProcessor.process(
            bufferList: bufferList, frames: frames,
            sampleRate: context.sampleRate,
            channels: context.channels,
            isFloat: context.isFloat,
            integerBits: context.integerBits,
            isInterleaved: context.isInterleaved,
            state: context.equalizerState)
        // オーディオスレッドを止めない。lockが取れなければ
        // この塊の解析だけ捨てる（音声自体は既に通っている）
        guard lock.try() else { return }
        defer { lock.unlock() }
        // 解析対象（本線）以外のサンプルは捨てる。クロス
        // フェード中は待機側タップにも次曲が流れるが、
        // 波形へ混ざらない。昇格で対象が切り替わる
        guard activeItemID == context.itemID else { return }
        sampleRate = context.sampleRate
        let isFloat = context.isFloat
        let integerBits = context.integerBits
        let isInterleaved = context.isInterleaved
        let channels = context.channels
        // 波形が見えていない間は解析せず素通りする
        // （タップ自体は付けっぱなし）
        // Floatと符号付き整数PCM（16/32bit）だけ解析する。
        // それ以外（8bit・符号なし等）は素通りさせる
        let bytesPerSample = isFloat ? 4
            : (integerBits == 16 || integerBits == 32)
                ? integerBits / 8 : 0
        guard isAnalyzing, bytesPerSample > 0 else { return }
        // サンプルが再び届いた＝再生再開。一時停止の
        // 畳み込みが解析結果を上書きしないよう止める
        decayActive = false
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !buffers.isEmpty else { return }
        // 1サンプルを-1〜1のFloatへ。整数は最大値で割る
        func sample(_ data: UnsafeMutableRawPointer,
                    _ index: Int) -> Float {
            if isFloat {
                return data.assumingMemoryBound(
                    to: Float.self)[index]
            }
            if integerBits == 16 {
                return Float(data.assumingMemoryBound(
                    to: Int16.self)[index]) / 32768
            }
            return Float(data.assumingMemoryBound(
                to: Int32.self)[index]) / 2147483648
        }
        if isInterleaved {
            guard let data = buffers[0].mData else { return }
            let ch = channels
            // prepare時のチャンネル数前提で範囲外を読まない
            guard ch > 0,
                  Int(buffers[0].mDataByteSize)
                      >= frames * ch * bytesPerSample
            else { return }
            let scale = 1 / Float(ch)
            for frame in 0..<frames {
                var sum: Float = 0
                for c in 0..<ch {
                    sum += sample(data, frame * ch + c)
                }
                pending.append(sum * scale)
            }
        } else {
            let count = buffers.count
            for buffer in buffers {
                guard buffer.mData != nil,
                      Int(buffer.mDataByteSize)
                          >= frames * bytesPerSample
                else { return }
            }
            let scale = 1 / Float(count)
            for frame in 0..<frames {
                var sum: Float = 0
                for buffer in buffers {
                    sum += sample(buffer.mData!, frame)
                }
                pending.append(sum * scale)
            }
        }
        // 溜まり過ぎたら古い方を捨てる（遅延を持ち越さない）
        if pending.count > Self.fftSize * 4 {
            pending.removeFirst(pending.count - Self.fftSize)
        }
        while pending.count >= Self.fftSize {
            // 確保済みスクラッチへ写してから進める
            // （Array(pending.prefix)の確保を避ける）
            for index in 0..<Self.fftSize {
                scratchBlock[index] = pending[index]
            }
            pending.removeFirst(Self.hopSize)
            analyze(scratchBlock)
        }
    }

    /// lock保持中に呼ぶ
    private func analyze(_ block: [Float]) {
        guard let fftSetup else { return }
        vDSP_vmul(block, 1, window, 1, &scratchWindowed, 1,
                  vDSP_Length(Self.fftSize))
        let half = Self.fftSize / 2
        scratchReal.withUnsafeMutableBufferPointer { realPtr in
            scratchImag.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(
                    realp: realPtr.baseAddress!,
                    imagp: imagPtr.baseAddress!)
                scratchWindowed.withUnsafeBufferPointer { input in
                    input.baseAddress!.withMemoryRebound(
                        to: DSPComplex.self, capacity: half) { complex in
                        vDSP_ctoz(complex, 2, &split, 1,
                                  vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2n,
                              FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &scratchMagnitudes, 1,
                            vDSP_Length(half))
            }
        }
        // 40Hz〜16kHzを対数で64帯域に割り、各帯域の最大値を取る。
        // bin範囲はsampleRateごとに事前計算し、解析のたびに
        // powを回さない
        if bandBinsSampleRate != sampleRate
            || bandBins.count != Self.bandCount {
            let minFreq = 40.0
            let maxFreq = min(16000.0, sampleRate / 2)
            bandBins = (0..<Self.bandCount).map { band in
                let ratio = Double(band) / Double(Self.bandCount)
                let nextRatio = Double(band + 1)
                    / Double(Self.bandCount)
                let lowFreq = minFreq
                    * pow(maxFreq / minFreq, ratio)
                let highFreq = minFreq
                    * pow(maxFreq / minFreq, nextRatio)
                let lowBin = max(
                    1, Int(lowFreq * Double(Self.fftSize)
                           / sampleRate))
                let highBin = min(
                    half - 1,
                    max(lowBin + 1,
                        Int(highFreq * Double(Self.fftSize)
                            / sampleRate)))
                return (lowBin, highBin)
            }
            bandBinsSampleRate = sampleRate
        }
        for band in 0..<Self.bandCount {
            let lowBin = bandBins[band].low
            let highBin = bandBins[band].high
            var peak: Float = 0
            for bin in lowBin..<highBin {
                peak = max(peak, scratchMagnitudes[bin])
            }
            // zripの出力は2倍スケール。振幅に戻してdB化し、
            // -60dB〜-10dBを0〜1に写す
            let amplitude = sqrt(peak) / Float(Self.fftSize)
            let db = 20 * log10(max(amplitude, 1e-7))
            let level = min(max((db + 60) / 50, 0), 1)
            if level > smoothed[band] {
                smoothed[band] = level
            } else {
                // 解析頻度が倍になった分、1回あたりの減衰を
                // 緩めて畳み具合の速さを従来と同じに保つ
                smoothed[band] *= 0.905
            }
        }
        let now = Date()
        guard now.timeIntervalSince(lastPublish) >= 1.0 / 60.0
        else { return }
        lastPublish = now
        let current = smoothed
        DispatchQueue.main.async { [weak self] in
            self?.publishLevels(current)
        }
    }
}

/// 円形波形の描画。色はアートワークの代表色を明るくした
/// ものを渡す（背景グラデーションは同じ代表色を暗くした
/// ものなので、明るくすれば埋もれない）。
/// アートワークとの重なり順はartworkPositionで決まる
/// （レイヤーの上下は呼び出し側、円内の粒／輪の
/// 消し込みは膜の最終合成シェーダーで行う）。
/// 棒はSwiftUI Canvasで円の周りへ伸ばし、膜は
/// NCS4JS（https://github.com/androidprod/NCS4JS、MIT）の
/// WebGL2方式をMetalへ移植したNCSMembraneViewで描く
struct CircularWaveformView: View {
    private let analyzer = WaveformAnalyzer.shared
    /// 膜レイヤーのMetal HUD表示（設定→その他）。
    /// 切り替えが既存の膜レイヤーへ即時反映されるよう
    /// AppStorageで購読する
    @AppStorage(Settings.metalHUDEnabledKey)
    private var metalHUDEnabled = false
    let style: MusicWaveformStyle
    var color: Color = .white
    /// 中心のアートワークを出すか。膜はNCS4JS方式の粒子場が
    /// 中心まで広がるため、アートワークのオン／オフで
    /// 描画自体は変えず、アートワークが上に重なるかどうか
    /// だけが変わる（オフで中心の粒子が見える）
    var showsArtwork = true
    /// 膜に対するアートワークの位置（最前面／粒の前・
    /// 輪の後ろ／最後面）。棒では粒・輪が無いため、
    /// レイヤーの上下（呼び出し側）だけで決まる
    var artworkPosition: WaveformArtworkPosition = .back
    /// アートワークの縮小率（再生時0.94／停止時0.85）。
    /// 円内の消し込み半径を実物に合わせるため
    var artworkScale: CGFloat = 1
    /// 棒をグラデーションで動くレインボーにするか。
    /// 膜には効かない
    var rainbow = false
    /// 膜（輪も粒も）を色相回転するレインボーにするか。
    /// 棒には効かない（オフ時はアートワーク代表色）
    var membraneRainbow = false
    /// 膜の負荷設定（粒子数・内部解像度・fps）。
    /// 波形チップのメニューで変えられる
    var membraneParticles: MembraneParticleLevel = .high
    var membraneResolution: MembraneResolutionLevel = .high
    var membraneFPS: MembraneFPSLevel = .high
    /// 描き直すか（見えているか）。膜は展開しきって
    /// 静止した時だけ挿入される（遷移中はレイヤー
    /// 自体が無い）。棒は展開途中から描く
    var isActive = true

    var body: some View {
        Group {
            if style == .membrane {
                NCSMembraneView(color: color,
                                rainbow: membraneRainbow,
                                isActive: isActive,
                                artworkPosition: showsArtwork
                                    ? artworkPosition : .back,
                                artworkScale: artworkScale,
                                particles: membraneParticles,
                                resolution: membraneResolution,
                                fps: membraneFPS,
                                metalHUD: metalHUDEnabled)
            } else if isActive {
                TimelineView(
                    .animation(minimumInterval: 1.0 / 30.0)
                ) { timeline in
                    barsCanvas(
                        levels: analyzer.interpolatedLevels(
                            at: timeline.date),
                        phase: timeline.date
                            .timeIntervalSinceReferenceDate)
                }
            } else {
                barsCanvas(levels: analyzer.levels)
            }
        }
        .allowsHitTesting(false)
        // 装飾表示のためVoiceOverの対象にしない
        .accessibilityHidden(true)
    }

    private func barsCanvas(levels: [Float],
                            phase: TimeInterval = 0)
        -> some View {
        Canvas { context, size in
            guard style == .bars else { return }
            let center = CGPoint(x: size.width / 2,
                                 y: size.height / 2)
            // アートワーク（波形枠の約0.70倍、半径は枠の
            // 約0.35倍）の外側に棒の根元を置く。最大到達半径は
            // 枠の約0.48倍で、枠内に収まる
            let baseRadius = min(size.width, size.height) * 0.375
            let maxReach = min(size.width, size.height) * 0.105
            for (index, level) in levels.enumerated() {
                let angle = -Double.pi / 2
                    + Double(index) / Double(levels.count)
                    * 2 * Double.pi
                let length = 3 + CGFloat(level) * maxReach
                let start = CGPoint(
                    x: center.x + CGFloat(cos(angle)) * baseRadius,
                    y: center.y + CGFloat(sin(angle)) * baseRadius)
                let end = CGPoint(
                    x: center.x
                        + CGFloat(cos(angle)) * (baseRadius + length),
                    y: center.y
                        + CGFloat(sin(angle)) * (baseRadius + length))
                var path = Path()
                path.move(to: start)
                path.addLine(to: end)
                let opacity = 0.35 + 0.6 * Double(level)
                if rainbow {
                    // 円周方向に虹色を並べ、棒の長さ方向にも
                    // 色相をずらしたグラデーションにする。
                    // 位相は時間で回る（約10秒で1周）ので
                    // 虹が円の周りを流れて見える
                    let hue = (Double(index)
                               / Double(levels.count)
                               + phase * 0.1)
                        .truncatingRemainder(dividingBy: 1)
                    let inner = Color(
                        hue: hue, saturation: 0.85,
                        brightness: 1, opacity: opacity)
                    let outer = Color(
                        hue: (hue + 0.12)
                            .truncatingRemainder(
                                dividingBy: 1),
                        saturation: 0.85, brightness: 1,
                        opacity: opacity)
                    context.stroke(
                        path,
                        with: .linearGradient(
                            Gradient(colors: [inner, outer]),
                            startPoint: start,
                            endPoint: end),
                        style: StrokeStyle(lineWidth: 3,
                                           lineCap: .round))
                } else {
                    context.stroke(
                        path,
                        with: .color(color.opacity(opacity)),
                        style: StrokeStyle(lineWidth: 3,
                                           lineCap: .round))
                }
            }
        }
    }
}

// MARK: - 膜（NCS4JS方式のMetal移植）

/// NCS4JS（androidprod、MIT License）のWebGL2
/// ビジュアライザをMetalへ移植したもの。方式と定義値は
/// ncs-visualizer.jsに合わせる:
/// 1. 粒子計算: 322×322の格子点ごとにPerlinフラクタル
///    ノイズ（3オクターブ、gain 0.5、lacunarity 1.5）で
///    位置をずらし、球面（半径0.675＋振幅×0.225）へ
///    投影してRG32Fテクスチャへ書く（compute）
/// 2. ドット描画: 322×322個のドットをインスタンシングで
///    R8テクスチャへ描く（中心ほど薄く、MAXブレンド）
/// 3. 分離ガウスぼかし: 半径は描画サイズの1%を横→縦の
///    2パスで掛ける
/// 4. 合成: max(ぼかし, 元ドット) × 色で画面へ出す
/// 入力はWeb AudioのAnalyserNodeの代わりに既存の
/// WaveformAnalyzerの帯域レベルから低音振幅を作る
/// （20〜150Hzを70Hz中心のガウス重みでRMS化し、
/// バネ定数220・減衰14のスプリングで滑らかにする点も
/// 元に合わせる）。色はアートワーク代表色を渡す。
/// 球の最大半径（0.9）が従来の膜の外縁（枠の約0.47倍
/// 半径）に合うよう、座標を1.05倍して描く
private struct NCSMembraneView: UIViewRepresentable {
    var color: Color
    /// 輪も粒も色相回転するレインボーにするか
    var rainbow: Bool
    var isActive: Bool
    var artworkPosition: WaveformArtworkPosition
    var artworkScale: CGFloat
    var particles: MembraneParticleLevel
    var resolution: MembraneResolutionLevel
    var fps: MembraneFPSLevel
    /// Metal HUDをこのレイヤーに出すか（設定→その他）。
    /// OFFではLC側でHUDが有効でもこのレイヤーには出さない
    var metalHUD: Bool

    /// レンダラーは使い回す。膜レイヤーは遷移のたびに
    /// 外して展開完了後に挿入し直すため、毎回作ると
    /// シェーダーのコンパイルとパイプライン生成が
    /// 展開完了の瞬間に走ってカクつく。膜は同時に
    /// 1枚しか出ないので共有で問題ない
    private static var sharedRenderer: NCSMembraneRenderer?

    func makeCoordinator() -> NCSMembraneRenderer? {
        if let shared = Self.sharedRenderer { return shared }
        guard let device = MTLCreateSystemDefaultDevice()
        else { return nil }
        let renderer = NCSMembraneRenderer(device: device)
        Self.sharedRenderer = renderer
        return renderer
    }

    func makeUIView(context: Context) -> MTKView {
        let view = MTKView(frame: .zero,
                           device: context.coordinator?.device)
        view.delegate = context.coordinator
        view.colorPixelFormat = .bgra8Unorm
        view.clearColor = MTLClearColor(red: 0, green: 0,
                                        blue: 0, alpha: 0)
        view.isOpaque = false
        view.backgroundColor = .clear
        view.layer.isOpaque = false
        applyMetalHUD(to: view)
        view.preferredFramesPerSecond = fps.rawValue
        view.enableSetNeedsDisplay = false
        view.isPaused = !isActive
        context.coordinator?.setQuality(
            particleCount: particles.rawValue,
            maxTextureSize: resolution.rawValue)
        context.coordinator?.setColor(color, snap: true)
        context.coordinator?.setRainbow(rainbow, snap: true)
        context.coordinator?.setArtworkMask(
            position: artworkPosition,
            scale: Float(artworkScale), snap: true)
        // 外していた間の時間をノイズの進みに持ち込まない
        context.coordinator?.resetClock()
        return view
    }

    private func applyMetalHUD(to view: MTKView) {
        (view.layer as? CAMetalLayer)?.developerHUDProperties =
            ["mode": metalHUD ? "default" : "disabled"]
    }

    func updateUIView(_ view: MTKView, context: Context) {
        applyMetalHUD(to: view)
        if view.preferredFramesPerSecond != fps.rawValue {
            view.preferredFramesPerSecond = fps.rawValue
        }
        context.coordinator?.setQuality(
            particleCount: particles.rawValue,
            maxTextureSize: resolution.rawValue)
        context.coordinator?.setColor(color, snap: false)
        context.coordinator?.setRainbow(rainbow, snap: false)
        context.coordinator?.setArtworkMask(
            position: artworkPosition,
            scale: Float(artworkScale), snap: false)
        if view.isPaused == isActive {
            view.isPaused = !isActive
            if isActive {
                // 止まっていた間の時間をノイズの進みに
                // 持ち込まない
                context.coordinator?.resetClock()
            }
        }
        // 停止中で一度も描いていない場合は、最初の1枚
        // だけ描いておく（空白のまま出るのを防ぐ。
        // 通常は展開完了後にしか挿入されない）
        if !isActive,
           context.coordinator?.hasDrawn == false,
           view.bounds.width > 0, view.bounds.height > 0 {
            view.draw()
        }
    }
}

private final class NCSMembraneRenderer: NSObject,
    MTKViewDelegate {
    /// 粒子数（1辺）。初期値はNCS4JSデフォルトの322で、
    /// 波形チップの設定で段階的に減らせる
    private var dotCount = MembraneParticleLevel.high.rawValue
    /// 球座標から画面座標への倍率（最大半径0.9×1.05で
    /// 枠の約0.47倍半径＝従来の膜の外縁に合わせる）
    private static let scale: Float = 1.05
    /// ドット／ぼかしの内部解像度の上限。発光する点の
    /// 見た目に対して十分で、ぼかしの負荷を抑える。
    /// 波形チップの設定で段階的に減らせる
    private var maxTextureSize =
        MembraneResolutionLevel.high.rawValue

    let device: MTLDevice
    private let queue: MTLCommandQueue
    private let particlePipeline: MTLComputePipelineState
    private let dotPipeline: MTLRenderPipelineState
    private let blurPipeline: MTLRenderPipelineState
    private let finalPipeline: MTLRenderPipelineState
    private let sampler: MTLSamplerState
    private let quadBuffer: MTLBuffer
    private var particleTexture: MTLTexture
    private var dotTexture: MTLTexture?
    private var blurXTexture: MTLTexture?
    private var blurYTexture: MTLTexture?
    private var textureSize = 0

    /// アートワーク円内の消し込み。modeは0=消さない
    /// （最後面）／1=粒だけ消す（粒の前・輪の後ろ）／
    /// 2=粒も輪も消す（最前面）。半径はUV単位で、
    /// アートワーク直径は波形枠の1/1.42（MusicView側の
    /// 枠倍率）なので半径は0.5/1.42。一時停止の縮小に
    /// 追従するよう目標値へ滑らかに寄せる
    private var maskMode: Float = 0
    private var targetMaskRadius: Float = 0
    private var displayedMaskRadius: Float = 0
    private var targetColor = SIMD3<Float>(1, 1, 1)
    private var displayedColor = SIMD3<Float>(1, 1, 1)
    /// レインボーの効き具合0〜1。切り替え時は代表色と
    /// 虹色の間を滑らかに移す
    private var targetRainbow: Float = 0
    private var displayedRainbow: Float = 0
    /// 一度でも描画できたか（停止中の初回1枚描画用）
    private(set) var hasDrawn = false
    private var lastFrameTime: CFTimeInterval?
    private var elapsed: Float = 0
    private var amplitudeIntegral: Float = 0
    private var smoothAmp: Float = 0
    private var ampVelocity: Float = 0
    private var smoothBass: Float = 0

    init?(device: MTLDevice) {
        self.device = device
        guard let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(
                source: Self.shaderSource, options: nil),
              let particleFunction = library.makeFunction(
                name: "ncsParticleKernel"),
              let particlePipeline = try? device
                .makeComputePipelineState(
                    function: particleFunction)
        else { return nil }
        self.queue = queue
        self.particlePipeline = particlePipeline

        func renderPipeline(
            vertex: String, fragment: String,
            pixelFormat: MTLPixelFormat,
            maxBlend: Bool) -> MTLRenderPipelineState? {
            guard let vertexFunction = library.makeFunction(
                    name: vertex),
                  let fragmentFunction = library.makeFunction(
                    name: fragment)
            else { return nil }
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = vertexFunction
            descriptor.fragmentFunction = fragmentFunction
            guard let attachment =
                descriptor.colorAttachments[0] else { return nil }
            attachment.pixelFormat = pixelFormat
            if maxBlend {
                attachment.isBlendingEnabled = true
                attachment.rgbBlendOperation = .max
                attachment.alphaBlendOperation = .max
                attachment.sourceRGBBlendFactor = .one
                attachment.destinationRGBBlendFactor = .one
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationAlphaBlendFactor = .one
            }
            return try? device.makeRenderPipelineState(
                descriptor: descriptor)
        }
        guard let dotPipeline = renderPipeline(
                vertex: "ncsDotVertex",
                fragment: "ncsDotFragment",
                pixelFormat: .r8Unorm, maxBlend: true),
              let blurPipeline = renderPipeline(
                vertex: "ncsQuadVertex",
                fragment: "ncsBlurFragment",
                pixelFormat: .r8Unorm, maxBlend: false),
              let finalPipeline = renderPipeline(
                vertex: "ncsQuadVertex",
                fragment: "ncsFinalFragment",
                pixelFormat: .bgra8Unorm, maxBlend: false)
        else { return nil }
        self.dotPipeline = dotPipeline
        self.blurPipeline = blurPipeline
        self.finalPipeline = finalPipeline

        let samplerDescriptor = MTLSamplerDescriptor()
        samplerDescriptor.minFilter = .linear
        samplerDescriptor.magFilter = .linear
        samplerDescriptor.sAddressMode = .clampToEdge
        samplerDescriptor.tAddressMode = .clampToEdge
        guard let sampler = device.makeSamplerState(
            descriptor: samplerDescriptor) else { return nil }
        self.sampler = sampler

        // ドットの四角形（TRIANGLE_STRIPで描く）
        let quad: [SIMD2<Float>] = [
            SIMD2(-1, -1), SIMD2(-1, 1),
            SIMD2(1, 1), SIMD2(1, -1),
        ]
        guard let quadBuffer = device.makeBuffer(
            bytes: quad,
            length: MemoryLayout<SIMD2<Float>>.stride
                * quad.count,
            options: .storageModeShared)
        else { return nil }
        self.quadBuffer = quadBuffer

        let particleDescriptor = MTLTextureDescriptor
            .texture2DDescriptor(
                pixelFormat: .rg32Float,
                width: MembraneParticleLevel.high.rawValue,
                height: MembraneParticleLevel.high.rawValue,
                mipmapped: false)
        particleDescriptor.usage = [.shaderWrite, .shaderRead]
        particleDescriptor.storageMode = .private
        guard let particleTexture = device.makeTexture(
            descriptor: particleDescriptor) else { return nil }
        self.particleTexture = particleTexture
        super.init()
    }

    /// 波形チップの負荷設定を反映する。粒子数が変わったら
    /// 粒子テクスチャを作り直す。解像度は次回描画時の
    /// ensureTexturesで追従する
    func setQuality(particleCount: Int, maxTextureSize: Int) {
        self.maxTextureSize = maxTextureSize
        guard particleCount != dotCount else { return }
        let descriptor = MTLTextureDescriptor
            .texture2DDescriptor(
                pixelFormat: .rg32Float,
                width: particleCount,
                height: particleCount,
                mipmapped: false)
        descriptor.usage = [.shaderWrite, .shaderRead]
        descriptor.storageMode = .private
        guard let texture = device.makeTexture(
            descriptor: descriptor) else { return }
        particleTexture = texture
        dotCount = particleCount
        // 停止中でも新しい粒子数で1枚描き直させる
        hasDrawn = false
    }

    func setColor(_ color: Color, snap: Bool) {
        var red: CGFloat = 1
        var green: CGFloat = 1
        var blue: CGFloat = 1
        var alpha: CGFloat = 1
        if UIColor(color).getRed(&red, green: &green,
                                 blue: &blue, alpha: &alpha) {
            targetColor = SIMD3(Float(red), Float(green),
                                Float(blue))
        } else {
            targetColor = SIMD3(1, 1, 1)
        }
        if snap { displayedColor = targetColor }
    }

    func setRainbow(_ on: Bool, snap: Bool) {
        targetRainbow = on ? 1 : 0
        if snap { displayedRainbow = targetRainbow }
    }

    func setArtworkMask(position: WaveformArtworkPosition,
                        scale: Float, snap: Bool) {
        switch position {
        case .back: maskMode = 0
        case .middle: maskMode = 1
        case .front: maskMode = 2
        }
        targetMaskRadius = maskMode == 0
            ? 0 : Float(0.5 / 1.42) * scale
        if snap { displayedMaskRadius = targetMaskRadius }
    }

    func resetClock() {
        lastFrameTime = nil
    }

    func mtkView(_ view: MTKView,
                 drawableSizeWillChange size: CGSize) {}

    func draw(in view: MTKView) {
        guard let drawable = view.currentDrawable,
              let commandBuffer = queue.makeCommandBuffer()
        else { return }
        let drawableWidth = Int(view.drawableSize.width)
        let drawableHeight = Int(view.drawableSize.height)
        guard drawableWidth > 0, drawableHeight > 0
        else { return }
        let size = min(min(drawableWidth, drawableHeight),
                       maxTextureSize)
        guard ensureTextures(size: size),
              let dotTexture, let blurXTexture,
              let blurYTexture
        else { return }

        // 時間と低音振幅（NCS4JSの_render/_getBassAmplitude
        // に対応）
        let now = CACurrentMediaTime()
        let rawDt = lastFrameTime.map { Float(now - $0) }
            ?? Float(1.0 / 60.0)
        lastFrameTime = now
        let dt = min(max(rawDt, 0), 0.1)
        let amplitude = updateAmplitude(dt: dt)
        elapsed += dt
        amplitudeIntegral += amplitude * dt * 3
        let noiseOffset = (0.5 * elapsed
                           + amplitudeIntegral) * 0.75
        // 色は曲が変わった時に滑らかに移す（背景と同じ
        // 0.6秒程度）
        let colorBlend = 1 - exp(-dt / 0.18)
        displayedColor += (targetColor - displayedColor)
            * colorBlend
        displayedRainbow += (targetRainbow - displayedRainbow)
            * colorBlend
        if abs(targetRainbow - displayedRainbow) < 0.001 {
            displayedRainbow = targetRainbow
        }
        // 消し込み半径も一時停止の縮小（0.35秒）と
        // 同程度の速さで追従させる
        displayedMaskRadius += (targetMaskRadius
            - displayedMaskRadius) * (1 - exp(-dt / 0.12))

        // 1. 粒子計算
        var particleUniforms = ParticleUniforms(
            noiseOffset: noiseOffset,
            amplitude: amplitude,
            seed: 0,
            dotSpacing: 0.9,
            dotOffset: -0.45,
            sphereRadius: 0.675 + amplitude * 0.225,
            feather: (amplitude + 3) * (amplitude + 3)
                * (45.0 / 1568.0),
            noiseFrequency: 4,
            noiseAmplitude: 0.288,
            centerPush: 0.45)
        if let encoder = commandBuffer
            .makeComputeCommandEncoder() {
            encoder.setComputePipelineState(particlePipeline)
            encoder.setTexture(particleTexture, index: 0)
            encoder.setBytes(
                &particleUniforms,
                length: MemoryLayout<ParticleUniforms>.stride,
                index: 0)
            let threadgroup = MTLSize(width: 16, height: 16,
                                      depth: 1)
            let groups = MTLSize(
                width: (dotCount + 15) / 16,
                height: (dotCount + 15) / 16,
                depth: 1)
            encoder.dispatchThreadgroups(
                groups, threadsPerThreadgroup: threadgroup)
            encoder.endEncoding()
        }

        // 2. ドット描画
        let dotRadius = 0.9 / Float(dotCount)
        var dotUniforms = DotUniforms(
            dotCount: Int32(dotCount),
            dotRadius: dotRadius,
            dotRadiusPX: dotRadius * Self.scale
                * 0.5 * Float(size),
            aspectRatio: 1,
            centerFade: 0.2,
            scale: Self.scale)
        encodePass(commandBuffer: commandBuffer,
                   texture: dotTexture, size: size) { encoder in
            encoder.setRenderPipelineState(dotPipeline)
            encoder.setVertexBuffer(quadBuffer, offset: 0,
                                    index: 0)
            encoder.setVertexBytes(
                &dotUniforms,
                length: MemoryLayout<DotUniforms>.stride,
                index: 1)
            encoder.setVertexTexture(particleTexture, index: 0)
            encoder.drawPrimitives(
                type: .triangleStrip, vertexStart: 0,
                vertexCount: 4,
                instanceCount: dotCount * dotCount)
        }

        // 3. 分離ガウスぼかし（横→縦）
        let blur = blurUniforms(size: size)
        var blurX = blur
        blurX.direction = SIMD2(1 / Float(size), 0)
        encodePass(commandBuffer: commandBuffer,
                   texture: blurXTexture, size: size) { encoder in
            encoder.setRenderPipelineState(blurPipeline)
            encoder.setFragmentBytes(
                &blurX,
                length: MemoryLayout<BlurUniforms>.stride,
                index: 0)
            encoder.setFragmentTexture(dotTexture, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle,
                                   vertexStart: 0,
                                   vertexCount: 3)
        }
        var blurY = blur
        blurY.direction = SIMD2(0, 1 / Float(size))
        encodePass(commandBuffer: commandBuffer,
                   texture: blurYTexture, size: size) { encoder in
            encoder.setRenderPipelineState(blurPipeline)
            encoder.setFragmentBytes(
                &blurY,
                length: MemoryLayout<BlurUniforms>.stride,
                index: 0)
            encoder.setFragmentTexture(blurXTexture, index: 0)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle,
                                   vertexStart: 0,
                                   vertexCount: 3)
        }

        // 4. 合成して画面へ
        if let descriptor = view.currentRenderPassDescriptor,
           let encoder = commandBuffer
            .makeRenderCommandEncoder(descriptor: descriptor) {
            let side = Double(min(drawableWidth,
                                  drawableHeight))
            encoder.setViewport(MTLViewport(
                originX: (Double(drawableWidth) - side) / 2,
                originY: (Double(drawableHeight) - side) / 2,
                width: side, height: side,
                znear: 0, zfar: 1))
            encoder.setRenderPipelineState(finalPipeline)
            let rainbowPhase: Float =
                (elapsed * Float(0.1))
                    .truncatingRemainder(dividingBy: Float(1))
            var finalUniforms = FinalUniforms(
                color: displayedColor,
                mask: SIMD2<Float>(displayedMaskRadius, maskMode),
                rainbow: SIMD2<Float>(
                    displayedRainbow, rainbowPhase))
            encoder.setFragmentBytes(
                &finalUniforms,
                length: MemoryLayout<FinalUniforms>.stride,
                index: 0)
            encoder.setFragmentTexture(blurYTexture, index: 0)
            encoder.setFragmentTexture(dotTexture, index: 1)
            encoder.setFragmentSamplerState(sampler, index: 0)
            encoder.drawPrimitives(type: .triangle,
                                   vertexStart: 0,
                                   vertexCount: 3)
            encoder.endEncoding()
        }
        commandBuffer.present(drawable)
        commandBuffer.commit()
        hasDrawn = true
    }

    /// 低音振幅。帯域レベル（40Hz〜16kHz対数64帯域）から
    /// 20〜150Hzを70Hz中心・σ40Hzのガウス重みでRMS化し、
    /// 立ち上がりを強調して、スプリングで滑らかにする
    /// 低音帯域のガウス重み（帯域→重み）。帯域の中心周波数は
    /// 固定なので、毎フレームpow/expを回さず一度だけ作る
    private static let bassWeights: [(band: Int, weight: Float)] =
        makeBassWeights()

    private static func makeBassWeights()
        -> [(band: Int, weight: Float)] {
        var result: [(band: Int, weight: Float)] = []
        let bandCount: Int = WaveformAnalyzer.bandCount
        for band in 0..<bandCount {
            let exponent: Double = (Double(band) + 0.5) / 64.0
            let hz: Double = 40.0 * pow(400.0, exponent)
            if hz > 150.0 { break }
            let dist: Double = hz - 70.0
            let exponentValue: Double =
                -(dist * dist) / 3200.0
            let weight: Float = Float(exp(exponentValue))
            result.append((band: band, weight: weight))
        }
        return result
    }

    private func updateAmplitude(dt: Float) -> Float {
        let levels = WaveformAnalyzer.shared
            .interpolatedLevels(at: Date())
        var sumSq: Float = 0
        var weightSum: Float = 0
        for (band, weight) in Self.bassWeights
        where band < levels.count {
            let value = levels[band]
            sumSq += value * value * weight
            weightSum += weight
        }
        let bassRMS = weightSum > 0
            ? sqrt(sumSq / weightSum) : 0
        smoothBass += (bassRMS - smoothBass) * 0.06
        let delta = max(0, bassRMS - smoothBass)
        let rawAmp = min(1, bassRMS * 0.75 + 0.1 + delta * 5)
        let stiffness: Float = 220
        let damping: Float = 14
        let force = stiffness * (rawAmp - smoothAmp)
            - damping * ampVelocity
        ampVelocity += force * dt
        smoothAmp = max(0, smoothAmp + ampVelocity * dt)
        return smoothAmp
    }

    /// ガウス係数（NCS4JSのBLUR_VSで計算していたもの）
    private func blurUniforms(size: Int) -> BlurUniforms {
        let radius = 0.01 * Float(size)
        let support = Int32(ceil(1.5 * radius)) * 2
        var gauss = SIMD3<Float>(
            1 / (sqrt(2 * Float.pi) * radius),
            exp(-0.5 / (radius * radius)), 0)
        gauss.z = gauss.y * gauss.y
        var total = gauss.x
        var coefficients = gauss
        for _ in 1..<max(support, 1) {
            coefficients.x *= coefficients.y
            coefficients.y *= coefficients.z
            total += 2 * coefficients.x
        }
        gauss.x /= total
        return BlurUniforms(direction: .zero,
                            support: support,
                            padding: 0, gauss: gauss)
    }

    private func ensureTextures(size: Int) -> Bool {
        if textureSize == size, dotTexture != nil {
            return true
        }
        func makeTexture() -> MTLTexture? {
            let descriptor = MTLTextureDescriptor
                .texture2DDescriptor(
                    pixelFormat: .r8Unorm,
                    width: size, height: size,
                    mipmapped: false)
            descriptor.usage = [.renderTarget, .shaderRead]
            descriptor.storageMode = .private
            return device.makeTexture(descriptor: descriptor)
        }
        guard let dot = makeTexture(),
              let blurX = makeTexture(),
              let blurY = makeTexture()
        else { return false }
        dotTexture = dot
        blurXTexture = blurX
        blurYTexture = blurY
        textureSize = size
        return true
    }

    private func encodePass(
        commandBuffer: MTLCommandBuffer,
        texture: MTLTexture, size: Int,
        encode: (MTLRenderCommandEncoder) -> Void) {
        let descriptor = MTLRenderPassDescriptor()
        descriptor.colorAttachments[0].texture = texture
        descriptor.colorAttachments[0].loadAction = .clear
        descriptor.colorAttachments[0].clearColor =
            MTLClearColor(red: 0, green: 0, blue: 0, alpha: 0)
        descriptor.colorAttachments[0].storeAction = .store
        guard let encoder = commandBuffer
            .makeRenderCommandEncoder(descriptor: descriptor)
        else { return }
        encoder.setViewport(MTLViewport(
            originX: 0, originY: 0,
            width: Double(size), height: Double(size),
            znear: 0, zfar: 1))
        encode(encoder)
        encoder.endEncoding()
    }

    private struct ParticleUniforms {
        var noiseOffset: Float
        var amplitude: Float
        var seed: Int32
        var dotSpacing: Float
        var dotOffset: Float
        var sphereRadius: Float
        var feather: Float
        var noiseFrequency: Float
        var noiseAmplitude: Float
        var centerPush: Float
    }

    private struct DotUniforms {
        var dotCount: Int32
        var dotRadius: Float
        var dotRadiusPX: Float
        var aspectRatio: Float
        var centerFade: Float
        var scale: Float
    }

    private struct BlurUniforms {
        var direction: SIMD2<Float>
        var support: Int32
        var padding: Float
        var gauss: SIMD3<Float>
    }

    private struct FinalUniforms {
        var color: SIMD3<Float>
        /// x=消し込み半径（UV）／y=モード
        /// （0=なし 1=粒だけ 2=粒も輪も）
        var mask: SIMD2<Float>
        /// x=レインボーの効き具合0〜1／y=色相の位相
        /// （0〜1で1周）
        var rainbow: SIMD2<Float>
    }

    /// NCS4JSのGLSLシェーダをMetal Shading Languageへ
    /// 移植したもの（MIT License、出典は
    /// THIRD_PARTY_NOTICES.md）
    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct ParticleUniforms {
        float noiseOffset;
        float amplitude;
        int seed;
        float dotSpacing;
        float dotOffset;
        float sphereRadius;
        float feather;
        float noiseFrequency;
        float noiseAmplitude;
        float centerPush;
    };

    constant float kGain = 0.5;
    constant float kLacunarity = 1.5;
    constant float kFractalBounding = 1.0 / 1.75;
    constant int3 kPrimes = int3(501125321, 1136930381,
                                 1720413743);
    constant float kGradients3D[256] = {
        0., 1., 1., 0., 0.,-1., 1., 0., 0., 1.,-1., 0.,
        0.,-1.,-1., 0.,
        1., 0., 1., 0., -1., 0., 1., 0., 1., 0.,-1., 0.,
        -1., 0.,-1., 0.,
        1., 1., 0., 0., -1., 1., 0., 0., 1.,-1., 0., 0.,
        -1.,-1., 0., 0.,
        0., 1., 1., 0., 0.,-1., 1., 0., 0., 1.,-1., 0.,
        0.,-1.,-1., 0.,
        1., 0., 1., 0., -1., 0., 1., 0., 1., 0.,-1., 0.,
        -1., 0.,-1., 0.,
        1., 1., 0., 0., -1., 1., 0., 0., 1.,-1., 0., 0.,
        -1.,-1., 0., 0.,
        0., 1., 1., 0., 0.,-1., 1., 0., 0., 1.,-1., 0.,
        0.,-1.,-1., 0.,
        1., 0., 1., 0., -1., 0., 1., 0., 1., 0.,-1., 0.,
        -1., 0.,-1., 0.,
        1., 1., 0., 0., -1., 1., 0., 0., 1.,-1., 0., 0.,
        -1.,-1., 0., 0.,
        0., 1., 1., 0., 0.,-1., 1., 0., 0., 1.,-1., 0.,
        0.,-1.,-1., 0.,
        1., 0., 1., 0., -1., 0., 1., 0., 1., 0.,-1., 0.,
        -1., 0.,-1., 0.,
        1., 1., 0., 0., -1., 1., 0., 0., 1.,-1., 0., 0.,
        -1.,-1., 0., 0.,
        0., 1., 1., 0., 0.,-1., 1., 0., 0., 1.,-1., 0.,
        0.,-1.,-1., 0.,
        1., 0., 1., 0., -1., 0., 1., 0., 1., 0.,-1., 0.,
        -1., 0.,-1., 0.,
        1., 1., 0., 0., -1., 1., 0., 0., 1.,-1., 0., 0.,
        -1.,-1., 0., 0.,
        1., 1., 0., 0., 0.,-1., 1., 0., -1., 1., 0., 0.,
        0.,-1.,-1., 0.
    };

    static float smootherStep(float t) {
        return t * t * t * (t * (t * 6.0 - 15.0) + 10.0);
    }

    static float3 smootherStep3(float3 coord) {
        return float3(smootherStep(coord.x),
                      smootherStep(coord.y),
                      smootherStep(coord.z));
    }

    static int hashSeed(int seed, int3 primed) {
        return (seed ^ primed.x ^ primed.y ^ primed.z)
            * 0x27d4eb2d;
    }

    static float gradCoord(int seed, int3 primed, float3 d) {
        int h = hashSeed(seed, primed);
        h ^= h >> 15;
        h &= 63 << 2;
        return d.x * kGradients3D[h]
            + d.y * kGradients3D[h | 1]
            + d.z * kGradients3D[h | 2];
    }

    static float perlinSingle(int seed, float3 coord) {
        int3 coord0 = int3(floor(coord));
        float3 d0 = coord - float3(coord0);
        float3 d1 = d0 - 1.0;
        float3 s = smootherStep3(d0);
        coord0 *= kPrimes;
        int3 coord1 = coord0 + kPrimes;
        float xf00 = mix(
            gradCoord(seed, coord0, d0),
            gradCoord(seed, int3(coord1.x, coord0.yz),
                      float3(d1.x, d0.yz)), s.x);
        float xf10 = mix(
            gradCoord(seed, int3(coord0.x, coord1.y, coord0.z),
                      float3(d0.x, d1.y, d0.z)),
            gradCoord(seed, int3(coord1.xy, coord0.z),
                      float3(d1.xy, d0.z)), s.x);
        float xf01 = mix(
            gradCoord(seed, int3(coord0.xy, coord1.z),
                      float3(d0.xy, d1.z)),
            gradCoord(seed, int3(coord1.x, coord0.y, coord1.z),
                      float3(d1.x, d0.y, d1.z)), s.x);
        float xf11 = mix(
            gradCoord(seed, int3(coord0.x, coord1.yz),
                      float3(d0.x, d1.yz)),
            gradCoord(seed, coord1, d1), s.x);
        float yf0 = mix(xf00, xf10, s.y);
        float yf1 = mix(xf01, xf11, s.y);
        return mix(yf0, yf1, s.z) * 0.964921414852142333984375;
    }

    static float fractalNoise(int seed, float3 coord) {
        return perlinSingle(seed, coord) * kFractalBounding
            + perlinSingle(seed + 1, coord * kLacunarity)
                * kFractalBounding * kGain
            + perlinSingle(seed + 2,
                           coord * kLacunarity * kLacunarity)
                * kFractalBounding * kGain * kGain;
    }

    kernel void ncsParticleKernel(
        texture2d<float, access::write> outTexture
            [[texture(0)]],
        constant ParticleUniforms &u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= outTexture.get_width()
            || gid.y >= outTexture.get_height()) {
            return;
        }
        // 元のGLSLは左下原点のUV。Metalのテクスチャは
        // 左上原点なのでyを反転して合わせる
        float2 fragUV = float2(
            (float(gid.x) + 0.5) / float(outTexture.get_width()),
            1.0 - (float(gid.y) + 0.5)
                / float(outTexture.get_height()));
        float noise = fractalNoise(
            u.seed,
            float3(fragUV * u.noiseFrequency, u.noiseOffset))
            * u.noiseAmplitude;
        float3 dotCenter = float3(
            fragUV * u.dotSpacing + u.dotOffset + noise,
            (noise + 0.5 * u.noiseAmplitude)
                * u.amplitude * 0.4);
        float radialDist = length(dotCenter.xy);
        float push = 1.0 + u.centerPush
            * max(0.0, 1.0 - radialDist / 0.8);
        dotCenter.xy *= push;
        float distanceFromCenter = length(dotCenter);
        dotCenter /= max(distanceFromCenter, 1e-5);
        distanceFromCenter = min(u.sphereRadius,
                                 distanceFromCenter);
        dotCenter *= distanceFromCenter;
        float featherRadius = u.sphereRadius - u.feather;
        float featherStrength = 1.0 - clamp(
            (distanceFromCenter - featherRadius) / u.feather,
            0.0, 1.0);
        dotCenter *= featherStrength
            * (u.sphereRadius
               / max(distanceFromCenter, 1e-5) - 1.0) + 1.0;
        dotCenter.y *= -1.0;
        outTexture.write(float4(dotCenter.xy, 0.0, 0.0), gid);
    }

    struct DotUniforms {
        int dotCount;
        float dotRadius;
        float dotRadiusPX;
        float aspectRatio;
        float centerFade;
        float scale;
    };

    struct DotOut {
        float4 position [[position]];
        float2 uv;
        float radiusPX;
        float alpha;
    };

    vertex DotOut ncsDotVertex(
        uint vertexID [[vertex_id]],
        uint instanceID [[instance_id]],
        constant float2 *positions [[buffer(0)]],
        constant DotUniforms &u [[buffer(1)]],
        texture2d<float> particleTexture [[texture(0)]]) {
        int2 dotIndex = int2(int(instanceID) % u.dotCount,
                             int(instanceID) / u.dotCount);
        float2 dotCenter = particleTexture.read(
            uint2(dotIndex)).xy;
        float centerDist = length(dotCenter);
        float atten = mix(u.centerFade, 1.0,
                          smoothstep(0.0, 0.5, centerDist));
        float sizeScale = mix(0.75, 1.0,
                              smoothstep(0.0, 0.35, centerDist));
        float2 inPosition = positions[vertexID];
        float2 pos = dotCenter + inPosition * u.dotRadius
            * sizeScale * (1.0 + 1.0 / u.dotRadiusPX);
        pos.x /= u.aspectRatio;
        pos *= u.scale;
        DotOut out;
        out.position = float4(pos, 0.0, 1.0);
        out.uv = inPosition;
        out.radiusPX = u.dotRadiusPX + 1.0;
        out.alpha = atten;
        return out;
    }

    fragment float ncsDotFragment(DotOut in [[stage_in]]) {
        float t = clamp((1.0 - length(in.uv)) * in.radiusPX,
                        0.0, 1.0);
        return t * in.alpha;
    }

    struct QuadOut {
        float4 position [[position]];
        float2 uv;
    };

    vertex QuadOut ncsQuadVertex(uint vertexID [[vertex_id]]) {
        float2 pos = float2(vertexID == 1 ? 3.0 : -1.0,
                            vertexID == 2 ? 3.0 : -1.0);
        QuadOut out;
        out.position = float4(pos, 0.0, 1.0);
        // テクスチャは左上原点、NDCは左下原点
        out.uv = float2(pos.x * 0.5 + 0.5,
                        1.0 - (pos.y * 0.5 + 0.5));
        return out;
    }

    struct BlurUniforms {
        float2 direction;
        int support;
        float padding;
        float3 gauss;
    };

    fragment float ncsBlurFragment(
        QuadOut in [[stage_in]],
        constant BlurUniforms &u [[buffer(0)]],
        texture2d<float> inputTexture [[texture(0)]],
        sampler textureSampler [[sampler(0)]]) {
        float3 gc = u.gauss;
        float outColor = gc.x
            * inputTexture.sample(textureSampler, in.uv).r;
        for (int i = 1; i < u.support; i += 2) {
            gc.xy *= gc.yz;
            float coefficientSum = gc.x;
            gc.xy *= gc.yz;
            coefficientSum += gc.x;
            float pixelRatio = gc.x / coefficientSum;
            float2 offset = (float(i) + pixelRatio)
                * u.direction;
            outColor += coefficientSum * (
                inputTexture.sample(textureSampler,
                                    in.uv + offset).r
                + inputTexture.sample(textureSampler,
                                      in.uv - offset).r);
        }
        return outColor;
    }

    struct FinalUniforms {
        float3 color;
        float2 mask;
        float2 rainbow;
    };

    static float3 hsvToRgb(float hue, float saturation,
                           float value) {
        float3 p = abs(fract(float3(hue) + float3(1.0, 2.0 / 3.0,
                                                   1.0 / 3.0))
                       * 6.0 - 3.0);
        return value * mix(float3(1.0),
                           clamp(p - 1.0, 0.0, 1.0),
                           saturation);
    }

    fragment float4 ncsFinalFragment(
        QuadOut in [[stage_in]],
        constant FinalUniforms &u [[buffer(0)]],
        texture2d<float> blurredTexture [[texture(0)]],
        texture2d<float> originalTexture [[texture(1)]],
        sampler textureSampler [[sampler(0)]]) {
        float blurred =
            blurredTexture.sample(textureSampler, in.uv).r;
        float dots =
            originalTexture.sample(textureSampler, in.uv).r;
        // アートワーク円内の消し込み。mode 1は粒だけ
        // 消して輪（ぼかし）を残し、mode 2は両方消す。
        // 縁はアートワークの円周に合わせて少しぼかす
        float inside = 1.0 - smoothstep(u.mask.x - 0.002,
                                        u.mask.x,
                                        length(in.uv - 0.5));
        if (u.mask.y > 1.5) {
            blurred *= 1.0 - inside;
            dots *= 1.0 - inside;
        } else if (u.mask.y > 0.5) {
            dots *= 1.0 - inside;
        }
        float value = max(blurred, dots);
        float3 color = u.color;
        if (u.rainbow.x > 0.001) {
            // 円周方向に虹色を並べて位相で回し、半径方向
            // にも少し色相をずらす（棒レインボーと同じ
            // 配色・速さ）。輪（ぼかし）も粒も同じ色に
            // なるため、粒も虹色になる
            float2 centered = in.uv - 0.5;
            float hue = atan2(centered.y, centered.x)
                / (2.0 * 3.14159265) + 0.5 + u.rainbow.y
                + length(centered) * 0.25;
            color = mix(color,
                        hsvToRgb(hue, 0.85, 1.0),
                        u.rainbow.x);
        }
        return float4(color * value, value);
    }
    """
}
