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
/// 半分重ねる）、表示への通知は約60fpsに間引く（棒・膜とも）。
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

    /// 帯域ごとのレベル0〜1（低音→高音）
    @Published private(set) var levels: [Float] =
        Array(repeating: 0, count: bandCount)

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
        levels = Array(repeating: 0, count: Self.bandCount)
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
                self.levels = current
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
            self?.levels = current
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

    var body: some View {
        Canvas { context, size in
            let center = CGPoint(x: size.width / 2,
                                 y: size.height / 2)
            let baseRadius = min(size.width, size.height) * 0.40
            let maxReach = min(size.width, size.height) * 0.085
            let levels = analyzer.levels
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
                // NCS風: 左右対称にし（低音が上、高音が下）、
                // 膜全体が低音で脈打ち、外側へだけ波打つ。
                // 単純な滑らかな円にならないよう、帯域の山谷を
                // ほぼそのまま残し（平滑化は最小限）、帯域を
                // ずらした波を重ねて細かい凹凸を作る。さらに
                // ずらし量の違う輪を内側に2枚重ね、波同士が
                // 交差して複雑に揺れて見えるようにする。
                // 発光は太い線を薄く重ねて作る（ぼかしより軽い）
                guard levels.count > 2 else { break }
                // 平滑化はごく弱く（山谷を潰さない）
                var smoothed: [Float] = []
                for index in levels.indices {
                    let prev = levels[(index + levels.count - 1)
                                      % levels.count]
                    let next = levels[(index + 1) % levels.count]
                    smoothed.append(prev * 0.12
                                    + levels[index] * 0.76
                                    + next * 0.12)
                }
                // 低音の平均で膜全体を脈打たせる。中音でも
                // わずかに膨らませ、単調な脈動にしない
                let bass = smoothed.prefix(8).reduce(0, +) / 8
                let mid = smoothed[8..<24].reduce(0, +) / 16
                let pulsedBase = baseRadius
                    * (1 + CGFloat(bass) * 0.045
                       + CGFloat(mid) * 0.012)
                // distance 0（上）〜1（下）で帯域を引く。
                // shift分ずらして折り返すと、同じスペクトラム
                // から位相の違う波が作れる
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
                func membranePath(reachScale: CGFloat,
                                  shift: Double,
                                  detail: CGFloat,
                                  spiky: Bool) -> Path {
                    // 点を増やして帯域ごとの山谷を拾う
                    let pointCount = 256
                    var points: [CGPoint] = []
                    points.reserveCapacity(pointCount)
                    for index in 0..<pointCount {
                        let fraction = Double(index)
                            / Double(pointCount)
                        let angle = -Double.pi / 2
                            + fraction * 2 * Double.pi
                        // 上を0、下を1として左右対称に帯域を引く
                        let distance = min(fraction, 1 - fraction)
                            * 2
                        let main = bandLevel(distance: distance,
                                             shift: shift)
                        // 帯域を大きくずらした波と、逆向きに
                        // ずらした波を薄く重ね、1本の波では
                        // 出ない細かい揺れを作る
                        let overlayA = bandLevel(
                            distance: distance,
                            shift: shift + 0.31)
                        let overlayB = bandLevel(
                            distance: distance,
                            shift: shift - 0.17)
                        var level = main * 0.62
                            + overlayA * 0.23
                            + overlayB * 0.15
                        // 隣帯域との差を強調して棘っぽい
                        // 山谷を立てる（detail分だけ）
                        let neighbor = bandLevel(
                            distance: distance,
                            shift: shift + 2.0
                                / Double(smoothed.count))
                        level += (main - neighbor)
                            * Float(detail)
                        level = min(max(level, 0), 1)
                        // 小さい波も見えるよう持ち上げる
                        let shaped = pow(level, 0.82)
                        let radius = pulsedBase
                            + CGFloat(shaped)
                            * maxReach * reachScale
                        points.append(CGPoint(
                            x: center.x
                                + CGFloat(cos(angle)) * radius,
                            y: center.y
                                + CGFloat(sin(angle)) * radius))
                    }
                    var path = Path()
                    if spiky {
                        // 外側の縁は直線でつないで山谷を
                        // 丸めない（NCSの棘っぽさ）
                        path.move(to: points[0])
                        for point in points.dropFirst() {
                            path.addLine(to: point)
                        }
                        path.closeSubpath()
                    } else {
                        for index in points.indices {
                            let current = points[index]
                            let next = points[(index + 1)
                                              % points.count]
                            let mid = CGPoint(
                                x: (current.x + next.x) / 2,
                                y: (current.y + next.y) / 2)
                            if index == 0 {
                                path.move(to: mid)
                            } else {
                                path.addQuadCurve(to: mid,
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
                    }
                    return path
                }
                let path = membranePath(reachScale: 1.12,
                                        shift: 0,
                                        detail: 0.55,
                                        spiky: true)
                // 発光（外側ほど薄く太く）
                context.stroke(
                    path,
                    with: .color(color.opacity(0.10)),
                    style: StrokeStyle(lineWidth: 12,
                                       lineJoin: .round))
                context.stroke(
                    path,
                    with: .color(color.opacity(0.18)),
                    style: StrokeStyle(lineWidth: 6,
                                       lineJoin: .round))
                // 中心が濃く縁で薄れる塗り
                context.fill(
                    path,
                    with: .radialGradient(
                        Gradient(colors: [
                            color.opacity(0.38),
                            color.opacity(0.10),
                        ]),
                        center: center,
                        startRadius: pulsedBase * 0.55,
                        endRadius: pulsedBase + maxReach))
                // 内側の残響の輪。ずらし量を変えて外側の波と
                // 交差させ、複雑に揺れて見せる
                context.stroke(
                    membranePath(reachScale: 0.82,
                                 shift: 0.23,
                                 detail: 0.4,
                                 spiky: false),
                    with: .color(color.opacity(0.45)),
                    lineWidth: 1.5)
                context.stroke(
                    membranePath(reachScale: 0.55,
                                 shift: -0.14,
                                 detail: 0.3,
                                 spiky: false),
                    with: .color(color.opacity(0.30)),
                    lineWidth: 1.2)
                // 明るい縁
                context.stroke(path,
                               with: .color(color.opacity(0.95)),
                               lineWidth: 2.5)
            }
        }
        .allowsHitTesting(false)
    }
}
