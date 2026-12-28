import SwiftUI

struct SyncedLyricsView: View {
    /// player全体を購読すると再生状態の変化のたびに
    /// 歌詞一覧全体が再評価される。位置はclockの
    /// onReceiveで受け、行が変わった時だけ状態を書く
    let player: PlayerController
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
    /// 間奏中なら、その間奏の直前の行番号（前奏は-1）。
    /// ドットのアニメーションと追従スクロールに使う
    @State private var activeGapAfter: Int?
    /// 手動スクロールで自動追従を止めた分。止めている間に
    /// 行が進んだ／5秒経った時点で現在位置へ戻すため
    @State private var needsRescroll = false
    /// 表示開始時の現在行への配置が済んだか。済むまで
    /// 隠し、先頭が見えてから現在行へ送られる動きを
    /// 見せない（キューシートと同じ方式）
    @State private var didInitialScroll = false
    /// 間奏表示（"off" / "dots" / "bar"）
    @AppStorage(Settings.interludeStyleKey)
    private var interludeStyle = "dots"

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

    /// 間奏とみなす行間の空き（秒）
    private static let gapThreshold: Double = 14

    /// afterより後ろの最初の非空行の番号
    private func nextNonEmptyIndex(after: Int) -> Int? {
        var index = after + 1
        while index < lines.count {
            if !lines[index].text.isEmpty { return index }
            index += 1
        }
        return nil
    }

    /// 行 after の後ろ（after=-1 は冒頭の前奏）に
    /// 間奏ドット行を入れるか。空行（♪行）で間奏を
    /// 表す歌詞でも、非空行同士の空きで判定する
    private func hasGap(after: Int) -> Bool {
        guard interludeStyle != "off" else { return false }
        guard let next = nextNonEmptyIndex(after: after)
        else { return false }
        if after < 0 {
            return lines[next].time - offset
                >= Self.gapThreshold
        }
        guard !lines[after].text.isEmpty else {
            return false
        }
        return lines[next].time - lines[after].time
            >= Self.gapThreshold
    }

    /// 間奏の開始時刻（歌詞時刻系）。直前の行を歌い終わる
    /// 目安からドットを動かし始める。単語時刻があれば
    /// 最後の単語の終わり、無ければ文字数からの推定
    /// （カラオケ色付けの上限と同じ係数）
    private func gapStart(after: Int,
                          nextIndex: Int? = nil) -> Double {
        if after < 0 { return offset }
        let line = lines[after]
        let end = nextIndex.map { lines[$0].time }
            ?? gapEnd(after: after)
        let gap = end - line.time
        let sung: Double
        if let lastEnd = line.words.map(\.end).max(),
           lastEnd > line.time {
            sung = lastEnd - line.time
        } else {
            sung = max(3, Double(line.text.count) * 0.34)
        }
        return line.time + min(sung, max(gap - 1.5, 0))
    }

    /// 間奏の終了時刻（歌詞時刻系）。次の非空行の開始
    private func gapEnd(after: Int) -> Double {
        guard let next = nextNonEmptyIndex(after: after)
        else { return offset }
        return lines[next].time
    }

    /// 再生位置 time で間奏中なら直前の行番号を返す
    private func activeGap(at time: Double,
                           index: Int) -> Int? {
        if index < 0 {
            return hasGap(after: -1) ? -1 : nil
        }
        // 空行の間は直前の非空行の間奏として扱う
        var after = index
        while after >= 0, lines[after].text.isEmpty {
            after -= 1
        }
        guard hasGap(after: after),
              time + offset >= gapStart(after: after) else {
            return nil
        }
        return after
    }

    /// 歌詞行と間奏ドット行を混ぜた表示行。
    /// 次の非空行を後ろから1回で求めておく
    /// （行ごとに前方走査すると空行が多い歌詞で
    /// O(n²)になる）。間奏の開始・終了もここで
    /// 求めて行に持たせ、bodyで再計算しない
    private var rows: [LyricRow] {
        guard interludeStyle != "off" else {
            return lines.enumerated().map {
                .line($0.offset, $0.element)
            }
        }
        // nextNonEmpty[i] = i以降の最初の非空行番号
        var nextNonEmpty = [Int?](repeating: nil,
                                  count: lines.count + 1)
        var next: Int?
        for index in stride(from: lines.count - 1,
                            through: 0, by: -1) {
            if !lines[index].text.isEmpty { next = index }
            nextNonEmpty[index] = next
        }
        func gap(after: Int) -> LyricRow? {
            let nextIndex = after + 1 < lines.count
                ? nextNonEmpty[after + 1] : nil
            guard let nextIndex else { return nil }
            if after < 0 {
                guard lines[nextIndex].time - offset
                        >= Self.gapThreshold else { return nil }
                return .gap(after: -1,
                            start: 0,
                            end: lines[nextIndex].time - offset)
            }
            guard !lines[after].text.isEmpty,
                  lines[nextIndex].time - lines[after].time
                      >= Self.gapThreshold else { return nil }
            return .gap(after: after,
                        start: gapStart(after: after,
                                        nextIndex: nextIndex)
                            - offset,
                        end: lines[nextIndex].time - offset)
        }
        var result: [LyricRow] = []
        result.reserveCapacity(lines.count + 4)
        // 間奏内かどうかは直前の非空行で決まるため、
        // 同じ判定を空行ごとに繰り返さない
        var previousHasGap = false
        if let row = gap(after: -1) {
            result.append(row)
            previousHasGap = true
        }
        for (index, line) in lines.enumerated() {
            if line.text.isEmpty {
                // ドットを出す間奏内の空行は♪と
                // 二重表示になるため出さない
                if !previousHasGap {
                    result.append(.line(index, line))
                }
                continue
            }
            result.append(.line(index, line))
            if let row = gap(after: index) {
                result.append(row)
                previousHasGap = true
            } else {
                previousHasGap = false
            }
        }
        return result
    }

    private var shouldAutoScroll: Bool {
        guard let manualScrollAt else { return true }
        return Date().timeIntervalSince(manualScrollAt) >= 5
    }

    /// 再生位置から現在行・間奏中を合わせ直す
    private func refreshCurrentPosition() {
        currentIndex = index(at: player.currentTime)
        activeGapAfter = activeGap(
            at: player.currentTime, index: currentIndex)
    }

    /// 表示開始時の配置。アニメーションなしで現在行
    /// （間奏中はドット行）を中央へ置く。前奏で
    /// 現在行が無い時は先頭のまま
    private func scrollToCurrentWithoutAnimation(
        _ proxy: ScrollViewProxy) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            if let gap = activeGapAfter {
                proxy.scrollTo("gap-\(gap)", anchor: .center)
            } else if currentIndex >= 0 {
                proxy.scrollTo(currentIndex, anchor: .center)
            }
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 18) {
                    ForEach(rows) { row in
                        if case .gap(let after, let start,
                                     let end) = row {
                            Group {
                                if interludeStyle == "bar" {
                                    InterludeBarView(
                                        player: player,
                                        active: activeGapAfter
                                            == after,
                                        start: start, end: end)
                                } else {
                                    InterludeDotsView(
                                        player: player,
                                        active: activeGapAfter
                                            == after,
                                        start: start, end: end)
                                }
                            }
                                .frame(maxWidth: .infinity,
                                       alignment: .leading)
                                .contentShape(Rectangle())
                                .onTapGesture {
                                    player.seek(to: max(start, 0))
                                    if !player.isPlaying {
                                        player.play()
                                    }
                                }
                                .accessibilityLabel(L("間奏"))
                                .accessibilityAddTraits(.isButton)
                                .id(row.id)
                        } else if case .line(let lineIndex,
                                              let line) = row {
                        let isCurrent = lineIndex == currentIndex
                        Group {
                            if wordSyncOn || !line.words.isEmpty,
                               !line.text.isEmpty {
                                // 現在行かどうかでビューを
                                // 差し替えると色・大きさの
                                // 変化が跳ぶため、同じビューで
                                // isCurrentだけ切り替える
                                KaraokeLyricLineView(
                                    player: player,
                                    isCurrent: isCurrent,
                                    text: line.text,
                                    words: line.words.map { SyncedLyricWord(time: $0.time - offset, end: $0.end - offset, text: $0.text) },
                                    start: line.time - offset,
                                    end: (lineIndex + 1 < lines.count
                                        ? lines[lineIndex + 1].time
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
                            .accessibilityLabel(
                                line.text.isEmpty
                                    ? L("間奏") : line.text)
                            .accessibilityAddTraits(
                                isCurrent
                                    ? [.isButton, .isSelected]
                                    : .isButton)
                            .id(lineIndex)
                        }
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
            // 現在行への配置が済むまで隠す。遅らせて
            // 見せると先頭が見えてから現在行へ飛んでしまう
            .opacity(didInitialScroll ? 1 : 0)
            .animation(.easeOut(duration: 0.15),
                       value: didInitialScroll)
            .allowsHitTesting(didInitialScroll)
            .simultaneousGesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { _ in
                        // 移動のたびに状態を書くと一覧全体が
                        // 再評価される。0.75秒に1回で十分
                        // （自動追従の停止は5秒なので、
                        // ドラッグ中は更新され続ける）
                        let now = Date()
                        if manualScrollAt.map({
                            now.timeIntervalSince($0) >= 0.75
                        }) ?? true {
                            manualScrollAt = now
                        }
                    }
                    .onEnded { _ in
                        manualScrollAt = Date()
                        needsRescroll = true
                    })
            .onChange(of: currentIndex) { _, index in
                // 表示開始時の配置前は送らない（配置側が
                // アニメーションなしで現在行へ置く）
                guard didInitialScroll else { return }
                if index < 0 {
                    // 冒頭へ戻した時は先頭行へ戻す
                    // （前奏間奏がある時は間奏側が送る）
                    guard activeGapAfter == nil,
                          !lines.isEmpty else { return }
                    guard shouldAutoScroll else {
                        needsRescroll = true
                        return
                    }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo(0, anchor: .center)
                    }
                    return
                }
                guard shouldAutoScroll else {
                    needsRescroll = true
                    return
                }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
            .onChange(of: activeGapAfter) { _, gap in
                guard didInitialScroll, let gap else { return }
                guard shouldAutoScroll else {
                    needsRescroll = true
                    return
                }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo("gap-\(gap)", anchor: .center)
                }
            }
            .onReceive(player.clock.$currentTime) { time in
                let index = index(at: time)
                if index != currentIndex {
                    currentIndex = index
                }
                let gap = activeGap(at: time, index: index)
                if gap != activeGapAfter {
                    activeGapAfter = gap
                }
                // 手動スクロールで止めた追従は、行が
                // 変わらなくても5秒経ったら現在位置へ戻す
                // （長い行・間奏で戻らない穴を塞ぐ）
                if didInitialScroll, needsRescroll,
                   shouldAutoScroll {
                    needsRescroll = false
                    withAnimation(.easeInOut(duration: 0.35)) {
                        if let gap {
                            proxy.scrollTo("gap-\(gap)",
                                           anchor: .center)
                        } else if index >= 0 {
                            proxy.scrollTo(index,
                                           anchor: .center)
                        } else if !lines.isEmpty {
                            proxy.scrollTo(0, anchor: .center)
                        }
                    }
                }
            }
            .onAppear {
                guard !didInitialScroll else { return }
                refreshCurrentPosition()
                // レイアウト後に現在行へ置き、もう1回
                // 置いてから出す（遠い行では1回目で
                // 位置が定まらない場合の保険。キュー
                // シートと同じ方式）。配置の間に再生位置が
                // 動いてもずれないよう毎回合わせ直す
                DispatchQueue.main.async {
                    refreshCurrentPosition()
                    scrollToCurrentWithoutAnimation(proxy)
                    DispatchQueue.main.async {
                        refreshCurrentPosition()
                        scrollToCurrentWithoutAnimation(proxy)
                        didInitialScroll = true
                    }
                }
            }
        }
    }
}

/// 補間アンカー（メディア時刻、その時点の壁時計、実速度）。
/// カラオケ行・間奏ドット・間奏バーで共通に使う
private struct InterpolatedAnchor {
    var media: Double = 0
    var wall: Date = Date()
    var rate: Double = 1

    mutating func reset(media: Double, rate: Double) {
        self.media = media
        wall = Date()
        self.rate = rate
    }

    /// clock更新への追従。大きな跳びは即合わせ、
    /// 通常は緩やかに寄せる（補正を強くすると
    /// 色・ドットの進みが跳んで見える）
    mutating func follow(clockTime: Double, playing: Bool,
                         rate: Double) {
        let predicted = time(at: Date(), playing: true,
                             fallback: clockTime)
        if abs(clockTime - predicted) > 0.6 || !playing {
            media = clockTime
        } else {
            media = predicted + (clockTime - predicted) * 0.25
        }
        wall = Date()
        self.rate = rate
    }

    func time(at date: Date, playing: Bool,
              fallback: Double) -> Double {
        guard playing else { return fallback }
        return media + date.timeIntervalSince(wall) * rate
    }
}

/// 現在行の文字追従。行の開始〜次行開始の時間を文字数で
/// 割り、再生位置に応じて歌い終わった文字から白くしていく。
/// 位置は0.25秒ごとのPlaybackClock更新をアンカーに実速度で
/// 補間し（弾幕と同じ方式）、現在行だけ30fpsで描き直す。
/// 一時停止中はTimelineViewを止めるので負荷はほぼ無い
struct KaraokeLyricLineView: View {
    /// player／clockを購読すると非現在行まで0.25秒ごとに
    /// 再評価される。onReceiveで受け、現在行の時だけ
    /// 状態を書く（非現在行は再描画されない）
    let player: PlayerController
    @State private var isPlaying: Bool
    /// 現在行でなければ薄い通常表示にし、30fps描画も止める
    let isCurrent: Bool
    let text: String
    var words: [SyncedLyricWord] = []
    let start: Double
    let end: Double
    /// 文字と重みの累積は行ごとに一度だけ求める。
    /// 30fpsの再描画で毎回配列化・重み付けし直さない
    private let characters: [Character]
    private let cumulativeWeights: [Double]
    private let totalWeight: Double

    @State private var anchor = InterpolatedAnchor()
    /// 単語表示の前計算（接頭辞除去・空白補い済み）。
    /// 30fpsの再描画で文字列処理を繰り返さない
    private let preparedWords: [PreparedWord]
    /// 単語が時刻順に重ならず並んでいるか。
    /// 並んでいれば歌い終わり／境界／未了の3区間で描ける
    private let wordsAreSequential: Bool

    private struct PreparedWord {
        let time: Double
        let end: Double
        let text: String
    }

    init(player: PlayerController, isCurrent: Bool,
         text: String,
         words: [SyncedLyricWord] = [],
         start: Double, end: Double) {
        self.player = player
        _isPlaying = State(initialValue: player.isPlaying)
        self.isCurrent = isCurrent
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
        var prepared: [PreparedWord] = []
        prepared.reserveCapacity(words.count)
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
                    wordText = String(trimmed.dropFirst(3))
                        .trimmingCharacters(in: .whitespaces)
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
                wordText = " " + wordText
            }
            prepared.append(PreparedWord(
                time: word.time, end: word.end,
                text: wordText))
        }
        self.preparedWords = prepared
        self.wordsAreSequential = zip(prepared, prepared.dropFirst())
            .allSatisfy { $0.end <= $1.time + 0.001 }
    }

    /// 現在行でない間の表示。カラオケ開始直後の
    /// 未了色（白45%）と揃え、切り替えで色が跳ばない
    private var dimmedText: AttributedString {
        var result = AttributedString(text)
        result.foregroundColor = Color.white.opacity(0.45)
        return result
    }

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0,
                                paused: !isPlaying
                                    || !isCurrent)) { context in
            Text(isCurrent
                 ? attributed(at: interpolatedTime(at: context.date))
                 : dimmedText)
        }
        .font(isCurrent ? .title3.bold() : .body)
        .onChange(of: isCurrent) { _, current in
            // 現在行になった時点で補間アンカーを合わせ直す
            // （非現在行の間はclock更新を受けていない）
            guard current else { return }
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
        .onReceive(player.clock.$currentTime) { newValue in
            guard isCurrent else { return }
            anchor.follow(clockTime: newValue,
                          playing: isPlaying,
                          rate: Double(player.effectiveRate))
        }
        .onReceive(player.$effectiveRate) { newRate in
            guard isCurrent else { return }
            anchor.reset(media: interpolatedTime(at: Date()),
                         rate: Double(newRate))
        }
        .onReceive(player.$isPlaying) { playing in
            if isPlaying != playing { isPlaying = playing }
            guard isCurrent else { return }
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
        .onAppear {
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
    }

    private func interpolatedTime(at date: Date) -> Double {
        anchor.time(at: date, playing: isPlaying,
                    fallback: player.currentTime)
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
        // 提供先の単語時刻がある行は推定せずそのまま使う。
        // 文字列処理は前計算済み。単語が重ならず並んで
        // いれば、色は歌い終わり／境界の1単語／未了の
        // 3区間しかないため、30fpsで全単語分の
        // AttributedStringを作らない
        if !preparedWords.isEmpty {
            if wordsAreSequential {
                var lo = 0
                var hi = preparedWords.count
                while lo < hi {
                    let mid = (lo + hi) / 2
                    if preparedWords[mid].end <= now {
                        lo = mid + 1
                    } else {
                        hi = mid
                    }
                }
                let boundary = lo
                var result = AttributedString()
                if boundary > 0 {
                    var sung = AttributedString(
                        preparedWords[..<boundary]
                            .map(\.text).joined())
                    sung.foregroundColor = Color.white
                    result += sung
                }
                if boundary < preparedWords.count {
                    let word = preparedWords[boundary]
                    let span = max(word.end - word.time, 0.05)
                    let progress = min(
                        max((now - word.time) / span, 0), 1)
                    var current = AttributedString(word.text)
                    current.foregroundColor = Color.white
                        .opacity(0.45 + 0.55 * progress)
                    result += current
                }
                if boundary + 1 < preparedWords.count {
                    var rest = AttributedString(
                        preparedWords[(boundary + 1)...]
                            .map(\.text).joined())
                    rest.foregroundColor = Color.white
                        .opacity(0.45)
                    result += rest
                }
                return result
            }
            var result = AttributedString()
            for word in preparedWords {
                var part = AttributedString(word.text)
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


/// 歌詞の表示行。間奏ドット行は直前の行番号で識別する
/// （前奏は-1）
private enum LyricRow: Identifiable {
    /// 行番号と行。現在行判定・スクロール先は保存済み
    /// 歌詞のid（旧形式では全行0等があり得る）ではなく
    /// 配列の位置で持つ
    case line(Int, SyncedLyricLine)
    /// 間奏（直前の行番号、開始・終了のメディア時刻）
    case gap(after: Int, start: Double, end: Double)

    var id: String {
        switch self {
        case .line(let index, _): return "line-\(index)"
        case .gap(let after, _, _): return "gap-\(after)"
        }
    }
}

/// 間奏の弾むドット（Apple Music風）。前後の歌詞と
/// 重ならないよう間奏の前後1秒は静止し、残りの
/// 時間で1個目→2個目→3個目と順に、弾みながら
/// 濃くなる（8秒の間奏なら1個あたり2秒）。
/// 間奏中かつ再生中だけ30fpsで描き直し、それ以外は
/// 静止表示にする。LazyVStack内なので画面外の行は
/// 生成されない。再生位置はカラオケ行と同じく
/// 0.25秒ごとのclock更新をアンカーに補間する
private struct InterludeDotsView: View {
    /// 非アクティブな間奏までclockで再描画しないよう
    /// 購読せずonReceiveで受ける（アクティブ時だけ書く）
    let player: PlayerController
    @State private var isPlaying: Bool
    let active: Bool
    /// 間奏の開始・終了（メディア時刻）
    let start: Double
    let end: Double

    @State private var anchor = InterpolatedAnchor()

    init(player: PlayerController, active: Bool,
         start: Double, end: Double) {
        self.player = player
        _isPlaying = State(initialValue: player.isPlaying)
        self.active = active
        self.start = start
        self.end = end
    }

    private var playing: Bool { isPlaying }

    var body: some View {
        TimelineView(
            .animation(minimumInterval: 1.0 / 30.0,
                       paused: !(active && playing))
        ) { context in
            let progress = gapProgress(
                at: interpolatedTime(at: context.date))
            HStack(spacing: 10) {
                ForEach(0..<3, id: \.self) { index in
                    Circle()
                        .fill(Color.white.opacity(
                            dotOpacity(index: index,
                                       progress: progress)))
                        .frame(width: 11, height: 11)
                        .offset(y: bounce(
                            index: index, progress: progress))
                }
            }
            .frame(height: 30)
        }
        .onChange(of: active) { _, nowActive in
            // アクティブになった時点でアンカーを合わせ直す
            // （非アクティブの間はclock更新を受けていない）
            guard nowActive else { return }
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
        .onReceive(player.clock.$currentTime) { newValue in
            guard active else { return }
            anchor.follow(clockTime: newValue,
                          playing: playing,
                          rate: Double(player.effectiveRate))
        }
        .onReceive(player.$effectiveRate) { newRate in
            // 再生速度の変更に間奏の進みも追従させる
            guard active else { return }
            anchor.reset(media: interpolatedTime(at: Date()),
                         rate: Double(newRate))
        }
        .onReceive(player.$isPlaying) { playing in
            if isPlaying != playing { isPlaying = playing }
            guard active else { return }
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
        .onAppear {
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
    }

    private func interpolatedTime(at date: Date) -> Double {
        anchor.time(at: date, playing: playing,
                    fallback: player.currentTime)
    }

    /// 間奏の進行率0〜1。間奏中でなければ0。
    /// 前後1秒は余白として進行させず（ドット静止・
    /// 濃さもそのまま）、残りを3等分して進める。
    /// 余白を引くと残らないほど短い場合は、凍結して
    /// 見えないよう余白を比例的に縮める
    private func gapProgress(at now: Double) -> Double {
        guard active else { return 0 }
        let span = max(end - start, 0.1)
        let padding = min(1, span / 4)
        let activeSpan = span - padding * 2
        return min(max((now - start - padding)
                       / activeSpan, 0), 1)
    }

    /// 進行率を3等分し、ドットごとに順に濃くする
    private func dotOpacity(index: Int,
                            progress: Double) -> Double {
        let local = min(max(progress * 3 - Double(index), 0), 1)
        return 0.35 + 0.6 * local
    }

    /// 濃くなるのと同じ進行で順に弾む。進行率を
    /// 3等分し、自分の区間（8秒の間奏なら前後の
    /// 余白を引いて2秒）の間だけ1回弾んで、
    /// 区間の終わりで着地する。
    /// 前後のドットは静止する。一時停止中は進行率が
    /// 止まるので、弾みもその位置で止まる
    private func bounce(index: Int,
                        progress: Double) -> Double {
        guard active else { return 0 }
        let local = progress * 3 - Double(index)
        guard local > 0, local < 1 else { return 0 }
        return -sin(local * .pi) * 7
    }
}

/// 間奏の進捗バー。ドットと同じ区間・余白で、
/// 横バーの白い部分が間奏の進行で伸びる。
/// 間奏中かつ再生中だけ30fpsで描き直す
private struct InterludeBarView: View {
    /// 非アクティブな間奏までclockで再描画しないよう
    /// 購読せずonReceiveで受ける（アクティブ時だけ書く）
    let player: PlayerController
    @State private var isPlaying: Bool
    let active: Bool
    let start: Double
    let end: Double

    @State private var anchor = InterpolatedAnchor()

    init(player: PlayerController, active: Bool,
         start: Double, end: Double) {
        self.player = player
        _isPlaying = State(initialValue: player.isPlaying)
        self.active = active
        self.start = start
        self.end = end
    }

    private var playing: Bool { isPlaying }

    var body: some View {
        TimelineView(
            .animation(minimumInterval: 1.0 / 30.0,
                       paused: !(active && playing))
        ) { context in
            let progress = gapProgress(
                at: interpolatedTime(at: context.date))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.white.opacity(0.25))
                    Capsule()
                        .fill(Color.white.opacity(0.95))
                        .frame(width: geo.size.width
                               * progress)
                }
            }
            .frame(height: 4)
            .padding(.vertical, 13)
        }
        .onChange(of: active) { _, nowActive in
            // アクティブになった時点でアンカーを合わせ直す
            // （非アクティブの間はclock更新を受けていない）
            guard nowActive else { return }
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
        .onReceive(player.clock.$currentTime) { newValue in
            guard active else { return }
            anchor.follow(clockTime: newValue,
                          playing: playing,
                          rate: Double(player.effectiveRate))
        }
        .onReceive(player.$effectiveRate) { newRate in
            // 再生速度の変更に間奏の進みも追従させる
            guard active else { return }
            anchor.reset(media: interpolatedTime(at: Date()),
                         rate: Double(newRate))
        }
        .onReceive(player.$isPlaying) { playing in
            if isPlaying != playing { isPlaying = playing }
            guard active else { return }
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
        .onAppear {
            anchor.reset(media: player.currentTime,
                         rate: Double(player.effectiveRate))
        }
    }

    private func interpolatedTime(at date: Date) -> Double {
        anchor.time(at: date, playing: playing,
                    fallback: player.currentTime)
    }

    /// ドットと同じ進行率（前後1秒は余白）
    private func gapProgress(at now: Double) -> Double {
        guard active else { return 0 }
        let span = max(end - start, 0.1)
        let padding = min(1, span / 4)
        let activeSpan = span - padding * 2
        return min(max((now - start - padding)
                       / activeSpan, 0), 1)
    }
}
