import Foundation
import MediaPlayer
import UIKit

/// ダイナミックアイランド／コントロールセンター／ロック画面の
/// Now Playing表示と、リモート操作（再生・一時停止・次・前・
/// シーク）の受け口。
///
/// 表示情報はMPNowPlayingInfoCenter、操作は
/// MPRemoteCommandCenterへ登録する。どちらもプロセス単位の
/// システム連携で、LiveContainerのゲストとして動いている
/// 場合にホスト側へどう出るかは実機未確認（出ない場合は
/// この登録自体は無害に無視される想定）。
///
/// 更新は状態変化時だけに絞る。再生位置は
/// MPNowPlayingInfoPropertyElapsedPlaybackTime＋再生レートから
/// システム側が補間するため、0.25秒ごとの位置監視で
/// 毎回書き直す必要はない（シーク等の位置の跳びだけ拾う）。
@MainActor
final class NowPlayingCenter {
    static let shared = NowPlayingCenter()

    /// リモート操作の実行先（PlaybackSessionが登録する）
    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    /// ロック画面等のシークバー操作（秒）
    var onSeek: ((Double) -> Void)?
    /// 長押しシーク（±秒）
    var onSkip: ((Double) -> Void)?

    private var configured = false
    /// 直近に書いた表示内容の署名。同じ内容の再書き込みを
    /// 省くため（位置監視のたびに辞書を書き直さない）
    private var lastSignature: String?
    private var lastElapsed: Double = 0
    private var lastRate: Double = 0
    private var lastUpdateAt = Date.distantPast
    /// アートワークの取得世代。曲が変わった後に古い取得が
    /// 完了しても新しい曲の表示へ混ざらないようにする
    private var artworkGeneration = 0
    private var cachedArtworkKey: String?
    private var cachedArtwork: MPMediaItemArtwork?

    private init() {}

    /// リモートコマンドを登録する（初回だけ）。
    /// ハンドラはMainActor上で実行する
    func configureIfNeeded() {
        guard !configured else { return }
        configured = true
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPlay?() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPause?() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.onTogglePlayPause?()
            }
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onNext?() }
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in self?.onPrevious?() }
            return .success
        }
        center.changePlaybackPositionCommand.addTarget {
            [weak self] event in
            guard let event =
                    event as? MPChangePlaybackPositionCommandEvent
            else { return .commandFailed }
            let position = event.positionTime
            Task { @MainActor [weak self] in
                self?.onSeek?(position)
            }
            return .success
        }
        // 長押しシーク。押し始めに±10秒だけ飛ばす
        // （押し続けの連続シークはしない）
        center.seekForwardCommand.addTarget { [weak self] event in
            guard let event = event as? MPSeekCommandEvent,
                  event.type == .beginSeeking else { return .success }
            Task { @MainActor [weak self] in self?.onSkip?(10) }
            return .success
        }
        center.seekBackwardCommand.addTarget { [weak self] event in
            guard let event = event as? MPSeekCommandEvent,
                  event.type == .beginSeeking else { return .success }
            Task { @MainActor [weak self] in self?.onSkip?(-10) }
            return .success
        }
        // 使わない操作は出さない
        center.skipForwardCommand.isEnabled = false
        center.skipBackwardCommand.isEnabled = false
        center.ratingCommand.isEnabled = false
        center.likeCommand.isEnabled = false
        center.dislikeCommand.isEnabled = false
        center.bookmarkCommand.isEnabled = false
        center.changeRepeatModeCommand.isEnabled = false
        center.changeShuffleModeCommand.isEnabled = false
        center.changePlaybackRateCommand.isEnabled = false
    }

    /// 表示を更新する。force=trueはシーク・再生／一時停止の
    /// 直後など、位置を即座に合わせ直したい時
    func update(videoID: String, title: String, artist: String,
                isMusic: Bool, isLive: Bool,
                isPlaying: Bool, rate: Double,
                duration: Double, elapsed: Double,
                artworkURL: URL?,
                canNext: Bool, canPrevious: Bool,
                canSeek: Bool, force: Bool = false) {
        configureIfNeeded()
        let signature = [
            videoID, title, artist,
            isMusic ? "music" : "video",
            isLive ? "live" : "vod",
            isPlaying ? "playing" : "paused",
            String(format: "%.2f", rate),
            String(format: "%.1f", duration),
            artworkURL?.absoluteString ?? "",
            canNext ? "next" : "-",
            canPrevious ? "prev" : "-",
            canSeek ? "seek" : "-",
        ].joined(separator: "|")
        if !force, signature == lastSignature {
            // 内容が同じなら、システム側の補間と実際の位置が
            // 大きくずれた時（シーク等）だけ書き直す
            let predicted = lastElapsed
                + Date().timeIntervalSince(lastUpdateAt) * lastRate
            if abs(elapsed - predicted) <= 2 { return }
        }
        lastSignature = signature
        lastElapsed = elapsed
        lastRate = isPlaying ? rate : 0
        lastUpdateAt = Date()

        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = true
        commands.pauseCommand.isEnabled = true
        commands.togglePlayPauseCommand.isEnabled = true
        commands.nextTrackCommand.isEnabled = canNext
        commands.previousTrackCommand.isEnabled = canPrevious
        commands.changePlaybackPositionCommand.isEnabled = canSeek
        commands.seekForwardCommand.isEnabled = canSeek
        commands.seekBackwardCommand.isEnabled = canSeek

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPNowPlayingInfoPropertyMediaType:
                (isMusic
                    ? MPNowPlayingInfoMediaType.audio
                    : MPNowPlayingInfoMediaType.video).rawValue,
            MPNowPlayingInfoPropertyIsLiveStream: isLive,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate:
                isPlaying ? rate : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: rate,
        ]
        if duration > 0, duration.isFinite, !isLive {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        // 取得済みアートワークが同じ曲のものなら即座に載せる
        // （一時停止のたびに画像が消えて戻るのを防ぐ）
        let artworkKey = artworkURL.map {
            videoID + "|" + $0.absoluteString
        }
        if let artworkKey, artworkKey == cachedArtworkKey,
           let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused

        // アートワークは後から差し込む（表示を待たせない）。
        // Musicの小さい寸法指定URLは512pxへ寄せて取り直す
        guard let artworkURL, let artworkKey,
              artworkKey != cachedArtworkKey else { return }
        artworkGeneration += 1
        let generation = artworkGeneration
        let fetchURL = Self.artworkFetchURL(artworkURL)
        Task { [weak self] in
            guard let image = await ImageCache.shared.image(
                for: fetchURL, maxPixelSize: 512) else { return }
            guard let self, generation == self.artworkGeneration
            else { return }
            let artwork = MPMediaItemArtwork(
                boundsSize: image.size) { _ in image }
            self.cachedArtworkKey = artworkKey
            self.cachedArtwork = artwork
            // 表示中の曲が同じ間だけ差し込む
            guard var current = center.nowPlayingInfo,
                  current[MPMediaItemPropertyTitle] as? String
                      == title else { return }
            current[MPMediaItemPropertyArtwork] = artwork
            center.nowPlayingInfo = current
        }
    }

    /// 表示を消す（再生終了・ショート表示中など）
    func clear() {
        guard lastSignature != nil else { return }
        lastSignature = nil
        lastElapsed = 0
        lastRate = 0
        artworkGeneration += 1
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        let commands = MPRemoteCommandCenter.shared()
        commands.playCommand.isEnabled = false
        commands.pauseCommand.isEnabled = false
        commands.togglePlayPauseCommand.isEnabled = false
        commands.nextTrackCommand.isEnabled = false
        commands.previousTrackCommand.isEnabled = false
        commands.changePlaybackPositionCommand.isEnabled = false
        commands.seekForwardCommand.isEnabled = false
        commands.seekBackwardCommand.isEnabled = false
    }

    /// googleusercontent系の寸法指定（=w120-h120-...）を
    /// 512pxへ書き換える。それ以外はそのまま。
    /// 動画サムネイル（16:9等）のw/hを両方512にすると
    /// 黒帯で埋めた正方形が返るため、元の縦横比を保って
    /// 長辺を512にし、埋め草指定（p）も外す
    private static func artworkFetchURL(_ url: URL) -> URL {
        let text = url.absoluteString
        guard text.contains("googleusercontent.com"),
              let equal = text.lastIndex(of: "="),
              !text[text.index(after: equal)...].contains("/")
        else { return url }
        let size = 512
        let head = String(text[...equal])
        let rawParts = text[text.index(after: equal)...]
            .split(separator: "-").map(String.init)
        func dimension(_ key: Character) -> Int? {
            for part in rawParts where part.first == key {
                let digits = part.dropFirst()
                if !digits.isEmpty,
                   digits.allSatisfy(\.isNumber) {
                    return Int(digits)
                }
            }
            return nil
        }
        let originalWidth = dimension("w")
        let originalHeight = dimension("h")
        let isSquare = originalWidth == nil
            || originalHeight == nil
            || originalWidth == originalHeight
        var targetWidth = size
        var targetHeight = size
        if let originalWidth, let originalHeight,
           originalWidth > 0, originalHeight > 0,
           originalWidth != originalHeight {
            if originalWidth > originalHeight {
                targetHeight = max(
                    1, (size * originalHeight
                        + originalWidth / 2) / originalWidth)
            } else {
                targetWidth = max(
                    1, (size * originalWidth
                        + originalHeight / 2) / originalHeight)
            }
        }
        let parts = rawParts.compactMap { part -> String? in
            let digits = part.dropFirst()
            guard let first = part.first,
                  "whs".contains(first),
                  !digits.isEmpty,
                  digits.allSatisfy(\.isNumber) else {
                return (!isSquare && part == "p") ? nil : part
            }
            switch first {
            case "w": return "w\(targetWidth)"
            case "h": return "h\(targetHeight)"
            default: return "s\(size)"
            }
        }
        return URL(string: head + parts.joined(separator: "-")) ?? url
    }
}
