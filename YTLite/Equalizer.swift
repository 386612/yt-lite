import SwiftUI
import AVFoundation

/// Music用5バンドイコライザ。波形解析と同じ音声タップ
/// （WaveformAnalyzer）の中で、解析の前にサンプルへ
/// バイクアッドフィルターを掛ける。タップはMusicの
/// 音声のみアイテムへ常時付いているため、波形オフでも
/// 効く。OFF・全バンド0dBの時は一切触らない
enum Equalizer {
    static let frequencies: [Double] = [60, 230, 910, 3600, 14000]
    static let frequencyLabels = ["60Hz", "230Hz", "910Hz",
                                  "3.6kHz", "14kHz"]
    static let presets: [(name: String, gains: [Double])] = [
        ("フラット", [0, 0, 0, 0, 0]),
        ("低音強め", [6, 4, 0, 0, 0]),
        ("ボーカル", [-2, 0, 4, 3, 0]),
        ("高音強め", [0, 0, 0, 3, 6]),
        ("ドンシャリ", [5, 2, -2, 2, 5]),
    ]

    static var isEnabled: Bool {
        UserDefaults.standard.bool(
            forKey: Settings.musicEqualizerKey)
    }

    static var gains: [Double] {
        let stored = UserDefaults.standard.array(
            forKey: Settings.musicEqualizerGainsKey)
            as? [Double] ?? []
        return (0..<frequencies.count).map { index in
            index < stored.count
                ? min(max(stored[index], -12), 12) : 0
        }
    }

    static var presetName: String {
        UserDefaults.standard.string(
            forKey: Settings.musicEqualizerPresetKey)
            ?? presets[0].name
    }

    /// 設定変更をオーディオスレッド側へ伝える版数
    private(set) static var version = 0
    private static let versionLock = NSLock()

    static func save(enabled: Bool, gains: [Double],
                     preset: String) {
        UserDefaults.standard.set(
            enabled, forKey: Settings.musicEqualizerKey)
        UserDefaults.standard.set(
            gains, forKey: Settings.musicEqualizerGainsKey)
        UserDefaults.standard.set(
            preset, forKey: Settings.musicEqualizerPresetKey)
        versionLock.lock()
        version += 1
        versionLock.unlock()
    }

    static func currentVersion() -> Int {
        versionLock.lock()
        defer { versionLock.unlock() }
        return version
    }
}

/// タップ1つ分のフィルター状態（本線と待機側で別々に持つ）
final class EqualizerState {
    struct Coefficients {
        var b0: Float = 1
        var b1: Float = 0
        var b2: Float = 0
        var a1: Float = 0
        var a2: Float = 0
    }
    struct BandState {
        var x1: Float = 0
        var x2: Float = 0
        var y1: Float = 0
        var y2: Float = 0
    }
    var version = -1
    var sampleRate: Double = 0
    var active = false
    var preamp: Float = 1
    var coefficients: [Coefficients] = []
    /// [チャンネル][バンド]
    var states: [[BandState]] = []
}

enum EqualizerProcessor {
    /// オーディオスレッドから呼ばれる。バッファへ直接
    /// フィルターを掛ける。Floatと符号付き整数PCM
    /// （16/32bit）だけ対象で、それ以外は素通り
    static func process(
        bufferList: UnsafeMutablePointer<AudioBufferList>,
        frames: Int, sampleRate: Double, channels: Int,
        isFloat: Bool, integerBits: Int,
        isInterleaved: Bool, state: EqualizerState) {
        let version = Equalizer.currentVersion()
        if state.version != version
            || state.sampleRate != sampleRate {
            rebuild(state: state, version: version,
                    sampleRate: sampleRate)
        }
        guard state.active else { return }
        let bytesPerSample = isFloat ? 4
            : (integerBits == 16 || integerBits == 32)
                ? integerBits / 8 : 0
        guard bytesPerSample > 0, channels > 0 else { return }
        let buffers = UnsafeMutableAudioBufferListPointer(
            bufferList)
        guard !buffers.isEmpty else { return }
        if state.states.count != channels {
            state.states = Array(
                repeating: Array(
                    repeating: EqualizerState.BandState(),
                    count: Equalizer.frequencies.count),
                count: channels)
        }
        func read(_ data: UnsafeMutableRawPointer,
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
        func write(_ data: UnsafeMutableRawPointer,
                   _ index: Int, _ value: Float) {
            let clamped = min(max(value, -1), 1)
            if isFloat {
                data.assumingMemoryBound(
                    to: Float.self)[index] = clamped
            } else if integerBits == 16 {
                data.assumingMemoryBound(
                    to: Int16.self)[index] =
                    Int16(clamped * 32767)
            } else {
                data.assumingMemoryBound(
                    to: Int32.self)[index] =
                    Int32(clamped * 2147483647)
            }
        }
        func filter(_ input: Float, channel: Int) -> Float {
            var value = input * state.preamp
            for band in state.coefficients.indices {
                let c = state.coefficients[band]
                var s = state.states[channel][band]
                let output = c.b0 * value + c.b1 * s.x1
                    + c.b2 * s.x2 - c.a1 * s.y1 - c.a2 * s.y2
                s.x2 = s.x1
                s.x1 = value
                s.y2 = s.y1
                s.y1 = output
                state.states[channel][band] = s
                value = output
            }
            return value
        }
        if isInterleaved {
            guard let data = buffers[0].mData,
                  Int(buffers[0].mDataByteSize)
                      >= frames * channels * bytesPerSample
            else { return }
            for frame in 0..<frames {
                for channel in 0..<channels {
                    let index = frame * channels + channel
                    write(data, index,
                          filter(read(data, index),
                                 channel: channel))
                }
            }
        } else {
            let count = min(buffers.count, channels)
            for buffer in buffers {
                guard buffer.mData != nil,
                      Int(buffer.mDataByteSize)
                          >= frames * bytesPerSample
                else { return }
            }
            for channel in 0..<count {
                let data = buffers[channel].mData!
                for frame in 0..<frames {
                    write(data, frame,
                          filter(read(data, frame),
                                 channel: channel))
                }
            }
        }
    }

    private static func rebuild(state: EqualizerState,
                                version: Int,
                                sampleRate: Double) {
        state.version = version
        state.sampleRate = sampleRate
        let gains = Equalizer.gains
        state.active = Equalizer.isEnabled
            && gains.contains { $0 != 0 }
        state.states = []
        guard state.active, sampleRate > 0 else { return }
        // 上げた分だけ全体を下げて音割れを防ぐ
        let maxGain = gains.max() ?? 0
        state.preamp = maxGain > 0
            ? Float(pow(10, -maxGain / 20)) : 1
        state.coefficients = zip(
            Equalizer.frequencies, gains).enumerated().map {
            index, pair in
            coefficients(frequency: pair.0, gainDb: pair.1,
                         sampleRate: sampleRate,
                         kind: index == 0 ? .lowShelf
                             : index == Equalizer
                                 .frequencies.count - 1
                                 ? .highShelf : .peaking)
        }
    }

    private enum Kind { case lowShelf, peaking, highShelf }

    /// RBJ Audio EQ Cookbookの係数
    private static func coefficients(
        frequency: Double, gainDb: Double,
        sampleRate: Double, kind: Kind)
        -> EqualizerState.Coefficients {
        guard gainDb != 0 else {
            return EqualizerState.Coefficients()
        }
        let a = pow(10, gainDb / 40)
        let w = 2 * Double.pi * frequency / sampleRate
        let cosW = cos(w)
        let sinW = sin(w)
        let alpha: Double
        switch kind {
        case .peaking:
            alpha = sinW / (2 * 1.1)
        case .lowShelf, .highShelf:
            let shelfSlope = 0.9
            alpha = sinW / 2 * sqrt(
                (a + 1 / a) * (1 / shelfSlope - 1) + 2)
        }
        let sqrtA = sqrt(a)
        var b0 = 0.0, b1 = 0.0, b2 = 0.0
        var a0 = 1.0, a1 = 0.0, a2 = 0.0
        switch kind {
        case .peaking:
            b0 = 1 + alpha * a
            b1 = -2 * cosW
            b2 = 1 - alpha * a
            a0 = 1 + alpha / a
            a1 = -2 * cosW
            a2 = 1 - alpha / a
        case .lowShelf:
            b0 = a * ((a + 1) - (a - 1) * cosW
                      + 2 * sqrtA * alpha)
            b1 = 2 * a * ((a - 1) - (a + 1) * cosW)
            b2 = a * ((a + 1) - (a - 1) * cosW
                      - 2 * sqrtA * alpha)
            a0 = (a + 1) + (a - 1) * cosW
                + 2 * sqrtA * alpha
            a1 = -2 * ((a - 1) + (a + 1) * cosW)
            a2 = (a + 1) + (a - 1) * cosW
                - 2 * sqrtA * alpha
        case .highShelf:
            b0 = a * ((a + 1) + (a - 1) * cosW
                      + 2 * sqrtA * alpha)
            b1 = -2 * a * ((a - 1) + (a + 1) * cosW)
            b2 = a * ((a + 1) + (a - 1) * cosW
                      - 2 * sqrtA * alpha)
            a0 = (a + 1) - (a - 1) * cosW
                + 2 * sqrtA * alpha
            a1 = 2 * ((a - 1) - (a + 1) * cosW)
            a2 = (a + 1) - (a - 1) * cosW
                - 2 * sqrtA * alpha
        }
        return EqualizerState.Coefficients(
            b0: Float(b0 / a0), b1: Float(b1 / a0),
            b2: Float(b2 / a0), a1: Float(a1 / a0),
            a2: Float(a2 / a0))
    }
}

/// イコライザ専用ページ（設定→音楽→音量→イコライザ）
struct EqualizerSettingsView: View {
    @State private var enabled = Equalizer.isEnabled
    @State private var gains = Equalizer.gains
    @State private var preset = Equalizer.presetName

    var body: some View {
        List {
            Section {
                Toggle(LK("イコライザ"), isOn: $enabled)
            }
            Section(LK("プリセット")) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(Equalizer.presets,
                                id: \.name) { item in
                            Button {
                                preset = item.name
                                gains = item.gains
                                save()
                            } label: {
                                Text(verbatim: L(item.name))
                                    .font(.subheadline)
                                    .padding(.horizontal, 14)
                                    .padding(.vertical, 7)
                                    .background(
                                        preset == item.name
                                            ? Color.primary
                                            : Color.secondary
                                                .opacity(0.2),
                                        in: Capsule())
                                    .foregroundColor(
                                        preset == item.name
                                            ? Color(UIColor
                                                .systemBackground)
                                            : .primary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                }
                .listRowInsets(EdgeInsets(
                    top: 4, leading: 16, bottom: 4,
                    trailing: 16))
            }
            Section {
                HStack(alignment: .top, spacing: 0) {
                    ForEach(gains.indices, id: \.self) { index in
                        VStack(spacing: 4) {
                            Text(verbatim: dbText(gains[index]))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .monospacedDigit()
                            Slider(
                                value: Binding(
                                    get: { gains[index] },
                                    set: { value in
                                        gains[index] =
                                            value.rounded()
                                        preset = "カスタム"
                                        save()
                                    }),
                                in: -12...12, step: 1)
                                .frame(width: 170)
                                .rotationEffect(.degrees(-90))
                                .frame(width: 44, height: 190)
                            Text(verbatim:
                                Equalizer.frequencyLabels[index])
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.vertical, 8)
            } footer: {
                Text(verbatim: L("上げた分だけ全体の音量を少し下げて、音割れを防ぎます。"))
            }
            Section {
                Button(LK("リセット"), role: .destructive) {
                    preset = Equalizer.presets[0].name
                    gains = Equalizer.presets[0].gains
                    save()
                }
                .frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(LK("イコライザ"))
        .onChange(of: enabled) { _, _ in save() }
    }

    private func dbText(_ value: Double) -> String {
        let int = Int(value.rounded())
        return int > 0 ? "+\(int)dB" : "\(int)dB"
    }

    private func save() {
        Equalizer.save(enabled: enabled, gains: gains,
                       preset: preset)
    }
}
