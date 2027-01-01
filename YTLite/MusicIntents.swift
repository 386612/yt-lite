import AppIntents
import CryptoKit
import Foundation
import ImageIO
import UIKit
import WidgetKit

/// iOSショートカット（App Intents）連携。Music関連の操作を
/// 純正ショートカットアプリ／Siriへ出す。
///
/// プレイリスト（いいねした曲・オフライン含む）の再生は
/// AudioPlaybackIntentとして裏で実行し、
/// 「アプリを開く」トグルがオンの時だけ前面へ出す
/// （iOS 26のsupportedModes＋continueInForeground。
/// それより前では前面化できず、次にアプリを開いた時に
/// Music画面へ切り替わる）。再生／一時停止・次曲・前曲は
/// アプリを開かずに実行する（再生中でプロセスが
/// 生きている場合のみ効く）。
///
/// LiveContainer等のゲスト実行では、システムがゲストアプリの
/// App Intentsを登録しない可能性があり、その場合は
/// ショートカットアプリに項目自体が出ない（実機未確認）。
///
/// 設定アプリの「Siri」行はSiriKit認可の表示で、署名に
/// com.apple.developer.siri（Siri capability）が入った時だけ
/// 出る。App Intents自体はentitlement不要で、設定行が無くても
/// ショートカット／Siriフレーズは使える想定。無料Apple IDの
/// Personal TeamはSiri capabilityを付与できないため、無料
/// サイドロードでは設定行が出ない（有料証明書で署名し、
/// entitlementが保持された場合のみ出る）。

/// ショートカットからMusicViewへ渡す操作。
/// キューはMusicViewの@Stateにあるため、ここでは
/// 「何を再生するか」だけを保持し、実行はMusicView側で行う
enum MusicShortcutCommand: Equatable {
    case playPlaylist(id: String, shuffle: Bool, opensMusic: Bool)
    case nextTrack
    case previousTrack

    /// Music画面へ切り替える操作か
    var opensMusic: Bool {
        switch self {
        case .playPlaylist(_, _, let opensMusic): return opensMusic
        case .nextTrack, .previousTrack: return false
        }
    }

    /// Musicの実行系（キューを持つMusicView）を階層に
    /// 入れる必要がある操作か。アプリを開かない再生でも、
    /// 実行系が無いとコマンドが消費されず再生が始まらない
    var needsMusicExecution: Bool {
        switch self {
        case .playPlaylist: return true
        case .nextTrack, .previousTrack: return false
        }
    }
}

/// ショートカット実行と画面側をつなぐ受け口。
/// コールド起動時はperformがRootView／MusicViewの生成より
/// 先に走り得るため、未消費のコマンドを保持しておき、
/// 画面側が表示時・信号変化時に取りに来る
@MainActor
final class MusicShortcutCenter: ObservableObject {
    static let shared = MusicShortcutCenter()

    private var pendingCommand: MusicShortcutCommand?
    private var pendingAt: Date?
    /// 未消費のコマンド。30秒を過ぎた分は期限切れとして
    /// 無いものにする（コールド起動で画面が生成されず
    /// 残ったコマンドが、後でアプリを開いた時に突然
    /// 再生を始めるのを防ぐ）。画面側の反応はcounterの
    /// 変化で受けるため、こちらは@Publishedにしない
    var pending: MusicShortcutCommand? {
        guard let pendingCommand, let pendingAt else { return nil }
        if Date().timeIntervalSince(pendingAt) > 30 {
            self.pendingCommand = nil
            self.pendingAt = nil
            self.playbackTimingStart = nil
            self.deferTabContent = false
            Diag.record(Diag.shortcut,
                        "コマンド期限切れ（30秒）で破棄")
            return nil
        }
        return pendingCommand
    }
    /// pendingが差し替わるたびに増える信号
    /// （同じコマンドの連続実行でも画面側が反応できるように）
    @Published private(set) var counter = 0

    /// ショートカットのコールド起動で、再生開始まで
    /// タブ中身の生成を後回しにするか。アプリを開かない
    /// 再生コマンドがRootView表示前に入った時だけ立てる
    /// （開く場合は通常通り生成し、暖機時は既に生成済みの
    /// 画面を消さないため立てない）。再生開始・失敗・
    /// 期限切れ・RootView側の上限時間で下ろす
    @Published private(set) var deferTabContent = false
    /// RootViewが一度でも表示されたか（暖機判定用）
    private var rootAppeared = false
    /// 再生コマンドのenqueue時刻と種別（診断の計測用。
    /// プレイリストID・名前は含めない）
    private var playbackTimingStart: Date?
    private var playbackTimingLabel = ""

    /// 再生／一時停止を画面を介さず直接行うための参照。
    /// RootViewが表示時に登録する
    weak var session: PlaybackSession?

    private init() {}

    /// RootView表示を記録する。以後のコマンドでは
    /// タブ中身の生成を後回しにしない
    func noteRootAppeared() {
        rootAppeared = true
    }

    func enqueue(_ command: MusicShortcutCommand) {
        pendingCommand = command
        pendingAt = Date()
        counter += 1
        if case .playPlaylist(let id, _, let opensMusic) = command {
            playbackTimingStart = Date()
            playbackTimingLabel =
                id == MusicPlaylistEntity.offlineID
                ? "オフライン"
                : id == MusicPlaylistEntity.likedID
                    ? "いいねした曲" : "通常プレイリスト"
            // アプリを開く場合は通常通り生成する。後回しは
            // 開かないコールド起動だけ（開くコマンドで
            // 差し替わった場合も後回しを解除する）
            deferTabContent = !rootAppeared && !opensMusic
        }
        // 期限が来たら残さず消す（誰も取りに来ない場合も
        // 古いコマンドを保持し続けない）。途中で新しい
        // コマンドに差し替わっていたらそちらは消さない
        let enqueuedCounter = counter
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            guard let self, self.counter == enqueuedCounter,
                  self.pendingCommand != nil else { return }
            self.pendingCommand = nil
            self.pendingAt = nil
            self.playbackTimingStart = nil
            self.deferTabContent = false
            Diag.record(Diag.shortcut,
                        "コマンド期限切れ（30秒）で破棄")
        }
    }

    /// 未消費のコマンドを取り出す（取り出したら消える）。
    /// 期限切れの分は取り出せない
    func consume() -> MusicShortcutCommand? {
        defer {
            pendingCommand = nil
            pendingAt = nil
        }
        return pending
    }

    /// 再生が始まったことを記録し、タブ中身の生成を
    /// 解放する。enqueueからの経過を診断へ残す
    /// （ショートカット爆速化の実測用）
    func notePlaybackStarted() {
        deferTabContent = false
        guard let start = playbackTimingStart else { return }
        playbackTimingStart = nil
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        Diag.record(
            Diag.shortcut,
            "再生開始まで\(ms)ms [\(playbackTimingLabel)]"
                + " enqueue→再生開始")
    }

    /// 再生開始に至らなかったことを記録し、タブ中身の
    /// 生成を解放する（曲なし・取得失敗等）
    func notePlaybackStartFailed(_ reason: String) {
        deferTabContent = false
        guard let start = playbackTimingStart else { return }
        playbackTimingStart = nil
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        Diag.record(
            Diag.shortcut,
            "再生開始せず\(ms)ms [\(playbackTimingLabel)]"
                + " \(reason)")
    }

    /// 上限時間でタブ中身の生成だけ解放する。計測は
    /// 残し、後から再生が始まればその時点で記録する
    func releaseTabDeferral() {
        deferTabContent = false
    }

    /// 再生中の曲がある時だけ再生／一時停止を切り替える。
    /// 曲が無ければfalse（呼び出し側で案内を出す）
    func togglePlayback() -> Bool {
        guard let session else {
            Diag.record(Diag.shortcut,
                        "再生／一時停止: 失敗"
                            + "（セッション未登録）")
            return false
        }
        guard session.isMusicTrack,
              session.currentVideo != nil else {
            Diag.record(
                Diag.shortcut,
                "再生／一時停止: 失敗（Music再生中でない"
                    + " isMusicTrack=\(session.isMusicTrack)"
                    + " currentVideo="
                    + (session.currentVideo == nil
                       ? "無" : "有") + "）")
            return false
        }
        session.player.togglePlayPause()
        Diag.record(Diag.shortcut, "再生／一時停止: 成功")
        return true
    }

    /// Musicの再生が始まるまで待つ（最大約10秒）。
    /// アプリを開かないショートカットでは、performが
    /// すぐ戻ると曲取得の途中でプロセスが止められ得るため、
    /// 再生開始（＝音声セッション有効化）まで実行を保持する。
    /// 既に再生中なら即戻る（音声再生中は止められない）
    func waitForMusicPlaybackStart() async {
        for _ in 0..<50 {
            if let session, session.isMusicTrack,
               session.player.isPlaying {
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}

/// ウィジェットの一覧・長押し編集へ出すプレイリストを
/// App Groupへ公開する。キャッシュ済み曲数もここで数える
/// （ウィジェット拡張からはキャッシュストアを読めない）。
/// アートワークはキャッシュ済み曲の保存済み画像を
/// 共有コンテナへコピーし、キャッシュが無い
/// プレイリストだけサムネイルを取得して置く
enum MusicWidgetPlaylistPublisher {
    /// サムネイル取得中に新しい公開が来たら古い方を捨てる
    @MainActor private static var generation = 0

    /// 呼び出し側のactorを問わないよう、数え上げは
    /// MainActorへ寄せて非同期に行う。
    /// 公開は非同期に遅れるため、呼び出し時点のアカウント
    /// 識別子を持ち回り、実行時点で切り替わっていたら
    /// 前アカウントの一覧をウィジェットへ書かない
    static func publish(playlists: [PlaylistItem],
                        includeLiked: Bool,
                        scope: String = Auth.loginScope) {
        Task { @MainActor in
            await publishOnMain(playlists: playlists,
                                includeLiked: includeLiked,
                                scope: scope)
        }
    }

    private static func artworkFileName(
        for playlistID: String) -> String {
        let safe = playlistID.filter {
            $0.isLetter || $0.isNumber
                || $0 == "-" || $0 == "_"
        }
        return (safe.isEmpty ? "playlist" : safe) + ".img"
    }

    /// ウィジェットのメモリ上限に収まるよう最大256pxの
    /// JPEGへ縮小する（表示は最大44ptなので十分）。
    /// ImageIOのサムネイル生成で原寸を展開しない。
    /// 画像として読めなければnil
    private static func shrunkArtworkData(
        _ data: Data) -> Data? {
        guard let source = CGImageSourceCreateWithData(
                data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(
                source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways:
                        true,
                    kCGImageSourceThumbnailMaxPixelSize: 256,
                    kCGImageSourceCreateThumbnailWithTransform:
                        true,
                ] as CFDictionary)
        else { return nil }
        return UIImage(cgImage: thumbnail)
            .jpegData(compressionQuality: 0.85)
    }

    @MainActor
    private static func publishOnMain(
        playlists: [PlaylistItem],
        includeLiked: Bool,
        scope: String) async {
        // アカウント切替前に積まれた公開は捨てる。
        // generationも進め、実行中の古い公開の
        // 後追い保存も止める
        generation += 1
        guard Auth.loginScope == scope else { return }
        let current = generation
        let cache = MusicCacheStore.shared
        var entries: [MusicWidgetPlaylist] = []
        /// キャッシュに絵が無くサムネイル取得が要る分
        var pendingThumbnails:
            [(index: Int, url: URL, fileName: String)] = []
        var artworkChanged = false

        /// キャッシュ済み曲のアートワークを共有コンテナへ
        /// コピーする。絵が無ければnilを返し、サムネイル
        /// URLがあれば取得待ちへ回す
        func resolveArtwork(
            playlistID: String,
            cachedItems: [MusicCacheStore.Item],
            thumbnailURL: URL?) -> String? {
            let fileName = artworkFileName(for: playlistID)
            for item in cachedItems {
                guard let artwork = cache.artworkFileURL(
                        for: item),
                      let raw = try? Data(
                        contentsOf: artwork.url),
                      let data = shrunkArtworkData(raw)
                else { continue }
                if MusicWidgetStore.savePlaylistArtwork(
                    data, fileName: fileName) {
                    artworkChanged = true
                }
                return fileName
            }
            if let existing = MusicWidgetStore
                .playlistArtworkURL(fileName: fileName) {
                // 前回取得したサムネイルが残っている。
                // 縮小前に置いた大きい分はここで詰める
                if let raw = try? Data(contentsOf: existing),
                   raw.count > 60_000,
                   let data = shrunkArtworkData(raw),
                   MusicWidgetStore.savePlaylistArtwork(
                       data, fileName: fileName) {
                    artworkChanged = true
                }
                return fileName
            }
            if let thumbnailURL {
                pendingThumbnails.append(
                    (entries.count, thumbnailURL, fileName))
            }
            return nil
        }

        if includeLiked {
            let likedItems = cache.cachedItems(
                forPlaylistID: MusicCacheStore.likedBrowseID)
            entries.append(MusicWidgetPlaylist(
                id: MusicWidgetPlaylist.likedID,
                title: L("いいねした曲"), countText: nil,
                cachedCount: likedItems.count,
                artworkFileName: resolveArtwork(
                    playlistID: MusicWidgetPlaylist.likedID,
                    cachedItems: likedItems,
                    thumbnailURL: nil)))
        }
        // オフラインは最近聴いた曲の絵を代表にする
        let recentItems = cache.items.sorted {
            $0.lastPlayedAt > $1.lastPlayedAt
        }
        entries.append(MusicWidgetPlaylist(
            id: MusicWidgetPlaylist.offlineID,
            title: L("オフライン"), countText: nil,
            cachedCount: cache.items.count,
            artworkFileName: resolveArtwork(
                playlistID: MusicWidgetPlaylist.offlineID,
                cachedItems: recentItems,
                thumbnailURL: nil)))
        for playlist in playlists where
            playlist.id != MusicWidgetPlaylist.likedID
            && playlist.id != MusicWidgetPlaylist.offlineID {
            let cachedItems = cache.cachedItems(
                forPlaylistID: "VL\(playlist.id)")
            entries.append(MusicWidgetPlaylist(
                id: playlist.id, title: playlist.title,
                countText: playlist.videoCountText,
                cachedCount: cachedItems.count,
                artworkFileName: resolveArtwork(
                    playlistID: playlist.id,
                    cachedItems: cachedItems,
                    thumbnailURL: playlist.thumbnailURL)))
        }

        MusicWidgetStore.prunePlaylistArtwork(
            keeping: Set(entries.compactMap(
                \.artworkFileName))
                .union(pendingThumbnails.map(\.fileName)))
        if MusicWidgetStore.savePlaylists(entries)
            || artworkChanged {
            WidgetCenter.shared.reloadAllTimelines()
        }

        // サムネイル取得は後追い。失敗した分は
        // アイコン表示のまま次回公開時に再試行する
        var fetched = false
        for pending in pendingThumbnails {
            guard generation == current else { return }
            guard let (data, response) = try? await URLSession
                    .shared.data(from: pending.url),
                  (response as? HTTPURLResponse)?
                    .statusCode == 200,
                  !data.isEmpty, data.count < 2_000_000,
                  let shrunk = shrunkArtworkData(data)
            else { continue }
            if MusicWidgetStore.savePlaylistArtwork(
                shrunk, fileName: pending.fileName) {
                fetched = true
            }
            if entries.indices.contains(pending.index) {
                entries[pending.index].artworkFileName =
                    pending.fileName
            }
        }
        guard generation == current, fetched,
              Auth.loginScope == scope else { return }
        _ = MusicWidgetStore.savePlaylists(entries)
        WidgetCenter.shared.reloadAllTimelines()
    }
}

// MARK: - プレイリスト項目

/// ショートカットのパラメータで選ぶ自分のプレイリスト
/// （キャッシュ済み曲だけの自動プレイリスト「オフライン」も含む）
struct MusicPlaylistEntity: AppEntity {
    /// 自動プレイリスト「オフライン」のID
    /// （サーバー上のプレイリストではないためbrowseIDは持たない。
    /// MusicViewのライブラリ表示と共通）
    static let offlineID = "ytlite-cached-playlist"

    /// 「いいねした曲」のID（MusicのbrowseIDそのもの。
    /// ライブラリのプレイリスト行・キャッシュ保存元判定と共通）
    static let likedID = MusicCacheStore.likedBrowseID

    var id: String
    var title: String
    var countText: String?

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "プレイリスト"
    }
    static var defaultQuery = MusicPlaylistQuery()

    var displayRepresentation: DisplayRepresentation {
        let icon = id == Self.offlineID
            ? "arrow.down.circle.fill"
            : id == Self.likedID ? "heart.fill" : "music.note.list"
        // 動的なプレイリスト名はstringLiteralで渡す。
        // 文字列補間で作るとSiri側の名前照合に
        // 使われない場合があるため
        if let countText, !countText.isEmpty {
            return DisplayRepresentation(
                title: LocalizedStringResource(
                    stringLiteral: title),
                subtitle: LocalizedStringResource(
                    stringLiteral: countText),
                image: .init(systemName: icon))
        }
        return DisplayRepresentation(
            title: LocalizedStringResource(
                stringLiteral: title),
            image: .init(systemName: icon))
    }
}

struct MusicPlaylistQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws
        -> [MusicPlaylistEntity] {
        // 「オフライン」「いいねした曲」だけの解決は即返す。
        // 一覧取得・保存済み一覧のデコード・キャッシュ
        // ストア初期化（全曲のファイル確認）を踏まないため、
        // ショートカット実行時の解決が速くなる。曲数は
        // 候補表示でしか使わないので付けない
        let specialOnly = !identifiers.isEmpty
            && identifiers.allSatisfy {
                $0 == MusicPlaylistEntity.offlineID
                    || $0 == MusicPlaylistEntity.likedID
            }
        if specialOnly {
            var seen = Set<String>()
            return identifiers.filter {
                seen.insert($0).inserted
            }.map { id in
                MusicPlaylistEntity(
                    id: id,
                    title: id == MusicPlaylistEntity.offlineID
                        ? L("オフライン") : L("いいねした曲"),
                    countText: nil)
            }
        }
        let usedSaved = Settings.isLoggedIn
            && Self.savedPlaylists() != nil
        var entities = await allPlaylists()
            .filter { identifiers.contains($0.id) }
        // 保存済み一覧で解決できないIDがある場合だけ
        // その場で取り直す（保存後に作られたプレイリストを
        // 指すショートカットが、TTL切れまで解決できない
        // 状態にしない）。通常の解決では通信しない
        let specialIDs = [MusicPlaylistEntity.offlineID,
                          MusicPlaylistEntity.likedID]
        if usedSaved,
           identifiers.contains(where: { id in
               !specialIDs.contains(id)
                   && !entities.contains { $0.id == id }
           }),
           let fetched = await Self.fetchAndSavePlaylists() {
            entities += fetched
                .filter { identifiers.contains($0.id) }
                .map {
                    MusicPlaylistEntity(
                        id: $0.id, title: $0.title,
                        countText: $0.videoCountText)
                }
                .filter { entity in
                    !entities.contains { $0.id == entity.id }
                }
        }
        // 保存済みショートカットが「オフライン」を指している
        // 場合は、キャッシュが空でも解決できるようにする
        // （実行時は曲が無ければMusicView側で案内を出す）
        if identifiers.contains(MusicPlaylistEntity.offlineID),
           !entities.contains(where: {
               $0.id == MusicPlaylistEntity.offlineID
           }) {
            entities.append(MusicPlaylistEntity(
                id: MusicPlaylistEntity.offlineID,
                title: L("オフライン"), countText: nil))
        }
        // 「いいねした曲」も同様に、未ログイン等で一覧に
        // 無くても保存済みショートカットから解決できるようにする
        if identifiers.contains(MusicPlaylistEntity.likedID),
           !entities.contains(where: {
               $0.id == MusicPlaylistEntity.likedID
           }) {
            entities.append(MusicPlaylistEntity(
                id: MusicPlaylistEntity.likedID,
                title: L("いいねした曲"), countText: nil))
        }
        // 要求順に並べ直し、重複IDは1件にまとめる
        // （一覧側の並びや重複で解決結果がぶれないように）
        var seen = Set<String>()
        let ordered = identifiers.compactMap { id in
            entities.first { $0.id == id }
        }.filter { seen.insert($0.id).inserted }
        if ordered.count < Set(identifiers).count {
            Diag.record(
                Diag.shortcut,
                "プレイリスト解決不足: 要求\(identifiers.count)件"
                    + " 解決\(ordered.count)件"
                    + "（保存済みショートカットの対象が"
                    + "一覧に無い可能性）")
        }
        return ordered
    }

    func entities(matching string: String) async throws
        -> [MusicPlaylistEntity] {
        let query = string.trimmingCharacters(
            in: .whitespacesAndNewlines)
        let all = await allPlaylists()
        guard !query.isEmpty else { return all }
        return all.filter {
            $0.title.localizedCaseInsensitiveContains(query)
        }
    }

    func suggestedEntities() async throws -> [MusicPlaylistEntity] {
        await allPlaylists()
    }

    /// 自分のプレイリスト一覧。キャッシュ済み曲が
    /// 1曲でもあれば、先頭に自動プレイリスト「オフライン」
    /// を出し（ログイン不要）、ログイン時はその次に
    /// 「いいねした曲」を出す。
    ///
    /// 解決のたびにネットワーク取得（browse×2＋guide）へ
    /// 行かないよう、保存済み一覧（MusicViewと共通の
    /// UserDefaults）が同じアカウントの分ならそれを即返し、
    /// 6時間以上古い時だけ裏で取り直して保存し直す。
    /// 保存済みが無い／別アカウントの分しか無い時は
    /// 従来通りその場で取得する（初回・切替直後）。
    /// 未ログイン時はmyPlaylistsがリンク追加分だけを
    /// ローカルで返すため、そのまま呼ぶ
    private func allPlaylists(retrying: Bool = false) async
        -> [MusicPlaylistEntity] {
        let scope = Auth.loginScope
        let cachedCount = await MainActor.run {
            MusicCacheStore.shared.items.count
        }
        var entities: [MusicPlaylistEntity] = []
        if cachedCount > 0 {
            entities.append(MusicPlaylistEntity(
                id: MusicPlaylistEntity.offlineID,
                title: L("オフライン"),
                countText: Lf("%@曲", "\(cachedCount)")))
        }
        // 「いいねした曲」はログイン時のみ（TV経路で取得。
        // ライブラリの
        // プレイリスト行と同じ並びでオフラインの次）
        if Settings.isLoggedIn {
            entities.append(MusicPlaylistEntity(
                id: MusicPlaylistEntity.likedID,
                title: L("いいねした曲"), countText: nil))
        }
        let playlists: [PlaylistItem]
        if Settings.isLoggedIn,
           let saved = Self.savedPlaylists() {
            playlists = saved
            if Self.savedPlaylistsStale {
                Self.refreshSavedPlaylistsInBackground()
            }
        } else {
            playlists = await Self.fetchAndSavePlaylists()
                ?? Self.savedPlaylists() ?? []
            if playlists.isEmpty {
                Diag.record(
                    Diag.shortcut,
                    "プレイリスト一覧取得失敗"
                        + "（オフライン／いいねした曲のみ候補"
                        + " cached=\(cachedCount)"
                        + " loggedIn=\(Settings.isLoggedIn)）")
                // 保存済みが無い／別アカウント分しか無い
                // 状態で一覧が空なら、ウィジェットに
                // 前アカウントの一覧が残っている可能性が
                // あるため、オフライン／いいねだけの
                // 一覧で上書きして消す。取得成功で本当に
                // 空の場合も同じ結果になる
                MusicWidgetPlaylistPublisher.publish(
                    playlists: [],
                    includeLiked: Settings.isLoggedIn)
            }
        }
        // 取得・保存分読み込みの間にアカウントが
        // 切り替わっていたら、前アカウントの候補を
        // 返さず今のアカウントで取り直す（1回だけ。
        // 再度切り替わっていたらオフラインだけ返す）
        if Auth.loginScope != scope {
            if !retrying {
                return await allPlaylists(retrying: true)
            }
            return entities.filter {
                $0.id == MusicPlaylistEntity.offlineID
            }
        }
        entities += playlists.map {
            MusicPlaylistEntity(id: $0.id, title: $0.title,
                                countText: $0.videoCountText)
        }
        // 保存済み一覧に「いいねした曲」等と同じIDが混ざっても
        // 候補を重複させない（先に出した方を残す）
        var seen = Set<String>()
        return entities.filter { seen.insert($0.id).inserted }
    }

    // MARK: 保存済み一覧（TTL付き）

    private static let savedKey = "ytlite.musicMyPlaylists"
    private static let savedAtKey =
        "ytlite.musicMyPlaylistsSavedAt"
    private static let savedScopeKey =
        "ytlite.musicMyPlaylistsSavedScope"
    /// こちらの取得で保存した一覧データの指紋。
    /// 保存キー自体はMusicViewと共通で、MusicView側は
    /// アカウント識別子を書かずに一覧だけ上書きするため、
    /// 識別子の一致だけでは「中身が今のアカウントの分」
    /// と言えない（別アカウントでMusicViewが上書きした
    /// 後、元のアカウントへ戻ると識別子だけ一致する）
    private static let savedFingerprintKey =
        "ytlite.musicMyPlaylistsSavedFingerprint"
    /// MusicView側が保存分のアカウントとして記録する
    /// 識別子（MusicView.loadPersisted）。これが今の
    /// アカウントと一致する間は、共通キーへMusicViewが
    /// 書いた一覧も今のアカウントの分として使える
    private static let persistedScopeKey =
        "ytlite.musicPersistedScope"
    /// 保存済み一覧をそのまま使う期間。これを過ぎたら
    /// 裏で取り直す（候補表示自体は待たせない）
    private static let savedTTL: TimeInterval = 6 * 3600

    /// 同じアカウントで保存された一覧だけ返す。
    /// 識別子はこちらの取得時に書き、切替後は一致せず
    /// その場取得へ落ちる（前アカウントの一覧を候補に
    /// 出さない）。ただし共通キーの中身はMusicViewも
    /// 識別子なしで上書きするため、識別子が一致しても
    /// 中身が別アカウントの分であり得る。そのため
    /// 「こちらが保存したデータそのまま（指紋一致）」か
    /// 「MusicViewの保存分識別子が今のアカウントと一致」
    /// のどちらかで裏付けられた時だけ使う。
    /// 未ログイン時は保存済みを使わない
    private static func savedPlaylists() -> [PlaylistItem]? {
        let defaults = UserDefaults.standard
        guard Settings.isLoggedIn,
              defaults.string(forKey: savedScopeKey)
                == Auth.loginScope,
              let data = defaults.data(forKey: savedKey),
              defaults.string(forKey: savedFingerprintKey)
                == fingerprint(data)
                || defaults.string(forKey: persistedScopeKey)
                    == Auth.loginScope,
              let decoded = try? JSONDecoder().decode(
                  [PlaylistItem].self, from: data)
        else { return nil }
        return decoded
    }

    private static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }.joined()
    }

    private static var savedPlaylistsStale: Bool {
        let savedAt = UserDefaults.standard.double(
            forKey: savedAtKey)
        return savedAt <= 0
            || Date().timeIntervalSince1970 - savedAt > savedTTL
    }

    /// その場で取得し、成功したら保存済み一覧と
    /// 保存時刻・アカウント識別子を更新する。
    /// 取得失敗（nil）では保存済みを消さない。
    /// 未ログイン時の戻り（リンク追加分だけ）で
    /// 保存済みのアカウント一覧を潰さないよう、
    /// 保存はログイン時だけ行う
    private static func fetchAndSavePlaylists()
        async -> [PlaylistItem]? {
        let scope = Auth.loginScope
        guard let fetched = await InnerTubeData().myPlaylists()
        else { return nil }
        // 取得中にアカウントが切り替わっていたら、
        // 前アカウントの一覧を保存・公開・候補返却の
        // どれにも使わず捨てる。ログアウト直後も同じ
        // （以前は未ログインだと公開だけ通っていた）
        guard Auth.loginScope == scope else { return nil }
        if Settings.isLoggedIn,
           let data = try? JSONEncoder().encode(fetched) {
            UserDefaults.standard.set(data, forKey: savedKey)
            UserDefaults.standard.set(
                Date().timeIntervalSince1970, forKey: savedAtKey)
            UserDefaults.standard.set(scope, forKey: savedScopeKey)
            UserDefaults.standard.set(
                fingerprint(data),
                forKey: savedFingerprintKey)
        }
        // ウィジェットの一覧・編集候補へも公開する
        MusicWidgetPlaylistPublisher.publish(
            playlists: fetched,
            includeLiked: Settings.isLoggedIn,
            scope: scope)
        return fetched
    }

    /// 裏更新の多重起動防止
    private static let refreshLock = NSLock()
    private static var refreshing = false

    private static func beginRefresh() -> Bool {
        refreshLock.lock()
        defer { refreshLock.unlock() }
        if refreshing { return false }
        refreshing = true
        return true
    }

    private static func endRefresh() {
        refreshLock.lock()
        refreshing = false
        refreshLock.unlock()
    }

    private static func refreshSavedPlaylistsInBackground() {
        guard beginRefresh() else { return }
        Task.detached(priority: .utility) {
            let fetched = await fetchAndSavePlaylists()
            endRefresh()
            if fetched != nil {
                // Siriの候補名も新しい一覧に合わせる
                await MainActor.run {
                    SiriShortcutUpdater.refresh()
                }
            }
        }
    }
}

// MARK: - 再生系

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "プレイリストを再生"
    static var description = IntentDescription(
        "選んだプレイリストをMusicで再生します。「いいねした曲」も選べます。シャッフルと、アプリを開くかどうかを選べます。オフライン時はキャッシュ済みの曲だけを再生します（「オフライン」を選ぶとキャッシュ済みの曲すべてが対象です）。")
    /// 裏で実行する（AudioPlaybackIntentとしてアプリの
    /// プロセスで動き、音声再生を始められる）。前面化は
    /// 「アプリを開く」オンの時だけperform内で行う
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    /// iOS 26ではopenAppWhenRunの代わりにこちらが効く。
    /// 裏で始めて、必要な時だけ前面へ移れる形にする
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }
    #endif

    @Parameter(title: "プレイリスト")
    var playlist: MusicPlaylistEntity

    @Parameter(title: "シャッフル", default: false)
    var shuffle: Bool

    @Parameter(title: "アプリを開く", default: true)
    var openApp: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("「\(\.$playlist)」を再生") {
            \.$shuffle
            \.$openApp
        }
    }

    func perform() async throws -> some IntentResult {
        let id = playlist.id
        let shuffleValue = shuffle
        let openAppValue = openApp
        // プレイリストID・名前は含めず種別だけ残す
        let kind = id == MusicPlaylistEntity.offlineID
            ? "オフライン"
            : id == MusicPlaylistEntity.likedID
                ? "いいねした曲" : "通常プレイリスト"
        let hadPending = await MainActor.run {
            let had = MusicShortcutCenter.shared.pending != nil
            MusicShortcutCenter.shared.enqueue(
                .playPlaylist(id: id, shuffle: shuffleValue,
                              opensMusic: openAppValue))
            return had
        }
        if openAppValue {
            let foreground = await bringAppToForeground()
            Diag.record(
                Diag.shortcut,
                "プレイリスト再生[\(kind)]: enqueue済み"
                    + " shuffle=\(shuffleValue)"
                    + " 未消費コマンド上書き=\(hadPending)"
                    + " 前面化=\(foreground)"
                    + "（再生開始は画面側）")
        } else {
            await MusicShortcutCenter.shared
                .waitForMusicPlaybackStart()
            let playing = await MainActor.run {
                guard let session =
                    MusicShortcutCenter.shared.session
                else { return false }
                return session.isMusicTrack
                    && session.player.isPlaying
            }
            Diag.record(
                Diag.shortcut,
                "プレイリスト再生[\(kind)]: "
                    + (playing
                       ? "再生開始を確認"
                       : "約10秒待っても再生開始せず"
                           + "（曲取得失敗／未消費／"
                           + "プロセス停止の可能性）")
                    + " shuffle=\(shuffleValue)"
                    + " 未消費コマンド上書き=\(hadPending)")
        }
        return .result()
    }

    /// 「アプリを開く」オンの時だけ前面へ出す。
    /// iOS 26未満では前面化の手段が無いため何もしない
    /// （再生自体は裏で始まり、次にアプリを開いた時に
    /// RootViewがMusic画面へ切り替える）。前面化が
    /// 拒否されても再生は続けるため、失敗は握り潰す
    /// 前面化の結果（診断用文字列）。失敗しても再生は続ける
    private func bringAppToForeground() async -> String {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            guard systemContext.currentMode
                .canContinueInForeground
            else { return "不可（モード）" }
            do {
                try await continueInForeground(
                    alwaysConfirm: false)
                return "成功"
            } catch {
                let nsError = error as NSError
                return "失敗 \(nsError.domain) \(nsError.code)"
            }
        }
        return "iOS 26未満のため手段なし"
        #else
        return "旧コンパイラのため手段なし"
        #endif
    }
}

// MARK: - 再生中操作（アプリを開かない）

struct ToggleMusicPlaybackIntent: AudioPlaybackIntent {
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background]
    }
    #endif

    static var title: LocalizedStringResource = "Musicの再生／一時停止"
    static var description = IntentDescription(
        "再生中の曲の再生と一時停止を切り替えます。")

    func perform() async throws -> some IntentResult {
        let handled = await MainActor.run {
            MusicShortcutCenter.shared.togglePlayback()
        }
        return .result(dialog: IntentDialog(stringLiteral: handled
            ? "再生／一時停止を切り替えました"
            : "再生中の曲がありません"))
    }
}

struct NextMusicTrackIntent: AudioPlaybackIntent {
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background]
    }
    #endif

    static var title: LocalizedStringResource = "Musicの次の曲"
    static var description = IntentDescription(
        "再生中のキューで次の曲へ進みます。オフライン時はキャッシュ済みの曲だけに進みます。")

    func perform() async throws -> some IntentResult {
        let hadPending = await MainActor.run {
            let had = MusicShortcutCenter.shared.pending != nil
            MusicShortcutCenter.shared.enqueue(.nextTrack)
            return had
        }
        Diag.record(
            Diag.shortcut,
            "次の曲: enqueue済み"
                + " 未消費コマンド上書き=\(hadPending)"
                + "（実際の切替は画面側の消費待ち）")
        return .result()
    }
}

struct PreviousMusicTrackIntent: AudioPlaybackIntent {
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background]
    }
    #endif

    static var title: LocalizedStringResource = "Musicの前の曲"
    static var description = IntentDescription(
        "再生中のキューで前の曲へ戻ります。オフライン時はキャッシュ済みの曲だけに戻ります。")

    func perform() async throws -> some IntentResult {
        let hadPending = await MainActor.run {
            let had = MusicShortcutCenter.shared.pending != nil
            MusicShortcutCenter.shared.enqueue(.previousTrack)
            return had
        }
        Diag.record(
            Diag.shortcut,
            "前の曲: enqueue済み"
                + " 未消費コマンド上書き=\(hadPending)"
                + "（実際の切替は画面側の消費待ち）")
        return .result()
    }
}

// MARK: - ショートカット一覧への登録

/// インストール直後からショートカットアプリ／Siriに出る項目。
/// フレーズにはアプリ名（\(.applicationName)）が必須
struct YTLiteShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: PlayPlaylistIntent(),
            phrases: [
                "\(.applicationName)でプレイリストを再生",
                "\(.applicationName)のプレイリストを再生",
                "\(.applicationName)で\(\.$playlist)を再生",
                "\(.applicationName)の\(\.$playlist)を再生",
                "\(.applicationName)で\(\.$playlist)をかけて",
            ],
            shortTitle: "プレイリストを再生",
            systemImageName: "music.note.list")
        AppShortcut(
            intent: ToggleMusicPlaybackIntent(),
            phrases: [
                "\(.applicationName)のMusicを再生／一時停止",
                "\(.applicationName)を一時停止",
                "\(.applicationName)の曲を止めて",
                "\(.applicationName)の再生を再開",
            ],
            shortTitle: "Musicの再生／一時停止",
            systemImageName: "playpause.fill")
        AppShortcut(
            intent: NextMusicTrackIntent(),
            phrases: [
                "\(.applicationName)のMusicで次の曲",
                "\(.applicationName)で次の曲",
                "\(.applicationName)の次の曲を再生",
            ],
            shortTitle: "Musicの次の曲",
            systemImageName: "forward.fill")
        AppShortcut(
            intent: PreviousMusicTrackIntent(),
            phrases: [
                "\(.applicationName)のMusicで前の曲",
                "\(.applicationName)で前の曲",
                "\(.applicationName)の前の曲を再生",
            ],
            shortTitle: "Musicの前の曲",
            systemImageName: "backward.fill")
    }
}

/// Siriがプレイリスト名（パラメータ付きフレーズ）を
/// 認識できるよう、システム側の候補一覧を取り直させる。
/// これを呼ばないと「YTLiteで◯◯を再生」の◯◯が
/// 一致せず、フレーズ自体が通らない。起動時・
/// プレイリスト取得時・キャッシュ曲数の変化時に呼ぶ
enum SiriShortcutUpdater {
    static func refresh() {
        YTLiteShortcuts.updateAppShortcutParameters()
    }
}
