import SwiftUI
import AVFoundation
import Accelerate
import MediaToolbox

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
        case .off: return "オフ"
        case .bars: return "棒"
        case .membrane: return "膜"
        }
    }
}

/// 再生中の音声をMTAudioProcessingTapで横取りし、vDSPのFFTで
/// 64帯域のレベルに変換する。音声自体はそのまま通す。
/// 解析は512サンプルごと（約86〜94回/秒、1024点FFTを
/// 半分重ねる）。ただし音声タップのコールバックは塊で
/// 届くため、表示への通知は実効約20回/秒しか来ず、その
/// まま描くと体感20fpsになる（実機報告）。表示側で
/// 前回値から最新値へ補間し、60fpsで描き直して滑らかに
/// 見せる（棒・膜とも）。
/// FFT自体は軽く、常時回しても負荷は小さい
/// （実機未実測）。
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
    @Published private(set) var levels: [Float] =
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

    private(set) var isEnabled = false
    private weak var attachedItem: AVPlayerItem?
    private var tap: MTAudioProcessingTap?

    private let lock = NSLock()
    private var sampleRate: Double = 44100
    private var channels: Int = 2
    private var isFloat = true
    private var isInterleaved = true
    private var pending: [Float] = []
    private var smoothed: [Float] =
        Array(repeating: 0, count: bandCount)
    private var lastPublish = Date.distantPast
    private var decayTask: Task<Void, Never>?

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

    /// 表示ON/OFF。OFFにしたらタップを外して解析を止める
    func setEnabled(_ enabled: Bool, currentItem: AVPlayerItem?) {
        isEnabled = enabled
        if enabled {
            if let currentItem { attach(to: currentItem) }
        } else {
            detach()
        }
    }

    /// 再生アイテムが変わった時にPlayerControllerから呼ばれる。
    /// OFFの間は何もしない（タップを付けないので再生経路に
    /// 一切触らない）
    func itemChanged(_ item: AVPlayerItem) {
        guard isEnabled else { return }
        attach(to: item)
    }

    private func attach(to item: AVPlayerItem) {
        if attachedItem === item, tap != nil { return }
        attachedItem = item
        Task { @MainActor [weak self] in
            guard let self, self.isEnabled,
                  self.attachedItem === item else { return }
            let tracks = try? await item.asset.loadTracks(
                withMediaType: .audio)
            guard self.isEnabled, self.attachedItem === item,
                  let track = tracks?.first,
                  let tap = self.makeTap() else { return }
            self.tap = tap
            let params = AVMutableAudioMixInputParameters(
                track: track)
            params.audioTapProcessor = tap
            let mix = AVMutableAudioMix()
            mix.inputParameters = [params]
            item.audioMix = mix
        }
    }

    private func detach() {
        attachedItem?.audioMix = nil
        attachedItem = nil
        tap = nil
        lock.lock()
        pending.removeAll()
        smoothed = Array(repeating: 0, count: Self.bandCount)
        lock.unlock()
        publishLevels(
            Array(repeating: 0, count: Self.bandCount))
    }

    /// 一時停止時はタップにサンプルが来なくなるため、
    /// 波形が固まったままにならないよう滑らかに畳む
    func decayToZero() {
        decayTask?.cancel()
        decayTask = Task { @MainActor [weak self] in
            for _ in 0..<24 {
                try? await Task.sleep(nanoseconds: 16_700_000)
                guard let self, !Task.isCancelled else { return }
                self.lock.lock()
                self.smoothed = self.smoothed.map { $0 * 0.82 }
                let current = self.smoothed
                self.lock.unlock()
                self.publishLevels(current)
            }
        }
    }

    private func makeTap() -> MTAudioProcessingTap? {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, clientInfo, tapStorageOut in
                tapStorageOut.pointee = clientInfo
            },
            finalize: { _ in },
            prepare: { tap, _, format in
                let storage = MTAudioProcessingTapGetStorage(tap)
                let analyzer = Unmanaged<WaveformAnalyzer>
                    .fromOpaque(storage).takeUnretainedValue()
                analyzer.prepare(format: format.pointee)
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
                let analyzer = Unmanaged<WaveformAnalyzer>
                    .fromOpaque(storage).takeUnretainedValue()
                analyzer.process(bufferList: bufferListInOut,
                                 frames: Int(framesOut))
            })
        var tap: MTAudioProcessingTap?
        let status = MTAudioProcessingTapCreate(
            kCFAllocatorDefault, &callbacks,
            kMTAudioProcessingTapCreationFlag_PostEffects, &tap)
        return status == noErr ? tap : nil
    }

    private func prepare(format: AudioStreamBasicDescription) {
        lock.lock()
        sampleRate = format.mSampleRate > 0
            ? format.mSampleRate : 44100
        channels = max(1, Int(format.mChannelsPerFrame))
        isFloat = format.mFormatFlags
            & kAudioFormatFlagIsFloat != 0
        isInterleaved = format.mFormatFlags
            & kAudioFormatFlagIsNonInterleaved == 0
        pending.removeAll()
        lock.unlock()
    }

    /// オーディオスレッドから呼ばれる。モノラル化して
    /// 1024サンプル溜まるごとにFFTし、512サンプル進める
    private func process(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frames: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard isEnabled, isFloat else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(bufferList)
        guard !buffers.isEmpty else { return }
        if isInterleaved {
            guard let data = buffers[0].mData else { return }
            let samples = data.assumingMemoryBound(to: Float.self)
            let ch = channels
            for frame in 0..<frames {
                var sum: Float = 0
                for c in 0..<ch {
                    sum += samples[frame * ch + c]
                }
                pending.append(sum / Float(ch))
            }
        } else {
            var pointers: [UnsafeMutablePointer<Float>] = []
            for buffer in buffers {
                guard let data = buffer.mData else { return }
                pointers.append(
                    data.assumingMemoryBound(to: Float.self))
            }
            for frame in 0..<frames {
                var sum: Float = 0
                for pointer in pointers { sum += pointer[frame] }
                pending.append(sum / Float(pointers.count))
            }
        }
        // 溜まり過ぎたら古い方を捨てる（遅延を持ち越さない）
        if pending.count > Self.fftSize * 4 {
            pending.removeFirst(pending.count - Self.fftSize)
        }
        while pending.count >= Self.fftSize {
            let block = Array(pending.prefix(Self.fftSize))
            pending.removeFirst(Self.hopSize)
            analyze(block)
        }
    }

    /// lock保持中に呼ぶ
    private func analyze(_ block: [Float]) {
        guard let fftSetup else { return }
        var windowed = [Float](repeating: 0, count: Self.fftSize)
        vDSP_vmul(block, 1, window, 1, &windowed, 1,
                  vDSP_Length(Self.fftSize))
        let half = Self.fftSize / 2
        var real = [Float](repeating: 0, count: half)
        var imag = [Float](repeating: 0, count: half)
        var magnitudes = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { realPtr in
            imag.withUnsafeMutableBufferPointer { imagPtr in
                var split = DSPSplitComplex(
                    realp: realPtr.baseAddress!,
                    imagp: imagPtr.baseAddress!)
                windowed.withUnsafeBufferPointer { input in
                    input.baseAddress!.withMemoryRebound(
                        to: DSPComplex.self, capacity: half) { complex in
                        vDSP_ctoz(complex, 2, &split, 1,
                                  vDSP_Length(half))
                    }
                }
                vDSP_fft_zrip(fftSetup, &split, 1, Self.log2n,
                              FFTDirection(FFT_FORWARD))
                vDSP_zvmags(&split, 1, &magnitudes, 1,
                            vDSP_Length(half))
            }
        }
        // 40Hz〜16kHzを対数で64帯域に割り、各帯域の最大値を取る
        let minFreq = 40.0
        let maxFreq = min(16000.0, sampleRate / 2)
        for band in 0..<Self.bandCount {
            let ratio = Double(band) / Double(Self.bandCount)
            let nextRatio = Double(band + 1)
                / Double(Self.bandCount)
            let lowFreq = minFreq * pow(maxFreq / minFreq, ratio)
            let highFreq = minFreq
                * pow(maxFreq / minFreq, nextRatio)
            let lowBin = max(1, Int(lowFreq * Double(Self.fftSize)
                                    / sampleRate))
            let highBin = min(half - 1,
                              max(lowBin + 1,
                                  Int(highFreq
                                      * Double(Self.fftSize)
                                      / sampleRate)))
            var peak: Float = 0
            for bin in lowBin..<highBin {
                peak = max(peak, magnitudes[bin])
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
/// アートワークの背後に重ねる。
/// 棒は円の周りへ伸び、膜は半径が波打つ円を塗る
struct CircularWaveformView: View {
    @ObservedObject private var analyzer = WaveformAnalyzer.shared
    let style: MusicWaveformStyle
    var color: Color = .white
    /// 中心のアートワークを出すか。消す時は膜の内側の波と
    /// 格子ドットを中心まで広げて、輪だけにならないようにする
    var showsArtwork = true
    /// 再生画面が開いている時だけ60fpsで描き直す。
    /// 閉じている間（透明）まで回すと無駄な負荷になる
    var isActive = true

    var body: some View {
        Group {
            if isActive {
                // 解析更新は約20回/秒しか来ないため、表示
                // リフレッシュごとに補間値を描いて60fpsに
                // 見せる
                TimelineView(
                    .animation(minimumInterval: 1.0 / 60.0)
                ) { timeline in
                    waveformCanvas(
                        levels: analyzer.interpolatedLevels(
                            at: timeline.date),
                        date: timeline.date)
                }
            } else {
                waveformCanvas(levels: analyzer.levels,
                               date: Date())
            }
        }
        .allowsHitTesting(false)
    }

    private func waveformCanvas(levels: [Float],
                                date: Date) -> some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2,
                                 y: size.height / 2)
            // アートワーク（波形枠の約0.70倍、半径は枠の
            // 約0.35倍）より内側の波の限界を外に置き、
            // 膜の内側の波や格子ドットが見える隙間を取る。
            // 空いた分で棒の最長も従来より長くする
            // （最大到達半径は枠の約0.48倍で、枠内に収まる）
            let baseRadius = min(size.width, size.height) * 0.375
            let maxReach = min(size.width, size.height) * 0.105
            switch style {
            case .off:
                break
            case .bars:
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
                    context.stroke(
                        path,
                        with: .color(color.opacity(
                            0.35 + 0.6 * Double(level))),
                        style: StrokeStyle(lineWidth: 3,
                                           lineCap: .round))
                }
            case .membrane:
                // NCSのオーディオスペクトラム風（凌提示GIF）:
                // 外側はほぼ固定の発光する円の縁、内側の縁が
                // 波打って膜の厚みが場所ごとに変わる液体状の輪。
                // 低音で輪全体が膨らみ、内側に位相のずれた波を
                // 重ねて立体感を出し、円の内側に格子状の
                // ドットを置く。中心は円形アートワークが
                // 覆うため、波はアートワークの外側で見える範囲
                // （baseRadius〜外縁）に収める
                guard levels.count > 2 else { break }
                // GIFの波は棘ではなく滑らかな大きなうねりなので
                // 平滑化は強めに
                var smoothed: [Float] = []
                for index in levels.indices {
                    let count = levels.count
                    smoothed.append(
                        levels[(index + count - 2) % count] * 0.04
                        + levels[(index + count - 1) % count] * 0.14
                        + levels[index] * 0.64
                        + levels[(index + 1) % count] * 0.14
                        + levels[(index + 2) % count] * 0.04)
                }
                let bass = smoothed.prefix(8).reduce(0, +) / 8
                let mid = smoothed[8..<24].reduce(0, +) / 16
                // 膨らむ動き: 低音で外縁ごと膨らむ
                let meanLevel = smoothed.reduce(0, +)
                    / Float(smoothed.count)
                let outerRadius = (baseRadius + maxReach * 0.92)
                    * (1 + CGFloat(bass) * 0.045
                       + CGFloat(mid) * 0.012)
                // アートワークを消す時は内側の波を中心寄りまで
                // 入れ込めるようにする
                let innerLimit = showsArtwork
                    ? baseRadius + 2 : baseRadius * 0.45
                let innerReach: CGFloat = showsArtwork ? 0.48 : 1.5
                let echoReach1: CGFloat = showsArtwork ? 0.72 : 1.8
                let echoReach2: CGFloat = showsArtwork ? 0.90 : 2.1
                func bandLevel(distance: Double,
                               shift: Double) -> Float {
                    var shifted = distance + shift
                    shifted -= floor(shifted / 2) * 2
                    if shifted > 1 { shifted = 2 - shifted }
                    let bandPosition = shifted
                        * Double(smoothed.count - 1)
                    let lower = Int(bandPosition)
                    let upper = min(lower + 1,
                                    smoothed.count - 1)
                    let blend = Float(bandPosition
                                      - Double(lower))
                    return smoothed[lower] * (1 - blend)
                        + smoothed[upper] * blend
                }
                // 内側の縁の半径。レベルが高い所ほど内側へ
                // 膨らんで膜が厚くなる。ずらした波を重ねて
                // うねりを複雑にする
                func innerRadius(fraction: Double,
                                 shift: Double,
                                 reach: CGFloat) -> CGFloat {
                    let distance = min(fraction, 1 - fraction) * 2
                    let level = bandLevel(distance: distance,
                                          shift: shift) * 0.62
                        + bandLevel(distance: distance,
                                    shift: shift + 0.31) * 0.23
                        + bandLevel(distance: distance,
                                    shift: shift - 0.17) * 0.15
                    // 全帯域が高めでも形が変わるよう、平均との
                    // 差を拡大してうねりを作る（実機で形がほぼ
                    // 変わらなかったため）。静かな時は全体を薄く
                    let contrast = min(
                        max(0.30 + (level - meanLevel) * 2.6, 0), 1)
                    let energy = min(
                        max(0.35 + meanLevel * 0.9, 0.35), 1)
                    let shaped = contrast * energy
                    // 膜はGIF並みに細く（基礎の厚みを小さく）
                    let radius = outerRadius
                        - maxReach * 0.07
                        - CGFloat(shaped) * maxReach * reach
                    return max(radius, innerLimit)
                }
                func wavyPath(shift: Double,
                              reach: CGFloat) -> Path {
                    let pointCount = 192
                    var points: [CGPoint] = []
                    points.reserveCapacity(pointCount)
                    for index in 0..<pointCount {
                        let fraction = Double(index)
                            / Double(pointCount)
                        let angle = -Double.pi / 2
                            + fraction * 2 * Double.pi
                        let radius = innerRadius(
                            fraction: fraction, shift: shift,
                            reach: reach)
                        points.append(CGPoint(
                            x: center.x
                                + CGFloat(cos(angle)) * radius,
                            y: center.y
                                + CGFloat(sin(angle)) * radius))
                    }
                    var path = Path()
                    for index in points.indices {
                        let current = points[index]
                        let next = points[(index + 1)
                                          % points.count]
                        let midPoint = CGPoint(
                            x: (current.x + next.x) / 2,
                            y: (current.y + next.y) / 2)
                        if index == 0 {
                            path.move(to: midPoint)
                        } else {
                            path.addQuadCurve(to: midPoint,
                                              control: current)
                        }
                    }
                    let first = points[0]
                    let second = points[1]
                    path.addQuadCurve(
                        to: CGPoint(
                            x: (first.x + second.x) / 2,
                            y: (first.y + second.y) / 2),
                        control: first)
                    path.closeSubpath()
                    return path
                }
                let outerPath = Path(ellipseIn: CGRect(
                    x: center.x - outerRadius,
                    y: center.y - outerRadius,
                    width: outerRadius * 2,
                    height: outerRadius * 2))
                let innerPath = wavyPath(shift: 0, reach: innerReach)
                // 膜本体: 外円と内側の波の間を塗る。外縁側が
                // 明るく内側へ薄れる放射グラデーションで
                // 立体感を出す
                var membrane = outerPath
                membrane.addPath(innerPath)
                context.fill(
                    membrane,
                    with: .radialGradient(
                        Gradient(colors: [
                            color.opacity(0.10),
                            color.opacity(0.45),
                            color.opacity(0.98),
                        ]),
                        center: center,
                        startRadius: innerLimit,
                        endRadius: outerRadius),
                    style: FillStyle(eoFill: true))
                // 内側の波の残響を2枚、位相をずらして重ねる
                // 残響は膜より内側（暗い隙間）へ出して目立たせる
                context.stroke(
                    wavyPath(shift: 0.23, reach: echoReach1),
                    with: .color(color.opacity(0.60)),
                    lineWidth: 1.7)
                context.stroke(
                    wavyPath(shift: -0.14, reach: echoReach2),
                    with: .color(color.opacity(0.38)),
                    lineWidth: 1.3)
                // 内側の縁の発光と明るい線
                context.stroke(
                    innerPath,
                    with: .color(color.opacity(0.28)),
                    style: StrokeStyle(lineWidth: 7,
                                       lineJoin: .round))
                context.stroke(
                    innerPath,
                    with: .color(color.opacity(0.95)),
                    lineWidth: 2.0)
                // 外縁の発光と芯。芯は白を混ぜてGIFの明るい
                // 縁に寄せる
                context.stroke(
                    outerPath,
                    with: .color(color.opacity(0.18)),
                    style: StrokeStyle(lineWidth: 22,
                                       lineJoin: .round))
                context.stroke(
                    outerPath,
                    with: .color(color.opacity(0.32)),
                    style: StrokeStyle(lineWidth: 11,
                                       lineJoin: .round))
                context.stroke(
                    outerPath,
                    with: .color(color.opacity(0.50)),
                    style: StrokeStyle(lineWidth: 5,
                                       lineJoin: .round))
                context.stroke(
                    outerPath,
                    with: .color(color.opacity(0.98)),
                    lineWidth: 2.8)
                context.stroke(
                    outerPath,
                    with: .color(Color.white.opacity(0.80)),
                    lineWidth: 1.4)
                // パーティクル: GIFと同じく、ランダムに散る点
                // ではなく円の内側に規則正しく並ぶ格子状の
                // ドット。点自体は格子の位置から大きく動かず、
                // 波の山が通る所だけ明るくなって少し外へ寄る
                // ことで、点の列が波の等高線のように見える。
                // 中心は円形アートワークに隠れるため、描くのは
                // アートワークの縁から膜の内側の波までの
                // 輪の部分だけ（格子の並びは全体で共通）。
                // 明るさ3段階にまとめて描くので負荷は小さい
                let time = date.timeIntervalSinceReferenceDate
                let spacing = max(
                    5, min(size.width, size.height) * 0.022)
                let steps = Int(outerRadius / spacing)
                var particlePaths = [Path(), Path(), Path()]
                for row in -steps...steps {
                    for col in -steps...steps {
                        let offsetX = CGFloat(col) * spacing
                        let offsetY = CGFloat(row) * spacing
                        let radius = hypot(offsetX, offsetY)
                        // アートワークを消す時は中心まで格子を描く
                        let dotInnerLimit = showsArtwork
                            ? baseRadius - spacing * 1.6 : 0
                        guard radius > dotInnerLimit,
                              radius < outerRadius else { continue }
                        let angle = atan2(Double(offsetY),
                                          Double(offsetX))
                        var fraction = (angle + Double.pi / 2)
                            / (2 * Double.pi)
                        fraction -= floor(fraction)
                        // 膜の内側の波より内側だけに置く
                        guard radius < innerRadius(
                            fraction: fraction, shift: 0,
                            reach: innerReach) - 2 else { continue }
                        let distance = min(fraction,
                                           1 - fraction) * 2
                        let level = bandLevel(distance: distance,
                                              shift: 0)
                        // 半径方向へ進む波の山。低音が強いほど
                        // 速く進み、帯域レベルが高い方向ほど
                        // 明るくなる
                        let phase = Double(radius / spacing)
                            * (Double.pi / 2)
                            - time * (1.4 + Double(bass) * 2.4)
                            + sin(angle * 3) * 0.7
                        let crest = 0.5 + 0.5 * sin(phase)
                        let intensity = crest * 0.62
                            + Double(level) * 0.38
                        // 山の所だけ点が少し外へ寄る（格子が
                        // 波打って見える程度に留める）
                        let shiftedRadius = radius
                            + CGFloat(crest - 0.5)
                            * (1.5 + CGFloat(level) * 3)
                        let sparse = row % 4 == 0 && col % 4 == 0
                        let bucket = sparse ? 2
                            : min(2, Int(intensity * 3))
                        let dotRadius = 0.5 + intensity * 0.55
                            + (sparse ? 0.25 : 0)
                        particlePaths[bucket].addEllipse(
                            in: CGRect(
                                x: center.x
                                    + CGFloat(cos(angle))
                                    * shiftedRadius
                                    - CGFloat(dotRadius),
                                y: center.y
                                    + CGFloat(sin(angle))
                                    * shiftedRadius
                                    - CGFloat(dotRadius),
                                width: CGFloat(dotRadius) * 2,
                                height: CGFloat(dotRadius) * 2))
                    }
                }
                let particleOpacities = [0.08, 0.20, 0.42]
                for bucket in particlePaths.indices {
                    context.fill(
                        particlePaths[bucket],
                        with: .color(color.opacity(
                            particleOpacities[bucket]
                            * (0.65 + 0.35 * Double(bass)))))
                }
            }
        }
    }
}
