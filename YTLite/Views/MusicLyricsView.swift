import SwiftUI

struct SyncedLyricsView: View {
    @ObservedObject var player: PlayerController
    let lines: [SyncedLyricLine]
    let footer: String?
    /// 誤差調整（秒）。正で歌詞を早める
    let offset: Double
    /// 単語同期（文字追従）。オフなら現在行全体を光らせる
    let wordSyncOn: Bool
    /// 手動スクロール直後は自動スクロールを止める（秒）
    @State private var manualScrollAt: Date?
    /// 現在行。clockを購読すると0.25秒ごとに一覧全体が
    /// 再評価されるため、行が変わった時だけ更新する
    @State private var currentIndex: Int = -1

    init(player: PlayerController, lines: [SyncedLyricLine],
         footer: String?, offset: Double, wordSyncOn: Bool) {
        self.player = player
        self.lines = lines
        self.footer = footer
        self.offset = offset
        self.wordSyncOn = wordSyncOn
    }

    private func index(at time: Double) -> Int {
        // linesは時刻昇順。二分探索で現在行を求める
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= time + offset {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        return lo - 1
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(lines) { line in
                        let isCurrent = line.id == currentIndex
                        Group {
                            if isCurrent,
                               wordSyncOn || !line.words.isEmpty,
                               !line.text.isEmpty {
                                KaraokeLyricLineView(
                                    player: player,
                                    text: line.text,
                                    words: line.words.map { SyncedLyricWord(time: $0.time - offset, end: $0.end - offset, text: $0.text) },
                                    start: line.time - offset,
                                    end: (line.id + 1 < lines.count
                                        ? lines[line.id + 1].time
                                        : line.time + 4) - offset)
                            } else {
                                Text(line.text.isEmpty ? "♪" : line.text)
                                    .font(isCurrent
                                          ? .title3.bold() : .body)
                                    .foregroundColor(
                                        isCurrent
                                            ? .white
                                            : Color.white.opacity(0.45))
                            }
                        }
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity,
                                   alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                player.seek(
                                    to: max(line.time - offset, 0))
                                if !player.isPlaying { player.play() }
                            }
                            .id(line.id)
                    }
                    if let footer {
                        Text(footer)
                            .font(.caption).foregroundColor(.gray)
                            .padding(.top, 8)
                    }
                }
                .padding(.horizontal, 28)
                // 先頭行が上端のフェードに掛からないよう余白を持つ
                .padding(.top, 64)
                .padding(.bottom, 24)
            }
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.10),
                        .init(color: .black, location: 0.90),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { _ in manualScrollAt = Date() })
            .onChange(of: currentIndex) { _, index in
                guard index >= 0 else { return }
                if let manualScrollAt,
                   Date().timeIntervalSince(manualScrollAt) < 5 {
                    return
                }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .onReceive(player.clock.$currentTime) { time in
                let index = index(at: time)
                if index != currentIndex {
                    currentIndex = index
                }
            }
            .onAppear {
                currentIndex = index(at: player.currentTime)
                if currentIndex >= 0 {
                    proxy.scrollTo(currentIndex, anchor: .center)
                }
            }
        }
    }
}

/// 現在行の文字追従。行の開始〜次行開始の時間を文字数で
/// 割り、再生位置に応じて歌い終わった文字から白くしていく。
/// 位置は0.25秒ごとのPlaybackClock更新をアンカーに実速度で
/// 補間し（弾幕と同じ方式）、現在行だけ30fpsで描き直す。
/// 一時停止中はTimelineViewを止めるので負荷はほぼ無い
struct KaraokeLyricLineView: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    let text: String
    var words: [SyncedLyricWord] = []
    let start: Double
    let end: Double
    /// 文字と重みの累積は行ごとに一度だけ求める。
    /// 30fpsの再描画で毎回配列化・重み付けし直さない
    private let characters: [Character]
    private let cumulativeWeights: [Double]
    private let totalWeight: Double

    // 補間アンカー: (メディア時刻, その時点の壁時計, 実速度)
    @State private var anchorMedia: Double = 0
    @State private var anchorWall: Date = Date()
    @State private var anchorRate: Double = 1

    init(player: PlayerController, text: String,
         words: [SyncedLyricWord] = [],
         start: Double, end: Double) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
        self.text = text
        self.words = words
        self.start = start
        self.end = end
        let characters = Array(text)
        var cumulative: [Double] = []
        cumulative.reserveCapacity(characters.count)
        var running = 0.0
        for character in characters {
            running += Self.weight(of: character)
            cumulative.append(running)
        }
        self.characters = characters
        self.cumulativeWeights = cumulative
        self.totalWeight = running
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: !player.isPlaying)) { context in
            Text(attributed(at: interpolatedTime(at: context.date)))
                .font(.title3.bold())
        }
        .onChange(of: clock.currentTime) { _, newValue in
            // シーク等の大きな跳びは即アンカー更新、通常は緩やかに
            // 寄せる（補正を強くすると色の進みが跳んで見える）
            let predicted = interpolatedTime(at: Date())
            if abs(newValue - predicted) > 0.6 || !player.isPlaying {
                anchorMedia = newValue
            } else {
                anchorMedia = predicted + (newValue - predicted) * 0.25
            }
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
        .onChange(of: player.effectiveRate) { _, newRate in
            anchorMedia = interpolatedTime(at: Date())
            anchorWall = Date()
            anchorRate = Double(newRate)
        }
        .onChange(of: player.isPlaying) { _, _ in
            anchorMedia = player.currentTime
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
        .onAppear {
            anchorMedia = player.currentTime
            anchorWall = Date()
            anchorRate = Double(player.effectiveRate)
        }
    }

    private func interpolatedTime(at date: Date) -> Double {
        guard player.isPlaying else { return player.currentTime }
        return anchorMedia
            + date.timeIntervalSince(anchorWall) * anchorRate
    }

    /// 文字種で重み付けする。拗音・促音は短く、長音は
    /// 長く、漢字は読みが複数音になりやすいので少し重く
    private static func weight(of character: Character) -> Double {
        if character.isWhitespace { return 0.35 }
        if "。、！？!?.,…・「」『』（）()".contains(character) {
            return 0.3
        }
        if "ぁぃぅぇぉゃゅょっァィゥェォャュョッ".contains(character) {
            return 0.55
        }
        if character == "ー" { return 1.25 }
        if character.unicodeScalars.contains(where: {
            (0x4E00...0x9FFF).contains($0.value)
        }) {
            return 1.2
        }
        return 1
    }

    private func attributed(at now: Double) -> AttributedString {
        // 提供先の単語時刻がある行は推定せずそのまま使う
        if !words.isEmpty {
            var result = AttributedString()
            for (index, word) in words.enumerated() {
                // 保存済み歌詞の単語側 "v1:" 接頭辞を落とす
                var wordText = word.text
                if index == 0 {
                    let trimmed = wordText.trimmingCharacters(
                        in: .whitespaces)
                    if trimmed.count >= 3,
                       trimmed.hasPrefix("v"),
                       trimmed[trimmed.index(
                           trimmed.startIndex,
                           offsetBy: 1)].isNumber,
                       trimmed[trimmed.index(
                           trimmed.startIndex,
                           offsetBy: 2)] == ":" {
                        wordText = String(
                            trimmed.dropFirst(3))
                            .trimmingCharacters(
                                in: .whitespaces)
                    }
                }
                if wordText.isEmpty { continue }
                // 提供先の単語に末尾スペースが無いと英語が
                // 詰まって見えるため、単語間に補う
                if index > 0,
                   let prev = words[index - 1].text.last,
                   let first = word.text.first,
                   !prev.isWhitespace, !first.isWhitespace,
                   prev.isASCII, first.isASCII {
                    result += AttributedString(" ")
                }
                var part = AttributedString(wordText)
                let span = max(word.end - word.time, 0.05)
                let progress = min(
                    max((now - word.time) / span, 0), 1)
                part.foregroundColor = Color.white.opacity(
                    0.45 + 0.55 * progress)
                result += part
            }
            return result
        }
        guard totalWeight > 0 else { return AttributedString(text) }
        // 次行まで間奏等で長く空く行は、文字数から見た上限で
        // 歌い終わらせる（無音区間を色が這い続けないように）。
        // 上限より短い行は次行開始までの実時間で割る
        let span = max(end - start, 0.1)
        let duration = min(span, max(1.0, totalWeight * 0.34))
        let progress = min(max((now - start) / duration, 0), 1)
        let filled = progress * totalWeight
        // 色は「歌い終わり=白」「境界の1文字=進んだ分だけ濃く」
        // 「未了=薄い」の3区間しかない。以前は30fpsで1文字ずつ
        // AttributedStringを作って連結していたため、行が長いほど
        // CPU処理が増えていた。境界位置だけ二分探索で求め、
        // 3区間だけ作る（見た目は従来と同一）
        var lo = 0
        var hi = cumulativeWeights.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if cumulativeWeights[mid] <= filled {
                lo = mid + 1
            } else {
                hi = mid
            }
        }
        let boundary = lo
        var result = AttributedString()
        if boundary > 0 {
            var sung = AttributedString(
                String(characters[..<boundary]))
            sung.foregroundColor = Color.white
            result += sung
        }
        if boundary < characters.count {
            let cursor = boundary > 0
                ? cumulativeWeights[boundary - 1] : 0
            let weight = cumulativeWeights[boundary] - cursor
            let opacity = weight > 0
                ? 0.45 + 0.55 * (filled - cursor) / weight
                : 0.45
            var current = AttributedString(
                String(characters[boundary]))
            current.foregroundColor = Color.white.opacity(opacity)
            result += current
        }
        if boundary + 1 < characters.count {
            var rest = AttributedString(
                String(characters[(boundary + 1)...]))
            rest.foregroundColor = Color.white.opacity(0.45)
            result += rest
        }
        return result
    }
}

