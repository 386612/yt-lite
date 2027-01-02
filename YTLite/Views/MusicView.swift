import SwiftUI
import UIKit
import Combine
import AVKit
import AVFoundation
import MediaPlayer
import CoreImage

/// YouTube Music専用UI。ホーム左上のロゴタップで切り替わり、
/// 左上のロゴタップで通常UIへ戻る。
/// データはWEB_REMIX文脈（music.youtube.com）のInnerTube、
/// 再生は既存のPlaybackSession／PlayerControllerを流用する
/// （動画ページは開かず、Music内の再生バー／再生画面で操作）。

/// Music画面の共有状態。以前は68個の@Publishedを持つ単一の
/// ObservableObjectで、検索1文字・再生画面プルのたびに
/// 全MusicView（タブ3つ＋オーバーレイ）とRoot全体が
/// 再評価されていた。用途ごとに分割し、各画面は必要な
/// グループだけを購読する（MusicViewのホスト参照）。
/// Rootはナビゲーションだけを購読する。
/// MusicState自体は購読対象ではない入れ物で、参照は
/// state.<グループ>.xxxと直接書く（RootViewも
/// ナビゲーションはmusicNav、検索リセットは
/// musicState.searchを直接使う）

/// タブ・詳細表示など、Rootも見るナビゲーション状態
final class MusicNavigationState: ObservableObject {
    /// 初期タブ（設定→表示→フィードと起動。
    /// ライブラリ指定時は2、通常はホームの0）
    @Published var tab: Int =
        Settings.initialMusicTabIsLibrary ? 2 : 0
    @Published var openedList: MusicItem? {
        // 同じ詳細の開き直しでも進める。スワイプ戻りの
        // 遅延クローズが、途中で開いた別の詳細（同じ
        // 詳細の開き直しを含む）を閉じないための世代
        didSet { openedListGeneration += 1 }
    }
    @Published private(set) var openedListGeneration = 0
    @Published var openedTracks: [MusicItem] = []
    /// プレイリストから削除中の項目（プレイリストID＋項目ID）。
    /// 二重に押して同じ曲の別項目まで消さないため
    @Published var removingPlaylistTrackKeys: Set<String> = []
    @Published var isLoadingList: Bool = false
    @Published var libraryLoadRequest: Int = 0
    /// 詳細の横ドラッグで曲行タップを抑止する状態。
    /// ラッパー（ジェスチャ側）と曲行（Button側）が
    /// 同じインスタンスを見る必要があるためここに置く。
    /// @Publishedにしない（ドラッグで再評価させない）
    let detailTapSuppressor = MusicDetailTapSuppressor()
}

/// Musicホームの棚
final class MusicHomeState: ObservableObject {
    @Published var shelves: [MusicShelf] = [] {
        didSet { shelvesVersion += 1 }
    }
    @Published var extraShelves: [MusicShelf] = [] {
        didSet { shelvesVersion += 1 }
    }
    /// 棚の世代。クイックピック等の派生計算キャッシュの
    /// 無効化判定用（表示には使わないため購読対象外）
    private(set) var shelvesVersion = 0
    /// クイックピック派生計算のキャッシュ（ホーム曲一覧・
    /// クイックピック・所有曲ID集合）。body評価のたびに
    /// 所有曲全件（千件規模）の集合構築を十数回繰り返さない
    /// ため、棚と所有曲の世代が変わった時だけ作り直す。
    /// 購読対象外（中身の変化で再描画させない）
    var cachedHomeSongs: [MusicItem] = []
    var cachedQuickPicks: [MusicItem] = []
    var cachedOwnedTrackIDs: Set<String> = []
    var cachedShelvesVersion = -1
    var cachedOwnTracksVersion = -1
    @Published var loadingExtraShelfTitles: Set<String> = []
    @Published var extraShelfErrors: [String: String] = [:]
    @Published var isLoadingHome: Bool = false
    @Published var homeError: String?
    @Published var didLoadHome: Bool = false
    /// ホーム取得の世代（古い結果で上書きしない。購読対象外）
    var homeLoadGeneration = 0
    /// 追加棚の世代。プル更新で棚を破棄した後に、破棄前に
    /// 始めた取得が古い棚を復活させないための照合用
    var extraShelfGeneration = 0
}

/// 棚の開閉状態。ホーム状態とは分け、ホームを購読しない
/// 構成でも見出しタップで即座に再描画されるようにする
final class MusicShelfExpansionState: ObservableObject {
    @Published var expandedExtraShelfTitles: Set<String> = []
    @Published var expandedHomeShelfKeys: Set<String> = []
}

/// 探すタブの検索
final class MusicSearchState: ObservableObject {
    @Published var query: String = ""
    @Published var searchFilter: MusicAPI.SearchFilter = .all
    @Published var searchResults: [MusicItem] = []
    @Published var isSearching: Bool = false
    @Published var searchError: String?
    @Published var searchSuggestions: [String] = []
    @Published var suggestionItems: [MusicItem] = []
    @Published var suggestionsActive: Bool = false
    /// 候補取得タスク（表示には使わないため購読対象外）
    var suggestionTask: Task<Void, Never>?
    /// 検索タスク。新しい検索で前の通信を止める
    var searchTask: Task<Void, Never>?
    @Published var musicSearchHistory: [String] = []
    @Published var searchFocusRequest: Int = 0
    @Published var searchFocusToggleRequest: Int = 0
    /// 検索の世代。リセットや新しい検索で進め、古い取得が
    /// 後から結果を書き戻さないようにする
    var searchGeneration: Int = 0

    /// 最初の検索画面（検索語なし・履歴表示）へ戻す。
    /// 探すタブの再タップと検索欄の×で使う
    func resetSearch() {
        searchGeneration += 1
        suggestionTask?.cancel()
        suggestionTask = nil
        searchTask?.cancel()
        searchTask = nil
        query = ""
        searchResults = []
        isSearching = false
        searchError = nil
        searchSuggestions = []
        suggestionItems = []
        suggestionsActive = false
    }
}

/// ライブラリ（自分のプレイリスト等）
final class MusicLibraryState: ObservableObject {
    @Published var myPlaylists: [PlaylistItem] = []
    /// 一覧が保存分で、取得に失敗した状態か。
    /// この間はキャッシュ曲があるプレイリストだけ出す
    @Published var playlistsOfflineOnly = false
    /// ライブラリで並び替えたプレイリスト順（ID一覧）。
    /// 端末に保存して次回も使う。ここに無い新しい
    /// プレイリストは取得順で後ろに付く
    @Published var playlistOrder: [String] = []
    /// 手動で非表示にしたプレイリストID（「オフライン」
    /// 「いいねした曲」の行IDを含む）。端末に保存する
    @Published var manuallyHiddenPlaylistIDs: Set<String> = []
    /// ライブラリのプレイリスト選択（編集）中か。
    /// 編集時は非表示分もチェック外れで表示し、
    /// シャッフル位置の丸チェックで表示／非表示を切り替える
    @Published var isEditingPlaylists: Bool = false
    /// 前回一覧へ統合したリンク追加分のID。設定→その他で
    /// 削除された分を、サーバー分が空の時でも一覧から
    /// 消せるように覚える（表示には使わない）
    var knownLinkedPlaylistIDs: Set<String> = []
    @Published var libraryShelves: [MusicShelf] = []
    /// 自分のプレイリスト（いいねした曲を含む）内の曲ID。
    /// クイックピックから既に持っている曲を除くため。
    /// プレイリストID→曲ID一覧で、端末に保存して
    /// 起動直後から除外に使う（loadLibraryで更新）
    @Published var ownPlaylistTrackIDs: [String: [String]] = [:] {
        didSet { ownTracksVersion += 1 }
    }
    /// 所有曲一覧の世代（クイックピック計算キャッシュの
    /// 無効化判定用。購読対象外）
    private(set) var ownTracksVersion = 0
    @Published var isLoadingLibrary: Bool = false
    /// 前回のライブラリ取得完了時刻（タブ移動のたびの
    /// 全件再取得を避けるTTL判定用。表示には使わない）。
    /// 取得に成功した時だけ進める（失敗で進めると
    /// 60秒間再試行できなくなるため）
    var lastLibraryLoadedAt: Date?
    /// 取得中に来た強制更新の保留（プル更新を取りこぼさない）
    var libraryRefreshPending = false
    /// cachedItems(forPlaylistID:)は呼ぶたびにキャッシュ
    /// 全件の辞書を作り直すため、body評価の繰り返しでは
    /// 短時間だけ結果を使い回す（所属変更の反映は
    /// 最大でこのTTLだけ遅れる。購読対象外）
    var cachedTracksMemo: [String: [MusicItem]] = [:]
    var cachedTracksMemoAt: Date?
    var cachedTracksMemoItemCount = -1
    /// loadPersistedを済ませたログイン状態。表示のたびに
    /// 全項目を上書きして通知を飛ばさないためと、
    /// アカウント切替で前アカウント分を残さないため
    var persistedLoadedScope: String?
}

/// キュー再生（曲行の現在曲・いいね表示でも使う）
final class MusicQueueState: ObservableObject {
    @Published var queue: [VideoItem] = []
    /// queueと並行する各曲の再生元browseID（プレイリスト
    /// 詳細・いいねした曲等から再生した場合だけ入る。
    /// クイックピック／検索等はnil）。自動キャッシュの
    /// キャッシュ保存有効／無効の判定に使う。表示には
    /// 使わないため購読対象外で、queueの変更と一緒に保つ
    var queueSourceBrowseIDs: [String?] = []
    @Published var queueIndex: Int = 0
    @Published var shuffleOn: Bool = false
    /// シャッフル前のキューの並び（オフで戻す用）
    var queueBeforeShuffle: [VideoItem]?
    var queueSourcesBeforeShuffle: [String?]?
    /// シャッフル後の各位置が、シャッフル前の何番目
    /// だったか。同じ曲が複数あるキューで、解除時に
    /// 現在位置を正しい重複へ戻すため
    var queueOrderBeforeShuffle: [Int]?
    /// 再生開始リクエストの世代。曲一覧の取得を待ってから
    /// 再生する操作（プレイリストのシャッフル・
    /// ショートカット）が、待機中に始まった新しい再生や
    /// 後から始めた取得を上書きしないための照合用。
    /// 表示には使わないため購読対象外
    var playbackRequestGeneration = 0
    @Published var repeatMode: Int = 0
    @Published var likedIDs: Set<String> = []
    /// いいね送信中の曲ID（連打でサーバーと表示が
    /// 食い違わないよう直列化。表示には使わない）
    var likeInFlightIDs: Set<String> = []
    /// 連続再生失敗回数。自動スキップの無限ループ防止用
    /// （再生が始まったら0に戻す。表示には使わない）
    var consecutiveFailureCount = 0
    /// スキップ連打の解決まとめ用。直近の解決時刻と
    /// 保留タスク（表示には使わない）
    var lastResolveAt: Date? = nil
    var pendingResolveTask: Task<Void, Never>? = nil
    /// シャッフル再生連打の取得まとめ用
    var pendingShuffleTask: Task<Void, Never>? = nil
    var lastShuffleAt: Date? = nil
    var lastPressAt: Date? = nil
    /// クロスフェード監視タスクと対象曲（表示には使わない）
    var crossfadeMonitorTask: Task<Void, Never>? = nil
    /// フェード対象・武装済みのキュー位置。曲IDだけだと
    /// 同じ曲が複数ある場合に位置を取り違えるため位置で持つ
    var crossfadeTargetIndex: Int? = nil
    /// フェード対象の曲ID。対象曲をキューから消すと
    /// 別の曲が同じ位置へ繰り上がり、位置だけの照合では
    /// 変化に気付けないため、IDでも照合する
    var crossfadeTargetID: String? = nil
    var crossfadeArmedIndex: Int? = nil
    var crossfadeLastSeekCounter = 0
}

/// 再生バー／再生画面の展開アニメーション。
/// プル中は高頻度で変わるため、タブ中身とは分ける
final class MusicNowPlayingState: ObservableObject {
    @Published var nowPlayingProgress: Double = 0
    /// 展開アニメーションが実際に終わって静止しているか。
    /// nowPlayingProgressはwithAnimationで目標値（1）へ
    /// 即座に変わり、見た目だけが補間されるため、これを
    /// そのまま膜の描画開始判定に使うとミニを押した瞬間に
    /// 描画が始まってしまう。完了コールバックで立てる
    @Published var nowPlayingExpandedSettled: Bool = false
    /// 展開／縮小アニメーションの世代。途中で逆向きの
    /// 遷移やプルが始まったら古い完了コールバックを捨てる
    var nowPlayingTransitionGeneration: Int = 0
    @Published var barArtworkFrame: CGRect = .zero
    @Published var fullArtworkFrame: CGRect = .zero
    /// 曲ID→アートワークの縦横比（幅÷高さ、黒帯
    /// 切り抜き後）。「画像比率に合わせる」時の
    /// 再生画面の枠の形に使う。背景色抽出と同じ
    /// 256px画像から取るため追加取得は無い
    @Published var artworkAspects: [String: Double] = [:]
    /// 縦横比キャッシュのLRU順（古い順。購読対象外）
    var artworkAspectOrder: [String] = []
    @Published var artworkHighRes: Bool = false
    /// 黒帯を残す曲ID（曲ごとの設定。保存は
    /// ArtworkBlackBars、ここは表示更新用）
    @Published var keepBlackBarIDs: Set<String> = Set(
        UserDefaults.standard.stringArray(
            forKey: "ytlite.artworkKeepBlackBarIDs") ?? [])
    /// 黒帯を検出した曲ID（メニュー表示用）
    @Published var detectedBlackBarIDs: Set<String> = Set(
        UserDefaults.standard.stringArray(
            forKey: "ytlite.artworkBlackBarDetectedIDs")
            ?? [])
    /// このセッションで黒帯判定済みの曲ID
    var blackBarCheckedIDs: Set<String> = []
    @Published var nowPlayingPullLocked: Bool?
    /// プル中の指速度の計測（表示には使わない）。
    /// 離した瞬間に初速度としてバネへ引き継ぎ、
    /// 速度が0へ落ちて減速して見えるのを防ぐ
    var pullLastTranslationY: Double?
    var pullLastTime: Date?
    var pullVelocityY: Double = 0
    /// 離した直後の遷移だけに使うバネ（応答・減衰・
    /// 残り距離で正規化した初速度）。次の開閉・プル開始で消す
    var releaseSpring: (response: Double, damping: Double,
                        velocity: Double)?
    @Published var skipPreviousTrigger: Int = 0
    @Published var skipNextTrigger: Int = 0
}

/// シート・トースト・スリープタイマー等、オーバーレイ側の状態
final class MusicChromeState: ObservableObject {
    @Published var showSettings: Bool = false
    /// 設定シートを開いた時点のログイン状態。閉じた時に
    /// 比べて、変わっていた時だけホーム／ライブラリを
    /// 取り直す（クイックピック等を設定開閉のたびに
    /// 更新しないため）。表示には使わないので購読対象外
    var settingsLoginScope: String?
    @Published var showQueue: Bool = false
    @Published var showWaveformSettings: Bool = false
    /// 横画面・膜の全画面表示（左ロゴ・右膜）
    @Published var membraneFullscreen: Bool = false
    @Published var saveTarget: VideoItem?
    /// キャッシュ曲の書き出し共有シート用
    @Published var exportURL: URL?
    @Published var toast: String?
    /// キャッシュ予約タスク（表示には使わないため購読対象外）
    var cacheScheduleTask: Task<Void, Never>?
    @Published var artworkPalettes: [String: [Double]] = [:]
    /// パレットキャッシュのLRU順（古い順。購読対象外）
    var artworkPaletteOrder: [String] = []
    /// トースト表示の世代。同じ文言を続けて出した時に
    /// 先のタイマーが後の表示を早く消さないため
    var toastGeneration = 0
}

/// 波形（棒／膜）の表示設定。端末に保存して次回も使う
final class MusicWaveformState: ObservableObject {
    /// 円形波形表示（オフ／棒／膜）。初期値はオフ
    @Published var waveformStyle: MusicWaveformStyle = .off
    /// 波形（棒／膜）の時にアートワークを出すか。
    /// オフでもミニ表示のアートワークは従来通り出る
    @Published var waveformArtworkOn: Bool = true
    /// 膜に対するアートワークの位置（最前面／粒の前・
    /// 輪の後ろ／最後面）。初期値は最前面
    @Published var artworkPosition:
        WaveformArtworkPosition = .front
    /// 棒をグラデーションで動くレインボーにするか。
    /// 膜には効かない
    @Published var waveformRainbowOn: Bool = false
    /// 膜（輪も粒も）を色相回転するレインボーにするか。
    /// 棒には効かない
    @Published var membraneRainbowOn: Bool = false
    /// 膜の負荷設定（粒子数・内部解像度・fps）。
    /// 波形チップのメニューで段階的に変えられる。
    /// 初期値は全て最大
    @Published var membraneParticles:
        MembraneParticleLevel = .high
    @Published var membraneResolution:
        MembraneResolutionLevel = .high
    @Published var membraneFPS: MembraneFPSLevel = .high
}

/// 歌詞の取得・表示
final class MusicLyricsState: ObservableObject {
    @Published var showLyrics: Bool = false
    @Published var lyricsCache: [String: MusicLyrics] = [:]
    @Published var lyricsLoadingID: String?
    @Published var lyricsFailedIDs: Set<String> = []
    @Published var showLyricsProviderPicker: Bool = false
    /// 提供元シートでiを押した提供元（説明表示用）
    @Published var lyricsInfoProvider: LyricsProvider?
    /// この曲で取得を試して取れなかった歌詞提供元
    /// （曲ID→提供元）。手動選択シートで押せなくする。
    /// 未取得（自動取得が成功して下位を試していない等）の
    /// 提供元は含めない。メモリのみで、自動で取り直せば更新
    @Published var lyricsUnavailableProviders:
        [String: Set<LyricsProvider>] = [:]
    /// 手動で選んだ歌詞提供元（曲ID→提供元）。
    /// 自動に戻すと消える。端末に保存して次回も使う
    @Published var manualLyricsProviders: [String: LyricsProvider] = [:]
    /// 歌詞の誤差調整（曲ID→秒。正で歌詞を早める）。
    /// 0に戻すと消える。端末に保存して次回も使う
    @Published var lyricsOffsets: [String: Double] = [:]
    /// 単語同期（文字追従）を出すか。オフなら同期歌詞でも
    /// 現在行全体を光らせる行同期表示にし、プレーン歌詞は
    /// そのまま出す。端末に保存して次回も使う
    @Published var lyricsWordSyncOn: Bool = true
    /// 歌詞取得の世代（曲IDごと）。提供元を続けて切り替えた
    /// 時に、古い取得が後から結果を上書きしないようにする
    var lyricsGenerations: [String: Int] = [:]
    /// 提供元シートで選択して取得待ちの曲ID。取得できた
    /// 時だけシートを閉じ、失敗したら開いたままにする。
    /// シートを自分で閉じたら消す（後から成功しても
    /// 開き直したシートを勝手に閉じないため）
    var lyricsPickerPendingTrackID: String?
    /// 歌詞キャッシュ取得時の提供元設定。設定が変わったら
    /// キャッシュを捨てて取り直す
    var lyricsSettingsSignature: String = ""
    /// 歌詞メモリキャッシュのLRU順（古い順。購読対象外）。
    /// 無制限に溜めると曲数分だけ歌詞全文が残り続ける
    var lyricsCacheOrder: [String] = []
    /// 誤差・提供元の保存デバウンス用タスク（購読対象外）。
    /// 連打のたびに辞書全量をUserDefaultsへ書かない
    var lyricsOffsetSaveTask: Task<Void, Never>?
    var lyricsProviderSaveTask: Task<Void, Never>?
}

/// Musicコメントの取得・表示。曲ID＝videoIdのため
/// 通常動画のコメント取得をそのまま使う。取得は
/// コメントを開いた時だけで、表示は閲覧のみ。
/// 保持は直近1曲分だけ（開き直しで取り直さないため）
final class MusicCommentsState: ObservableObject {
    @Published var showComments: Bool = false
    @Published var comments: [CommentItem] = []
    /// commentsがどの曲のものか。曲が変わったら
    /// 前曲分を表示せず取り直す
    @Published var loadedTrackID: String?
    @Published var loadingTrackID: String?
    /// 取得失敗・コメント無効の曲。開き直すたびに
    /// 取り直さないようセッション内だけ覚える
    @Published var failedTrackIDs: Set<String> = []
    @Published var continuation: String?
    @Published var initialContinuation: String?
    @Published var sortTokens: CommentSortTokens?
    @Published var countText: String?
    /// 取得世代。曲送りで古い取得が後から
    /// 新しい曲の表示を上書きしないようにする
    var generation: Int = 0
    /// 一覧の表示状態（スクロール位置・追加取得分・
    /// チップ選択）。閉じて開き直しても同じ曲なら
    /// その位置・その並びから始める。曲が変わったら
    /// resetして先頭・人気順に戻す
    let retained = CommentsRetainedState()
    /// retainedがどの曲のものか
    var retainedTrackID: String?
}

/// 分割した状態グループの入れ物（購読対象ではない）。
/// タブ中身（Root側TabViewの3タブ）と再生バー等の
/// オーバーレイが別々のMusicViewになるため、状態は
/// ここに置いて全員で共有する
/// （キュー再生を通常UIへ戻っても続けるためでもある）
final class MusicState {
    let nav: MusicNavigationState
    let home = MusicHomeState()
    let shelfExpansion = MusicShelfExpansionState()
    let search = MusicSearchState()
    let library = MusicLibraryState()
    let queueState = MusicQueueState()
    let nowPlaying = MusicNowPlayingState()
    let chrome = MusicChromeState()
    let waveform = MusicWaveformState()
    let lyricsState = MusicLyricsState()
    let commentsState = MusicCommentsState()

    /// navはRootが購読するため外から渡す
    init(nav: MusicNavigationState = MusicNavigationState()) {
        self.nav = nav
    }
}

/// Music画面の入口。担当部分ごとに必要な状態グループ
/// だけを購読する（検索入力でホームやRootが、
/// 再生画面プルでタブ中身が再評価されないように）。
/// 購読はMusicHostが担当部分ごとの組み合わせで受ける
struct MusicView: View {
    @Binding var isPresented: Bool
    let player: PlayerController
    let state: MusicState
    let part: Part

    /// このMusicViewが担う部分。RootViewから指定するため、
    /// privateなMusicViewContent側ではなくこちらに定義する
    enum Part {
        /// Root側TabViewのMusicタブ中身（0=ホーム 1=探す 2=ライブラリ）
        case tab(Int)
        /// 再生バー／再生画面／シート等のオーバーレイ
        case chrome
    }

    /// 担当部分が購読する状態グループの変更通知
    private var publishers: [AnyPublisher<Void, Never>] {
        let objects: [ObservableObjectPublisher]
        switch part {
        case .tab(let index):
            switch index {
            case 1:
                // 探すタブ（ホーム・再生画面・波形・歌詞は
                // 購読しない。詳細表示がライブラリ情報を見るため
                // libraryも含める）
                objects = [state.nav.objectWillChange,
                           state.search.objectWillChange,
                           state.library.objectWillChange,
                           state.queueState.objectWillChange]
            case 2:
                // ライブラリタブ（ホーム・検索・再生画面・
                // 波形・歌詞は購読しない。棚開閉は専用グループを
                // 購読する）
                objects = [state.nav.objectWillChange,
                           state.shelfExpansion.objectWillChange,
                           state.library.objectWillChange,
                           state.queueState.objectWillChange]
            default:
                // ホームタブ（検索・再生画面・波形・歌詞は
                // 購読しない）
                objects = [state.nav.objectWillChange,
                           state.home.objectWillChange,
                           state.shelfExpansion.objectWillChange,
                           state.library.objectWillChange,
                           state.queueState.objectWillChange]
            }
        case .chrome:
            // 再生バー／再生画面オーバーレイ（検索・ホームは
            // 購読しない。キュー・保存先でlibraryも見る）
            objects = [state.nav.objectWillChange,
                       state.library.objectWillChange,
                       state.queueState.objectWillChange,
                       state.nowPlaying.objectWillChange,
                       state.chrome.objectWillChange,
                       state.waveform.objectWillChange,
                       state.lyricsState.objectWillChange,
                       state.commentsState.objectWillChange]
        }
        return objects.map { $0.eraseToAnyPublisher() }
    }

    var body: some View {
        MusicHost(publishers: publishers) {
            MusicViewContent(isPresented: $isPresented,
                             player: player, state: state,
                             part: part)
        }
    }
}

/// 再生画面の展開度に合わせてタブ中身（と自前タブバー）を
/// フェードアウトする。展開中はタブ中身（背景含む）を
/// 消して、再生画面側の背景と再生画面だけを見せる。
/// 展開度だけを購読し、
/// タブ中身自体は再評価しない
struct MusicPlayerExpansionFadeModifier: ViewModifier {
    @ObservedObject private var nowPlaying: MusicNowPlayingState
    @AppStorage(Settings.musicArtworkAnimationKey)
    private var musicArtworkAnimation = true
    var enabled: Bool

    init(nowPlaying: MusicNowPlayingState, enabled: Bool) {
        _nowPlaying = ObservedObject(wrappedValue: nowPlaying)
        self.enabled = enabled
    }

    /// 再生画面側の不透明度（進捗0.9で出切る）と同じ形で
    /// 逆向きに消す。アニメーションも再生画面側と揃える
    /// （プル中は指追従、離した直後は初速度付きバネ）
    private var animation: Animation? {
        if nowPlaying.nowPlayingPullLocked == true {
            return nil
        }
        guard musicArtworkAnimation else {
            return .easeInOut(duration: 0.25)
        }
        if let release = nowPlaying.releaseSpring {
            return .interpolatingSpring(
                mass: 1,
                stiffness: pow(2 * Double.pi
                               / release.response, 2),
                damping: 4 * Double.pi * release.damping
                    / release.response,
                initialVelocity: release.velocity)
        }
        return .spring(response: 0.55, dampingFraction: 0.92)
    }

    func body(content: Content) -> some View {
        let progress = nowPlaying.nowPlayingProgress
        let t = min(max(progress / 0.9, 0), 1)
        let factor = t * t * (3 - 2 * t)
        content
            .opacity(enabled ? 1 - factor : 1)
            .allowsHitTesting(!enabled || progress < 0.5)
            .animation(animation, value: progress)
    }
}

/// 再生画面の展開中はシステムタブバーを隠す。隠さないと
/// 展開中もタブバーだけが再生画面の背景の上に残って見える
struct MusicPlayerTabBarHideModifier: ViewModifier {
    @ObservedObject private var nowPlaying: MusicNowPlayingState
    var baseHidden: Bool

    init(nowPlaying: MusicNowPlayingState, baseHidden: Bool) {
        _nowPlaying = ObservedObject(wrappedValue: nowPlaying)
        self.baseHidden = baseHidden
    }

    func body(content: Content) -> some View {
        content.modifier(YTHideSystemTabBar(
            hidden: baseHidden
                || nowPlaying.nowPlayingProgress > 0.5))
    }
}

/// 状態グループの変更で中身を作り直すホスト。
/// 以前は@ObservedObjectを持つViewModifierの連鎖で
/// 購読していたが、モディファイアへ渡された中身は
/// 入力が同じだとSwiftUIが再評価を省くため、状態が
/// 変わっても画面へ反映されなかった（ホーム取得が
/// 終わっても骨組みのまま、歯車を押しても設定シートが
/// 開かず、YTLiteへ切り替えると開く、実機報告
/// 2026-12-24）。中身はこのホストのbodyの中で作る
/// （従来のホスト5種と同じ形で、組み合わせだけを
/// 呼び出し側から渡す）
private struct MusicHost<Content: View>: View {
    private let publisher: AnyPublisher<Void, Never>
    private let content: () -> Content
    @State private var tick = 0
    @State private var tickScheduled = false

    init(publishers: [AnyPublisher<Void, Never>],
         @ViewBuilder content: @escaping () -> Content) {
        publisher = Publishers.MergeMany(publishers)
            .eraseToAnyPublisher()
        self.content = content
    }

    var body: some View {
        // tickを読むことで変更通知のたびにこのbodyが
        // 再評価され、中身が作り直される
        let _ = tick
        content()
            .onReceive(publisher) { _ in
                // 同じフレーム内の複数変更は1回の再評価にまとめる
                guard !tickScheduled else { return }
                tickScheduled = true
                DispatchQueue.main.async {
                    tickScheduled = false
                    tick &+= 1
                }
            }
    }
}

/// 詳細内の横ドラッグで曲行タップが成立しないよう
/// 抑止するための共有状態。縦ScrollViewは横ドラッグでは
/// スクロール自体を始めないため、方向ロック＋
/// canCancelContentTouchesだけではタッチがキャンセル
/// されず、指を離した時に行のButtonが発火してしまう
/// （実機報告 2026-12-23）。ドラッグ中と終了直後だけ
/// タップを無効化する。ObservableObjectにしないのは、
/// ドラッグのたびに詳細全体を再評価させないため
/// （参照をそのまま渡し、中身の変化では再描画しない）
final class MusicDetailTapSuppressor {
    private var isDragActive = false
    private var lastDragEndedAt: Date?
    private var clearGeneration = 0
    private var lastClearScheduledAt: Date?

    /// 8pt以上のドラッグが始まった／続いている。
    /// 軸を問わない（斜め引きでもタップにしない。
    /// 縦スクロールは従来通りScrollView側が担う）
    func noteDragChanged() {
        isDragActive = true
        // 終了通知が来なかった場合の保険。移動が続く間は
        // 予約を先送りし、長いスライドの途中で解除しない
        let now = Date()
        if let last = lastClearScheduledAt,
           now.timeIntervalSince(last) < 1 {
            return
        }
        lastClearScheduledAt = now
        clearGeneration += 1
        let generation = clearGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            [weak self] in
            guard let self,
                  self.clearGeneration == generation else { return }
            self.isDragActive = false
        }
    }

    func noteDragEnded() {
        isDragActive = false
        lastDragEndedAt = Date()
        clearGeneration += 1
        lastClearScheduledAt = nil
    }

    func reset() {
        isDragActive = false
        lastDragEndedAt = nil
        clearGeneration += 1
        lastClearScheduledAt = nil
    }

    /// Buttonの発火とドラッグ終了通知のどちらが先でも
    /// 抑止できるよう、終了後0.25秒も対象にする
    /// （通常タップはドラッグ自体が始まらないため不変）
    var shouldSuppressTap: Bool {
        if isDragActive { return true }
        guard let ended = lastDragEndedAt else { return false }
        return Date().timeIntervalSince(ended) < 0.25
    }
}

/// 詳細（プレイリスト／アルバム／アーティスト等）の
/// 左端スワイプ戻り専用ラッパー。詳細はNavigationStack
/// ではなくタブ中身への重ね表示のためシステムの戻る
/// ジェスチャが無く自前で付ける。追従量をここに閉じ込め、
/// 指の移動でMusicViewContent全体（下のタブ中身・
/// ヘッダー含む）が再評価されないようにする。中身は
/// 親が作った値をそのまま保持し、再評価範囲はこの
/// ラッパーのoffset変換だけに絞る。影は付けない
/// （全画面ビューへの影は移動中の再合成が重いため）
private struct MusicListBackSwipe<Content: View>: View {
    /// 詳細の世代。開き直し・別詳細への切替で追従量を
    /// リセットし、遅延クローズの対象判定にも使う
    let generation: Int
    /// 閉じ確定時に世代を渡す。親は現在の世代と一致する
    /// 時だけ閉じる（滑っている間に開いた別の詳細を
    /// 閉じないため）
    let onClose: (Int) -> Void
    let content: Content

    @State private var offset: CGFloat = 0
    /// 方向ロック。nil=未判定、true=横（戻り）で確定、
    /// false=このドラッグでは戻らない（縦・左端外等）。
    /// 一度決めたらドラッグ終了まで変えない（斜め引きで
    /// 追従が止まっては跳ぶのを防ぐ）。そのドラッグ中だけ
    /// の判定で、他の操作は通常通り受け付ける
    @State private var lockedHorizontal: Bool?
    /// 左端以外も含め、横ドラッグで確定した間だけ
    /// 詳細内の縦スクロールを止める（斜め引きで縦横
    /// 両方が動くのを防ぐ。曲タップの抑止は
    /// tapSuppressorが担う。方向ロックだけでは横
    /// ドラッグ時にタッチがキャンセルされないため）
    @State private var horizontalDragLocked = false
    /// 横スライドで曲行タップが発火しないための抑止状態。
    /// 曲行側と同じインスタンスを親から受け取る
    let tapSuppressor: MusicDetailTapSuppressor
    /// 横／縦の軸判定が済んだドラッグかどうか。
    /// 一度決めたらドラッグ終了まで変えない
    @State private var dragAxisDecided = false
    /// 解除予約の世代。古い予約で新しいドラッグの
    /// ロックを外さないため
    @State private var suppressionGeneration = 0
    /// ジェスチャ実行中フラグ。キャンセル時はonEndedが
    /// 来ないがGestureStateは必ず戻るため、戻った時点で
    /// ロックが残っていればキャンセルとみなして掃除する
    @GestureState private var swipeGestureActive = false
    @GestureState private var horizontalGestureActive = false

    init(generation: Int, onClose: @escaping (Int) -> Void,
         tapSuppressor: MusicDetailTapSuppressor,
         @ViewBuilder content: () -> Content) {
        self.generation = generation
        self.onClose = onClose
        self.tapSuppressor = tapSuppressor
        self.content = content()
    }

    var body: some View {
        content
            .scrollDisabled(horizontalDragLocked)
            .offset(x: offset)
            .simultaneousGesture(gesture)
            .simultaneousGesture(horizontalDragGesture)
            .onChange(of: generation) { _, _ in
                // 開き直し・ロゴ／タブでの閉じで追従量を
                // 残さない（同じ詳細の開き直しでも世代が
                // 進むので効く）
                offset = 0
                lockedHorizontal = nil
                horizontalDragLocked = false
                dragAxisDecided = false
                suppressionGeneration += 1
                tapSuppressor.reset()
            }
            .onChange(of: swipeGestureActive) { _, active in
                // 通常終了はonEndedでロックを外すため、
                // ここで残っているのはキャンセル時だけ
                guard !active, lockedHorizontal != nil
                else { return }
                lockedHorizontal = nil
                tapSuppressor.noteDragEnded()
                withAnimation(.spring(response: 0.32,
                                      dampingFraction: 0.86)) {
                    offset = 0
                }
            }
            .onChange(of: horizontalGestureActive) { _, active in
                guard !active, dragAxisDecided else { return }
                dragAxisDecided = false
                horizontalDragLocked = false
                tapSuppressor.noteDragEnded()
            }
    }

    /// 開始位置を問わず、横優勢のドラッグで確定したら
    /// 縦スクロールを止める。縦優勢なら何もしない。
    /// 通常タップは8pt未満で確定しないため不変。
    /// 解除は終了80ms後（離した瞬間の勢いの持ち越し
    /// 回避）。終了が来なかった場合の保険として
    /// 4秒で強制解除する
    private var horizontalDragGesture: some Gesture {
        DragGesture(minimumDistance: 8,
                    coordinateSpace: .global)
            .updating($horizontalGestureActive) { _, state, _ in
                state = true
            }
            .onChanged { value in
                // 軸判定前でも、8pt以上動いた時点でタップ
                // 抑止を始める（離した時のButton発火防止）
                tapSuppressor.noteDragChanged()
                guard !dragAxisDecided else { return }
                let width = abs(value.translation.width)
                let height = abs(value.translation.height)
                if width > height * 1.15 {
                    dragAxisDecided = true
                    horizontalDragLocked = true
                    suppressionGeneration += 1
                    let token = suppressionGeneration
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 4) {
                        guard suppressionGeneration == token
                        else { return }
                        horizontalDragLocked = false
                        dragAxisDecided = false
                    }
                } else if height > width * 1.15 {
                    dragAxisDecided = true
                }
            }
            .onEnded { _ in
                tapSuppressor.noteDragEnded()
                dragAxisDecided = false
                guard horizontalDragLocked else { return }
                suppressionGeneration += 1
                let token = suppressionGeneration
                DispatchQueue.main.asyncAfter(
                    deadline: .now() + 0.08) {
                    guard suppressionGeneration == token
                    else { return }
                    horizontalDragLocked = false
                }
            }
    }

    /// 左端（セーフエリア内側28pt以内）から始まった
    /// 横優勢のドラッグだけ
    /// 追従する（縦スクロールや曲行タップと競合させない
    /// ため同時ジェスチャにする）。90pt以上、または
    /// 勢いよく離したら閉じる
    private var gesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($swipeGestureActive) { _, state, _ in
                state = true
            }
            .onChanged { value in
                tapSuppressor.noteDragChanged()
                if lockedHorizontal == nil {
                    // 横画面は左セーフエリア約59ptの中身が
                    // 始まる位置を基準にする（縦画面は0＋28）
                    let safeLeft = UIApplication.shared
                        .connectedScenes
                        .compactMap {
                            ($0 as? UIWindowScene)?.keyWindow
                        }
                        .first?.safeAreaInsets.left ?? 0
                    lockedHorizontal =
                        value.startLocation.x <= safeLeft + 28
                        && value.translation.width > 0
                        && abs(value.translation.width)
                            > abs(value.translation.height)
                }
                guard lockedHorizontal == true else { return }
                // 認識までの12pt分を引いて、認識した瞬間に
                // 12pt跳ばないようにする
                offset = max(0, value.translation.width - 12)
            }
            .onEnded { value in
                tapSuppressor.noteDragEnded()
                let wasLocked = lockedHorizontal == true
                lockedHorizontal = nil
                guard wasLocked, offset > 0 else { return }
                let flick = value.predictedEndTranslation.width
                    - value.translation.width
                if value.translation.width > 90 || flick > 160 {
                    // 画面外まで滑らせてから閉じる
                    let closingGeneration = generation
                    withAnimation(.easeOut(duration: 0.22)) {
                        offset = UIScreen.main.bounds.width
                    }
                    DispatchQueue.main.asyncAfter(
                        deadline: .now() + 0.22) {
                        onClose(closingGeneration)
                    }
                } else {
                    withAnimation(.spring(response: 0.32,
                                          dampingFraction: 0.86)) {
                        offset = 0
                    }
                }
            }
    }
}

/// プレイリスト詳細の曲一覧スクロールへ方向ロックを
/// 当てるための透明ビュー。曲一覧のScrollViewの中
/// （LazyVStackの背景）に置き、祖先の実物
/// UIScrollViewを探して設定する。横ドラッグが先に
/// 優勢になると縦スクロールが始まらない。ただし
/// スクロールが始まらない分canCancelContentTouches
/// では曲行タップがキャンセルされないため、タップ
/// 抑止はMusicDetailTapSuppressor側で明示的に行う。
/// 縦ドラッグは従来通り。
/// 左端スワイプ戻りはMusicListBackSwipe側が担う
private struct MusicDetailScrollLockConfigurator:
    UIViewRepresentable {
    final class ConfiguratorView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { configure() }
        }

        func configure() {
            var ancestor = superview
            while let current = ancestor {
                if let scrollView = current as? UIScrollView {
                    if !scrollView.isDirectionalLockEnabled {
                        scrollView.isDirectionalLockEnabled = true
                    }
                    if !scrollView.canCancelContentTouches {
                        scrollView.canCancelContentTouches = true
                    }
                    if !scrollView.delaysContentTouches {
                        scrollView.delaysContentTouches = true
                    }
                    return
                }
                ancestor = current.superview
            }
        }
    }

    func makeUIView(context: Context) -> ConfiguratorView {
        let view = ConfiguratorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: ConfiguratorView,
                      context: Context) {
        if uiView.window != nil { uiView.configure() }
    }
}

private struct MusicViewContent: View {
    @Binding var isPresented: Bool
    /// 再生状態（isPlaying／ended等）はPlayerController側で
    /// 公開されるため、セッションとは別に直接購読する
    @ObservedObject var player: PlayerController
    @EnvironmentObject private var session: PlaybackSession
    /// ショートカット（App Intents）からの操作の受け口
    @ObservedObject private var shortcutCenter =
        MusicShortcutCenter.shared
    /// プレイリスト曲キャッシュ（保存済み表示・キャッシュ再生用）
    @ObservedObject private var musicCache = MusicCacheStore.shared
    /// デザイン設定（タブバーの形をYTLite側と揃えるため）
    @Environment(\.ytLiquidGlass) private var liquidGlass
    /// バックグラウンドでは波形FFT解析を止める
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @Namespace private var playlistMorph
    @AppStorage(Settings.leftHandedKey) private var leftHanded = false
    /// 再生画面アートワークの画質（設定→表示、長辺px）
    @AppStorage(Settings.musicCacheEnabledKey)
    private var musicCacheEnabled = true
    @AppStorage(Settings.musicArtworkQualityKey)
    private var musicArtworkQuality = 720
    /// 曲切替時のアートワーク切り替え効果
    /// （既存／クロスフェード／スライド）
    @AppStorage(Settings.artworkTransitionKey) private var artworkTransition = "shuffle"
    /// 間奏表示（"off" / "dots" / "bar"）
    @AppStorage(Settings.interludeStyleKey)
    private var interludeStyle = "dots"
    @AppStorage(Settings.musicArtworkAnimationKey)
    private var musicArtworkAnimation = true
    /// 再生画面のアートワーク枠を画像比率に合わせるか
    /// （設定→表示、デフォルトOFF＝正方形枠）
    @AppStorage(Settings.musicArtworkMatchAspectKey)
    private var musicArtworkMatchAspect = false
    /// タブ中身とオーバーレイで共有する状態
    /// 購読はホスト側が担当し、こちらは入れ物だけ持つ
    let state: MusicState
    /// このMusicViewが担う部分
    let part: Part

    typealias Part = MusicView.Part

    // 共有状態への転送（本文側の参照を従来通り保つため）
    private var tab: Int {
        get { state.nav.tab }
        nonmutating set { state.nav.tab = newValue }
    }
    private var shelves: [MusicShelf] {
        get { state.home.shelves }
        nonmutating set { state.home.shelves = newValue }
    }
    private var extraShelves: [MusicShelf] {
        get { state.home.extraShelves }
        nonmutating set { state.home.extraShelves = newValue }
    }
    private var expandedExtraShelfTitles: Set<String> {
        get { state.shelfExpansion.expandedExtraShelfTitles }
        nonmutating set { state.shelfExpansion.expandedExtraShelfTitles = newValue }
    }
    private var loadingExtraShelfTitles: Set<String> {
        get { state.home.loadingExtraShelfTitles }
        nonmutating set { state.home.loadingExtraShelfTitles = newValue }
    }
    private var extraShelfErrors: [String: String] {
        get { state.home.extraShelfErrors }
        nonmutating set { state.home.extraShelfErrors = newValue }
    }
    private var expandedHomeShelfKeys: Set<String> {
        get { state.shelfExpansion.expandedHomeShelfKeys }
        nonmutating set { state.shelfExpansion.expandedHomeShelfKeys = newValue }
    }
    private var isLoadingHome: Bool {
        get { state.home.isLoadingHome }
        nonmutating set { state.home.isLoadingHome = newValue }
    }
    private var homeError: String? {
        get { state.home.homeError }
        nonmutating set { state.home.homeError = newValue }
    }
    private var didLoadHome: Bool {
        get { state.home.didLoadHome }
        nonmutating set { state.home.didLoadHome = newValue }
    }
    private var query: String {
        get { state.search.query }
        nonmutating set { state.search.query = newValue }
    }
    private var searchFilter: MusicAPI.SearchFilter {
        get { state.search.searchFilter }
        nonmutating set { state.search.searchFilter = newValue }
    }
    private var searchResults: [MusicItem] {
        get { state.search.searchResults }
        nonmutating set { state.search.searchResults = newValue }
    }
    private var isSearching: Bool {
        get { state.search.isSearching }
        nonmutating set { state.search.isSearching = newValue }
    }
    private var searchError: String? {
        get { state.search.searchError }
        nonmutating set { state.search.searchError = newValue }
    }
    private var searchSuggestions: [String] {
        get { state.search.searchSuggestions }
        nonmutating set { state.search.searchSuggestions = newValue }
    }
    private var suggestionItems: [MusicItem] {
        get { state.search.suggestionItems }
        nonmutating set { state.search.suggestionItems = newValue }
    }
    private var suggestionsActive: Bool {
        get { state.search.suggestionsActive }
        nonmutating set { state.search.suggestionsActive = newValue }
    }
    private var suggestionTask: Task<Void, Never>? {
        get { state.search.suggestionTask }
        nonmutating set { state.search.suggestionTask = newValue }
    }
    private var myPlaylists: [PlaylistItem] {
        get { state.library.myPlaylists }
        nonmutating set { state.library.myPlaylists = newValue }
    }
    private var playlistsOfflineOnly: Bool {
        get { state.library.playlistsOfflineOnly }
        nonmutating set {
            state.library.playlistsOfflineOnly = newValue
        }
    }
    private var playlistOrder: [String] {
        get { state.library.playlistOrder }
        nonmutating set { state.library.playlistOrder = newValue }
    }
    private var manuallyHiddenPlaylistIDs: Set<String> {
        get { state.library.manuallyHiddenPlaylistIDs }
        nonmutating set {
            state.library.manuallyHiddenPlaylistIDs = newValue
        }
    }
    private var isEditingPlaylists: Bool {
        get { state.library.isEditingPlaylists }
        nonmutating set { state.library.isEditingPlaylists = newValue }
    }
    private var knownLinkedPlaylistIDs: Set<String> {
        get { state.library.knownLinkedPlaylistIDs }
        nonmutating set { state.library.knownLinkedPlaylistIDs = newValue }
    }
    private var libraryShelves: [MusicShelf] {
        get { state.library.libraryShelves }
        nonmutating set { state.library.libraryShelves = newValue }
    }
    private var ownPlaylistTrackIDs: [String: [String]] {
        get { state.library.ownPlaylistTrackIDs }
        nonmutating set { state.library.ownPlaylistTrackIDs = newValue }
    }
    private var isLoadingLibrary: Bool {
        get { state.library.isLoadingLibrary }
        nonmutating set { state.library.isLoadingLibrary = newValue }
    }
    private var openedList: MusicItem? {
        get { state.nav.openedList }
        nonmutating set { state.nav.openedList = newValue }
    }
    private var openedTracks: [MusicItem] {
        get { state.nav.openedTracks }
        nonmutating set { state.nav.openedTracks = newValue }
    }
    private var removingPlaylistTrackKeys: Set<String> {
        get { state.nav.removingPlaylistTrackKeys }
        nonmutating set {
            state.nav.removingPlaylistTrackKeys = newValue
        }
    }
    private var isLoadingList: Bool {
        get { state.nav.isLoadingList }
        nonmutating set { state.nav.isLoadingList = newValue }
    }
    private var queue: [VideoItem] {
        get { state.queueState.queue }
        nonmutating set { state.queueState.queue = newValue }
    }
    private var queueSourceBrowseIDs: [String?] {
        get { state.queueState.queueSourceBrowseIDs }
        nonmutating set { state.queueState.queueSourceBrowseIDs = newValue }
    }
    /// 現在の曲の再生元browseID（不明ならnil）
    private var currentQueueSourceBrowseID: String? {
        queueSourceBrowseIDs.indices.contains(queueIndex)
            ? queueSourceBrowseIDs[queueIndex] : nil
    }
    private var queueIndex: Int {
        get { state.queueState.queueIndex }
        nonmutating set { state.queueState.queueIndex = newValue }
    }
    private var shuffleOn: Bool {
        get { state.queueState.shuffleOn }
        nonmutating set { state.queueState.shuffleOn = newValue }
    }
    private var repeatMode: Int {
        get { state.queueState.repeatMode }
        nonmutating set { state.queueState.repeatMode = newValue }
    }
    private var nowPlayingProgress: Double {
        get { state.nowPlaying.nowPlayingProgress }
        nonmutating set { state.nowPlaying.nowPlayingProgress = newValue }
    }
    private var nowPlayingExpandedSettled: Bool {
        get { state.nowPlaying.nowPlayingExpandedSettled }
        nonmutating set {
            state.nowPlaying.nowPlayingExpandedSettled = newValue
        }
    }
    private var barArtworkFrame: CGRect {
        get { state.nowPlaying.barArtworkFrame }
        nonmutating set { state.nowPlaying.barArtworkFrame = newValue }
    }
    private var fullArtworkFrame: CGRect {
        get { state.nowPlaying.fullArtworkFrame }
        nonmutating set { state.nowPlaying.fullArtworkFrame = newValue }
    }
    private var artworkAspects: [String: Double] {
        get { state.nowPlaying.artworkAspects }
        nonmutating set { state.nowPlaying.artworkAspects = newValue }
    }
    /// 再生画面の枠に使う縦横比。「画像比率に合わせる」
    /// OFF・未取得の間は従来通り1（正方形）
    private func artworkAspect(_ track: VideoItem) -> CGFloat {
        guard musicArtworkMatchAspect,
              let aspect = artworkAspects[track.id],
              aspect > 0 else { return 1 }
        return CGFloat(aspect)
    }
    private var keepBlackBarIDs: Set<String> {
        get { state.nowPlaying.keepBlackBarIDs }
        nonmutating set {
            state.nowPlaying.keepBlackBarIDs = newValue
        }
    }
    private var detectedBlackBarIDs: Set<String> {
        get { state.nowPlaying.detectedBlackBarIDs }
        nonmutating set {
            state.nowPlaying.detectedBlackBarIDs = newValue
        }
    }
    private var artworkHighRes: Bool {
        get { state.nowPlaying.artworkHighRes }
        nonmutating set { state.nowPlaying.artworkHighRes = newValue }
    }
    /// 展開時のアートワーク寸法（設定値が候補外なら720）
    private var expandedArtworkSize: Int {
        [256, 544, 720, 1080].contains(musicArtworkQuality)
            ? musicArtworkQuality : 720
    }
    private var nowPlayingPullLocked: Bool? {
        get { state.nowPlaying.nowPlayingPullLocked }
        nonmutating set { state.nowPlaying.nowPlayingPullLocked = newValue }
    }
    /// response/dampingFraction指定のバネと同等の硬さで、
    /// 初速度（残り距離で正規化した値）を持てるバネ。`.spring`は
    /// 初速度を渡せないためinterpolatingSpringへ換算する
    /// （質量1、剛性=(2π/response)²、減衰係数=4π×減衰率/response）
    private func springWithVelocity(
        response: Double, dampingFraction: Double,
        initialVelocity: Double) -> Animation {
        .interpolatingSpring(
            mass: 1,
            stiffness: pow(2 * Double.pi / response, 2),
            damping: 4 * Double.pi * dampingFraction / response,
            initialVelocity: initialVelocity)
    }
    /// 展開度変化へ付けるアニメーション。プル中は指追従を
    /// 優先して切り、離した直後は指速度を引き継いだバネ、
    /// それ以外は通常の開閉バネ
    /// 透明度の段階を早めに始めて徐々に変えるための
    /// smoothstep（0〜1に丸めて両端を緩やかにする）
    private func smoothStep(_ value: Double) -> Double {
        let t = min(max(value, 0), 1)
        return t * t * (3 - 2 * t)
    }
    private var nowPlayingProgressAnimation: Animation? {
        if nowPlayingPullLocked == true { return nil }
        guard musicArtworkAnimation else {
            return .easeInOut(duration: 0.25)
        }
        if let release = state.nowPlaying.releaseSpring {
            return springWithVelocity(
                response: release.response,
                dampingFraction: release.damping,
                initialVelocity: release.velocity)
        }
        return .spring(response: 0.55, dampingFraction: 0.92)
    }
    private var showSettings: Bool {
        get { state.chrome.showSettings }
        nonmutating set { state.chrome.showSettings = newValue }
    }
    private var settingsLoginScope: String? {
        get { state.chrome.settingsLoginScope }
        nonmutating set { state.chrome.settingsLoginScope = newValue }
    }
    private var showQueue: Bool {
        get { state.chrome.showQueue }
        nonmutating set { state.chrome.showQueue = newValue }
    }
    private var showWaveformSettings: Bool {
        get { state.chrome.showWaveformSettings }
        nonmutating set { state.chrome.showWaveformSettings = newValue }
    }
    private var membraneFullscreen: Bool {
        get { state.chrome.membraneFullscreen }
        nonmutating set { state.chrome.membraneFullscreen = newValue }
    }
    /// 膜の全画面表示が実際に効いているか。状態だけ残って
    /// 縦画面・歌詞表示中などでも膜の位置やアートワーク
    /// 非表示が効き続けないよう、表示側は全てこちらで判定する。
    /// 条件を外れたらchromeChangeModifiers側で状態自体も戻す
    private var membraneFullscreenActive: Bool {
        membraneFullscreen
            && verticalSizeClass == .compact
            && waveformStyle == .membrane
            && !showLyrics && !showMusicComments
            && nowPlayingProgress > 0.5
            && currentTrack != nil
    }
    private var saveTarget: VideoItem? {
        get { state.chrome.saveTarget }
        nonmutating set { state.chrome.saveTarget = newValue }
    }
    private var toast: String? {
        get { state.chrome.toast }
        nonmutating set { state.chrome.toast = newValue }
    }
    private var likedIDs: Set<String> {
        get { state.queueState.likedIDs }
        nonmutating set { state.queueState.likedIDs = newValue }
    }
    private var musicSearchHistory: [String] {
        get { state.search.musicSearchHistory }
        nonmutating set { state.search.musicSearchHistory = newValue }
    }
    private var waveformStyle: MusicWaveformStyle {
        get { state.waveform.waveformStyle }
        nonmutating set { state.waveform.waveformStyle = newValue }
    }
    private var waveformArtworkOn: Bool {
        get { state.waveform.waveformArtworkOn }
        nonmutating set { state.waveform.waveformArtworkOn = newValue }
    }
    /// 波形（棒／膜）でアートワークをオフにしているか
    private var waveformHidesArtwork: Bool {
        waveformStyle != .off && !waveformArtworkOn
    }
    /// 移動するアートワークのレイヤー自体を出さないか。
    /// アートワークオフ時・歌詞表示中・アニメーション
    /// オフ時は、透明にして残すのではなくレイヤーごと
    /// 外し、遷移の合成対象から除く。ミニ枠の画像だけは
    /// 再生バー側に常時残し、アニメーションオフ時の
    /// 全画面アートワークは再生画面側に静止で出す
    private var hidesArtworkLayer: Bool {
        waveformHidesArtwork || showLyrics
            || showMusicComments
            || !musicArtworkAnimation
    }
    /// アートワークを停止時の寸法へ縮めるか。再生意図が
    /// 無く、読み込み中でもない時だけ。スキップ直後は
    /// 実rateが落ちて停止扱いになりやすく、そのまま使うと
    /// 再生が始まるまで少し縮んで見える
    private var artworkPaused: Bool {
        !player.isPlaybackActive && !player.isLoading
    }
    private var artworkPosition: WaveformArtworkPosition {
        get { state.waveform.artworkPosition }
        nonmutating set { state.waveform.artworkPosition = newValue }
    }
    private var waveformRainbowOn: Bool {
        get { state.waveform.waveformRainbowOn }
        nonmutating set { state.waveform.waveformRainbowOn = newValue }
    }
    private var membraneRainbowOn: Bool {
        get { state.waveform.membraneRainbowOn }
        nonmutating set { state.waveform.membraneRainbowOn = newValue }
    }
    private var membraneParticles: MembraneParticleLevel {
        get { state.waveform.membraneParticles }
        nonmutating set { state.waveform.membraneParticles = newValue }
    }
    private var membraneResolution: MembraneResolutionLevel {
        get { state.waveform.membraneResolution }
        nonmutating set { state.waveform.membraneResolution = newValue }
    }
    private var membraneFPS: MembraneFPSLevel {
        get { state.waveform.membraneFPS }
        nonmutating set { state.waveform.membraneFPS = newValue }
    }
    private var showLyrics: Bool {
        get { state.lyricsState.showLyrics }
        nonmutating set { state.lyricsState.showLyrics = newValue }
    }
    private var showMusicComments: Bool {
        get { state.commentsState.showComments }
        nonmutating set {
            state.commentsState.showComments = newValue
        }
    }
    private var lyricsCache: [String: MusicLyrics] {
        get { state.lyricsState.lyricsCache }
        nonmutating set { state.lyricsState.lyricsCache = newValue }
    }
    private var lyricsLoadingID: String? {
        get { state.lyricsState.lyricsLoadingID }
        nonmutating set { state.lyricsState.lyricsLoadingID = newValue }
    }
    private var lyricsFailedIDs: Set<String> {
        get { state.lyricsState.lyricsFailedIDs }
        nonmutating set { state.lyricsState.lyricsFailedIDs = newValue }
    }
    private var showLyricsProviderPicker: Bool {
        get { state.lyricsState.showLyricsProviderPicker }
        nonmutating set { state.lyricsState.showLyricsProviderPicker = newValue }
    }
    private var lyricsInfoProvider: LyricsProvider? {
        get { state.lyricsState.lyricsInfoProvider }
        nonmutating set {
            state.lyricsState.lyricsInfoProvider = newValue
        }
    }
    private var lyricsUnavailableProviders:
        [String: Set<LyricsProvider>] {
        get { state.lyricsState.lyricsUnavailableProviders }
        nonmutating set {
            state.lyricsState.lyricsUnavailableProviders = newValue
        }
    }
    private var manualLyricsProviders: [String: LyricsProvider] {
        get { state.lyricsState.manualLyricsProviders }
        nonmutating set { state.lyricsState.manualLyricsProviders = newValue }
    }
    private var lyricsOffsets: [String: Double] {
        get { state.lyricsState.lyricsOffsets }
        nonmutating set { state.lyricsState.lyricsOffsets = newValue }
    }
    private var lyricsWordSyncOn: Bool {
        get { state.lyricsState.lyricsWordSyncOn }
        nonmutating set { state.lyricsState.lyricsWordSyncOn = newValue }
    }
    private var cacheScheduleTask: Task<Void, Never>? {
        get { state.chrome.cacheScheduleTask }
        nonmutating set { state.chrome.cacheScheduleTask = newValue }
    }
    private var artworkPalettes: [String: [Double]] {
        get { state.chrome.artworkPalettes }
        nonmutating set { state.chrome.artworkPalettes = newValue }
    }
    private var searchFocusRequest: Int {
        get { state.search.searchFocusRequest }
        nonmutating set { state.search.searchFocusRequest = newValue }
    }
    private var searchFocusToggleRequest: Int {
        get { state.search.searchFocusToggleRequest }
        nonmutating set {
            state.search.searchFocusToggleRequest = newValue
        }
    }
    private var libraryLoadRequest: Int {
        get { state.nav.libraryLoadRequest }
        nonmutating set { state.nav.libraryLoadRequest = newValue }
    }
    @FocusState private var searchFocused: Bool

    private let api = MusicAPI()
    private let dataAPI = InnerTubeData()
    // 自分のプレイリスト編集（詳細画面の「…」）
    @State private var playlistEditID: String?
    @State private var showPlaylistRename = false
    @State private var playlistRenameTitle = ""
    @State private var showPlaylistDescription = false
    @State private var playlistDescription = ""
    @State private var showPlaylistDelete = false
    @State private var currentPlaylistPrivacy: String?
    @State private var currentPlaylistDescription: String?
    @AppStorage(Settings.musicAmbientBackgroundKey)
    private var musicAmbientBackground = true
    // プレイリストアイコンの再生中曲への追従（デフォルトOFF）
    @AppStorage(Settings.musicPlaylistIconFollowTrackKey)
    private var playlistIconFollowTrack = false
    // クロスフェード＋次曲プリロード（デフォルトOFF）
    @AppStorage(Settings.musicCrossfadeKey)
    private var musicCrossfade = false
    // ギャップレス再生（デフォルトOFF）
    @AppStorage(Settings.musicGaplessKey)
    private var musicGapless = false
    // コメントボタン（デフォルトON）
    @AppStorage(Settings.musicCommentsKey)
    private var musicCommentsEnabled = true
    // アートワーク下の音質表示（デフォルトON）
    @AppStorage(Settings.musicAudioInfoKey)
    private var musicAudioInfo = true
    // 音量バー（デフォルトOFF）
    @AppStorage(Settings.musicVolumeBarKey)
    private var musicVolumeBar = false
    @AppStorage(Settings.musicLoudnessKey)
    private var musicLoudness = true
    /// プルジェスチャ実行中フラグ。キャンセル時は
    /// onEndedが来ないがGestureStateは必ず戻るため、
    /// 戻った時点でロックが残っていれば掃除する
    @GestureState private var pullGestureActive = false
    /// 歌詞・コメント枠の実測位置（全体座標）。横画面の
    /// 下プルでこの枠内だけを除くために記録する
    @State private var lyricsCommentsFrame: CGRect = .zero
    /// YTLiteからMusicへ切り替えた直後は、アートワーク枠の
    /// 実測が回転前の位置から追いつく過程で一度だけ
    /// 右上へ寄って戻る動きになるため、その間だけ
    /// 枠追従アニメーションを切る
    @State private var suppressArtworkFrameAnimation = false
    /// 膜の全画面表示でタップした時に出す操作オーバーレイ
    /// （YTLiteプレーヤーの横全画面と同じ出し入れ）
    @State private var membraneControlsVisible = false
    @State private var membraneControlsHideTask:
        Task<Void, Never>?
    @State private var membraneScrubState = ScrubState()
    @State private var membraneScrubbing = false
    /// ダブルタップ±10秒の累積表示（プレーヤーと同じ）
    @State private var membraneSeekIndicator: String?
    @State private var membraneSeekIndicatorRight = true
    @State private var membraneAccumulatedSeek: Double = 0
    @State private var membraneSeekResetTask: Task<Void, Never>?
    @State private var membraneLastTapDate: Date?
    @State private var membraneControlsBeforeTapSequence: Bool?
    @State private var membraneTapSequenceStart: Date?
    /// 設定「タップ遅延表示」用の保留タスク
    @State private var membranePendingControlsTask:
        Task<Void, Never>?
    /// 長押し2倍速（プレーヤーと同じ）
    @State private var membraneBoosting = false
    @State private var membraneBoostTask: Task<Void, Never>?
    @GestureState private var membraneBoostTouchActive = false
    /// 全画面の歯車から開く膜の画質設定
    /// （解像度・fps・粒子数だけ）
    @State private var showMembraneQualitySettings = false
    /// 画質パネルのページ（0=一覧、1=解像度、2=fps、3=粒子数）
    @State private var membraneQualityPage = 0
    /// 全画面のままバックグラウンドへ行ったか。
    /// 縦向きで復帰したらアニメーションなしで即時解除する
    @State private var membraneWasBackgrounded = false
    @State private var suppressMembraneFullscreenAnimation =
        false
    /// 波形（膜・棒）の枠追従を復帰時だけ即時にするため
    @State private var waveformWasBackgrounded = false

    /// 枠追従アニメーションを短時間だけ切る。切り替え直後や
    /// 再生開始直後は実測枠が前の位置（ヘッダー等）から
    /// 追いつくため、アートワークが降ってくる動きになる
    private func suppressArtworkFrameAnimationBriefly() {
        suppressArtworkFrameAnimation = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 450_000_000)
            suppressArtworkFrameAnimation = false
        }
    }

    private var currentTrack: VideoItem? {
        guard queue.indices.contains(queueIndex),
              session.isMusicTrack,
              session.currentVideo?.id == queue[queueIndex].id
        else { return nil }
        return queue[queueIndex]
    }

    var body: some View {
        switch part {
        case .tab(let index):
            tabBody(index)
        case .chrome:
            chromeBody
        }
    }

    /// Root側TabViewのMusicタブ中身。タブバーはYTLite側と
    /// 同じシステムタブバーを共有し、Music表示中はボタンが
    /// ホーム／探す／ライブラリに切り替わる（RootView側で
    /// 8タブを持ち、表示する3つ／5つを.hiddenで切り替える）。
    /// 以前はMusic側にもシステムTabViewを持ち、二つ同時に
    /// 生きる形で画面（UIViewController）が複数のUITabへ
    /// 結び付け直されて落ちた（#163・#166でも再発）ため、
    /// システムTabViewはRoot側の一つだけにした
    /// シートが画面を覆っているか。覆われている間に
    /// 背景フェードを完了させると、戻った時に即時切替に
    /// 見えるため、可視判定に含める
    private static func sheetCovering(_ state: MusicState)
        -> Bool {
        state.chrome.showSettings
            || state.chrome.showQueue
            || state.chrome.showWaveformSettings
            || state.chrome.saveTarget != nil
            || state.lyricsState.showLyricsProviderPicker
    }

    /// 背景フェードを始めてよいかの判定。各タブと
    /// 再生画面の背景は同時にフェードさせるため、
    /// Music表示中でシートに覆われていなければ、
    /// その画面自体が見えていなくてもフェードしてよい
    /// （開いた時に二重にフェードしないため）。
    /// 状態は参照で読むため、再評価が来なくても
    /// 保留中のフェードが表示開始を検知できる
    private func sharedBackgroundVisibility() -> () -> Bool {
        let presented = $isPresented
        let musicState = state
        return {
            presented.wrappedValue
                && !Self.sheetCovering(musicState)
        }
    }

    /// ホーム／探す／ライブラリ／再生画面の背景。
    /// TabViewの背面に1枚だけ置く形は、TabView自体の
    /// 不透明描画に隠れて真っ暗なままになったため、
    /// 各タブと再生画面側がそれぞれ持つ。二重フェードは、
    /// 見えていない画面でも同時にフェードさせることと、
    /// 後から生成された画面は表示済みの曲を即時出すこと
    /// （MusicPlayerBackground側）で避ける。
    /// プレイリスト詳細だけは下のタブ中身を隠す必要が
    /// あるため別に持ち、初回フェードを抑制する。
    /// 見た目の差は被せで出す：タブ側は暗い膜＋下部
    /// グラデーション（設定OFF・曲なしは単色）、再生画面
    /// 側（undimmed）は被せなしで、展開度で薄れて出る
    /// membraneClearは膜の全画面表示用（再生画面側だけ）。
    /// 別レイヤーを被せるのではなく、この背景のぼかしの
    /// 上へ同じ構図のくっきりしたアートワークをフェード
    /// インさせ、ぼかしが消えてピントが合うように見せる
    private func sharedBackground(undimmed: Bool = false,
                                  membraneClear: Bool = false)
        -> some View {
        let track = currentTrack
        // タブ側の黒幕は展開度に連動させず0.45固定。
        // 展開中に曲が変わるとタブが再評価され、黒幕0で
        // 焼き付いて戻った後に遅れてフェードで付くため。
        // 遷移中の薄れはタブ全体のフェードで賄う
        let factor: Double = undimmed ? 1 : 0
        let ambient = musicAmbientBackground && track != nil
        return ZStack {
            Color.black
            // 曲が無い時は空IDで前面・背面を消す
            // （再再生時に前セッションの背景が残らない）
            MusicPlayerBackground(
                trackID: track?.id ?? "",
                url: track.flatMap {
                    artwork($0.thumbnailURL, size: 256)
                },
                isVisible: sharedBackgroundVisibility(),
                fadesWhileHidden: true,
                // 再生画面側だけ「黒帯を残す」を背景にも
                // 効かせ、全画面のくっきり背景と構図を揃える
                cropsBlackBars: undimmed
                    ? track.map {
                        !keepBlackBarIDs.contains($0.id)
                    } : nil)
            // 黒幕・グラデーションは常駐させて不透明度で
            // 出し入れする。条件で外すと取り外しが即時になり、
            // ぼかしが一瞬明るく見えてから黒へ戻る
            Color.black.opacity(
                ambient ? 0.45 * (1 - factor) : 0)
            LinearGradient(
                colors: [.clear, .black.opacity(0.7)],
                startPoint: .center,
                endPoint: .bottom)
                .opacity(ambient ? 1 - factor : 0)
            // 設定OFF・曲なしのタブ側は単色固定。展開時は
            // 再生画面側のぼかし背景が上に出る
            // （再生画面の背景は設定によらず従来通り）
            YTColor.background
                .opacity(track == nil ? 1
                         : ambient ? 0 : 1 - factor)
            // 膜の全画面表示では、ぼかし背景と同じ構図の
            // アートワークをくっきり重ねてフェードイン
            // させる（画質はアートワーク設定のまま、
            // 黒25%で「YTL」と膜を見やすくする）
            if membraneClear, let track {
                ZStack {
                    // 曲替わりは前曲とクロスフェードする
                    // （黒25%は二重にならないよう外に置く）
                    GeometryReader { geo in
                        CachedImage(
                            url: artwork(track.thumbnailURL,
                                         size: expandedArtworkSize),
                            maxPixelSize: expandedArtworkSize,
                            fallbackURL: expandedArtworkSize != 256
                                ? artwork(track.thumbnailURL,
                                          size: 256) : nil,
                            cropsBlackBars: !keepBlackBarIDs
                                .contains(track.id))
                            .scaledToFill()
                            .frame(width: geo.size.width,
                                   height: geo.size.height)
                            .clipped()
                    }
                    .id(track.id)
                    .transition(.opacity)
                    Color.black.opacity(0.25)
                }
                .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        // 膜のスライド・操作系のフェードと同じ0.45秒
        .animation(suppressMembraneFullscreenAnimation
                   ? nil : .easeInOut(duration: 0.45),
                   value: membraneClear)
        // 全画面中の曲替わりクロスフェードも同じ0.45秒
        .animation(.easeInOut(duration: 0.45),
                   value: track?.id)
        // 初回再生時は単色背景・黒幕・グラデーションの
        // 出入りも、ぼかし画像のフェード（0.6秒）に
        // 合わせてゆっくり替える（即時切替だと
        // 背景だけ先に跳ねて見えるため）
        .animation(.easeInOut(duration: 0.6),
                   value: ambient)
        // アートワーク背景の時だけダーク配色に固定し、
        // それ以外はテーマ（ライト含む）に追従する
        .environment(\.colorScheme,
                     musicAmbientBackground && currentTrack != nil
                     ? .dark : systemColorScheme)
    }

    /// プレイリスト詳細の背景。詳細はタブ中身の上に
    /// 重なるため、下が透けないよう自分の背景を持つ。
    /// 開くたび新規生成されるので初回だけフェードを
    /// 抑制し、共有背景で表示済みの現在曲を即時出す
    /// （開いたまま曲が変わった場合は通常通りフェード）
    @ViewBuilder
    private func detailBackground(tabIndex: Int) -> some View {
        if musicAmbientBackground, let track = currentTrack {
            ZStack {
                Color.black
                MusicPlayerBackground(
                    trackID: track.id,
                    url: artwork(track.thumbnailURL, size: 256),
                    isVisible: detailBackgroundVisibility(
                        tabIndex: tabIndex))
                Color.black.opacity(0.45)
                LinearGradient(
                    colors: [.clear, .black.opacity(0.7)],
                    startPoint: .center,
                    endPoint: .bottom)
            }
            .ignoresSafeArea()
        } else {
            YTColor.background.ignoresSafeArea()
        }
    }

    /// 詳細背景が実際に見えているかの判定（詳細表示中・
    /// 再生画面未展開・シートなし）。状態は参照で読む
    private func detailBackgroundVisibility(tabIndex: Int)
        -> () -> Bool {
        let presented = $isPresented
        let musicState = state
        return {
            presented.wrappedValue
                && musicState.nav.tab == tabIndex
                && musicState.nav.openedList != nil
                && musicState.nowPlaying.nowPlayingProgress < 0.5
                && !Self.sheetCovering(musicState)
        }
    }

    private func tabBody(_ index: Int) -> some View {
        // ヘッダーはsafeAreaInsetで浮かせ、中身がその下を
        // スクロールする形にする。YTLite側ホーム上部と
        // 同じく全デザインですりガラス（被せも他と同じ
        // 背景色。黒被せだと他より暗く見えたため揃えた）
        tabChangeModifiers(index, tabContent(index)
            .ytModeSwitchContentFade()
        // 背景はタブ中身自身が持つ（TabViewの背面に置くと
        // TabViewの不透明描画に隠れて見えない）
        .background {
            sharedBackground()
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                header
            }
            // 横画面はYTLite側ロゴ行と同じ44ptにし、
            // すりガラスも44ptで終わらせる
            .frame(height: verticalSizeClass == .compact
                   ? 44 : nil, alignment: .top)
            .background {
                // アートワーク背景時は被せを薄くして浮かせない
                YTFrostedBackground(
                    overlayOpacity: musicAmbientBackground
                        && currentTrack != nil ? 0.08 : 0.65)
                    .ignoresSafeArea(edges: [.top, .leading, .trailing])
            }
        }
        // 背景は上の.backgroundで敷く
        .foregroundColor(YTColor.primaryText)
        // Musicは白文字前提の常時ダーク配色。ライトテーマでも
        // 背景と上部すりガラスの被せが白にならないよう固定する
        .environment(\.colorScheme, .dark)
        // システムタブバー時はコンテンツを画面下端まで伸ばし、
        // カプセルの後ろをスクロールさせる。キーボード分は
        // 避けたままにするため.containerだけ無視する。
        // 従来型バー（Root側で重ねる）時はセーフエリアのまま
        // （探す／詳細のスクロールだけ個別に後ろへ伸ばす）
        .ignoresSafeArea(.container,
                         edges: useFloatingTabBar ? .bottom : [])
        )
        // 再生画面の展開中はタブ中身（背景含む）を消し、
        // 再生画面側の背景と再生画面だけを見せる
        // （曲が無い時は消さない）
        .modifier(MusicPlayerExpansionFadeModifier(
            nowPlaying: state.nowPlaying,
            enabled: currentTrack != nil))
    }

    @ViewBuilder
    private func tabContent(_ index: Int) -> some View {
        ZStack {
                switch index {
                case 1: searchView
                case 2: libraryView
                default: homeView
                }
                // 詳細は開いたタブの中身の上に重ねる。
                // タブを押すとRoot側で閉じる。左端からの
                // 右スワイプでも戻れる（指に追従し、一定量
                // または勢いで離すと閉じ、それ以外は戻る）。
                // 背景ごとずらして下のタブ中身を見せる
                // （詳細背景の初回フェードは抑制済み）
                if index == tab, let openedList {
                    // 追従量はラッパー側に閉じ込める（指の
                    // 移動でタブ中身全体を再評価させない）
                    MusicListBackSwipe(
                        generation: state.nav.openedListGeneration,
                        onClose: { [state] generation in
                            guard state.nav.openedListGeneration
                                    == generation else { return }
                            state.nav.openedList = nil
                            state.nav.openedTracks = []
                        },
                        tapSuppressor: state.nav.detailTapSuppressor) {
                        ZStack {
                            // 背景を先に不透明にして下のタブの
                            // アートワークが透ける残像を消す。
                            // 閉じる時は中身が消えてから背景を消す
                            detailBackground(tabIndex: index)
                                .transition(.asymmetric(
                                    insertion: .opacity.animation(
                                        .easeOut(duration: 0.1)),
                                    removal: .opacity.animation(
                                        .easeOut(duration: 0.1)
                                            .delay(0.15))))
                            listView(openedList)
                                .transition(.opacity)
                        }
                    }
                }
        }
        .animation(.easeOut(duration: 0.25),
                   value: state.nav.openedListGeneration)
    }

    private func tabChangeModifiers<Content: View>(
        _ index: Int, _ content: Content) -> some View {
        content
        .onChange(of: searchFocusRequest) { _, _ in
            // ヘッダーの検索アイコン（別タブのMusicView）から
            // 探すタブへ移った時にキーボードを出す
            if index == 1 {
                searchFocused = true
            }
        }
        .onChange(of: searchFocusToggleRequest) { _, _ in
            // 探すタブで検索アイコンを再度押したら
            // キーボードを開閉する
            if index == 1 {
                searchFocused.toggle()
            }
        }
        .onChange(of: tab) { _, newTab in
            if index == 1, newTab != 1 {
                searchFocused = false
            }
        }
    }

    /// 再生バー／再生画面／トースト／シートのオーバーレイ。
    /// Root側でタブ中身の上に重ねる。再生画面の背景は
    /// 展開度で薄れて出るため、閉じている間はタブ中身が
    /// そのまま見え、タッチもタブ中身へ通る
    private var chromeBody: some View {
        chromeChangeModifiers(
            chromeSheetModifiers(chromeMain))
    }

    /// chromeBodyの土台（型推論タイムアウト回避のため分割）。
    /// 適用順は従来通り：土台→シート→変化監視
    private var chromeMain: some View {
        GeometryReader { geo in
            chromeStack(geo)
        }
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.footnote.bold()).foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Color(white: 0.22))
                    .clipShape(Capsule())
                    .padding(.bottom, tabBarFootprint
                             + (currentTrack == nil
                                || miniBarInHeader ? 13 : 81))
                    .transition(.opacity)
            }
        }
        // 展開度の変化を明示的にアニメーションさせる。
        // 状態通知経由の再評価ではwithAnimationの
        // トランザクションが伝わらず即時切替になるため。
        // プル中は指追従を優先してアニメーションを切る
        .animation(nowPlayingProgressAnimation,
                   value: nowPlayingProgress)
        .animation(.easeInOut(duration: 0.3), value: showLyrics)
        .animation(.easeInOut(duration: 0.3),
                   value: showMusicComments)
        .animation(.easeInOut(duration: 0.3),
                   value: waveformStyle)
        .animation(.easeInOut(duration: 0.3),
                   value: artworkPosition)
        .animation(.easeInOut(duration: 0.2), value: toast)
        .animation(.easeOut(duration: 0.2),
                   value: currentTrack == nil)
    }

    @ViewBuilder
    private func chromeStack(_ geo: GeometryProxy)
        -> some View {
        ZStack(alignment: .bottom) {
            // 再生画面の背景。閉じている間も曲切替に合わせて
            // 裏でフェードしておくため常駐させ、表示だけ
            // 展開度で切り替える（開いた時に二重に
            // フェードしない）。曲が無い時は出さない
            sharedBackground(
                undimmed: true,
                membraneClear: membraneFullscreenActive)
                .opacity(currentTrack == nil ? 0
                         : smoothStep(nowPlayingProgress / 0.9))
            if currentTrack != nil {
                // 横画面は置く場所が無いため、ロゴのある
                // ヘッダー（高さ44pt）の中央へ入れる。
                // 背景はヘッダーのすりガラスそのままで、
                // バー自体のカプセル背景は付けない。
                // ヘッダーはタブごとに複製されるため、
                // 実物はここ（chromeStack）に1つだけ置いて
                // ヘッダー位置へ重ねる（アートワーク枠の
                // 実測が複数にならないように）
                nowPlayingBar(compact: miniBarInHeader)
                    .frame(maxWidth: miniBarInHeader
                           ? 380 : .infinity)
                    .frame(maxWidth: .infinity,
                           maxHeight: miniBarInHeader
                           ? .infinity : nil,
                           alignment: miniBarInHeader
                           ? .top : .center)
                    .padding(.horizontal, 8)
                    // ヘッダー44ptの中心にバー40ptの中心を
                    // 合わせる（上余白2pt）
                    .offset(y: miniBarInHeader ? 2 : 0)
                    .padding(.bottom, miniBarInHeader
                             ? 0 : tabBarFootprint + 8)
                    // 展開に合わせて早めに消す（アートワークだけが
                    // オーバーレイで残って大きくなっていく）
                    // 横画面のヘッダーミニはRoot側の共通
                    // 実物が出すため、こちらはアートワーク枠の
                    // 実測だけに使って見せない
                    .opacity(miniBarInHeader ? 0
                             : session.miniClosing ? 0
                             : 1 - smoothStep(
                                nowPlayingProgress / 0.6))
                    .animation(.easeOut(duration: 0.25),
                               value: session.miniClosing)
                    .allowsHitTesting(!miniBarInHeader
                                      && nowPlayingProgress < 0.5)
                    // 初めて出る時はフェードインだけ
                    .transition(.opacity)
            }
            if let track = currentTrack {
                // 常駐させてアートワーク枠を実測しておく。
                // 表示は展開度でフェードし、閉じている間は
                // タッチを受けない
                nowPlayingView(track)
                    // 膜の全画面表示では操作系をフェード
                    // アウトさせ、背景のぼかしが消えるのと
                    // 同時に画面が切り替わるようにする
                    .opacity(smoothStep(nowPlayingProgress / 0.9)
                             * (membraneFullscreenActive
                                ? 0 : 1))
                    .animation(
                        suppressMembraneFullscreenAnimation
                        ? nil : .easeInOut(duration: 0.45),
                        value: membraneFullscreenActive)
                    .allowsHitTesting(!membraneFullscreenActive
                                      && nowPlayingProgress > 0.5)
                    // 全画面中は覆われている操作系を
                    // VoiceOverからも触れないようにする
                    .accessibilityHidden(membraneFullscreenActive)
                    .zIndex(2)
                chromeWaveform(track)
                if membraneFullscreenActive {
                    membraneFullscreenView(track)
                        .zIndex(4)
                        .transition(.opacity)
                }
                // アートワークオフ時・歌詞表示中・
                // アニメーションオフ時は移動レイヤー自体を
                // 出さない。ミニ画像は再生バーの枠に常時
                // 残るため、遷移はプレーヤーのフェードだけ
                // になる
                if !hidesArtworkLayer, !membraneFullscreenActive {
                    artworkOverlay(track)
                        .transition(.opacity)
                        .zIndex(3)
                }
            }
        }
        .onPreferenceChange(MusicArtworkFrameKey.self) { frames in
            // 同値でも代入すると共有状態の通知が飛び、タブ中身
            // 含む全MusicViewが再評価される。遷移中に何度も
            // 呼ばれるとカクつきの元になるため、実際に
            // 動いた時だけ書く
            let origin = geo.frame(in: .global).origin
            if let frame = frames["bar"] {
                let converted = frame.offsetBy(dx: -origin.x,
                                               dy: -origin.y)
                if abs(converted.minX - barArtworkFrame.minX) > 0.5
                    || abs(converted.minY - barArtworkFrame.minY) > 0.5
                    || abs(converted.width - barArtworkFrame.width) > 0.5
                    || abs(converted.height - barArtworkFrame.height) > 0.5 {
                    barArtworkFrame = converted
                }
            }
            if let frame = frames["full"] {
                let converted = frame.offsetBy(dx: -origin.x,
                                               dy: -origin.y)
                if abs(converted.minX - fullArtworkFrame.minX) > 0.5
                    || abs(converted.minY - fullArtworkFrame.minY) > 0.5
                    || abs(converted.width - fullArtworkFrame.width) > 0.5
                    || abs(converted.height - fullArtworkFrame.height) > 0.5 {
                    fullArtworkFrame = converted
                }
            }
        }
    }

    /// 膜の全画面表示の操作オーバーレイの出し入れ。
    /// YTLiteプレーヤーの横全画面と同じく、表示は0.15秒、
    /// 非表示は0.08秒で、再生中は2秒で自動で消える
    private func setMembraneControls(_ visible: Bool) {
        withAnimation(.easeInOut(duration: visible
                                 ? 0.15 : 0.08)) {
            membraneControlsVisible = visible
        }
        scheduleMembraneControlsHide()
    }

    private func scheduleMembraneControlsHide() {
        membraneControlsHideTask?.cancel()
        guard membraneControlsVisible else { return }
        membraneControlsHideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled,
                  membraneControlsVisible else { return }
            // シーク中・シート表示中は消さず先送りする
            if membraneScrubbing || membraneBoosting
                || showQueue || showMembraneQualitySettings
                || showSettings || showWaveformSettings {
                scheduleMembraneControlsHide()
                return
            }
            guard player.isPlaying else { return }
            withAnimation(.easeInOut(duration: 0.08)) {
                membraneControlsVisible = false
            }
        }
    }

    /// 長押し倍速の後始末（キャンセルで終了を取りこぼしても
    /// 倍速が残らないようにする）
    private func finishMembraneBoost() {
        membraneBoostTask?.cancel()
        membraneBoostTask = nil
        if membraneBoosting {
            membraneBoosting = false
            player.setBoosting(false)
        }
    }

    /// バックグラウンドから縦向きで復帰した時の即時解除。
    /// 回転アニメーションと重なって中途半端に滑らないよう、
    /// 全画面まわりのアニメーションを切って完成形を出す
    private func exitMembraneFullscreenInstantly() {
        suppressMembraneFullscreenAnimation = true
        suppressArtworkFrameAnimationBriefly()
        var transaction = Transaction()
        transaction.animation = nil
        withTransaction(transaction) {
            membraneFullscreen = false
            membraneControlsVisible = false
            showMembraneQualitySettings = false
        }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            suppressMembraneFullscreenAnimation = false
        }
    }

    /// 横画面・膜の全画面表示の前面分だけ。背景は
    /// sharedBackground側でぼかしからくっきりへ切り替わり、
    /// 膜はchromeWaveform側がスライドする。ここは左の
    /// 「YTL」と、タップで出る操作オーバーレイ
    /// （YTLiteプレーヤーの横全画面と同じ部品・配置）
    private func membraneFullscreenView(
        _ track: VideoItem) -> some View {
        GeometryReader { geo in
            ZStack {
                HStack(spacing: 0) {
                    Text("YTL")
                        .font(.system(size: 72, weight: .black))
                        .italic()
                        .fontWidth(.condensed)
                        .tracking(-2)
                        .foregroundColor(.white)
                        .shadow(color: .black.opacity(0.45),
                                radius: 12, y: 4)
                        // 左欄の中心より少し右へ寄せる
                        .offset(x: 56)
                    .frame(width: geo.size.width * 0.42)
                    Color.clear
                        .frame(maxWidth: .infinity)
                }
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .allowsHitTesting(false)

                // タップでオーバーレイを出し入れする層。
                // 表示中はプレーヤーと同じ黒30%の暗幕になる。
                // シングルは即時反応し、ダブルタップ±10秒の
                // 2回目では表示状態を変えない（プレーヤーと同じ）
                Color.black.opacity(
                    membraneControlsVisible ? 0.3 : 0)
                    .contentShape(Rectangle())
                    .simultaneousGesture(
                        SpatialTapGesture(count: 1)
                            .onEnded { _ in
                                let now = Date()
                                if let last =
                                    membraneLastTapDate,
                                   now.timeIntervalSince(last)
                                    < 0.12 {
                                    membranePendingControlsTask?
                                        .cancel()
                                    membranePendingControlsTask =
                                        nil
                                    membraneLastTapDate = nil
                                    return
                                }
                                membraneLastTapDate = now
                                if membraneSeekIndicator != nil {
                                    membranePendingControlsTask?
                                        .cancel()
                                    membranePendingControlsTask =
                                        nil
                                    if membraneControlsVisible {
                                        setMembraneControls(true)
                                    }
                                    return
                                }
                                // 設定「タップ遅延表示」：250ms
                                // 待ってから出し入れし、その間に
                                // ダブルタップが来たら取り消す
                                if UserDefaults.standard.bool(
                                    forKey: Settings.tapDelayKey) {
                                    membranePendingControlsTask?
                                        .cancel()
                                    let show =
                                        !membraneControlsVisible
                                    membranePendingControlsTask =
                                        Task { @MainActor in
                                            try? await Task.sleep(
                                                nanoseconds:
                                                    250_000_000)
                                            guard !Task.isCancelled
                                            else { return }
                                            setMembraneControls(show)
                                        }
                                    return
                                }
                                if membraneTapSequenceStart
                                    .map({
                                        now.timeIntervalSince($0)
                                            > 0.4
                                    }) ?? true {
                                    membraneControlsBeforeTapSequence =
                                        membraneControlsVisible
                                    membraneTapSequenceStart = now
                                }
                                setMembraneControls(
                                    !membraneControlsVisible)
                            })
                    .simultaneousGesture(
                        SpatialTapGesture(count: 2)
                            .onEnded { value in
                                let delta: Double =
                                    value.location.x
                                        < geo.size.width / 2
                                    ? -10 : 10
                                if (membraneAccumulatedSeek > 0)
                                    != (delta > 0) {
                                    membraneAccumulatedSeek = 0
                                }
                                membranePendingControlsTask?
                                    .cancel()
                                membranePendingControlsTask = nil
                                // 最初のダブルタップで切り替わった
                                // 表示状態を開始時点へ戻す
                                // （遅延表示時は保留の取り消しで
                                // 済むため戻さない）
                                if membraneSeekIndicator == nil,
                                   !UserDefaults.standard.bool(
                                       forKey:
                                           Settings.tapDelayKey) {
                                    if let before =
                                        membraneControlsBeforeTapSequence,
                                       membraneTapSequenceStart
                                        .map({
                                            Date()
                                                .timeIntervalSince($0)
                                                < 0.6
                                        }) ?? false {
                                        setMembraneControls(before)
                                    } else {
                                        setMembraneControls(
                                            !membraneControlsVisible)
                                    }
                                    membraneControlsBeforeTapSequence =
                                        nil
                                    membraneTapSequenceStart = nil
                                }
                                membraneAccumulatedSeek += delta
                                membraneSeekIndicatorRight =
                                    delta > 0
                                player.seekBy(delta)
                                membraneSeekIndicator = Lf(
                                    "%@秒",
                                    "\(abs(Int(membraneAccumulatedSeek)))")
                                membraneSeekResetTask?.cancel()
                                membraneSeekResetTask =
                                    Task { @MainActor in
                                        try? await Task.sleep(
                                            nanoseconds:
                                                800_000_000)
                                        guard !Task.isCancelled
                                        else { return }
                                        membraneAccumulatedSeek = 0
                                        membraneSeekIndicator = nil
                                    }
                            })
                    // 長押しで2倍速（離すと戻る。判定100ms、
                    // 開始前の移動12pt超で取り消し、開始後は
                    // 移動で解除しない。プレーヤーと同じ）
                    .highPriorityGesture(
                        DragGesture(minimumDistance: 0,
                                    coordinateSpace: .global)
                            .updating(
                                $membraneBoostTouchActive) {
                                _, state, _ in
                                state = true
                            }
                            .onChanged { value in
                                guard !membraneBoosting
                                else { return }
                                guard player.isPlaybackActive
                                else {
                                    membraneBoostTask?.cancel()
                                    membraneBoostTask = nil
                                    return
                                }
                                if abs(value.translation.width)
                                    > 12
                                    || abs(
                                        value.translation.height)
                                        > 12 {
                                    membraneBoostTask?.cancel()
                                    membraneBoostTask = nil
                                    return
                                }
                                guard membraneBoostTask == nil,
                                      !membraneScrubbing
                                else { return }
                                membraneBoostTask =
                                    Task { @MainActor in
                                        try? await Task.sleep(
                                            nanoseconds:
                                                100_000_000)
                                        guard !Task.isCancelled,
                                              !membraneScrubbing,
                                              player
                                                .isPlaybackActive
                                        else { return }
                                        membraneBoosting = true
                                        player.setBoosting(true)
                                    }
                            }
                            .onEnded { _ in
                                finishMembraneBoost()
                            })

                // 中央：前へ／再生・一時停止／次へ
                // （横全画面プレーヤーと同じ寸法・間隔）
                HStack(spacing: 56) {
                    Button {
                        state.nowPlaying
                            .skipPreviousTrigger += 1
                        playPrevious()
                        scheduleMembraneControlsHide()
                    } label: {
                        SkipTrianglesView(
                            direction: -1,
                            trigger: state.nowPlaying
                                .skipPreviousTrigger)
                            .shadow(color: .black.opacity(0.4),
                                    radius: 6)
                            .scaleEffect(0.95)
                            .frame(width: 56, height: 56)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("前の曲"))
                    CenterPlayButton(
                        isPlaying: player.isPlaybackActive,
                        isEnded: player.ended, size: 56) {
                        player.togglePlayPause()
                        scheduleMembraneControlsHide()
                    }
                    Button {
                        state.nowPlaying.skipNextTrigger += 1
                        playNext(auto: false)
                        scheduleMembraneControlsHide()
                    } label: {
                        SkipTrianglesView(
                            direction: 1,
                            trigger: state.nowPlaying
                                .skipNextTrigger)
                            .shadow(color: .black.opacity(0.4),
                                    radius: 6)
                            .scaleEffect(0.95)
                            .frame(width: 56, height: 56)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("次の曲"))
                }
                .opacity(membraneControlsVisible ? 1 : 0)
                .allowsHitTesting(membraneControlsVisible)
                .accessibilityHidden(!membraneControlsVisible)

                VStack(spacing: 0) {
                    // 上段：閉じる／キュー／設定
                    // （横全画面プレーヤーと同じ並び）
                    HStack(spacing: 2) {
                        Button {
                            withAnimation(
                                .easeInOut(duration: 0.45)) {
                                membraneFullscreen = false
                            }
                        } label: {
                            Image(systemName: "chevron.down")
                                .foregroundColor(.white)
                                .font(.title3)
                                .frame(width: 48, height: 48)
                                .ytFrostedCircleOnly(size: 40)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(L("全画面を閉じる"))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(track.title)
                                .font(.headline)
                                .foregroundColor(.white)
                                .lineLimit(1)
                            Text(track.channelTitle)
                                .font(.subheadline)
                                .foregroundColor(
                                    .white.opacity(0.75))
                                .lineLimit(1)
                        }
                        .padding(.leading, 8)
                        Spacer()
                        Button {
                            showQueue = true
                            scheduleMembraneControlsHide()
                        } label: {
                            Image(systemName: "list.bullet")
                                .foregroundColor(.white)
                                .font(.title3)
                                .frame(width: 40, height: 40)
                                .ytFrostedCircle()
                                .contentShape(Circle())
                        }
                        .accessibilityLabel(L("キュー"))
                        Button {
                            membraneQualityPage = 0
                            withAnimation(
                                .easeInOut(duration: 0.25)) {
                                showMembraneQualitySettings = true
                            }
                            scheduleMembraneControlsHide()
                        } label: {
                            Image(systemName: "gearshape")
                                .foregroundColor(.white)
                                .font(.title3)
                                .frame(width: 48, height: 48)
                                .ytFrostedCircleOnly(size: 40)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(L("設定"))
                    }
                    // セーフエリアは足さず画面端寄りに置く
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                    Spacer()

                    // 下段：時間／シークバー／戻る矢印
                    // （横全画面プレーヤーと同じ並び・見た目）
                    HStack(spacing: 8) {
                        PlaybackTimeLabelView(
                            controller: player,
                            clock: player.clock,
                            scrubState: membraneScrubState,
                            isScrubbing: membraneScrubbing)
                            .font(.caption.monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .ytFrostedCapsule()
                            .allowsHitTesting(false)
                        ObservedSeekBarView(
                            controller: player,
                            clock: player.clock,
                            scrubState: membraneScrubState,
                            isScrubbing: $membraneScrubbing) {
                            target in
                            player.seek(to: target)
                            scheduleMembraneControlsHide()
                        } onScrubStart: {
                            if !membraneControlsVisible {
                                setMembraneControls(true)
                            }
                        }
                        Button {
                            withAnimation(
                                .easeInOut(duration: 0.45)) {
                                membraneFullscreen = false
                            }
                        } label: {
                            Image(systemName:
                                "arrow.down.right.and.arrow.up.left")
                                .foregroundColor(.white)
                                .frame(width: 48, height: 48)
                                .ytFrostedCircleOnly(
                                    size: 40,
                                    fallback:
                                        Color.black.opacity(0.65))
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel(L("全画面を閉じる"))
                    }
                    .frame(height: 48)
                    .padding(.leading, 16)
                    .padding(.trailing, 6)
                    .padding(.bottom, 8)
                }
                .opacity(membraneControlsVisible ? 1 : 0)
                .allowsHitTesting(membraneControlsVisible)
                .accessibilityHidden(!membraneControlsVisible)

                if let membraneSeekIndicator {
                    SeekRippleView(
                        text: membraneSeekIndicator,
                        rightSide: membraneSeekIndicatorRight)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                }

                if membraneBoosting {
                    BoostPillView()
                        .padding(.top, 16)
                        .frame(maxWidth: .infinity,
                               maxHeight: .infinity,
                               alignment: .top)
                        .allowsHitTesting(false)
                }

                // 歯車メニュー：動画プレーヤーの横全画面と
                // 同じ右側パネル（暗幕なし、外側タップで閉じる）
                if showMembraneQualitySettings {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            withAnimation(
                                .easeInOut(duration: 0.25)) {
                                showMembraneQualitySettings =
                                    false
                            }
                        }
                }
                if showMembraneQualitySettings {
                    HStack(spacing: 0) {
                        Spacer()
                        membraneQualitySettingsView
                            .frame(width: 340)
                            .frame(maxHeight: .infinity)
                            .background(YTColor.background)
                    }
                    .transition(.offset(x: 340))
                }
            }
            .animation(.easeOut(duration: 0.15),
                       value: membraneSeekIndicator)
        }
        .ignoresSafeArea()
        .onAppear {
            membraneControlsVisible = false
        }
        .onChange(of: player.isPlaybackActive) { _, active in
            if !active { finishMembraneBoost() }
        }
        .onChange(of: membraneBoostTouchActive) { _, active in
            if !active { finishMembraneBoost() }
        }
        .onDisappear {
            finishMembraneBoost()
            membraneControlsHideTask?.cancel()
            membraneSeekResetTask?.cancel()
            membranePendingControlsTask?.cancel()
            membraneControlsVisible = false
            membraneScrubbing = false
            membraneSeekIndicator = nil
            membraneAccumulatedSeek = 0
        }
        // 下スワイプでも全画面を抜ける（再生画面自体は
        // 閉じない）
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    // 倍速中は下スワイプで抜けない
                    guard !membraneBoosting,
                          value.translation.height > 60,
                          value.translation.height
                            > abs(value.translation.width)
                    else { return }
                    withAnimation(.easeInOut(duration: 0.45)) {
                        membraneFullscreen = false
                    }
                })
    }

    /// 全画面の歯車から開く膜の画質設定。
    /// 動画プレーヤーの設定シートと同じ作りで、
    /// 解像度・fps・粒子数だけ（波形設定と同じ保存先）。
    /// 選択したらパネルを閉じるのもプレーヤーと同じ
    private var membraneQualitySettingsView: some View {
        NavigationStack {
            Group {
                switch membraneQualityPage {
                case 1:
                    List {
                        ForEach(
                            MembraneResolutionLevel.allCases,
                            id: \.self) { level in
                            membraneQualityRow(
                                label: level.label,
                                selected:
                                    membraneResolution == level) {
                                setMembraneResolution(level)
                                closeMembraneQualitySettings()
                            }
                        }
                    }
                    .listStyle(.plain)
                case 2:
                    List {
                        ForEach(MembraneFPSLevel.allCases,
                                id: \.self) { level in
                            membraneQualityRow(
                                label: level.label,
                                selected: membraneFPS == level) {
                                setMembraneFPS(level)
                                closeMembraneQualitySettings()
                            }
                        }
                    }
                    .listStyle(.plain)
                case 3:
                    List {
                        ForEach(
                            MembraneParticleLevel.allCases,
                            id: \.self) { level in
                            membraneQualityRow(
                                label: level.label,
                                selected:
                                    membraneParticles == level) {
                                setMembraneParticles(level)
                                closeMembraneQualitySettings()
                            }
                        }
                    }
                    .listStyle(.plain)
                default:
                    List {
                        membraneQualityMenuRow(
                            icon: "slider.horizontal.3",
                            label: L("膜の解像度"),
                            value: membraneResolution.label) {
                            membraneQualityPage = 1
                        }
                        membraneQualityMenuRow(
                            icon:
                                "gauge.with.dots.needle.50percent",
                            label: L("膜のfps"),
                            value: membraneFPS.label) {
                            membraneQualityPage = 2
                        }
                        membraneQualityMenuRow(
                            icon: "sparkles",
                            label: L("膜の粒子数"),
                            value: membraneParticles.label) {
                            membraneQualityPage = 3
                        }
                        Toggle(isOn: Binding(
                            get: { membraneRainbowOn },
                            set: { setMembraneRainbowOn($0) })) {
                            Label {
                                Text(LK("膜レインボー"))
                            } icon: {
                                Image(systemName: "rainbow")
                                    .foregroundColor(.primary)
                            }
                        }
                        // 音質表示（アートワーク下と同じ内容を
                        // そのまま。設定で非表示にしていても
                        // ここでは出す）
                        Text(audioInfoText ?? "—")
                            .foregroundColor(.secondary)
                    }
                    .listStyle(.plain)
                }
            }
            .navigationTitle(membraneQualityPage == 1
                             ? L("膜の解像度")
                             : membraneQualityPage == 2
                             ? L("膜のfps")
                             : membraneQualityPage == 3
                             ? L("膜の粒子数") : L("設定"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if membraneQualityPage != 0 {
                    ToolbarItem(
                        placement: .topBarLeading) {
                        Button {
                            withAnimation(
                                .easeInOut(duration: 0.2)) {
                                membraneQualityPage = 0
                            }
                        } label: {
                            Image(systemName: "chevron.left")
                        }
                    }
                    .ytToolbarGlass(liquidGlass)
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        closeMembraneQualitySettings()
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .accessibilityLabel(L("閉じる"))
                }
                .ytToolbarGlass(liquidGlass)
            }
        }
    }

    private func closeMembraneQualitySettings() {
        withAnimation(.easeInOut(duration: 0.25)) {
            showMembraneQualitySettings = false
        }
    }

    private func membraneQualityMenuRow(
        icon: String, label: String, value: String,
        action: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                action()
            }
        } label: {
            HStack(spacing: 16) {
                Image(systemName: icon)
                    .font(.body)
                    .foregroundColor(.primary)
                    .frame(width: 24)
                Text(label).foregroundColor(.primary)
                Spacer()
                Text(value).foregroundColor(.secondary)
                Image(systemName: "chevron.right")
                    .font(.footnote.bold())
                    .foregroundColor(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func membraneQualityRow(
        label: String, selected: Bool,
        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(label)
                    .foregroundColor(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer()
                if selected {
                    Image(systemName: "checkmark")
                        .foregroundColor(.primary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func chromeWaveform(_ track: VideoItem)
        -> some View {
        // 円形波形とアートワークの上下はアートワーク
        // 位置設定で決まる（最前面だけ波形が下、
        // 粒の前・輪の後ろと最後面は波形が上で
        // 円内の粒をシェーダーで消す）。膜は大きな
        // Metalレイヤーの合成が
        // 遷移とGPUで競合してカクつくため、遷移中は
        // レイヤー自体を外し、展開しきって静止してから
        // フェードインさせる（解析は遷移中も続ける）。
        // 判定にnowPlayingProgressは使えない（目標値へ
        // 即座に変わり見た目だけ補間されるため、押した
        // 瞬間に描画が始まってしまう）。アニメーション
        // 完了で立つnowPlayingExpandedSettledで判定する。
        // 棒は軽いので従来通り遷移中も出す
        if waveformStyle != .off, !showLyrics,
           !showMusicComments,
           fullArtworkFrame != .zero {
            GeometryReader { geo in
            CircularWaveformView(
                style: waveformStyle,
                color: waveformColor(track),
                // アートワークを消すと膜の中心の
                // 粒子まで見える
                showsArtwork: membraneFullscreenActive
                    ? false : waveformArtworkOn,
                artworkPosition: artworkPosition,
                // 膜の円形消し込みは、比率枠では
                // 枠に内接する円までに抑える
                // （円全体を消すと横長枠の上下に
                // 粒の無い円形の穴が残るため）
                artworkScale: membraneFullscreenActive ? 0
                    : (!artworkPaused ? 1 : 0.94)
                    * min(artworkAspect(track),
                          1 / artworkAspect(track)),
                rainbow: waveformRainbowOn,
                membraneRainbow: membraneRainbowOn,
                membraneParticles: membraneParticles,
                membraneResolution: membraneResolution,
                membraneFPS: membraneFPS,
                // 膜は展開しきって静止した時だけ挿入
                // されるので常時描画。ただしシート表示中は
                // 裏でMetal描画を続けても見えない分が
                // 無駄なので止める（棒は軽いので続ける。
                // 全画面の歯車メニューは膜が見えるので続ける）。
                // 棒は展開途中から描き、閉じている間は
                // 60fps描画を止める
                isActive: waveformStyle == .membrane
                    ? nowPlayingExpandedSettled
                        && nowPlayingProgress >= 0.999
                        && !showWaveformSettings
                        && !showQueue
                    : nowPlayingProgress > 0.55)
                // アートワークを小さくした分、波形の
                // 外側の広がりは従来と同程度に保つ
                // （268×1.42≒381）。比率枠では長辺を
                // 基準にし、中心は枠の中心に合わせる
                .frame(width: max(fullArtworkFrame.width,
                                  fullArtworkFrame.height)
                           * 1.42,
                       height: max(fullArtworkFrame.width,
                                   fullArtworkFrame.height)
                           * 1.42)
                // 全画面では同じ膜が右側へスライドする。
                // 背景・「YTL」は画面全体基準、ここの座標は
                // セーフエリア基準のため、全画面側の中心
                // （幅の71%・高さの中央）をセーフエリア
                // 基準へ換算する
                .position(
                    x: membraneFullscreenActive
                        ? (geo.size.width
                           + geo.safeAreaInsets.leading
                           + geo.safeAreaInsets.trailing)
                            * 0.71
                            - geo.safeAreaInsets.leading
                        : fullArtworkFrame.midX,
                    y: membraneFullscreenActive
                        ? (geo.size.height
                           + geo.safeAreaInsets.top
                           + geo.safeAreaInsets.bottom) / 2
                            - geo.safeAreaInsets.top
                        : fullArtworkFrame.midY)
                .animation(
                    suppressMembraneFullscreenAnimation
                    ? nil : .easeInOut(duration: 0.45),
                    value: membraneFullscreen)
                // 膜は取り外し遷移だと描画停止と同時に
                // 消えてしまうため、常駐させて透明度で
                // フェードする
                .opacity(waveformStyle == .membrane
                         && !nowPlayingExpandedSettled
                         ? 0
                         : min(max(
                             (nowPlayingProgress - 0.6)
                                 / 0.4, 0), 1))
                .animation(.easeInOut(duration: 0.3),
                           value: nowPlayingExpandedSettled)
                // 回転で枠が移ったら中心も滑らかに追従する
                .animation(suppressArtworkFrameAnimation
                           ? nil : .easeInOut(duration: 0.3),
                           value: fullArtworkFrame)
                // 曲が変わる／抽出が終わると波形の色も
                // 背景と同じ速さで滑らかに移る
                .animation(.easeInOut(duration: 0.6),
                           value: artworkPalettes[track.id])
                .allowsHitTesting(false)
                // 膜の挿入／取り外しはフェードで
                // （取り外し後はレイヤーごと消える）
                .transition(.opacity)
                // 最前面の時だけ移動アートワーク
                // （zIndex 3）の下。それ以外は上で、
                // 円内の粒は膜の合成で消す。アニメー
                // ションオフ時の静止アートワークは
                // 再生画面内（zIndex 2）にあるため、
                // 最前面でも円内はシェーダーで消す
                .zIndex(membraneFullscreenActive ? 5
                        : artworkPosition == .front
                        ? 2.5 : 3.5)
            }
        }
    }

    private func chromeSheetModifiers<Content: View>(
        _ content: Content) -> some View {
        chromeSheetModifiersC(
            chromeSheetModifiersB(
                chromeSheetModifiersA(content)))
    }

    /// ログイン状態が変わったら、前アカウント分を
    /// 消してから個人向け表示を取り直す。ホーム未表示
    /// （初期タブがライブラリ等）の間はホーム取得を
    /// 始めず、ホームタブを開いた時に新しい
    /// アカウントで取る
    private func handleLoginScopeChanged() {
        loadPersisted()
        let shouldLoadHome = tab == 0
        if !shouldLoadHome {
            didLoadHome = false
        }
        Task {
            if shouldLoadHome {
                await loadHome()
            }
            await loadLibrary()
        }
    }

    private func chromeSheetModifiersA<Content: View>(
        _ content: Content) -> some View {
        content
        .sheet(isPresented: Binding(
            get: { showSettings },
            set: { showSettings = $0 }), onDismiss: {
            // 設定を開いた時からログイン状態が変わった時だけ
            // 個人向け表示を取り直す。変わっていなければ
            // クイックピック等の棚をそのまま残す
            let scopeAtOpen = settingsLoginScope
            settingsLoginScope = nil
            guard scopeAtOpen != Auth.loginScope else { return }
            handleLoginScopeChanged()
            // ホーム／登録タブにも取り直しを知らせる
            // （Music自身は上で取り直し済みなので、
            // sourceで見分けて通知側では受けない）
            NotificationCenter.default.post(
                name: .ytLoginScopeChanged, object: nil,
                userInfo: ["source": "music"])
        }) {
            SettingsSheetView { }
                .ytSheetContentWidth()
                .ytSheetBackground()
        }
        .sheet(isPresented: Binding(
            get: { showQueue },
            set: { showQueue = $0 })) {
            queueView
                .ytSheetContentWidth()
        }
    }

    private func chromeSheetModifiersB<Content: View>(
        _ content: Content) -> some View {
        content
        .sheet(isPresented: Binding(
            get: { showWaveformSettings },
            set: { showWaveformSettings = $0 })) {
            waveformSettingsView
                .ytSheetContentWidth()
                .ytSheetBackground()
        }
        .sheet(isPresented: Binding(
            get: { showLyricsProviderPicker },
            set: { showLyricsProviderPicker = $0 }),
               onDismiss: {
                   state.lyricsState.lyricsPickerPendingTrackID = nil
               }) {
            lyricsProviderPickerView
                .ytSheetContentWidth()
                .ytSheetBackground()
        }
    }

    private func chromeSheetModifiersC<Content: View>(
        _ content: Content) -> some View {
        content
        .sheet(item: Binding(
            get: { saveTarget },
            set: { saveTarget = $0 })) { target in
            SaveToPlaylistSheet(video: target)
                .ytSheetContentWidth()
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: Binding(
            get: { state.chrome.exportURL != nil },
            set: { if !$0 { state.chrome.exportURL = nil } }
        )) {
            if let url = state.chrome.exportURL {
                ExportShareSheet(url: url) {
                    state.chrome.exportURL = nil
                }
            }
        }
    }

    private func chromeChangeModifiers<Content: View>(
        _ content: Content) -> some View {
        chromeChangeModifiersC(
            chromeChangeModifiersB(
                chromeChangeModifiersA(content)))
    }

    private func chromeChangeModifiersA<Content: View>(
        _ content: Content) -> some View {
        content
        .onChange(of: isPresented) { _, presented in
            if presented {
                suppressArtworkFrameAnimationBriefly()
            }
            updateWaveformAnalyzer()
            // ショートカットのコールド起動では再生開始まで
            // 初期タブの取得を後回しにする（解放時に下で拾う）
            if presented, !shortcutCenter.deferTabContent {
                loadInitialMusicTabIfNeeded()
            }
        }
        .onChange(of: shortcutCenter.deferTabContent) {
            _, deferred in
            if !deferred, isPresented {
                loadInitialMusicTabIfNeeded()
            }
        }
        .onChange(of: tab) { _, newTab in
            // 初期タブがライブラリの間はホーム取得を始めず、
            // ホームタブを開いた時に初めて取る
            if newTab == 0, isPresented,
               !shortcutCenter.deferTabContent {
                loadMusicHomeIfNeeded()
            }
            // ライブラリタブへ移るたびに取り直す
            // （従来のタブボタンと同じ挙動）
            if newTab == 2 {
                Task { await loadLibrary() }
            }
        }
        .onChange(of: libraryLoadRequest) { _, _ in
            Task { await loadLibrary() }
        }
        // YTLite側の設定でログイン状態が変わった時も
        // 取り直す（これが無いと旧アカウントの棚・
        // ライブラリが残る）。自分の歯車経由は閉じた
        // 時点で取り直し済みなので除く
        .onReceive(NotificationCenter.default.publisher(
            for: .ytLoginScopeChanged)) { notification in
            guard notification.userInfo?["source"]
                    as? String != "music" else { return }
            handleLoginScopeChanged()
        }
        .onChange(of: session.currentVideo?.id) { _, _ in
            // 再生開始でミニバーが出る時、枠がヘッダー位置から
            // 追いついてアートワークが降ってこないようにする
            suppressArtworkFrameAnimationBriefly()
            if let track = currentTrack {
                // コメントを閉じたまま曲が変わっても、前の曲の
                // スクロール位置等を持ち越さない
                if let retainedID = state.commentsState.retainedTrackID,
                   retainedID != track.id {
                    state.commentsState.retained.reset()
                    state.commentsState.retainedTrackID = nil
                }
                // 再生画面を開いた時に背景色が遅れて切り替わらないよう、
                // 曲が変わった時点で先に抽出しておく（小さい画像で済む）
                Task { await loadArtworkPalette(track) }
                if showLyrics {
                    loadLyrics(track)
                }
                if showMusicComments {
                    loadMusicComments(track)
                }
            }
        }
        .onChange(of: session.musicNowPlayingRequestCounter) { _, _ in
            // YTLite側ミニプレーヤーのタップでMusicへ切り替わった時、
            // そのまま再生画面を開く
            if currentTrack != nil {
                openNowPlaying()
            }
        }
        .onChange(of: player.isPlaying) { _, playing in
            if playing {
                state.queueState.consecutiveFailureCount = 0
                // ショートカット計測とタブ中身生成の解放
                shortcutCenter.notePlaybackStarted()
            }
            // 一時停止中は波形が固まらないよう畳む
            if !playing, waveformStyle != .off {
                WaveformAnalyzer.shared.decayToZero()
            }
        }
    }

    private func chromeChangeModifiersB<Content: View>(
        _ content: Content) -> some View {
        content
        .onChange(of: showLyrics) { _, shown in
            // 歌詞・コメント表示中は膜の全画面を抜ける
            // （状態が残ると戻った時に勝手に全画面になる）
            if shown { membraneFullscreen = false }
            updateWaveformAnalyzer()
        }
        .onChange(of: showMusicComments) { _, shown in
            if shown { membraneFullscreen = false }
            updateWaveformAnalyzer()
        }
        .onChange(of: verticalSizeClass) { _, sizeClass in
            // バックグラウンド中に向きが変わっていたら、
            // 波形（膜・棒）の枠追従は即時にする
            if waveformWasBackgrounded {
                suppressArtworkFrameAnimationBriefly()
            }
            // 縦画面へ回したら膜の全画面を抜ける。残すと
            // アートワークが消え、膜だけずれたまま戻る
            // ボタンも出なくなる。バックグラウンド復帰で
            // 縦向きになっていた場合は即時解除する
            if sizeClass != .compact {
                if membraneWasBackgrounded {
                    membraneWasBackgrounded = false
                    exitMembraneFullscreenInstantly()
                } else {
                    membraneFullscreen = false
                }
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                waveformWasBackgrounded = true
                if membraneFullscreen {
                    membraneWasBackgrounded = true
                }
            } else if phase == .active {
                if waveformWasBackgrounded {
                    suppressArtworkFrameAnimationBriefly()
                    Task { @MainActor in
                        try? await Task.sleep(
                            nanoseconds: 1_000_000_000)
                        waveformWasBackgrounded = false
                    }
                }
                if membraneWasBackgrounded {
                    if verticalSizeClass != .compact {
                        membraneWasBackgrounded = false
                        exitMembraneFullscreenInstantly()
                    } else {
                        // 横向き復帰。直後の回転まで即時解除に
                        // ならないよう少しだけ待って旗を下ろす
                        Task { @MainActor in
                            try? await Task.sleep(
                                nanoseconds: 1_000_000_000)
                            membraneWasBackgrounded = false
                        }
                    }
                }
            }
        }
        .onChange(of: waveformStyle) { _, style in
            if style != .membrane {
                membraneFullscreen = false
            }
        }
        .onChange(of: currentTrack?.id) { _, trackID in
            // 曲が無くなったら全画面状態を持ち越さない
            // （曲替わりでは全画面のまま続ける）。展開中に
            // キューを空にした場合も再生画面を閉じる。
            // 閉じないと展開度が残り、タブバー非表示のまま
            // 閉じる手段も無くなる
            if trackID == nil {
                if nowPlayingProgress > 0 {
                    closeNowPlaying()
                } else {
                    membraneFullscreen = false
                }
            }
        }
        .onChange(of: musicLoudness) { _, _ in
            // 再生中でも即反映する
            player.refreshVolumeGain()
        }
        .onChange(of: musicVolumeBar) { _, enabled in
            // 音量バーを切るとバー自体が消え、細かい
            // 音量のアプリ側ゲインを戻す経路が無くなる
            // ため、ここで必ず1へ戻す
            if !enabled {
                player.setAppVolumeGain(1)
            }
        }
        .onChange(of: musicCommentsEnabled) { _, enabled in
            // 設定で切ったら表示中でも閉じて
            // アートワークへ戻す（ボタンも消える）
            if !enabled, showMusicComments {
                withAnimation(.easeInOut(duration: 0.3)) {
                    showMusicComments = false
                }
            }
        }
        .onChange(of: waveformAnalyzing) { _, _ in
            updateWaveformAnalyzer()
        }
        .onChange(of: player.errorMessage) { _, error in
            // 解決失敗・全候補失敗で止まらず次曲へ。
            // オフライン時はplayNext側でキャッシュ済み曲
            // だけに絞られる。全曲失敗で回り続けないよう
            // 連続失敗はキュー曲数（上限10）で打ち切る
            // スキップ解決待ち（0.8秒まとめ）の間は旧曲が
            // 鳴り続けている。その終了・エラーで新キューを
            // 進めないよう、player側の曲と一致する時だけ効かせる
            guard let error, let track = currentTrack,
                  player.currentVideoID == track.id,
                  session.isMusicTrack else { return }
            // bot判定時は叩くほど悪化するため即止める
            if error.contains("bot")
                || error.contains("LOGIN_REQUIRED") {
                shortcutCenter.notePlaybackStartFailed(
                    "bot判定で停止")
                showToast(L("再生できませんでした"))
                return
            }
            state.queueState.consecutiveFailureCount += 1
            let limit = min(queue.count, 10)
            guard state.queueState.consecutiveFailureCount
                    < limit else {
                shortcutCenter.notePlaybackStartFailed(
                    "連続失敗で停止")
                showToast(L("再生できませんでした"))
                return
            }
            playNext(auto: true)
        }
        .onChange(of: player.ended) { _, ended in
            // Musicのキュー再生中だけ次曲へ（通常動画の終了で
            // 勝手にMusicが鳴り出さないよう現在曲一致を条件にする）
            guard ended, let track = currentTrack,
                  player.currentVideoID == track.id
            else { return }
            if repeatMode == 2 {
                player.play()
            } else if musicCrossfade || musicGapless,
                      let nextIndex = autoNextIndex(),
                      player.promotePreloadedNext(
                          videoID: queue[nextIndex].id,
                          queueIndex: nextIndex) {
                // プリロード済み次曲へ即昇格済み。
                // キュー位置は昇格ハンドラ側で進む
            } else {
                playNext(auto: true)
            }
        }
    }

    private func chromeChangeModifiersC<Content: View>(
        _ content: Content) -> some View {
        content
        .onAppear {
            // 再生中のダウンロード動画を削除させないため、
            // 共有プレーヤーを削除側へ渡しておく
            DownloadManager.shared.playbackPlayer = player
            startCrossfadeMonitorIfNeeded()
            // Now Playing（ロック画面等）の次曲／前曲は
            // キューを持つこちらで実行する。状態はMusicState
            // 共有のため、捕捉したビュー経由でも最新キューを見る
            session.musicNextHandler = { [self] in
                guard currentTrack != nil else { return }
                playNext(auto: false)
            }
            session.musicPreviousHandler = { [self] in
                guard currentTrack != nil else { return }
                playPrevious()
            }
            // ショートカットのコールド起動時は、表示前に
            // コマンドが入っていることがある
            handleShortcutCommand()
            // ミニプレーヤータップで初めてMusicを開いた場合、
            // 信号の変化を取りこぼしても再生画面を開く
            if currentTrack != nil,
               session.musicNowPlayingRequestCounter > 0 {
                openNowPlaying()
            }
            // 初回表示時にisPresentedの変化を取りこぼしても
            // 初期タブを取得する（ショートカット再生開始までは
            // 後回しにし、解放時のonChangeで拾う）
            if isPresented, !shortcutCenter.deferTabContent {
                loadInitialMusicTabIfNeeded()
            }
        }
        .onChange(of: shortcutCenter.counter) { _, _ in
            handleShortcutCommand()
        }
        .onChange(of: musicCrossfade) { _, enabled in
            if enabled {
                startCrossfadeMonitorIfNeeded()
            } else if musicGapless {
                // ギャップレス用に待機側は残し、進行中の
                // フェードだけ止める
                player.cancelMusicCrossfade(
                    discardStandby: false)
                state.queueState.crossfadeTargetIndex = nil
                state.queueState.crossfadeTargetID = nil
                state.queueState.crossfadeArmedIndex = nil
                startCrossfadeMonitorIfNeeded()
            } else {
                state.queueState.crossfadeMonitorTask?.cancel()
                state.queueState.crossfadeMonitorTask = nil
                player.cancelMusicCrossfade(
                    discardStandby: true)
                state.queueState.crossfadeTargetIndex = nil
                state.queueState.crossfadeTargetID = nil
                state.queueState.crossfadeArmedIndex = nil
                musicCache.standbyProtectedID = nil
            }
        }
        .onChange(of: musicGapless) { _, enabled in
            if enabled {
                startCrossfadeMonitorIfNeeded()
            } else if !musicCrossfade {
                state.queueState.crossfadeMonitorTask?.cancel()
                state.queueState.crossfadeMonitorTask = nil
                player.cancelMusicCrossfade(
                    discardStandby: true)
                state.queueState.crossfadeTargetIndex = nil
                state.queueState.crossfadeTargetID = nil
                state.queueState.crossfadeArmedIndex = nil
                musicCache.standbyProtectedID = nil
            }
        }
        .onChange(of: player.playbackStarted) { _, started in
            if started {
                // isPlayingの変化を取りこぼした場合の保険
                shortcutCenter.notePlaybackStarted()
                // プレイリスト内の曲なら、再生が始まった時点で
                // キャッシュ保存を予約する（対象判定はストア側）
                scheduleMusicCache()
            }
        }
    }

    // MARK: - ヘッダー／タブ

    /// 高さはYTLite側ホーム上部バー（HomeView.topBar）と揃える。
    /// あちらは最大28pt（アバター）＋上下padding 8ずつで44pt。
    /// こちらもロゴ円を28ptにし、検索アイコンに36pt枠を付けず
    /// title3のまま、上下padding 8で同じ44ptにする
    /// （従来は円30＋検索枠36＋上下10で56ptあり、切り替え時に
    /// タイトルの位置がずれていた）。
    /// 戻るのは左上ロゴタップのみ（「YTLiteへ」ボタンは置かない）
    private var header: some View {
        HStack(spacing: 18) {
            Button {
                // 詳細表示中でもYTLiteへ戻る。openedListは保持し、
                // Musicへ戻った時に詳細画面のままにする
                // （詳細を閉じるのは左端スワイプ等）。
                // 入る時（RootView側）と同じ0.25秒でフェードアウト
                isPresented = false
            } label: {
                HStack(spacing: 5) {
                    ModeLogoView(isMusic: true)
                    ModeLogoTextView(
                        text: "Music",
                        previousText: Settings.logoText(
                            UserDefaults.standard.string(
                                forKey: Settings.logoTextKey)
                                ?? ""),
                        color: YTColor.primaryText)

                }
                // 横画面はすりガラス44pt全体を当たり判定に
                // する（見た目は中心のまま）
                .frame(height: verticalSizeClass == .compact
                       ? 44 : 28)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            Button {
                // 詳細表示中は閉じてから探すタブへ移る
                openedList = nil
                if tab == 1 {
                    searchFocusToggleRequest += 1
                } else {
                    tab = 1
                    // 検索欄は探すタブ側のMusicViewにあるため、
                    // 信号でフォーカスを依頼する
                    searchFocusRequest += 1
                }
            } label: {
                // オフライン時は検索が通信できないため、
                // 虫眼鏡の位置にwifi.slashを出して無効化する
                Image(systemName: musicCache.isOffline
                      ? "wifi.slash" : "magnifyingglass")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    // ロゴと同じく横画面は44pt全体、縦は28ptを
                    // 当たり判定にする（見た目は中心のまま）
                    .frame(height: verticalSizeClass == .compact
                           ? 44 : 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(musicCache.isOffline)
            .accessibilityLabel(musicCache.isOffline
                ? L(Settings.offlineModeEnabled
                    ? "オフラインモードです" : "オフラインです")
                : L("検索"))
            // 旧「YTLiteへ」の場所に歯車（設定）
            Button {
                // 閉じた時にログイン変更があったか比べるため、
                // 開く直前のログイン状態を覚えておく
                settingsLoginScope = Auth.loginScope
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .foregroundColor(YTColor.primaryText)
                    .frame(height: verticalSizeClass == .compact
                           ? 44 : 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("設定"))
        }
        .padding(.horizontal, 14)
        // 横画面はロゴ枠44ptがそのまま高さになる
        .padding(.vertical, verticalSizeClass == .compact
                 ? 0 : 8)
    }

    /// タブバーがシステム製（YTLite側と共有）かどうか。
    /// 既存／公式風（iOS 26）はRoot側の自前バーに替わり、
    /// それ以外（通常Liquid Glass・旧iOS）はシステム
    /// タブバーで、Music表示中はボタンだけが切り替わる
    private var useFloatingTabBar: Bool {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            return false
        }
        #endif
        return true
    }

    /// セーフエリア下端からタブバー上端までの高さ
    /// （再生バー・トーストの位置決め用）。従来型は42pt、
    /// 公式風はカプセル50pt＋下余白4ptで54pt。
    /// システム型は浮遊カプセル／従来型とも上端まで
    /// おおよそ44〜49ptのため、隙間を見て44ptとする
    private var tabBarFootprint: CGFloat {
        if useFloatingTabBar { return 44 }
        // タブバーの下げ分（公式風は縦10pt・横15pt、既存は
        // 横15ptのみ）を引く。ミニバー・トースト・末尾余白
        // がタブバー上端に追従する
        #if compiler(>=6.2)
        if liquidGlass, #available(iOS 26.0, *) {
            return 54
                - (verticalSizeClass == .compact ? 15 : 10)
        }
        #endif
        return 42
            - (verticalSizeClass == .compact ? 15 : 0)
    }

    /// 横画面ではミニバーをヘッダー中央へ入れる。
    /// デザインによらず同じ場所で、下端はタブバーだけになる
    private var miniBarInHeader: Bool {
        verticalSizeClass == .compact
    }

    /// スクロール末尾の余白。システム型はタブバー分の
    /// セーフエリアがコンテンツへ渡るためそのまま。
    /// 従来型はRoot側でバーを重ねるだけでセーフエリアが
    /// タブ中身へ伝わらないため、バー高さ分を足す
    /// （最下部がバーの後ろに隠れて出し切れなくなるため）
    private func contentBottomPadding(_ base: CGFloat) -> CGFloat {
        // 横画面はミニバーがヘッダーへ移り下端は
        // タブバーだけのため、末尾余白はタブバー分＋
        // 少しで足りる
        if miniBarInHeader, base >= 72 {
            return tabBarFootprint + 24
        }
        return useFloatingTabBar
            ? base : base + tabBarFootprint
    }

    /// 探す／詳細のスクロール末尾に足す分。検索欄等と並ぶ
    /// VStack内のScrollViewは、そのままではバーの手前で
    /// 止まり黒帯に見える。従来型ではScrollViewにcontainerの
    /// セーフエリア下端を無視させてバーの後ろまで伸ばす
    /// （キーボード分は無視しないため表示時はその上端で
    /// 止まる）。その分ホームインジケータ分をここで足す
    /// （バー高さ分はcontentBottomPadding側で足している）。
    /// システム型では0で、セーフエリアのまま
    private var searchScrollBottomExtra: CGFloat {
        guard !useFloatingTabBar else { return 0 }
        return UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets.bottom ?? 0
    }

    // MARK: - ホーム

    @ViewBuilder
    private var homeView: some View {
        // ホーム棚が取れなくても出せる手元の内容の有無。
        // 条件判定と棚表示の両方で使うため、プレイリストの
        // ソート・絞り込みとキャッシュ引き当ては1回だけ
        let visiblePlaylists = visibleMyPlaylists
        let hasHomeLocalContentValue =
            !visiblePlaylists.isEmpty
            || !musicCache.items.isEmpty
            || !(likedShelf?.items.isEmpty ?? true)
            || !cachedTracks(
                forPlaylistBrowseID: Self.likedPlaylistID)
                .isEmpty
        // 手元の内容（保存分プレイリスト等）が出せる時は
        // スケルトンを出さない。オフラインで取得に失敗すると
        // didLoadHomeが戻り、タブを行き来するたび再取得が
        // 走るため、毎回一瞬スケルトンが見えていた
        if isLoadingHome && shelves.isEmpty
            && !hasHomeLocalContentValue {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    ForEach(0..<3, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 12) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(YTColor.musicOverlay(0.12))
                                .frame(width: 160, height: 20)
                                .padding(.horizontal, 14)
                            HStack(spacing: 14) {
                                ForEach(0..<3, id: \.self) { _ in
                                    VStack(alignment: .leading,
                                           spacing: 6) {
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(YTColor.musicOverlay(0.10))
                                            .frame(width: 150, height: 150)
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(YTColor.musicOverlay(0.10))
                                            .frame(width: 120, height: 14)
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(YTColor.musicOverlay(0.08))
                                            .frame(width: 80, height: 12)
                                    }
                                }
                            }
                            .padding(.horizontal, 14)
                        }
                    }
                }
                .padding(.vertical, 14)
            }
            .disabled(true)
        } else if shelves.isEmpty && !hasHomeLocalContentValue {
            VStack(spacing: 12) {
                Spacer()
                if Settings.offlineModeEnabled
                    || musicCache.isOffline {
                    OfflineNoticeView(
                        offlineMode:
                            Settings.offlineModeEnabled,
                        primary: YTColor.primaryText, secondary: .gray)
                } else {
                    Text(homeError ?? L("取得できませんでした"))
                        .font(.footnote).foregroundColor(.gray)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                Button(L("再試行")) { Task { await loadHome() } }
                    .font(.subheadline.bold()).foregroundColor(YTColor.background)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(YTColor.primaryText).cornerRadius(20)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            // クイックピック等の派生計算は世代キャッシュから
            // 1回だけ引く（棚・所有曲が変わった時だけ作り直す）
            let derived = homeDerived
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    greetingHeader(homeSongs: derived.songs)
                    // 個人向けホームに本物のクイックピック棚が
                    // 表示できる時は、合成したものと重ねない。
                    // 公式棚が所有曲除外で空になる場合は合成側を
                    // 出す（起動直後に何も出なかったため）
                    // 公式クイックピック棚の所有曲除外は
                    // 棚ごとに1回だけ（表示判定と棚本体で
                    // 同じ絞り込みを繰り返さない）
                    let quickPickItemsByShelf =
                        quickPickItemsByShelf(
                            owned: derived.owned)
                    let officialPicksVisible =
                        quickPickItemsByShelf.values.contains {
                            !$0.isEmpty
                        }
                    // オフライン時は未キャッシュ曲が再生
                    // できないため、クイックピックは隠す
                    if !musicCache.isOffline,
                       !derived.picks.isEmpty,
                       !officialPicksVisible {
                        quickPicksSection(derived.picks)
                    } else if !musicCache.isOffline,
                              isLoadingHome
                                || (!shelves.isEmpty
                                    && extraShelfSpecs.contains {
                                        spec in
                                        !extraShelves.contains {
                                            $0.title == spec.title
                                        } && extraShelfErrors[
                                            spec.title] == nil
                                    }) {
                        // 起動直後は棚取得までクイック
                        // ピックが出ず、下が押し下げ
                        // られるため、同じ高さの
                        // スケルトンを先に置く。棚が
                        // 取れても元曲が足りず追加棚の
                        // 裏読み込み待ちの間は、本物が
                        // 出るまでスケルトンを残す
                        // （消えてから出ると跳ねるため）
                        quickPicksSkeletonSection
                    }
                    if hasHomeLocalContentValue {
                        myPlaylistsShelf(
                            visiblePlaylists: visiblePlaylists)
                    }
                    // オフライン時は未キャッシュ曲が再生
                    // できないため、折りたたみ棚も隠す
                    // （自分のプレイリスト棚は残す）。
                    // 棚データは保持するので、オンライン
                    // 復帰で通信なしに再表示される
                    if !musicCache.isOffline {
                    ForEach(Array(shelves.enumerated()),
                            id: \.offset) { index, shelf in
                        // 自分のプレイリスト（上）とクイック
                        // ピック以外は折りたたみ表示にする。
                        // 公式棚は取得済みなので、開閉で通信は
                        // 増えない（カード表示だけ止める）。
                        // 公式クイックピック棚は自分のプレイ
                        // リスト内の曲を除き、残らなければ出さない
                        if (quickPickItemsByShelf[index] == nil
                            || !(quickPickItemsByShelf[index]?
                                .isEmpty ?? true)),
                           !(musicCache.isOffline
                             && quickPickItemsByShelf[index]
                                != nil) {
                            shelfSection(
                                shelf, large: index == 0,
                                collapsible:
                                    quickPickItemsByShelf[index]
                                        == nil,
                                ownedTrackIDs: derived.owned,
                                prefilteredItems:
                                    quickPickItemsByShelf[index])
                        }
                    }
                    }
                    // 棚が取れていない時やオフライン時は
                    // 検索が要る追加棚を出さない
                    if !shelves.isEmpty,
                       !musicCache.isOffline {
                        ForEach(extraShelfSpecs) { spec in
                            extraShelfSection(spec)
                        }
                    }
                }
                .padding(.vertical, 14)
                .padding(.bottom, contentBottomPadding(
                    currentTrack == nil ? 0 : 72))
            }
            .refreshable { await loadHome(forceRefresh: true) }
        }
    }

    private func quickPickItemsByShelf(
        owned: Set<String>) -> [Int: [MusicItem]] {
        var result: [Int: [MusicItem]] = [:]
        for (index, shelf) in shelves.enumerated()
        where isQuickPicksShelf(shelf) {
            result[index] = excludingOwnPlaylistTracks(
                shelf.items, owned: owned)
        }
        return result
    }

    /// ホーム派生計算（曲一覧・クイックピック・所有曲集合）。
    /// 棚か所有曲一覧の世代が進んだ時だけ作り直し、それ以外は
    /// キャッシュを返す。以前はbody評価のたびに所有曲全件の
    /// 集合構築がクイックピック参照箇所（行ごと含む）ごとに
    /// 走っていた。結果は従来の計算と同一
    private var homeDerived: (songs: [MusicItem],
                              picks: [MusicItem],
                              owned: Set<String>) {
        let home = state.home
        let shelvesVersion = home.shelvesVersion
        let ownVersion = state.library.ownTracksVersion
        if home.cachedShelvesVersion == shelvesVersion,
           home.cachedOwnTracksVersion == ownVersion {
            return (home.cachedHomeSongs, home.cachedQuickPicks,
                    home.cachedOwnedTrackIDs)
        }
        let songs = computeHomeSongs()
        let owned = Set(ownPlaylistTrackIDs.values.flatMap { $0 })
        var picks = Array(
            excludingOwnPlaylistTracks(songs, owned: owned)
                .prefix(6))
        // 除外で空になる場合は所有曲でも出す。追加棚を
        // 開くまでクイックピックが出なかったため
        if picks.isEmpty {
            picks = Array(songs.prefix(6))
        }
        home.cachedHomeSongs = songs
        home.cachedQuickPicks = picks
        home.cachedOwnedTrackIDs = owned
        home.cachedShelvesVersion = shelvesVersion
        home.cachedOwnTracksVersion = ownVersion
        return (songs, picks, owned)
    }

    /// ホームに並んでいる曲（棚＋追加棚から重複を除いたもの）。
    /// クイックピックと一括シャッフル再生に使う
    private func computeHomeSongs() -> [MusicItem] {
        var seen = Set<String>()
        var songs: [MusicItem] = []
        for shelf in shelves + extraShelves {
            for item in shelf.items where item.videoID != nil {
                if seen.insert(item.id).inserted {
                    songs.append(item)
                }
            }
        }
        return songs
    }

    /// ホーム棚だけでクイックピック6件が埋まるか。
    /// 判定はhomeDerivedのクイックピック計算と同じ
    /// （所有曲を除いて6件、除外で空なら所有曲でも6件）。
    /// 埋まる時は追加棚の裏読み込みをしない
    private var homeShelvesFillQuickPicks: Bool {
        let owned = Set(ownPlaylistTrackIDs.values.flatMap { $0 })
        var seen = Set<String>()
        var total = 0
        var fresh = 0
        for shelf in shelves {
            for item in shelf.items {
                guard let videoID = item.videoID,
                      seen.insert(item.id).inserted else {
                    continue
                }
                total += 1
                if !owned.contains(videoID) {
                    fresh += 1
                    if fresh >= 6 { return true }
                }
            }
        }
        return fresh == 0 && total >= 6
    }

    /// 自分のプレイリスト（いいねした曲を含む）内の曲を
    /// 除く。クイックピックは既に持っている曲ではなく
    /// 個人向けの新しい曲を出すため
    private func excludingOwnPlaylistTracks(
        _ items: [MusicItem],
        owned: Set<String>) -> [MusicItem] {
        guard !owned.isEmpty else { return items }
        return items.filter { item in
            guard let videoID = item.videoID else { return true }
            return !owned.contains(videoID)
        }
    }

    /// 公式ホーム側のクイックピック棚か（折りたたみの例外）。
    /// 棚に安定したIDが無いため見出し文字列で判定するしか
    /// ない。日本語以外の見出しでも拾えるよう英語表記も見る
    private func isQuickPicksShelf(_ shelf: MusicShelf) -> Bool {
        shelf.title.contains("クイック")
            || shelf.title.localizedCaseInsensitiveContains(
                "quick picks")
    }

    /// 「いいねした曲」棚か（同上、見出し文字列判定。
    /// 自分で作る棚は日本語見出しのままなので必ず当たる）
    private func isLikedShelf(_ shelf: MusicShelf) -> Bool {
        shelf.title == "いいねした曲"
            || shelf.title.localizedCaseInsensitiveContains(
                "liked music")
            || shelf.title.localizedCaseInsensitiveContains(
                "liked songs")
    }

    /// アーティスト項目か（副題文字列判定。英語表記も見る）
    private func isArtistItem(_ item: MusicItem) -> Bool {
        item.videoID == nil
            && (item.subtitle.contains("アーティスト")
                || item.subtitle
                    .localizedCaseInsensitiveContains("artist"))
    }

    private func greetingHeader(
        homeSongs: [MusicItem]) -> some View {
        let hour = Calendar.current.component(.hour, from: Date())
        let greeting: String
        switch hour {
        case 5..<11: greeting = L("おはよう")
        case 11..<17: greeting = L("こんにちは")
        default: greeting = L("こんばんは")
        }
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(greeting)
                    .font(.title2.bold())
                    .foregroundColor(YTColor.primaryText)
                Text(verbatim: L("今日は何を聴く？"))
                    .font(.subheadline)
                    .foregroundColor(.gray)
            }
            Spacer()
            if homeSongs.count > 1 {
                Button {
                    // ホームの曲をまとめてシャッフル再生
                    // （他のシャッフル開始と同じく、開始曲を
                    // 先頭に残りを混ぜた並びで順送りする）
                    playQueue(homeSongs,
                              startAt: Int.random(
                                in: 0..<homeSongs.count),
                              shuffle: true)
                } label: {
                    Label(L("シャッフル再生"), systemImage: "shuffle")
                        .font(.subheadline.bold())
                        .foregroundColor(YTColor.background)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(YTColor.primaryText)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
    }

    private func quickPicksSection(
        _ quickPicks: [MusicItem]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(verbatim: L("クイックピック"))
                    .font(.title3.bold())
                Spacer()
                Button {
                    playQueue(quickPicks, startAt: 0)
                } label: {
                    Image(systemName: "play.fill")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundColor(YTColor.background)
                        .frame(width: 34, height: 34)
                        .background(YTColor.primaryText)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("再生"))
                Button {
                    playQueue(quickPicks,
                              startAt: Int.random(
                                in: 0..<quickPicks.count),
                              shuffle: true)
                } label: {
                    Image(systemName: "shuffle")
                        .foregroundColor(YTColor.primaryText)
                        .frame(width: 34, height: 34)
                        .background(
                                    musicAmbientBackground
                                        && currentTrack != nil
                                        ? YTColor.musicOverlay(0.14)
                                        : YTColor.musicSurface(darkWhite: 0.18))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("シャッフル再生"))
            }
            .padding(.horizontal, 14)
            // 横画面は2列にして高さを半分にする
            if verticalSizeClass == .compact {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 0),
                              GridItem(.flexible(), spacing: 0)],
                    spacing: 6) {
                    ForEach(quickPicks) { item in
                        trackRow(item, siblings: quickPicks)
                    }
                }
            } else {
                ForEach(quickPicks) { item in
                    trackRow(item, siblings: quickPicks)
                }
            }
        }
    }

    /// クイックピックのスケルトン。本物と同じ高さ
    /// （縦は見出し34＋間隔6＋曲行66×6＋行間6×5、
    /// 横は2列で3行分）にし、差し替え時に下の棚が
    /// 動かないようにする
    private var quickPicksSkeletonSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Text(verbatim: L("クイックピック"))
                    .font(.title3.bold())
                    .foregroundColor(
                        YTColor.primaryText.opacity(0.35))
                Spacer()
                Circle()
                    .fill(YTColor.musicOverlay(0.12))
                    .frame(width: 34, height: 34)
                Circle()
                    .fill(YTColor.musicOverlay(0.12))
                    .frame(width: 34, height: 34)
            }
            .padding(.horizontal, 14)
            if verticalSizeClass == .compact {
                LazyVGrid(
                    columns: [GridItem(.flexible(), spacing: 0),
                              GridItem(.flexible(), spacing: 0)],
                    spacing: 6) {
                    ForEach(0..<6, id: \.self) { _ in
                        quickPickSkeletonRow
                    }
                }
            } else {
                ForEach(0..<6, id: \.self) { _ in
                    quickPickSkeletonRow
                }
            }
        }
        .accessibilityHidden(true)
    }

    private var quickPickSkeletonRow: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 6)
                .fill(YTColor.musicOverlay(0.10))
                .frame(width: 52, height: 52)
            VStack(alignment: .leading, spacing: 6) {
                RoundedRectangle(cornerRadius: 4)
                    .fill(YTColor.musicOverlay(0.10))
                    .frame(width: 180, height: 14)
                RoundedRectangle(cornerRadius: 4)
                    .fill(YTColor.musicOverlay(0.08))
                    .frame(width: 110, height: 12)
            }
            Spacer()
        }
        .padding(.leading, 14)
        .padding(.vertical, 7)
    }

    /// ホーム棚の先頭に出すオフライン／いいねした曲カード
    private func homeSpecialPlaylistCard(
        title: String, count: Int, thumbnailURL: URL?,
        icon: String, isPlayingSource: Bool = false,
        openAction: @escaping () -> Void,
        shuffleAction: @escaping () -> Void) -> some View {
        ZStack(alignment: .topTrailing) {
            VStack(alignment: .leading, spacing: 6) {
                playlistArtwork(baseURL: thumbnailURL,
                                isPlayingSource: isPlayingSource,
                                size: 512, dimension: 150,
                                cornerRadius: 12)
                    .overlay(alignment: .bottomTrailing) {
                        if isPlayingSource {
                            EqualizerBarsView(
                                playing: player.isPlaying)
                                .padding(4)
                                .background(
                                    Color.black.opacity(0.45))
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 5))
                                .padding(3)
                        } else {
                            Image(systemName: icon)
                                .font(.system(size: 20))
                                .foregroundColor(YTColor.primaryText)
                                .shadow(
                                    color: .black.opacity(0.6),
                                    radius: 2)
                                .padding(6)
                        }
                    }
                Text(verbatim: title)
                    .font(.subheadline.bold())
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Text(verbatim: Lf("%@曲", "\(count)"))
                    .font(.caption)
                    .foregroundColor(.gray)
                    .lineLimit(1)
            }
            .frame(width: 150, alignment: .leading)
            .contentShape(Rectangle())
            .onTapGesture { openAction() }
            Button {
                shuffleAction()
            } label: {
                Image(systemName: "shuffle")
                    .foregroundColor(YTColor.primaryText)
                    .frame(width: 34, height: 34)
                    .background(
                        musicAmbientBackground
                            && currentTrack != nil
                            ? YTColor.musicOverlay(0.14)
                            : YTColor.musicSurface(darkWhite: 0.18))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(LK("シャッフル再生"))
            .padding(8)
        }
    }

    /// プレイリストのアイコン。設定ONで再生元に
    /// なっている間は再生中の曲のアートワークに追従し、
    /// 曲替わり・再生終了で0.25秒フェードして切り替わる。
    /// 設定OFF（デフォルト）と再生中でない時は従来の
    /// プレイリスト画像のまま
    /// 黒帯を切り抜くか。曲IDが分かる場合はその曲の
    /// 設定、プレイリスト画像はURL内の動画IDで判定し、
    /// 分からなければ従来通り切り抜く
    private func cropsBlackBars(videoID: String?,
                                url: URL?) -> Bool {
        let id = videoID ?? url.flatMap { url in
            url.pathComponents.firstIndex(of: "vi")
                .flatMap { index in
                    url.pathComponents.indices
                        .contains(index + 1)
                        ? url.pathComponents[index + 1] : nil
                }
        }
        guard let id else { return true }
        return !keepBlackBarIDs.contains(id)
    }

    private func playlistArtwork(baseURL: URL?,
                                 isPlayingSource: Bool,
                                 size: Int,
                                 dimension: CGFloat,
                                 cornerRadius: CGFloat,
                                 isCircular: Bool = false)
        -> some View {
        let following = isPlayingSource
            && playlistIconFollowTrack
            && currentTrack != nil
        return PlaylistArtworkView(
            url: artwork(
                following
                    ? currentTrack?.thumbnailURL ?? baseURL
                    : baseURL,
                size: size),
            size: size,
            dimension: dimension,
            cornerRadius: cornerRadius,
            isCircular: isCircular,
            cropsBlackBars: cropsBlackBars(
                videoID: following
                    ? currentTrack?.id : nil,
                url: baseURL))
    }

    /// アイコン右下の再生中バー（下地付き）
    private var playingBarsBadge: some View {
        EqualizerBarsView(playing: player.isPlaying)
            .padding(3)
            .background(Color.black.opacity(0.45))
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .padding(2)
            .transition(.opacity)
    }

    /// 指定プレイリストを再生元として再生中か
    private func isPlayingFrom(_ sourceID: String) -> Bool {
        guard currentTrack != nil,
              let source = currentQueueSourceBrowseID
        else { return false }
        return source == sourceID
            || source == "VL\(sourceID)"
    }

    private func myPlaylistsShelf(
        visiblePlaylists: [PlaylistItem]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(verbatim: L("自分のプレイリスト"))
                    .font(.title3.bold())
                Spacer()
                Button(L("すべて見る")) {
                    tab = 2
                    Task { await loadLibrary() }
                }
                .font(.subheadline.bold())
                .foregroundColor(.gray)
            }
            .padding(.horizontal, 14)
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(alignment: .top, spacing: 14) {
                    if !musicCache.items.isEmpty {
                        homeSpecialPlaylistCard(
                            title: L("オフライン"),
                            count: musicCache.items.count,
                            thumbnailURL: musicCache.items.first
                                .flatMap {
                                    musicCache
                                        .displayThumbnailURL(
                                            for: $0)
                                },
                            icon: "arrow.down.circle.fill",
                            isPlayingSource: isPlayingFrom(
                                Self.cachedPlaylistID),
                            openAction: {
                                openedList = MusicItem(
                                    id: Self.cachedPlaylistID,
                                    title: L("オフライン"),
                                    subtitle: Lf(
                                        "%@曲",
                                        "\(musicCache.items.count)"),
                                    thumbnailURL: musicCache
                                        .items.first.flatMap {
                                            musicCache
                                                .displayThumbnailURL(
                                                    for: $0)
                                        },
                                    videoID: nil, browseID: nil)
                                openedTracks = cachedTracks
                                isLoadingList = false
                            },
                            shuffleAction: {
                                let songs = cachedTracks
                                guard !songs.isEmpty
                                else { return }
                                playQueue(
                                    songs,
                                    startAt: Int.random(
                                        in: 0..<songs.count),
                                    sourceBrowseID:
                                        Self.cachedPlaylistID,
                                    shuffle: true)
                            })
                    }
                    if let liked = likedShelf,
                       !liked.items.isEmpty,
                       !playlistsOfflineOnly
                        || !cachedTracks(
                            forPlaylistBrowseID:
                                Self.likedPlaylistID)
                            .isEmpty {
                        // いいね棚取得済み
                        homeSpecialPlaylistCard(
                            title: L("いいねした曲"),
                            count: liked.items.count,
                            thumbnailURL: liked.items.first?
                                .thumbnailURL,
                            icon: "heart.fill",
                            isPlayingSource: isPlayingFrom(
                                Self.likedPlaylistID),
                            openAction: {
                                open(MusicItem(
                                    id: Self.likedPlaylistID,
                                    title: L("いいねした曲"),
                                    subtitle: Lf(
                                        "%@曲",
                                        "\(liked.items.count)"),
                                    thumbnailURL: liked.items
                                        .first?.thumbnailURL,
                                    videoID: nil,
                                    browseID:
                                        Self.likedPlaylistID),
                                     siblings: [])
                            },
                            shuffleAction: {
                                shufflePlayLiked()
                            })
                    } else if !cachedTracks(
                        forPlaylistBrowseID:
                            Self.likedPlaylistID).isEmpty {
                        // オフライン等で棚が無い時は
                        // キャッシュ済みのいいね曲だけ出す
                        // （直上の判定と同じメモを引くため
                        // 辞書の再構築は起きない）
                        let likedCached = cachedTracks(
                            forPlaylistBrowseID:
                                Self.likedPlaylistID)
                        homeSpecialPlaylistCard(
                            title: L("いいねした曲"),
                            count: likedCached.count,
                            thumbnailURL: likedCached.first?
                                .thumbnailURL,
                            icon: "heart.fill",
                            isPlayingSource: isPlayingFrom(
                                Self.likedPlaylistID),
                            openAction: {
                                open(MusicItem(
                                    id: Self.likedPlaylistID,
                                    title: L("いいねした曲"),
                                    subtitle: Lf(
                                        "%@曲",
                                        "\(likedCached.count)"),
                                    thumbnailURL: likedCached
                                        .first?.thumbnailURL,
                                    videoID: nil,
                                    browseID:
                                        Self.likedPlaylistID),
                                     siblings: [])
                            },
                            shuffleAction: {
                                guard !likedCached.isEmpty
                                else { return }
                                playQueue(
                                    likedCached,
                                    startAt: Int.random(
                                        in: 0..<likedCached
                                            .count),
                                    sourceBrowseID:
                                        Self.likedPlaylistID,
                                    shuffle: true)
                            })
                    }
                    ForEach(Array(visiblePlaylists.enumerated()),
                                    id: \.element.id) { index, playlist in
                        ZStack(alignment: .topTrailing) {
                            VStack(alignment: .leading, spacing: 6) {
                                playlistArtwork(
                                    baseURL: playlist.thumbnailURL,
                                    isPlayingSource: isPlayingFrom(
                                        playlist.id),
                                    size: 512, dimension: 150,
                                    cornerRadius: 12)
                                    .overlay(
                                        alignment: .bottomTrailing) {
                                        if isPlayingFrom(
                                            playlist.id) {
                                            EqualizerBarsView(
                                                playing:
                                                    player
                                                        .isPlaying)
                                                .padding(4)
                                                .background(
                                                    Color.black
                                                        .opacity(
                                                            0.45))
                                                .clipShape(
                                                    RoundedRectangle(
                                                        cornerRadius:
                                                            5))
                                                .padding(3)
                                        }
                                    }
                                Text(playlist.title)
                                    .font(.subheadline.bold())
                                    .foregroundColor(YTColor.primaryText)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if let count = playlist.videoCountText {
                                    Text(count)
                                        .font(.caption)
                                        .foregroundColor(.gray)
                                        .lineLimit(1)
                                }
                            }
                            .frame(width: 150, alignment: .leading)
                            .contentShape(Rectangle())
                            .onTapGesture {
                                open(MusicItem(
                                    id: "VL\(playlist.id)",
                                    title: playlist.title,
                                    subtitle: playlist
                                        .videoCountText ?? "",
                                    thumbnailURL:
                                        playlist.thumbnailURL,
                                    videoID: nil,
                                    browseID: "VL\(playlist.id)"),
                                     siblings: [])
                            }
                            Button {
                                shufflePlayPlaylist(playlist)
                            } label: {
                                Image(systemName: "shuffle")
                                    .foregroundColor(YTColor.primaryText)
                                    .frame(width: 34, height: 34)
                                    .background(
                                        musicAmbientBackground
                                            && currentTrack != nil
                                            ? YTColor.musicOverlay(0.14)
                                                .opacity(0.14)
                                            : YTColor.musicSurface(darkWhite: 0.18))
                                    .clipShape(Circle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                LK("シャッフル再生"))
                            .padding(8)
                        }
                    }
                }
                .padding(.horizontal, 14)
            }
            .animation(.easeInOut(duration: 0.25),
                       value: currentQueueSourceBrowseID)
        }
    }

    /// 棚の再生元browseID。いいねした曲の棚だけ分かり、
    /// 他の棚（クイックピック等）は不明として従来判定
    private func shelfSourceBrowseID(
        _ shelf: MusicShelf) -> String? {
        isLikedShelf(shelf)
            ? MusicCacheStore.likedBrowseID : nil
    }

    /// 棚1つ分。見出しの右に、その棚の曲だけを再生／
    /// シャッフル再生するボタンを置く（曲が無い棚では出さない）。
    /// collapsibleの棚（ホームの公式棚）は最初は見出しだけを
    /// 出し、見出しタップで開閉する。それ以外の棚は
    /// 従来通り開いたまま
    private func shelfSection(_ shelf: MusicShelf,
                              large: Bool,
                              collapsible: Bool = false,
                              ownedTrackIDs: Set<String> = [],
                              prefilteredItems: [MusicItem]? = nil)
        -> some View {
        // 公式クイックピック棚だけ、自分のプレイリスト内の
        // 曲を除いて表示・再生する（他の棚は従来通り）。
        // 絞り込み済みが渡されればそれを使う
        let items = prefilteredItems
            ?? (isQuickPicksShelf(shelf)
                ? excludingOwnPlaylistTracks(
                    shelf.items, owned: ownedTrackIDs)
                : shelf.items)
        let songs = items.filter { $0.videoID != nil }
        // 同名の棚が並んでも別々に開閉できるよう、先頭の
        // 項目まで含めてキーにする
        let key = shelf.title + "|"
            + (shelf.items.first?.id ?? "")
        let expanded = !collapsible
            || expandedHomeShelfKeys.contains(key)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                if collapsible {
                    Button {
                        if expanded {
                            expandedHomeShelfKeys.remove(key)
                        } else {
                            expandedHomeShelfKeys.insert(key)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading,
                                   spacing: 2) {
                                Text(verbatim: L(shelf.title))
                                    .font(.title3.bold())
                                    .lineLimit(2)
                                    .multilineTextAlignment(
                                        .leading)
                                Text(verbatim: Lf("%@件", "\(items.count)"))
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                            Image(systemName: "chevron.down")
                                .font(.subheadline.bold())
                                .foregroundColor(.gray)
                                .rotationEffect(
                                    .degrees(expanded ? 180 : 0))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: L(shelf.title))
                            .font(.title3.bold())
                            .lineLimit(2)
                        Text(verbatim: Lf("%@件", "\(items.count)"))
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                }
                Spacer()
                if expanded, !songs.isEmpty {
                    Button {
                        playQueue(songs, startAt: 0,
                                  sourceBrowseID:
                                      shelfSourceBrowseID(shelf))
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(YTColor.background)
                            .frame(width: 34, height: 34)
                            .background(YTColor.primaryText)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("再生"))
                    if songs.count > 1 {
                        Button {
                            playQueue(songs,
                                      startAt: Int.random(
                                        in: 0..<songs.count),
                                      sourceBrowseID:
                                          shelfSourceBrowseID(shelf),
                                      shuffle: true)
                        } label: {
                            Image(systemName: "shuffle")
                                .foregroundColor(YTColor.primaryText)
                                .frame(width: 34, height: 34)
                                .background(
                                    musicAmbientBackground
                                        && currentTrack != nil
                                        ? YTColor.musicOverlay(0.14)
                                        : YTColor.musicSurface(darkWhite: 0.18))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("シャッフル再生"))
                    }
                }
            }
            .padding(.horizontal, 14)
            if expanded {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(alignment: .top, spacing: 14) {
                        ForEach(items) { item in
                            shelfCard(item, in: items,
                                      size: large ? 168 : 150,
                                      sourceBrowseID:
                                          shelfSourceBrowseID(shelf))
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: expanded)
    }

    /// 追加棚の定義（見出し・検索語・曲だけに絞るか）。
    /// 公式ホームに同名の棚があるものは重ねない
    private struct ExtraShelfSpec: Identifiable {
        /// 取得結果の絞り込み方。見出し文字列で判定すると
        /// 見出しを変えた時に黙って壊れるため種別で持つ
        enum Kind { case songs, albums, artists }
        let title: String
        let query: String
        let kind: Kind
        var id: String { title }
    }

    private var extraShelfSpecs: [ExtraShelfSpec] {
        [
            ExtraShelfSpec(title: "日本のトップソング",
                           query: "日本のトップソング",
                           kind: .songs),
            ExtraShelfSpec(title: "新着リリース",
                           query: "最新リリース アルバム",
                           kind: .albums),
            ExtraShelfSpec(title: "人気のアーティスト",
                           query: "人気 アーティスト",
                           kind: .artists),
        ].filter { spec in
            !shelves.contains(where: { $0.title == spec.title })
        }
    }

    /// 追加棚1つ分。最初は見出しだけの折りたたみで、
    /// 開いた時に初めて取得する。取得済みなら通信なしで開く
    private func extraShelfSection(
        _ spec: ExtraShelfSpec) -> some View {
        let shelf = extraShelves.first {
            $0.title == spec.title
        }
        let expanded = expandedExtraShelfTitles
            .contains(spec.title)
        let songs = shelf?.items.filter {
            $0.videoID != nil
        } ?? []
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Button {
                    toggleExtraShelf(spec)
                } label: {
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: L(spec.title))
                                .font(.title3.bold())
                                .lineLimit(2)
                            if let shelf {
                                Text(verbatim: Lf("%@件", "\(shelf.items.count)"))
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                        }
                        Image(systemName: "chevron.down")
                            .font(.subheadline.bold())
                            .foregroundColor(.gray)
                            .rotationEffect(
                                .degrees(expanded ? 180 : 0))
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                Spacer()
                if expanded, !songs.isEmpty {
                    Button {
                        playQueue(songs, startAt: 0)
                    } label: {
                        Image(systemName: "play.fill")
                            .font(.system(size: 13, weight: .bold))
                            .foregroundColor(YTColor.background)
                            .frame(width: 34, height: 34)
                            .background(YTColor.primaryText)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(L("再生"))
                    if songs.count > 1 {
                        Button {
                            playQueue(songs,
                                      startAt: Int.random(
                                        in: 0..<songs.count),
                                      shuffle: true)
                        } label: {
                            Image(systemName: "shuffle")
                                .foregroundColor(YTColor.primaryText)
                                .frame(width: 34, height: 34)
                                .background(
                                    musicAmbientBackground
                                        && currentTrack != nil
                                        ? YTColor.musicOverlay(0.14)
                                        : YTColor.musicSurface(darkWhite: 0.18))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("シャッフル再生"))
                    }
                }
            }
            .padding(.horizontal, 14)
            if expanded {
                if let shelf {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(shelf.items) { item in
                                shelfCard(item, in: shelf.items,
                                          size: 150)
                            }
                        }
                        .padding(.horizontal, 14)
                    }
                } else if loadingExtraShelfTitles
                    .contains(spec.title) {
                    HStack(spacing: 10) {
                        ProgressView().tint(YTColor.primaryText)
                        Text(verbatim: L("読み込み中…"))
                            .font(.footnote)
                            .foregroundColor(.gray)
                    }
                    .padding(.horizontal, 14)
                } else {
                    HStack(spacing: 12) {
                        Text(extraShelfErrors[spec.title]
                             ?? L("取得できませんでした"))
                            .font(.footnote)
                            .foregroundColor(.gray)
                        Button(L("再試行")) {
                            Task {
                                await loadExtraShelf(spec)
                            }
                        }
                        .font(.subheadline.bold())
                        .foregroundColor(YTColor.primaryText)
                    }
                    .padding(.horizontal, 14)
                }
            }
        }
        .animation(.easeInOut(duration: 0.2), value: expanded)
    }

    private func toggleExtraShelf(_ spec: ExtraShelfSpec) {
        if expandedExtraShelfTitles.contains(spec.title) {
            expandedExtraShelfTitles.remove(spec.title)
            return
        }
        expandedExtraShelfTitles.insert(spec.title)
        // 未取得の棚だけ、開いたこのタイミングで取得する
        if !extraShelves.contains(where: {
            $0.title == spec.title
        }) {
            Task { await loadExtraShelf(spec) }
        }
    }

    private func shelfCard(_ item: MusicItem,
                           in items: [MusicItem],
                           size: CGFloat = 150,
                           sourceBrowseID: String? = nil)
        -> some View {
        // アーティストは円形アートワーク＋中央揃え（本家寄せ）
        let isArtist = isArtistItem(item)
        return Button {
            open(item, siblings: items,
                 sourceBrowseID: sourceBrowseID)
        } label: {
            VStack(alignment: isArtist ? .center : .leading,
                   spacing: 6) {
                playlistArtwork(
                    baseURL: item.thumbnailURL,
                    isPlayingSource: !isArtist
                        && item.videoID == nil
                        && (item.browseID.map {
                                isPlayingFrom($0)
                            } ?? false),
                    size: 512, dimension: size,
                    cornerRadius: 12,
                    isCircular: isArtist)
                    .overlay(alignment: .bottomTrailing) {
                        if let videoID = item.videoID,
                           musicCache.isCached(videoID) {
                            // プレイリスト曲キャッシュ済みの目印。
                            // 棚カードではアートワーク右下に小さく
                            Image(systemName:
                                    "arrow.down.circle.fill")
                                .font(.system(size: 16))
                                .foregroundColor(YTColor.primaryText)
                                .shadow(color: .black.opacity(0.6),
                                        radius: 2)
                                .padding(6)
                                .accessibilityLabel(LK("キャッシュ済み"))
                        }
                    }
                Text(item.title)
                    .font(.subheadline.bold())
                    .foregroundColor(YTColor.primaryText)
                    .lineLimit(2)
                    .multilineTextAlignment(isArtist ? .center
                                            : .leading)
                if !item.subtitle.isEmpty {
                    Text(item.subtitle)
                        .font(.caption)
                        .foregroundColor(.gray)
                        .lineLimit(2)
                        .multilineTextAlignment(isArtist ? .center
                                                : .leading)
                }
            }
            .frame(width: size,
                   alignment: isArtist ? .center : .leading)
        }
        .buttonStyle(.plain)
    }

    // MARK: - 検索

    /// ホームと同じ形のオフライン表示
    /// （wifi.slash＋見出し＋説明）
    private var searchOfflineNotice: some View {
        OfflineNoticeView(
            offlineMode: Settings.offlineModeEnabled,
            primary: YTColor.primaryText, secondary: .gray)
            .frame(maxWidth: .infinity)
    }

    /// 検索カテゴリのチップ（すべて／曲／動画／
    /// アルバム／アーティスト／プレイリスト）
    private var searchFilterChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(MusicAPI.SearchFilter.allCases,
                        id: \.self) { filter in
                    Button {
                        guard searchFilter != filter
                        else { return }
                        searchFilter = filter
                        if !query.trimmingCharacters(
                            in: .whitespaces).isEmpty,
                           !searchResults.isEmpty
                            || searchError != nil {
                            startSearch(debounceMs: 300)
                        }
                    } label: {
                        Text(verbatim: L(filterLabel(filter)))
                            .font(.subheadline)
                            .foregroundColor(
                                searchFilter == filter
                                    ? .black
                                    : YTColor.primaryText)
                            .padding(.horizontal, 12)
                            .frame(height: 32)
                            .background(
                                searchFilter == filter
                                    ? Color.white
                                    : YTColor.musicSurface(
                                        darkWhite: 0.15))
                            .clipShape(Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14)
        }
        .padding(.bottom, 10)
    }

    private func filterLabel(
        _ filter: MusicAPI.SearchFilter) -> String {
        switch filter {
        case .all: return "すべて"
        case .songs: return "曲"
        case .videos: return "動画"
        case .albums: return "アルバム"
        case .artists: return "アーティスト"
        case .playlists: return "プレイリスト"
        }
    }

    private var searchView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.gray)
                TextField(LK("曲、アーティスト、アルバムを検索"), text: Binding(get: { query },
                              set: { query = $0 }))
                    .foregroundColor(YTColor.primaryText)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .autocorrectionDisabled()
                    .onSubmit { startSearch() }
                    .onChange(of: query) { _, newValue in
                        // 履歴／候補タップ等のプログラム的な代入では
                        // 候補を出さない（フォーカス中＝入力中だけ）
                        guard searchFocused else { return }
                        scheduleSuggestions(for: newValue)
                    }
                if !query.isEmpty {
                    Button {
                        state.search.resetSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.gray)
                    }
                    .accessibilityLabel(L("クリア"))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(
                musicAmbientBackground && currentTrack != nil
                    ? YTColor.musicOverlay(0.14)
                    : YTColor.musicSurface(darkWhite: 0.15))
            .cornerRadius(10)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            searchFilterChips

            if isSearching {
                Spacer()
                ProgressView().tint(YTColor.primaryText)
                Spacer()
            } else if suggestionsActive,
                      !query.trimmingCharacters(in: .whitespaces).isEmpty {
                // 検索候補（テキスト候補→曲／アーティスト項目）
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(searchSuggestions, id: \.self) { term in
                            suggestionRow(term)
                        }
                        ForEach(suggestionItems) { item in
                            trackRow(item, siblings: suggestionItems)
                        }
                    }
                    .padding(.top, 4)
                    .padding(.bottom, contentBottomPadding(
                        currentTrack == nil ? 8 : 80)
                        + searchScrollBottomExtra)
                }
                .ignoresSafeArea(.container,
                                 edges: useFloatingTabBar
                                     ? [] : .bottom)
            } else if searchResults.isEmpty {
                if musicSearchHistory.isEmpty {
                    Spacer()
                    if musicCache.isOffline {
                        searchOfflineNotice
                    } else {
                        Text(searchError
                             ?? L("曲名やアーティスト名で検索"))
                            .font(.footnote).foregroundColor(.gray)
                    }
                    Spacer()
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            HStack {
                                Text(verbatim: L("最近の検索"))
                                    .font(.subheadline.bold())
                                Spacer()
                                Button(L("すべて削除")) {
                                    musicSearchHistory = []
                                    UserDefaults.standard.removeObject(
                                        forKey: Self.searchHistoryKey)
                                }
                                .font(.caption).foregroundColor(.gray)
                            }
                            ForEach(musicSearchHistory, id: \.self) { term in
                                Button {
                                    query = term
                                    startSearch()
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundColor(.gray)
                                        Text(term).foregroundColor(YTColor.primaryText)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            if let searchError {
                                if musicCache.isOffline {
                                    // 履歴は残したまま、エラー文だけ
                                    // ホームと同じオフライン表示にする
                                    searchOfflineNotice
                                        .padding(.top, 12)
                                } else {
                                    Text(searchError)
                                        .font(.footnote)
                                        .foregroundColor(.gray)
                                }
                            }
                        }
                        .padding(14)
                        .padding(.bottom, contentBottomPadding(0)
                                 + searchScrollBottomExtra)
                    }
                    .ignoresSafeArea(.container,
                                     edges: useFloatingTabBar
                                         ? [] : .bottom)
                }
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(searchResults) { item in
                            trackRow(item, siblings: searchResults)
                        }
                    }
                    .padding(.bottom, contentBottomPadding(
                        currentTrack == nil ? 8 : 80)
                        + searchScrollBottomExtra)
                }
                .ignoresSafeArea(.container,
                                 edges: useFloatingTabBar
                                     ? [] : .bottom)
            }
        }
    }

    // MARK: - ライブラリ

    /// Musicに表示する自分のプレイリスト（ライブラリと
    /// ホームの「自分のプレイリスト」棚で共通）。
    /// 手動で非表示にした分だけ除く（曲なし等の自動判定は
    /// しない）。保存先選択はmyPlaylistsを直接使うため、
    /// 非表示分も保存先には出る
    private var visibleMyPlaylists: [PlaylistItem] {
        orderedMyPlaylists.filter {
            !manuallyHiddenPlaylistIDs.contains($0.id)
                && hasCachedTracksIfOffline($0.id)
        }
    }

    /// オフライン表示中はキャッシュ曲がある
    /// プレイリストだけ出す
    private func hasCachedTracksIfOffline(
        _ playlistID: String) -> Bool {
        // オフライン時はプレイリストごとに呼ばれるため、
        // 全件辞書を作り直すcachedItemsを直接呼ばず
        // 短時間メモ経由にする
        !playlistsOfflineOnly
            || !cachedTracks(
                forPlaylistBrowseID: "VL\(playlistID)").isEmpty
    }

    /// 自分のプレイリスト全部（非表示分含む）を、
    /// ライブラリで並び替えた順に並べたもの。順番に無い
    /// 新しいプレイリストは取得順で後ろに付く
    private var orderedMyPlaylists: [PlaylistItem] {
        guard !playlistOrder.isEmpty else { return myPlaylists }
        let rank = Dictionary(
            playlistOrder.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first })
        return myPlaylists.enumerated().sorted {
            let a = rank[$0.element.id] ?? Int.max
            let b = rank[$1.element.id] ?? Int.max
            return a != b ? a < b : $0.offset < $1.offset
        }.map { $0.element }
    }

    /// ライブラリのプレイリスト一覧の並び（自動プレイリスト
    /// 「オフライン」と「いいねした曲」も含む）。並び替えた
    /// 順を優先し、順番に無い「オフライン」は従来通り先頭、
    /// 「いいねした曲」はその次、新しいプレイリストは
    /// 取得順のまま後ろに付ける。手動非表示分は通常時は
    /// 出さず、選択（編集）時だけチェック外れで出す
    private func libraryPlaylistIDs(
        includeHidden: Bool,
        ordered: [PlaylistItem]? = nil) -> [String] {
        func shown(_ id: String) -> Bool {
            includeHidden
                || !manuallyHiddenPlaylistIDs.contains(id)
        }
        var base: [String] = []
        if !musicCache.items.isEmpty,
           shown(Self.cachedPlaylistID) {
            base.append(Self.cachedPlaylistID)
        }
        // オフライン起動等で棚が無い時は、ホームと同じく
        // キャッシュ済みのいいね曲があれば行を出す
        // オフライン絞り込み中は他と同じく
        // キャッシュ曲がある時だけ出す
        if shown(Self.likedPlaylistID),
           (!playlistsOfflineOnly
            && !(likedShelf?.items.isEmpty ?? true))
            || !cachedTracks(
                forPlaylistBrowseID: Self.likedPlaylistID)
                .isEmpty {
            base.append(Self.likedPlaylistID)
        }
        base += (ordered ?? orderedMyPlaylists).map { $0.id }
            .filter { shown($0) && hasCachedTracksIfOffline($0) }
        guard !playlistOrder.isEmpty else { return base }
        let rank = Dictionary(
            playlistOrder.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first })
        func defaultRank(_ id: String) -> Int {
            if id == Self.cachedPlaylistID { return -2 }
            if id == Self.likedPlaylistID { return -1 }
            return Int.max
        }
        return base.enumerated().sorted {
            let a = rank[$0.element] ?? defaultRank($0.element)
            let b = rank[$1.element] ?? defaultRank($1.element)
            return a != b ? a < b : $0.offset < $1.offset
        }.map { $0.element }
    }

    private static let manuallyHiddenPlaylistsKey =
        "ytlite.musicManuallyHiddenPlaylistIDs"

    /// 選択（編集）時の丸チェック。チェック＝表示、
    /// 外す＝非表示。変更は即保存する
    private func playlistVisibilityCheck(
        id: String) -> some View {
        let visible = !manuallyHiddenPlaylistIDs.contains(id)
        return Button {
            withAnimation(.easeInOut(duration: 0.2)) {
                if visible {
                    manuallyHiddenPlaylistIDs.insert(id)
                } else {
                    manuallyHiddenPlaylistIDs.remove(id)
                }
            }
            UserDefaults.standard.set(
                Array(manuallyHiddenPlaylistIDs),
                forKey: Self.manuallyHiddenPlaylistsKey)
        } label: {
            Image(systemName: visible
                  ? "checkmark.circle.fill" : "circle")
                .font(.system(size: 24))
                .foregroundColor(visible ? YTColor.primaryText : .gray)
                .frame(width: 40, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, -6)
        .accessibilityLabel(LK(visible
                               ? "非表示にする" : "表示する"))
    }

    /// 選択（編集）時のキャッシュ保存アイコン。
    /// 塗り＝有効、輪郭＋斜線＝無効。変更は即保存する。
    /// 「オフライン」は対象外のため呼び出し側で空ける
    private func playlistCacheCheck(
        browseID: String) -> some View {
        let enabled = !musicCache.isCacheExcluded(
            browseID: browseID)
        return Button {
            musicCache.setCacheExcluded(
                enabled, browseID: browseID)
        } label: {
            ZStack {
                Image(systemName: enabled
                      ? "arrow.down.circle.fill"
                      : "arrow.down.circle")
                    .font(.system(size: 24))
                    .foregroundColor(enabled ? YTColor.primaryText : .gray)
                if !enabled {
                    Capsule()
                        .fill(Color.gray)
                        .frame(width: 30, height: 2)
                        .rotationEffect(.degrees(45))
                }
            }
            .frame(width: 36, height: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.trailing, -6)
        .accessibilityLabel(LK(enabled
                               ? "キャッシュ保存を無効にする"
                               : "キャッシュ保存を有効にする"))
    }

    private static let playlistOrderKey =
        "ytlite.musicPlaylistOrder"
    /// プレイリスト行右端の上下シェブロンで1つ移動する。
    /// 端ではボタン自体を押せなくする。「オフライン」も
    /// 同じ並びの中で移動し、順番は保存される
    private func movePlaylist(id: String, by delta: Int) {
        var ids = libraryPlaylistIDs(includeHidden: true)
        guard let index = ids.firstIndex(of: id)
        else { return }
        let target = index + delta
        guard ids.indices.contains(target) else { return }
        ids.swapAt(index, target)
        // 一覧に出ていない分（キャッシュが空の間の
        // 「オフライン」等）の順番は元の位置に残して保持する
        var full = ids
        for (oldIndex, restID) in playlistOrder.enumerated()
        where !ids.contains(restID) {
            full.insert(restID,
                        at: min(oldIndex, full.count))
        }
        withAnimation(.easeInOut(duration: 0.2)) {
            playlistOrder = full
        }
        UserDefaults.standard.set(
            playlistOrder, forKey: Self.playlistOrderKey)
    }

    /// プレイリスト行右端の上下シェブロン（通常の
    /// プレイリストと「オフライン」で共通）。
    /// 端では薄く表示され押せない
    private func playlistMoveButtons(id: String,
                                     index: Int,
                                     count: Int) -> some View {
        VStack(spacing: 0) {
            Button {
                movePlaylist(id: id, by: -1)
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(index == 0
                                     ? Color.gray.opacity(0.4)
                                     : .gray)
                    .padding(.trailing, 2)
                    .frame(width: 36, height: 26,
                           alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index == 0)
            .accessibilityLabel(LK("上へ移動"))
            Button {
                movePlaylist(id: id, by: 1)
            } label: {
                Image(systemName: "chevron.down")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundColor(index == count - 1
                                     ? Color.gray.opacity(0.4)
                                     : .gray)
                    .padding(.trailing, 2)
                    .frame(width: 36, height: 26,
                           alignment: .trailing)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(index == count - 1)
            .accessibilityLabel(LK("下へ移動"))
        }
    }

    /// キャッシュ済み曲だけの自動プレイリストのID
    /// （サーバー上のプレイリストではないためbrowseIDは持たない。
    /// ショートカットのプレイリスト選択と共通）
    private static let cachedPlaylistID =
        MusicPlaylistEntity.offlineID

    /// 「いいねした曲」のプレイリスト行ID。取得データは
    /// 従来通り libraryShelves の棚として持ち、ライブラリ
    /// 表示だけプレイリスト一覧の行にする
    private static let likedPlaylistID =
        MusicCacheStore.likedBrowseID

    private var likedShelf: MusicShelf? {
        libraryShelves.first { isLikedShelf($0) }
    }

    /// キャッシュ済み曲を曲一覧の形にしたもの
    /// （新しい順。キャッシュの追加・削除で即座に変わる）
    private var cachedTracks: [MusicItem] {
        musicCache.items.map {
            MusicItem(id: $0.id, title: $0.title,
                      subtitle: $0.artist,
                      thumbnailURL: musicCache.displayThumbnailURL(for: $0),
                      videoID: $0.id, browseID: nil,
                      durationText: Format.duration(
                          $0.durationSeconds))
        }
    }

    /// プレイリスト（いいねした曲を含む）に属する
    /// キャッシュ済み曲だけを曲一覧の形にしたもの。
    /// オフラインで一覧を取得できない時の代替用
    private func cachedTracks(
        forPlaylistBrowseID browseID: String,
        fresh: Bool = false) -> [MusicItem] {
        // cachedItemsは呼ぶたびにキャッシュ全件の辞書を
        // 作り直す。body評価の繰り返し（ホーム／ライブラリ
        // の行ごと等）で何度も走らないよう、曲数が同じ間
        // 2秒だけ結果を使い回す。所属だけの変更は最大で
        // 2秒遅れて反映される（表示の正しさより再描画の
        // 軽さを優先する範囲）
        let library = state.library
        let now = Date()
        if !fresh,
           library.cachedTracksMemoItemCount
               == musicCache.items.count,
           let memoAt = library.cachedTracksMemoAt,
           now.timeIntervalSince(memoAt) < 2,
           let memo = library.cachedTracksMemo[browseID] {
            return memo
        }
        if library.cachedTracksMemoItemCount
               != musicCache.items.count
            || library.cachedTracksMemoAt.map({
                now.timeIntervalSince($0) >= 2
            }) ?? true {
            library.cachedTracksMemo = [:]
            library.cachedTracksMemoAt = now
            library.cachedTracksMemoItemCount =
                musicCache.items.count
        }
        let tracks = musicCache.cachedItems(
            forPlaylistID: browseID).map {
            MusicItem(id: $0.id, title: $0.title,
                      subtitle: $0.artist,
                      thumbnailURL: musicCache
                          .displayThumbnailURL(for: $0),
                      videoID: $0.id, browseID: nil,
                      durationText: Format.duration(
                          $0.durationSeconds))
        }
        library.cachedTracksMemo[browseID] = tracks
        return tracks
    }

    /// ライブラリのプレイリスト一覧に出す
    /// キャッシュ済み自動プレイリストの行
    /// プレイリスト行のシャッフル丸ボタン（共通ラベル）
    private var shuffleCircleLabel: some View {
        Image(systemName: "shuffle")
            .foregroundColor(YTColor.primaryText)
            .frame(width: 36, height: 36)
            .background(
                                    musicAmbientBackground
                                        && currentTrack != nil
                                        ? YTColor.musicOverlay(0.14)
                                        : YTColor.musicSurface(darkWhite: 0.18))
            .clipShape(Circle())
    }

    private func cachedPlaylistRow(index: Int,
                                   count: Int) -> some View {
        HStack(spacing: 12) {
            Button {
                guard !isEditingPlaylists else { return }
                openedList = MusicItem(
                    id: Self.cachedPlaylistID,
                    title: L("オフライン"),
                    subtitle: Lf("%@曲", "\(musicCache.items.count)"),
                    thumbnailURL: musicCache.items.first.flatMap {
                        musicCache.displayThumbnailURL(for: $0)
                    },
                    videoID: nil, browseID: nil)
                openedTracks = cachedTracks
                isLoadingList = false
            } label: {
                HStack(spacing: 12) {
                    playlistArtwork(
                        baseURL: musicCache.items.first.flatMap {
                            musicCache.displayThumbnailURL(
                                for: $0)
                        },
                        isPlayingSource: isPlayingFrom(
                            Self.cachedPlaylistID),
                        size: 256, dimension: 64,
                        cornerRadius: 8)
                        .overlay(alignment: .bottomTrailing) {
                            if isPlayingFrom(
                                Self.cachedPlaylistID) {
                                playingBarsBadge
                            } else {
                                Image(systemName:
                                      "arrow.down.circle.fill")
                                    .transition(.opacity)
                                    .font(.system(size: 16))
                                    .foregroundColor(YTColor.primaryText)
                                    .shadow(
                                        color: .black
                                            .opacity(0.6),
                                        radius: 2)
                                    .padding(4)
                            }
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: L("オフライン"))
                            .font(.callout.bold())
                            .foregroundColor(YTColor.primaryText)
                            .lineLimit(1)
                        Text(verbatim: Lf("%@曲", "\(musicCache.items.count)"))
                            .font(.footnote)
                            .foregroundColor(.gray)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            // 選択（編集）時はシャッフルの位置に丸チェック、
            // 上下シェブロンは編集時だけ出す。「オフライン」は
            // キャッシュ保存切替の対象外なので場所だけ空ける
            if isEditingPlaylists {
                Color.clear
                    .frame(width: 36, height: 36)
                    .padding(.trailing, -6)
                playlistVisibilityCheck(
                    id: Self.cachedPlaylistID)
                playlistMoveButtons(id: Self.cachedPlaylistID,
                                    index: index, count: count)
            } else {
                Button {
                    let songs = cachedTracks
                    guard !songs.isEmpty else { return }
                    playQueue(songs,
                              startAt: Int.random(
                                in: 0..<songs.count),
                              sourceBrowseID:
                                  Self.cachedPlaylistID,
                              shuffle: true)
                } label: {
                    shuffleCircleLabel
                }
                .buttonStyle(.plain)
                .accessibilityLabel(LK("シャッフル再生"))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
        .opacity(isEditingPlaylists
                 && manuallyHiddenPlaylistIDs
                     .contains(Self.cachedPlaylistID)
                 ? 0.5 : 1)
    }

    /// ライブラリのプレイリスト一覧に出す
    /// 「いいねした曲」の行。開くとプレイリスト詳細
    /// （曲一覧）になり、再生元は従来の棚と同じ
    /// FEmusic_liked_videos なのでキャッシュ保存元判定・
    /// キャッシュ保存有効／無効の指定もそのまま効く
    private func likedPlaylistRow(index: Int,
                                  count: Int) -> some View {
        // 棚が無い時はキャッシュ済みのいいね曲で
        // 件数・サムネイルを出す（ホームの代替と同じ）
        let shelfItems = likedShelf?.items ?? []
        let items = shelfItems.isEmpty
            ? cachedTracks(
                forPlaylistBrowseID: Self.likedPlaylistID)
            : shelfItems
        return HStack(spacing: 12) {
            Button {
                guard !isEditingPlaylists else { return }
                open(MusicItem(
                    id: Self.likedPlaylistID,
                    title: L("いいねした曲"),
                    subtitle: Lf("%@曲", "\(items.count)"),
                    thumbnailURL: items.first?.thumbnailURL,
                    videoID: nil,
                    browseID: Self.likedPlaylistID),
                     siblings: [])
            } label: {
                HStack(spacing: 12) {
                    playlistArtwork(
                        baseURL: items.first?.thumbnailURL,
                        isPlayingSource: isPlayingFrom(
                            Self.likedPlaylistID),
                        size: 256, dimension: 64,
                        cornerRadius: 8)
                        .overlay(alignment: .bottomTrailing) {
                            if isPlayingFrom(
                                Self.likedPlaylistID) {
                                playingBarsBadge
                            } else {
                                Image(systemName: "heart.fill")
                                    .transition(.opacity)
                                    .font(.system(size: 14))
                                    .foregroundColor(YTColor.primaryText)
                                    .shadow(
                                        color: .black
                                            .opacity(0.6),
                                        radius: 2)
                                    .padding(4)
                            }
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: L("いいねした曲"))
                            .font(.callout.bold())
                            .foregroundColor(YTColor.primaryText)
                            .lineLimit(1)
                        Text(verbatim: Lf("%@曲", "\(items.count)"))
                            .font(.footnote)
                            .foregroundColor(.gray)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if isEditingPlaylists {
                if musicCacheEnabled {
                    playlistCacheCheck(
                        browseID: Self.likedPlaylistID)
                }
                playlistVisibilityCheck(
                    id: Self.likedPlaylistID)
                playlistMoveButtons(id: Self.likedPlaylistID,
                                    index: index, count: count)
            } else {
                Button {
                    shufflePlayLiked()
                } label: {
                    shuffleCircleLabel
                }
                .buttonStyle(.plain)
                .accessibilityLabel(LK("シャッフル再生"))
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
        .opacity(isEditingPlaylists
                 && manuallyHiddenPlaylistIDs
                     .contains(Self.likedPlaylistID)
                 ? 0.5 : 1)
    }

    // ScrollView自体は常駐させ、中身だけ切り替える。
    // 空／一覧で別々のScrollViewにすると、プル更新の途中で
    // ビューが差し替わって更新タスクがキャンセルされ、
    // 取得が失敗して一覧が消える原因になる
    private var libraryView: some View {
        ScrollView {
            if isLoadingLibrary && myPlaylists.isEmpty
                && libraryShelves.isEmpty
                && musicCache.items.isEmpty {
                ProgressView().tint(YTColor.primaryText)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 200)
            } else if myPlaylists.isEmpty
                && libraryShelves.isEmpty
                && musicCache.items.isEmpty {
                Text(Settings.isLoggedIn
                     ? L("プレイリストがありません")
                     : L("ログインすると自分のプレイリストが表示されます"))
                    .font(.footnote).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 200)
            } else {
                LazyVStack(alignment: .leading, spacing: 26) {
                    // プレイリストを一番上に置く。キャッシュ済み
                    // 自動プレイリスト「オフライン」も同じ一覧に
                    // 入れて上下シェブロンで並び替えできる
                    // （ログイン不要で、キャッシュが1曲でも
                    // あれば出す。初期位置は先頭）
                    // 全件非表示でも「選択」から戻せるよう、
                    // 見出しは非表示分しか無くても出す
                    if !myPlaylists.isEmpty
                        || !musicCache.items.isEmpty
                        || !(likedShelf?.items.isEmpty ?? true) {
                        VStack(alignment: .leading, spacing: 0) {
                            HStack {
                                Text(verbatim: L("プレイリスト"))
                                    .font(.title3.bold())
                                Spacer()
                                Button {
                                    withAnimation(
                                        .easeInOut(duration: 0.2)) {
                                        isEditingPlaylists.toggle()
                                    }
                                } label: {
                                    Text(verbatim: L(isEditingPlaylists
                                         ? "完了" : "選択"))
                                        .font(.subheadline.bold())
                                        .foregroundColor(
                                            isEditingPlaylists
                                            ? .white : .gray)
                                        .padding(.horizontal, 14)
                                        .padding(.vertical, 6)
                                        .background(
                                            Capsule().fill(
                                                isEditingPlaylists
                                                ? Color.blue
                                                : YTColor.musicOverlay(0.12)))
                                        .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                            }
                            .padding(.horizontal, 14)
                            .padding(.bottom, 6)
                            // 行ごとにorderedMyPlaylistsを
                            // ソートし直して線形検索しない。
                            // 編集時の件数も行ごとに
                            // 数え直さない
                            let ordered = orderedMyPlaylists
                            let playlistIDs = libraryPlaylistIDs(
                                includeHidden: isEditingPlaylists,
                                ordered: ordered)
                            let playlistByID = Dictionary(
                                ordered.map { ($0.id, $0) },
                                uniquingKeysWith: { first, _ in
                                    first
                                })
                            let editingCount = isEditingPlaylists
                                ? libraryPlaylistIDs(
                                    includeHidden: true,
                                    ordered: ordered).count
                                : playlistIDs.count
                            ForEach(Array(playlistIDs.enumerated()),
                                    id: \.element) { index, playlistID in
                                if playlistID == Self.cachedPlaylistID {
                                    cachedPlaylistRow(
                                        index: index,
                                        count: playlistIDs.count)
                                } else if playlistID
                                    == Self.likedPlaylistID {
                                    likedPlaylistRow(
                                        index: index,
                                        count: playlistIDs.count)
                                } else if let playlist =
                                    playlistByID[playlistID] {
                                HStack(spacing: 12) {
                                    Button {
                                        guard !isEditingPlaylists
                                        else { return }
                                        open(MusicItem(
                                            id: "VL\(playlist.id)",
                                            title: playlist.title,
                                            subtitle: playlist.videoCountText ?? "",
                                            thumbnailURL: playlist.thumbnailURL,
                                            videoID: nil,
                                            browseID: "VL\(playlist.id)"),
                                             siblings: [])
                                    } label: {
                                        HStack(spacing: 12) {
                                            playlistArtwork(
                                                baseURL: playlist
                                                    .thumbnailURL,
                                                isPlayingSource:
                                                    isPlayingFrom(
                                                        playlist.id),
                                                size: 256,
                                                dimension: 64,
                                                cornerRadius: 8)
                                                .overlay(
                                                    alignment:
                                                        .bottomTrailing) {
                                                    if isPlayingFrom(
                                                        playlist.id) {
                                                        playingBarsBadge
                                                    }
                                                }
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(playlist.title)
                                                    .font(.callout.bold())
                                                    .foregroundColor(YTColor.primaryText)
                                                    .lineLimit(1)
                                                if let count = playlist.videoCountText {
                                                    Text(count)
                                                        .font(.footnote)
                                                        .foregroundColor(.gray)
                                                }
                                            }
                                            Spacer()
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    if isEditingPlaylists {
                                        if musicCacheEnabled {
                                            playlistCacheCheck(
                                                browseID: playlist.id)
                                        }
                                        playlistVisibilityCheck(
                                            id: playlist.id)
                                        playlistMoveButtons(
                                            id: playlist.id,
                                            index: index,
                                            count: editingCount)
                                    } else {
                                        Button {
                                            shufflePlayPlaylist(
                                                playlist)
                                        } label: {
                                            shuffleCircleLabel
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(
                                            LK("シャッフル再生"))
                                    }
                                }
                                .padding(.leading, 14)
                                .padding(.trailing, 6)
                                .padding(.vertical, 10)
                                .opacity(isEditingPlaylists
                                         && manuallyHiddenPlaylistIDs
                                             .contains(playlist.id)
                                         ? 0.5 : 1)
                                }
                            }
                        }
                    }
                }
                .padding(.vertical, 14)
                .padding(.bottom, contentBottomPadding(
                    currentTrack == nil ? 8 : 80))
                // 状態通知経由の再評価ではwithAnimationが
                // 伝わらないため、選択モード切替を明示する
                .animation(.easeInOut(duration: 0.2),
                           value: isEditingPlaylists)
                .animation(.easeInOut(duration: 0.2),
                           value: playlistOrder)
                .animation(.easeInOut(duration: 0.2),
                           value: manuallyHiddenPlaylistIDs)
            }
        }
        .refreshable {
            // プル更新のタスクは表示の再構成でキャンセル
            // され得るため、取得自体は切り離して完走させる
            await Task { await loadLibrary(forceRefresh: true) }
                .value
        }
    }

    // MARK: - プレイリスト／アルバム詳細

    /// 横画面の左欄は1つの一覧で、選択中の行だけが
    /// その場で詳細ヘッダーに展開する。行のIDが
    /// 現在の詳細を指すか（オフライン／いいね／
    /// VL付きbrowseIDの表記ゆれを吸収）
    private func isCurrentCompactID(
        _ id: String, current: MusicItem) -> Bool {
        id == current.id
            || "VL" + id == current.browseID
            || (id == Self.likedPlaylistID
                && current.browseID
                    == MusicCacheStore.likedBrowseID)
            || (id == Self.cachedPlaylistID
                && current.id == Self.cachedPlaylistID)
    }

    /// アートワーク遷移のID。行側（左欄のID）と
    /// ヘッダー側（詳細のID）で同じ形に揃える
    private func playlistMorphID(for list: MusicItem) -> String {
        if list.id == Self.cachedPlaylistID {
            return "art-" + Self.cachedPlaylistID
        }
        if list.browseID == MusicCacheStore.likedBrowseID {
            return "art-" + Self.likedPlaylistID
        }
        let raw = list.browseID.map {
            $0.hasPrefix("VL") ? String($0.dropFirst(2)) : $0
        } ?? list.id
        return "art-" + raw
    }

    /// オフライン／いいねのアイコン。ライブラリの行と
    /// 同じく、先頭曲のアートワーク＋右下に小さい記号
    /// （再生元なら再生中バー）。左欄の行（48pt）と
    /// 展開ヘッダー（110pt）で共用し、そのまま遷移させる
    @ViewBuilder
    private func specialPlaylistArtwork(
        id: String, dimension: CGFloat,
        cornerRadius: CGFloat,
        showsPlayingBadge: Bool = true,
        symbolHiddenWhenPlaying: Bool = false)
        -> some View {
        let thumbnailURL: URL? = id == Self.cachedPlaylistID
            ? musicCache.items.first.flatMap {
                musicCache.displayThumbnailURL(for: $0)
            }
            : (likedShelf?.items.first?.thumbnailURL
               ?? cachedTracks(
                   forPlaylistBrowseID: Self.likedPlaylistID)
                   .first?.thumbnailURL)
        playlistArtwork(
            baseURL: thumbnailURL,
            isPlayingSource: isPlayingFrom(id),
            size: 544, dimension: dimension,
            cornerRadius: cornerRadius)
            .overlay(alignment: .bottomTrailing) {
                if isPlayingFrom(id), showsPlayingBadge {
                    playingBarsBadge
                } else if !isPlayingFrom(id)
                    || !symbolHiddenWhenPlaying {
                    Image(systemName:
                          id == Self.cachedPlaylistID
                          ? "arrow.down.circle.fill"
                          : "heart.fill")
                        .transition(.opacity)
                        .font(.system(
                            size: dimension * 0.25))
                        .foregroundColor(
                            YTColor.primaryText)
                        .shadow(color: .black.opacity(0.6),
                                radius: 2)
                        .padding(dimension * 0.0625)
                }
            }
    }

    /// 横画面左欄の1行。選択中かどうかで同じビューの
    /// アートワーク寸法だけを48⇄110ptに変えるため、
    /// 小から大へそのまま滑らかに伸縮する
    /// （matchedGeometryはスクロール内では座標がずれて
    /// 跳ねて見えたため使わない）
    @ViewBuilder
    private func landscapePlaylistRow(
        id: String, expanded: Bool, list: MusicItem,
        tracks: [MusicItem], isCachedList: Bool,
        showsOfflineCount: Bool,
        listSourceBrowseID: String?,
        removablePlaylistID: String?) -> some View {
        let playlist = visibleMyPlaylists.first { $0.id == id }
        let title = id == Self.cachedPlaylistID
            ? L("オフライン")
            : id == Self.likedPlaylistID
            ? L("いいねした曲") : playlist?.title ?? ""
        let dimension: CGFloat = expanded ? 110 : 48
        HStack(alignment: expanded ? .top : .center,
               spacing: expanded ? 14 : 10) {
            Group {
                if let playlist {
                    CachedImage(
                        url: artwork(playlist.thumbnailURL,
                                     size: 544),
                        maxPixelSize: 544,
                        cropsBlackBars: cropsBlackBars(
                            videoID: nil,
                            url: playlist.thumbnailURL))
                        .id(cropsBlackBars(
                            videoID: nil,
                            url: playlist.thumbnailURL))
                        .frame(width: dimension,
                               height: dimension)
                        .background(YTColor.musicSurface(
                            darkWhite: 0.15))
                        .cornerRadius(expanded ? 8 : 7)
                        .clipped()
                } else {
                    specialPlaylistArtwork(
                        id: id, dimension: dimension,
                        cornerRadius: expanded ? 8 : 7,
                        showsPlayingBadge: false,
                        // 未選択は外側のイコライザーが
                        // 記号と置き換わり、選択中は
                        // 記号に戻る
                        symbolHiddenWhenPlaying: !expanded)
                }
            }
            // 未選択はアートワークも名前も薄くし、
            // 選択中（展開行）との差を出す
            .opacity(expanded ? 1 : 0.55)
            // イコライザーは未選択かつ再生元の行だけ。
            // 選択中は右欄の曲側に出るため重ねない
            .overlay(alignment: .bottomTrailing) {
                if !expanded, isPlayingFrom(id) {
                    playingBarsBadge
                }
            }
            .onTapGesture {
                guard !expanded else { return }
                openCompactPlaylist(id: id,
                                    playlist: playlist)
            }
            if expanded {
                headerDetails(
                    list, tracks: tracks,
                    isCachedList: isCachedList,
                    showsOfflineCount: showsOfflineCount,
                    listSourceBrowseID: listSourceBrowseID,
                    removablePlaylistID: removablePlaylistID)
                    .transition(.opacity)
            } else {
                Button {
                    openCompactPlaylist(id: id,
                                        playlist: playlist)
                } label: {
                    HStack(spacing: 0) {
                        Text(title)
                            .font(.callout)
                            .foregroundColor(
                                YTColor.primaryText
                                    .opacity(0.55))
                            .lineLimit(1)
                            .frame(maxWidth: 274,
                                   alignment: .leading)
                        Spacer()
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .transition(.opacity)
            }
        }
        // padding込みで360pt（listHeaderと同じ総幅）。
        // frame 360の後にpaddingを足すと388ptになり、
        // 自分のプレイリスト詳細だけ右欄が狭くなる
        .frame(width: 332, alignment: .leading)
        .padding(.horizontal, 14)
    }

    /// 左欄の行を押した時の詳細切替（伸縮アニメーション付き）
    private func openCompactPlaylist(
        id: String, playlist: PlaylistItem?) {
        withAnimation(.smooth(duration: 0.35)) {
            if id == Self.cachedPlaylistID {
                openedList = MusicItem(
                    id: Self.cachedPlaylistID,
                    title: L("オフライン"),
                    subtitle: Lf(
                        "%@曲", "\(musicCache.items.count)"),
                    thumbnailURL: musicCache.items.first
                        .flatMap {
                            musicCache.displayThumbnailURL(
                                for: $0)
                        },
                    videoID: nil, browseID: nil)
                openedTracks = cachedTracks
                isLoadingList = false
            } else if id == Self.likedPlaylistID {
                open(MusicItem(
                    id: MusicCacheStore.likedBrowseID,
                    title: L("いいねした曲"),
                    subtitle: "", thumbnailURL: nil,
                    videoID: nil,
                    browseID: MusicCacheStore.likedBrowseID),
                     siblings: [])
            } else if let playlist {
                open(MusicItem(
                    id: playlist.id, title: playlist.title,
                    subtitle: playlist.videoCountText ?? "",
                    thumbnailURL: playlist.thumbnailURL,
                    videoID: nil,
                    browseID: "VL" + playlist.id),
                     siblings: [])
            }
        }
    }

    @ViewBuilder
    private func compactPlaylistRow(
        id: String, current: MusicItem) -> some View {
        let playlist = visibleMyPlaylists.first { $0.id == id }
        let title = id == Self.cachedPlaylistID
            ? L("オフライン")
            : id == Self.likedPlaylistID
            ? L("いいねした曲") : playlist?.title ?? ""
        Button {
            withAnimation(.smooth(duration: 0.35)) {
                if id == Self.cachedPlaylistID {
                    openedList = MusicItem(
                        id: Self.cachedPlaylistID,
                        title: L("オフライン"),
                        subtitle: Lf(
                            "%@曲", "\(musicCache.items.count)"),
                        thumbnailURL: musicCache.items.first
                            .flatMap {
                                musicCache.displayThumbnailURL(
                                    for: $0)
                            },
                        videoID: nil, browseID: nil)
                    openedTracks = cachedTracks
                    isLoadingList = false
                } else if id == Self.likedPlaylistID {
                    open(MusicItem(
                        id: MusicCacheStore.likedBrowseID,
                        title: L("いいねした曲"),
                        subtitle: "", thumbnailURL: nil,
                        videoID: nil,
                        browseID: MusicCacheStore.likedBrowseID),
                         siblings: [])
                } else if let playlist {
                    open(MusicItem(
                        id: playlist.id, title: playlist.title,
                        subtitle: playlist.videoCountText ?? "",
                        thumbnailURL: playlist.thumbnailURL,
                        videoID: nil,
                        browseID: "VL" + playlist.id),
                         siblings: [])
                }
            }
        } label: {
            HStack(spacing: 10) {
                if let playlist {
                    // ヘッダーと同じURL・サイズで取得し、
                    // 遷移中に画像を読み直さない
                    CachedImage(
                        url: artwork(playlist.thumbnailURL,
                                     size: 544),
                        maxPixelSize: 544,
                        cropsBlackBars: cropsBlackBars(
                            videoID: nil,
                            url: playlist.thumbnailURL))
                        .id(cropsBlackBars(
                            videoID: nil,
                            url: playlist.thumbnailURL))
                        .frame(width: 48, height: 48)
                        .background(YTColor.musicSurface(
                            darkWhite: 0.15))
                        .cornerRadius(7)
                        .clipped()
                        .matchedGeometryEffect(
                            id: "art-" + id, in: playlistMorph,
                            anchor: .topLeading)
                        .opacity(0.55)
                        .overlay(alignment: .bottomTrailing) {
                            if isPlayingFrom(id) {
                                playingBarsBadge
                            }
                        }
                } else {
                    // オフライン／いいねはライブラリと同じ
                    // アートワーク＋右下記号で、ヘッダー側と
                    // そのまま遷移させる
                    specialPlaylistArtwork(
                        id: id, dimension: 48,
                        cornerRadius: 7,
                        showsPlayingBadge: false,
                        symbolHiddenWhenPlaying: true)
                        .matchedGeometryEffect(
                            id: "art-" + id, in: playlistMorph,
                            anchor: .topLeading)
                        .opacity(0.55)
                        .overlay(alignment: .bottomTrailing) {
                            if isPlayingFrom(id) {
                                playingBarsBadge
                            }
                        }
                }
                Text(title)
                    .font(.callout)
                    .foregroundColor(
                        YTColor.primaryText.opacity(0.55))
                    .lineLimit(1)
                    // 欄幅332−アイコン48−間隔10＝274ptを
                    // 上限に省略する。幅は固定上限なので
                    // 伸縮アニメーション中に狭まって
                    // 一時的に…になることはない
                    .frame(maxWidth: 274, alignment: .leading)
                    .transition(.opacity)
                Spacer()
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: 332, alignment: .leading)
        .padding(.leading, 14)
    }

    /// 詳細ヘッダーの右側（名前・曲数・再生／シャッフル・
    /// メニュー）。縦画面ヘッダーと横画面左欄の展開行で共用
    @ViewBuilder
    private func headerDetails(
        _ list: MusicItem, tracks: [MusicItem],
        isCachedList: Bool, showsOfflineCount: Bool,
        listSourceBrowseID: String?,
        removablePlaylistID: String?) -> some View {
        HStack(alignment: .top, spacing: 0) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(list.title)
                        .font(.headline)
                        .fixedSize(horizontal: false,
                                   vertical: true)
                        .foregroundColor(YTColor.primaryText)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                    if isCachedList || showsOfflineCount
                        || !list.subtitle.isEmpty {
                        Text(isCachedList || showsOfflineCount
                             ? Lf("%@曲", "\(tracks.count)") : list.subtitle)
                            .font(.caption).foregroundColor(.gray)
                            .lineLimit(2)
                    }
                    if !tracks.isEmpty {
                        HStack(spacing: 10) {
                            Button {
                                guard !state.nav.detailTapSuppressor
                                    .shouldSuppressTap
                                else { return }
                                playQueue(tracks, startAt: 0,
                                          sourceBrowseID: listSourceBrowseID)
                            } label: {
                                Label(L("再生"), systemImage: "play.fill")
                                    .font(.subheadline.bold())
                                    .fixedSize(horizontal: true,
                                               vertical: false)
                                    .foregroundColor(YTColor.background)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(YTColor.primaryText)
                                    .cornerRadius(18)
                            }
                            Button {
                                guard !state.nav.detailTapSuppressor
                                    .shouldSuppressTap
                                else { return }
                                playQueue(tracks,
                                          startAt: Int.random(
                                            in: 0..<tracks.count),
                                          sourceBrowseID: listSourceBrowseID,
                                          shuffle: true)
                            } label: {
                                Image(systemName: "shuffle")
                                    .foregroundColor(YTColor.primaryText)
                                    .frame(width: 36, height: 36)
                                    .background(
                                    musicAmbientBackground
                                        && currentTrack != nil
                                        ? YTColor.musicOverlay(0.14)
                                        : YTColor.musicSurface(darkWhite: 0.18))
                                    .clipShape(Circle())
                            }
                            .accessibilityLabel(L("シャッフル再生"))
                        }
                    }
                }
                .transition(verticalSizeClass == .compact
                            ? .opacity : .identity)
                Spacer()
                // プレイリスト単位のメニュー。曲ごとの
                // 「…」と同じ列（右端36pt）に揃える
                Menu {
                    if let browseID = list.browseID,
                       browseID.hasPrefix("VL"),
                       let url = URL(string:
                           "https://music.youtube.com/playlist?list="
                           + String(browseID.dropFirst(2))) {
                        ShareLink(item: url) {
                            Label(L("共有"),
                                  systemImage:
                                      "square.and.arrow.up")
                        }
                    }
                    if !tracks.isEmpty {
                        Button {
                            for track in tracks {
                                addToQueue(track)
                            }
                        } label: {
                            Label(L("全曲をキューに追加"),
                                  systemImage: "text.append")
                        }
                    }
                    // 自分のプレイリスト以外は、リンク追加
                    // なしでその場でコピーできる
                    if removablePlaylistID == nil,
                       Settings.isLoggedIn,
                       let browseID = list.browseID,
                       browseID.hasPrefix("VL"),
                       !tracks.isEmpty {
                        Button {
                            copyCurrentPlaylist(
                                title: list.title,
                                tracks: tracks)
                        } label: {
                            Label(L("自分のものにコピー"),
                                  systemImage: "doc.on.doc")
                        }
                    }
                    if let removablePlaylistID {
                        Divider()
                        Button(L("説明文を編集")) {
                            playlistEditID = removablePlaylistID
                            playlistDescription =
                                currentPlaylistDescription ?? ""
                            showPlaylistDescription = true
                        }
                        Button(L("名前を変更")) {
                            playlistEditID = removablePlaylistID
                            playlistRenameTitle = list.title
                            showPlaylistRename = true
                        }
                        Menu(L("公開範囲")) {
                            Button {
                                setPlaylistPrivacy(
                                    removablePlaylistID, "PUBLIC")
                            } label: {
                                if currentPlaylistPrivacy == "PUBLIC" {
                                    Label(L("公開"),
                                          systemImage: "checkmark")
                                } else {
                                    Text(L("公開"))
                                }
                            }
                            Button {
                                setPlaylistPrivacy(
                                    removablePlaylistID, "UNLISTED")
                            } label: {
                                if currentPlaylistPrivacy == "UNLISTED" {
                                    Label(L("限定公開"),
                                          systemImage: "checkmark")
                                } else {
                                    Text(L("限定公開"))
                                }
                            }
                            Button {
                                setPlaylistPrivacy(
                                    removablePlaylistID, "PRIVATE")
                            } label: {
                                if currentPlaylistPrivacy == "PRIVATE" {
                                    Label(L("非公開"),
                                          systemImage: "checkmark")
                                } else {
                                    Text(L("非公開"))
                                }
                            }
                        }
                        Button(L("再生リストを削除"),
                               role: .destructive) {
                            playlistEditID = removablePlaylistID
                            showPlaylistDelete = true
                        }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundColor(YTColor.primaryText)
                        .frame(width: 36,
                               height: verticalSizeClass == .compact
                               ? 22 : 44)
                        .padding(.trailing,
                                 verticalSizeClass == .compact
                                 ? 14 : 0)
                        .contentShape(Rectangle())
                }
        }
    }

    /// プレイリスト詳細ヘッダー。縦画面は単独、
    /// 横画面は左欄一覧の選択行としてその場に展開する
    @ViewBuilder
    private func listHeader(
        _ list: MusicItem, tracks: [MusicItem],
        isCachedList: Bool, showsOfflineCount: Bool,
        listSourceBrowseID: String?,
        removablePlaylistID: String?) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Group {
                if verticalSizeClass == .compact,
                   isCachedList
                    || list.browseID
                        == MusicCacheStore.likedBrowseID {
                    // 横画面はライブラリと同じアートワーク＋
                    // 右下記号で、左欄の行とそのまま
                    // 遷移させる（縦画面は従来通り画像）
                    specialPlaylistArtwork(
                        id: isCachedList
                            ? Self.cachedPlaylistID
                            : Self.likedPlaylistID,
                        dimension: 110, cornerRadius: 8)
                } else {
                    CachedImage(url: artwork(
                                    isCachedList
                                        ? tracks.first?
                                            .thumbnailURL
                                        : list.thumbnailURL,
                                    size: 544),
                                maxPixelSize: 544,
                                cropsBlackBars:
                                    cropsBlackBars(
                                        videoID: isCachedList
                                            ? tracks.first?
                                                .videoID
                                            : nil,
                                        url: list
                                            .thumbnailURL))
                        .id(cropsBlackBars(
                            videoID: isCachedList
                                ? tracks.first?.videoID
                                : nil,
                            url: list.thumbnailURL))
                        .frame(width: 110, height: 110)
                        .background(YTColor.musicSurface(
                            darkWhite: 0.15))
                        .cornerRadius(8)
                        .clipped()
                }
            }
            .matchedGeometryEffect(
                id: playlistMorphID(for: list),
                in: playlistMorph, anchor: .topLeading)
            headerDetails(
                list, tracks: tracks,
                isCachedList: isCachedList,
                showsOfflineCount: showsOfflineCount,
                listSourceBrowseID: listSourceBrowseID,
                removablePlaylistID: removablePlaylistID)
            .transition(verticalSizeClass == .compact
                        ? .opacity : .identity)
        }
        .padding(.horizontal, 14)
        .padding(.vertical,
                 verticalSizeClass == .compact ? 0 : 14)
        .frame(width: verticalSizeClass == .compact
               ? 360 : nil,
               alignment: .topLeading)
    }

    private func listView(_ list: MusicItem) -> some View {
        // キャッシュ済み自動プレイリストは開いた時点の
        // 一覧ではなく今のキャッシュ内容をそのまま出す
        // （曲行「…」で削除したら一覧からも消える）
        let isCachedList = list.id == Self.cachedPlaylistID
        // オンラインで開いた詳細の途中でオフラインに
        // なっても未キャッシュ曲が残らないよう、表示側
        // だけキャッシュ済みに絞る。openedTracks自体は
        // 保持するので、オンライン復帰で通信なしに
        // 全曲表示へ戻る。開き直し時の応答キャッシュ
        // 命中（全曲返る）もここで吸収できる
        let tracks = isCachedList
            ? cachedTracks
            : musicCache.isOffline
                ? openedTracks.filter {
                    $0.videoID.map { musicCache.isCached($0) }
                        ?? false
                }
                : openedTracks
        // オフライン中はサーバー由来の副題（全曲数）と
        // 絞り込み後の表示曲数が食い違うため、副題は
        // 表示曲数に差し替える
        let showsOfflineCount = !isCachedList
            && musicCache.isOffline
        // オフライン詳細はbrowseIDを持たないため、
        // 再生元判定には自動プレイリストのIDを使う
        let listSourceBrowseID = isCachedList
            ? Self.cachedPlaylistID : list.browseID
        // 「このプレイリストから削除」は自分のプレイリスト
        // 詳細の中だけに出す（アルバム／アーティスト／
        // いいねした曲／オフライン／他人のプレイリストでは
        // 出さない）
        let removablePlaylistID: String? = {
            guard let browseID = list.browseID,
                  browseID.hasPrefix("VL") else { return nil }
            let playlistID = String(browseID.dropFirst(2))
            return myPlaylists.contains { $0.id == playlistID }
                ? playlistID : nil
        }()
        // 横画面左欄の一覧（ライブラリ順・非表示除外）
        let compactIDs = verticalSizeClass == .compact
            ? libraryPlaylistIDs(includeHidden: false) : []
        let currentRowID = compactIDs.first {
            isCurrentCompactID($0, current: list)
        }
        return (verticalSizeClass == .compact
                ? AnyLayout(HStackLayout(spacing: 0))
                : AnyLayout(VStackLayout(spacing: 0))) {
          ScrollView {
           VStack(alignment: .leading,
                  spacing: verticalSizeClass == .compact
                      ? 6 : 8) {
            if verticalSizeClass == .compact {
                // 左欄は1つの一覧。選択中の行だけが
                // その場でヘッダーに展開し、前の行は
                // その場でcompact行に戻る。スクロール
                // 位置は押した行の場所のまま
                if let currentRowID {
                    ForEach(compactIDs, id: \.self) { id in
                        landscapePlaylistRow(
                            id: id,
                            expanded: id == currentRowID,
                            list: list, tracks: tracks,
                            isCachedList: isCachedList,
                            showsOfflineCount:
                                showsOfflineCount,
                            listSourceBrowseID:
                                listSourceBrowseID,
                            removablePlaylistID:
                                removablePlaylistID)
                    }
                } else {
                    // 一覧に無い詳細（アルバム・他人の
                    // プレイリスト等）はヘッダーの後ろに
                    // 全行を並べる
                    listHeader(
                        list, tracks: tracks,
                        isCachedList: isCachedList,
                        showsOfflineCount: showsOfflineCount,
                        listSourceBrowseID: listSourceBrowseID,
                        removablePlaylistID:
                            removablePlaylistID)
                    ForEach(compactIDs, id: \.self) { id in
                        compactPlaylistRow(
                            id: id, current: list)
                    }
                }
            } else {
                listHeader(
                    list, tracks: tracks,
                    isCachedList: isCachedList,
                    showsOfflineCount: showsOfflineCount,
                    listSourceBrowseID: listSourceBrowseID,
                    removablePlaylistID: removablePlaylistID)
            }
           }
           // 横画面は上に15pt余白を置き、
           // 右欄と揃える
           .padding(.top, verticalSizeClass == .compact
                    ? 15 : 0)
           // 末尾余白は横画面の左欄スクロール用。
           // 縦画面に付けるとヘッダーの下に空白が残る
           .padding(.bottom, verticalSizeClass == .compact
                    ? contentBottomPadding(72) : 0)
          }
          .scrollDisabled(verticalSizeClass != .compact)
          // 縦画面は中身の高さちょうど（最低138pt）。
          // ScrollViewはそのままだと縦に伸びて曲一覧と
          // 高さを分け合い、ヘッダーの下に大きな空白が
          // できる。長いタイトルで中身が伸びた分は
          // ヘッダー自体が高くなり、再生ボタン等は切れない
          .fixedSize(horizontal: false,
                     vertical: verticalSizeClass != .compact)
          .frame(minHeight: verticalSizeClass == .compact
                 ? nil : 138)
          .animation(.spring(response: 0.4,
                             dampingFraction: 0.92),
                     value: list.id)
            .alert(L("名前を変更"),
                   isPresented: $showPlaylistRename) {
                TextField(L("新しい再生リスト名"),
                          text: $playlistRenameTitle)
                Button(L("キャンセル"), role: .cancel) {}
                Button(L("保存")) {
                    if let playlistEditID {
                        renamePlaylist(playlistEditID)
                    }
                }
            }
            .alert(L("説明文を編集"),
                   isPresented: $showPlaylistDescription) {
                TextField(L("説明文"),
                          text: $playlistDescription)
                Button(L("キャンセル"), role: .cancel) {}
                Button(L("保存")) {
                    if let playlistEditID {
                        savePlaylistDescription(playlistEditID)
                    }
                }
            }
            .confirmationDialog(
                L("再生リストを削除しますか？"),
                isPresented: $showPlaylistDelete,
                titleVisibility: .visible) {
                Button(L("削除"), role: .destructive) {
                    if let playlistEditID {
                        deletePlaylist(playlistEditID)
                    }
                }
                Button(L("キャンセル"), role: .cancel) {}
            }
            .task(id: removablePlaylistID) {
                currentPlaylistPrivacy = nil
                currentPlaylistDescription = nil
                guard let removablePlaylistID else { return }
                let metadata = await dataAPI
                    .playlistMetadata(id: removablePlaylistID)
                // 切り替え済みなら前の結果で上書きしない
                guard !Task.isCancelled else { return }
                currentPlaylistPrivacy = metadata?.privacy
                currentPlaylistDescription =
                    metadata?.description
            }

            if isLoadingList {
                Spacer()
                YTDelayedProgressView()
                Spacer()
            } else if tracks.isEmpty {
                Spacer()
                // オフラインで0曲なのは取得失敗ではなく
                // キャッシュ済みが無いためなので、文面を分ける
                Text(isCachedList || showsOfflineCount
                     ? L("キャッシュ済みの曲がありません")
                     : L("曲を取得できませんでした"))
                    .font(.footnote).foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // 同じ曲が複数入っている一覧では
                        // id（動画ID）が重なるため、位置で
                        // 識別してタップ位置も渡す
                        ForEach(Array(tracks.enumerated()),
                                id: \.offset) { index, item in
                            trackRow(item, siblings: tracks,
                                     index: index,
                                     playlistID: removablePlaylistID,
                                     sourceBrowseID: listSourceBrowseID,
                                     inDetail: true)
                        }
                    }
                    // ヘッダーと並ぶVStack内のScrollViewのため
                    // 探すタブと同じ敷き方（searchScrollBottomExtra
                    // のコメント参照）。従来型ではバーの後ろまで
                    // 伸ばし、その分を末尾余白に足す。浮遊型では
                    // 加算0・無視なしでsafeAreaInsetのまま。
                    // 再生バー（高さ56＋タブバー上の隙間8）より
                    // 大きく取り、最下層の曲がバーに重ならない
                    // ようにする。ミニの有無でスクロール限度が
                    // 変わらないよう常に同じ余白にし、余裕を
                    // 持たせて144にする
                    // 横画面は左欄とアートワーク上端を
                    // 揃える。曲行の内側余白7ptがある
                    // ため、ここは8ptで合計15pt
                    .padding(.top, verticalSizeClass
                             == .compact ? 8 : 0)
                    .padding(.bottom, contentBottomPadding(144)
                        + searchScrollBottomExtra)
                    // 横ドラッグ時に縦スクロールと曲タップを
                    // 止める方向ロックを実物へ当てる
                    .background(
                        MusicDetailScrollLockConfigurator())
                }
                .ignoresSafeArea(.container,
                                 edges: useFloatingTabBar
                                     ? [] : .bottom)
            }
        }
    }

    private func trackRow(_ item: MusicItem,
                          siblings: [MusicItem],
                          index: Int? = nil,
                          playlistID: String? = nil,
                          sourceBrowseID: String? = nil,
                          inDetail: Bool = false)
        -> some View {
        let isCurrent = item.videoID != nil
            && session.currentVideo?.id == item.videoID
            && currentTrack != nil
        return HStack(spacing: 0) {
          Button {
            // 詳細で横スライドした直後の発火はタップとして
            // 扱わない（方向ロックだけではキャンセルされず
            // 再生されてしまうため）
            guard !inDetail
                    || !state.nav.detailTapSuppressor.shouldSuppressTap
            else { return }
            open(item, siblings: siblings, index: index,
                 sourceBrowseID: sourceBrowseID)
          } label: {
            HStack(spacing: 12) {
                Group {
                    if item.videoID == nil {
                        // 検索結果のプレイリスト行も
                        // 再生中の曲に追従させる
                        playlistArtwork(
                            baseURL: item.thumbnailURL,
                            isPlayingSource: item.browseID
                                .map { isPlayingFrom($0) }
                                ?? false,
                            size: 256, dimension: 52,
                            cornerRadius: 6)
                    } else {
                        CachedImage(
                            url: artwork(item.thumbnailURL,
                                         size: 256),
                            maxPixelSize: 256,
                            cropsBlackBars: cropsBlackBars(
                                videoID: item.videoID,
                                url: item.thumbnailURL))
                            .id(cropsBlackBars(
                                videoID: item.videoID,
                                url: item.thumbnailURL))
                            .frame(width: 52, height: 52)
                            .background(YTColor.musicSurface(darkWhite: 0.15))
                            .cornerRadius(6)
                            .clipped()
                    }
                }
                    .overlay(alignment: .bottomTrailing) {
                        if isCurrent {
                            EqualizerBarsView(
                                playing: player.isPlaying)
                                .padding(4)
                                .background(
                                    Color.black.opacity(0.45))
                                .clipShape(RoundedRectangle(
                                    cornerRadius: 5))
                                .padding(3)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline)
                        .foregroundColor(isCurrent ? YTColor.red : YTColor.primaryText)
                        .lineLimit(1)
                    if !item.subtitle.isEmpty {
                        Text(item.subtitle)
                            .font(.caption).foregroundColor(.gray)
                            .lineLimit(1)
                    }
                }
                Spacer()
                if let duration = item.durationText {
                    Text(duration).font(.caption).foregroundColor(.gray)
                }
                if let videoID = item.videoID,
                   musicCache.isCached(videoID) {
                    // プレイリスト曲キャッシュ済みの目印。
                    // 右端の「…」のすぐ横に小さく出す
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.gray)
                        .padding(.leading, -6)
                        .accessibilityLabel(LK("キャッシュ済み"))
                }
            }
            .padding(.leading, 14)
            .padding(.vertical, 7)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if item.videoID != nil {
            trackMenu(item, playlistID: playlistID)
        } else {
            Color.clear.frame(width: 14)
        }
        }
    }

    /// 曲ごとにアートワークの黒帯を残すか切り替える。
    /// 表示中なら比率を覚え直し、ロック画面・
    /// ウィジェット側は次回更新で追従する
    private func toggleKeepBlackBars(_ videoID: String) {
        let keeps = !keepBlackBarIDs.contains(videoID)
        ArtworkBlackBars.setKeeps(keeps, videoID: videoID)
        if keeps {
            keepBlackBarIDs.insert(videoID)
        } else {
            keepBlackBarIDs.remove(videoID)
        }
        // 保存済みアートワークも設定通りの形へ上書き
        musicCache.rewriteArtwork(videoID: videoID)
        artworkAspects[videoID] = nil
        if let track = currentTrack, track.id == videoID {
            Task { await loadArtworkPalette(track) }
        }
        showToast(keeps
            ? L("この曲は黒帯を残します")
            : L("この曲は黒帯を切り抜きます"))
    }

    private func trackMenu(_ item: MusicItem,
                           playlistID: String? = nil) -> some View {
        Menu {
            Button {
                playNextInQueue(item)
            } label: {
                Label(L("次に再生"), systemImage: "text.line.first.and.arrowtriangle.forward")
            }
            Button {
                addToQueue(item)
            } label: {
                Label(L("キューに追加"), systemImage: "text.append")
            }
            Button {
                saveToWatchLater(item)
            } label: {
                Label(L("後で見るに保存"), systemImage: "clock")
            }
            Button {
                saveTarget = item.asVideoItem
            } label: {
                Label(L("再生リストに保存"),
                      systemImage: "list.bullet.rectangle")
            }
            if let playlistID {
                Button(role: .destructive) {
                    removeFromPlaylist(item,
                                       playlistID: playlistID)
                } label: {
                    Label(L("このプレイリストから削除"),
                          systemImage: "minus.circle")
                }
                .disabled(removingPlaylistTrackKeys.contains(
                    playlistID + "|"
                        + (item.playlistSetVideoID
                           ?? item.videoID ?? "")))
            }
            if let videoID = item.videoID {
                if musicCache.isCached(videoID) {
                    Button {
                        exportCachedTrack(videoID)
                    } label: {
                        Label(L("書き出し"),
                              systemImage: "square.and.arrow.up")
                    }
                    Button(role: .destructive) {
                        // 再生中・次曲（待機側）は削除が
                        // 拒否されるため、結果で文言を分ける
                        if musicCache.delete(videoID: videoID) {
                            showToast(L("キャッシュを削除しました"))
                        } else {
                            showToast(musicCache.lastError
                                ?? L("削除できませんでした"))
                        }
                    } label: {
                        Label(L("キャッシュを削除"),
                              systemImage: "trash")
                    }
                } else if musicCache.downloadingIDs
                    .contains(videoID) {
                    Button {
                    } label: {
                        Label(L("キャッシュ中…"),
                              systemImage: "arrow.down.circle")
                    }
                    .disabled(true)
                } else {
                    Button {
                        cacheManually(item)
                    } label: {
                        Label(L("キャッシュに追加"),
                              systemImage: "arrow.down.circle")
                    }
                }
            }
            // 黒帯を検出した曲と、既にONの曲だけに出す
            if let videoID = item.videoID,
               detectedBlackBarIDs.contains(videoID)
                || keepBlackBarIDs.contains(videoID) {
                Button {
                    toggleKeepBlackBars(videoID)
                } label: {
                    Label(
                        L("アートワークの黒帯を残す"),
                        systemImage: keepBlackBarIDs
                            .contains(videoID)
                            ? "checkmark.rectangle"
                            : "rectangle")
                }
            }
            if let videoID = item.videoID,
               let url = URL(string: "https://music.youtube.com/watch?v=\(videoID)") {
                ShareLink(item: url) {
                    Label(L("共有"), systemImage: "square.and.arrow.up")
                }
            }
        } label: {
            Image(systemName: "ellipsis")
                .foregroundColor(.gray)
                .frame(width: 36, height: 44)
                .contentShape(Rectangle())
        }
    }

    private func renamePlaylist(_ playlistID: String) {
        let title = playlistRenameTitle
            .trimmingCharacters(in: .whitespaces)
        guard !title.isEmpty else { return }
        Task {
            let ok = await dataAPI.renamePlaylist(
                playlistID: playlistID, title: title)
            showToast(ok ? L("名前を変更しました")
                         : L("名前を変更できませんでした。"))
        }
    }

    private func savePlaylistDescription(_ playlistID: String) {
        let value = playlistDescription
        Task {
            let ok = await dataAPI.setPlaylistDescription(
                playlistID: playlistID, description: value)
            if ok {
                currentPlaylistDescription = value
            }
            showToast(ok ? L("説明文を変更しました")
                         : L("説明文を変更できませんでした。"))
        }
    }

    private func setPlaylistPrivacy(_ playlistID: String,
                                    _ privacy: String) {
        Task {
            let ok = await dataAPI.setPlaylistPrivacy(
                playlistID: playlistID, privacy: privacy)
            if ok {
                currentPlaylistPrivacy = privacy
            }
            showToast(ok ? L("公開範囲を変更しました")
                         : L("公開範囲を変更できませんでした。"))
        }
    }

    private func copyCurrentPlaylist(
        title: String, tracks: [MusicItem]) {
        let videoIDs = tracks.compactMap(\.videoID)
        guard !videoIDs.isEmpty else { return }
        showToast(L("コピーしています"))
        Task { @MainActor in
            let result = await dataAPI.copyPlaylist(
                title: title, videoIDs: videoIDs)
            if let result {
                showToast(Lf("コピーしました（%@/%@件）",
                             "\(result.added)",
                             "\(result.total)"))
            } else {
                showToast(L("コピーできませんでした"))
            }
        }
    }

    private func deletePlaylist(_ playlistID: String) {
        Task {
            let ok = await dataAPI.deletePlaylist(
                playlistID: playlistID)
            if ok {
                openedList = nil
            }
            showToast(ok ? L("再生リストを削除しました")
                         : L("再生リストを削除できませんでした。"))
        }
    }

    /// 自分のプレイリストから曲を1件削除してサーバーへ
    /// 反映する。プレイリスト編集はTVHTML5＋OAuth固定
    /// （TVで通るかは実機未確認）。
    /// 成功したら開いている一覧とクイックピック除外用の
    /// 記録からも消す。キャッシュ済みファイル自体は消さない
    private func removeFromPlaylist(_ item: MusicItem,
                                    playlistID: String) {
        guard let videoID = item.videoID else { return }
        let key = playlistID + "|"
            + (item.playlistSetVideoID ?? videoID)
        guard !removingPlaylistTrackKeys.contains(key)
        else { return }
        removingPlaylistTrackKeys.insert(key)
        Task {
            defer { removingPlaylistTrackKeys.remove(key) }
            let ok: Bool
            if var video = item.asVideoItem {
                video.playlistSetVideoID =
                    item.playlistSetVideoID
                ok = await dataAPI.removeFromPlaylist(
                    playlistID: playlistID, video: video)
            } else {
                ok = false
            }
            guard ok else {
                showToast(L("プレイリストから削除できませんでした"))
                return
            }
            // 同じ曲が複数入っている場合は削除した1件分だけ
            // 一覧から消す（setVideoIdが取れていればその項目）
            if openedList?.browseID == "VL" + playlistID,
               let index = openedTracks.firstIndex(where: {
                $0.videoID == videoID
                    && (item.playlistSetVideoID == nil
                        || $0.playlistSetVideoID
                            == item.playlistSetVideoID)
            }) {
                openedTracks.remove(at: index)
            }
            if var ids = ownPlaylistTrackIDs[playlistID],
               let index = ids.firstIndex(of: videoID) {
                ids.remove(at: index)
                ownPlaylistTrackIDs[playlistID] = ids
                persistOwnPlaylistTrackIDs()
            }
            showToast(L("プレイリストから削除しました"))
        }
    }

    // MARK: - 再生バー／再生画面

    /// compactは横画面ヘッダー用（高さ40pt、アートワーク
    /// 32pt、背景なしでヘッダーのすりガラスに直接置く）
    private func nowPlayingBar(compact: Bool) -> some View {
        let track = currentTrack
        let artworkSize: CGFloat = compact ? 32 : 44
        return HStack(spacing: 10) {
            // 実物はオーバーレイが描く。ここは枠の実測用プレースホルダ。
            // 色を付けると一時停止でオーバーレイが縮んだ時に
            // 背後に黒い枠として残って見えるため透明にする。
            // ただしアートワークオフ時・歌詞表示中・
            // アニメーションオフ時は移動レイヤー自体を
            // 出さないため、ミニ枠自体に画像を常時残す
            // （展開時はバーごと透明）
            Color.clear
                .frame(width: artworkSize,
                       height: artworkSize)
                .cornerRadius(5)
                .overlay {
                    if hidesArtworkLayer, let track {
                        CachedImage(
                            url: artwork(track.thumbnailURL,
                                         size: 256),
                            maxPixelSize: 256, fadesIn: false,
                            cropsBlackBars: !keepBlackBarIDs
                                .contains(track.id))
                            // 黒帯設定の切替で読み直す
                            .id(keepBlackBarIDs
                                .contains(track.id))
                            .frame(width: artworkSize,
                                   height: artworkSize)
                            .clipped()
                            .clipShape(RoundedRectangle(
                                cornerRadius: 5,
                                style: .circular))
                            .id(track.id)
                            .transition(.opacity)
                    }
                }
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: MusicArtworkFrameKey.self,
                            value: ["bar": geo.frame(in: .global)])
                    }
                }
            VStack(alignment: .leading, spacing: 2) {
                Text(track?.title ?? "")
                    .font(compact ? .footnote.bold()
                          : .subheadline.bold())
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text(track?.channelTitle ?? "")
                    .font(compact ? .caption2 : .caption)
                    .foregroundColor(.gray)
                    .lineLimit(1)
            }
            .id(track?.id)
            .transition(.opacity)
            Spacer()
            Button {
                player.togglePlayPause()
            } label: {
                // 再生画面と同じ、重ねたアイコンの
                // 縮小＋フェードで切り替える
                ZStack {
                    Image(systemName: "play.fill")
                        .opacity(player.isPlaybackActive ? 0 : 1)
                        .scaleEffect(player.isPlaybackActive
                                     ? 0.85 : 1)
                    Image(systemName: "pause.fill")
                        .opacity(player.isPlaybackActive ? 1 : 0)
                        .scaleEffect(player.isPlaybackActive
                                     ? 1 : 0.85)
                }
                .font(compact ? .title3 : .title2)
                .foregroundColor(.white)
                .frame(width: compact ? 36 : 40,
                       height: compact ? 40 : 44)
                .animation(.easeInOut(duration: 0.25),
                           value: player.isPlaybackActive)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(
                L(player.isPlaybackActive ? "一時停止" : "再生"))
            .buttonStyle(.plain)
            Button {
                state.nowPlaying.skipNextTrigger += 1
                playNext(auto: false)
            } label: {
                // 再生画面と同じ三角アニメーションを、
                // ミニのtitle3相当（20/24）に縮小して使う
                SkipTrianglesView(
                    direction: 1,
                    trigger: state.nowPlaying
                        .skipNextTrigger)
                    .scaleEffect(20.0 / 24.0)
                    .frame(width: compact ? 36 : 40,
                           height: compact ? 40 : 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(L("次の曲"))
            .buttonStyle(.plain)
            if compact {
                // YTLite側ヘッダーミニと並びを揃える
                // （切り替えでボタン位置がずれない）
                Button {
                    session.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.footnote.bold())
                        .foregroundColor(.white)
                        .frame(width: 30, height: 40)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L("閉じる"))
                .buttonStyle(.plain)
            }
        }
        // 曲替わりはアートワークと曲名を0.3秒クロスフェード
        .animation(.easeInOut(duration: 0.3), value: track?.id)
        .padding(.horizontal, compact ? 4 : 10)
        // compactはボタン高さ40ptちょうどにする
        // （余白を付けると48ptになり、ヘッダー44ptから
        // 進捗線がはみ出す）
        .padding(.vertical, compact ? 0 : 6)
        .background {
            // ヘッダー用は背景なし（ヘッダーのすりガラス）
            if !compact {
                Color.clear.ytGlassRounded(
                    14, fallback: Color(white: 0.16))
            }
        }
        .overlay(alignment: .bottom) {
            // ヘッダー用は進捗線をヘッダー下端の内側に
            // ぴったり合わせる（バー40pt＋上余白2pt＋
            // 下へ2pt＝下端44pt）
            MusicBarProgress(player: player)
                .padding(.horizontal, compact ? 0 : 14)
                .offset(y: compact ? 2 : 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { openNowPlaying() }
    }

    /// 歌詞・コメント枠の実測位置を記録する背景
    private var lyricsCommentsFrameReporter: some View {
        GeometryReader { geo in
            Color.clear
                .onAppear {
                    lyricsCommentsFrame = geo.frame(in: .global)
                }
                .onChange(of: geo.frame(in: .global)) { _, frame in
                    lyricsCommentsFrame = frame
                }
        }
    }

    /// 再生画面の下プルで閉じる。指に追従し、一定量下げるか
    /// 下向きに弾いて離したら閉じ、それ以外は元の位置へ戻る。
    /// グローバル座標で測る（ローカル座標だと画面自体が下がる分だけ
    /// 移動量が減って戻り、ガクガク振動するため）。
    /// 歌詞表示中はスクロールと競合しないよう、上部バー付近から
    /// 始めたプルだけを対象にする
    private var nowPlayingPullGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .updating($pullGestureActive) { _, state, _ in
                state = true
            }
            .onChanged { value in
                let isFirst = nowPlayingPullLocked == nil
                if isFirst {
                    nowPlayingPullLocked =
                        value.translation.height > 0
                        && abs(value.translation.height)
                            > abs(value.translation.width) * 1.2
                        && (verticalSizeClass == .compact
                            // 横画面は全範囲。ただし歌詞・
                            // コメント表示中は実測した枠内
                            // （周囲12ptの余裕込み）だけ除き、
                            // 欄のスクロールを優先する
                            ? !(showLyrics || showMusicComments)
                                || !lyricsCommentsFrame
                                    .insetBy(dx: -12, dy: -12)
                                    .contains(value.startLocation)
                            : (!showLyrics && !showMusicComments)
                                || value.startLocation.y < 120)
                }
                guard nowPlayingPullLocked == true else { return }
                if isFirst {
                    // プル開始で膜レイヤーをフェードアウトして
                    // 外し、進行中だった展開アニメーションの
                    // 完了通知も無効化する
                    state.nowPlaying.nowPlayingTransitionGeneration += 1
                    state.nowPlaying.releaseSpring = nil
                    state.nowPlaying.pullVelocityY = 0
                    state.nowPlaying.pullLastTranslationY = nil
                    state.nowPlaying.pullLastTime = nil
                    withAnimation(.easeInOut(duration: 0.3)) {
                        nowPlayingExpandedSettled = false
                    }
                }
                // 指速度（pt/秒）を平滑化して記録する。
                // 離した時に初速度へ換算する
                let nowPlayingState = state.nowPlaying
                if let lastY = nowPlayingState.pullLastTranslationY,
                   let lastTime = nowPlayingState.pullLastTime {
                    let dt = value.time.timeIntervalSince(lastTime)
                    if dt > 0.001 && dt < 0.1 {
                        let instant =
                            (Double(value.translation.height) - lastY) / dt
                        nowPlayingState.pullVelocityY =
                            nowPlayingState.pullVelocityY * 0.5
                            + instant * 0.5
                    }
                }
                nowPlayingState.pullLastTranslationY =
                    Double(value.translation.height)
                nowPlayingState.pullLastTime = value.time
                // 400pt引くと再生バーまで縮む。アートワーク中心の
                // 移動量が概ね指と一致する距離
                var transaction = Transaction()
                transaction.animation = nil
                withTransaction(transaction) {
                    nowPlayingProgress = min(max(
                        1 - max(Double(value.translation.height) - 12, 0) / 400,
                        0), 1)
                }
            }
            .onEnded { value in
                let wasPulling = nowPlayingPullLocked == true
                nowPlayingPullLocked = nil
                guard wasPulling else { return }
                // 指が止まってから離した場合は速度0扱い。
                // 400ptで展開度1ぶんなのでpt/秒÷400が
                // 展開度/秒。下向きは展開度が減る向き。
                // interpolatingSpringの初速度は「残り距離を
                // 1秒で進む速さ＝1」という正規化値で、符号は
                // 目標へ向かう向きが正。展開度/秒をそのまま
                // 渡すと閉じる時に逆向き（目標から離れる向き）
                // になり、引っかかりになるため残り距離で割る
                let heldStill = state.nowPlaying.pullLastTime.map {
                    value.time.timeIntervalSince($0) > 0.08
                } ?? true
                let velocityY = heldStill
                    ? 0 : state.nowPlaying.pullVelocityY
                let progressVelocity = -velocityY / 400
                func initialVelocity(to target: Double) -> Double {
                    let travel = target - nowPlayingProgress
                    guard abs(travel) > 0.05 else { return 0 }
                    return min(max(progressVelocity / travel, -8), 8)
                }
                if value.translation.height > 90
                    || (value.translation.height > 40
                        && value.predictedEndTranslation.height > 160) {
                    closeNowPlaying(
                        initialVelocity: initialVelocity(to: 0))
                } else {
                    let initialVelocity = initialVelocity(to: 1)
                    if musicArtworkAnimation {
                        state.nowPlaying.releaseSpring =
                            (response: 0.4, damping: 0.86,
                             velocity: initialVelocity)
                    }
                    animateNowPlayingProgress(
                        to: 1,
                        animation: musicArtworkAnimation
                            ? springWithVelocity(
                                response: 0.4,
                                dampingFraction: 0.86,
                                initialVelocity: initialVelocity)
                            : .easeInOut(duration: 0.25))
                }
            }
    }

    /// アートワーク下の音質表示（例: AAC · 44.1kHz ·
    /// 128kbps）。取れた分だけ出す。キャッシュ再生で
    /// 候補が無い時は記録済みビットレートだけ出す
    private var audioInfoText: String? {
        var parts: [String] = []
        if let candidate = player.currentStreamCandidate,
           candidate.audioOnlyFormat {
            if let codec = candidate.audioCodec {
                parts.append(codec)
            }
            if let rate = candidate.audioSampleRate, rate > 0 {
                let khz = Double(rate) / 1000
                parts.append(khz == khz.rounded()
                             ? "\(Int(khz))kHz"
                             : String(format: "%.1fkHz", khz))
            }
            if let kbps = candidate.audioBitrateKbps {
                parts.append("\(kbps)kbps")
            }
        }
        if parts.isEmpty, let track = currentTrack,
           let item = musicCache.items.first(where: {
               $0.id == track.id
           }) {
            if let codec = item.audioCodec {
                parts.append(codec)
            }
            if let rate = item.audioSampleRate, rate > 0 {
                let khz = Double(rate) / 1000
                parts.append(khz == khz.rounded()
                             ? "\(Int(khz))kHz"
                             : String(format: "%.1fkHz", khz))
            }
            if let kbps = musicCache.audioBitrateKbps(for: item) {
                parts.append(item.audioBitrateKbps != nil
                             ? "\(kbps)kbps" : "約\(kbps)kbps")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private func nowPlayingView(_ track: VideoItem) -> some View {
        // 横画面ではスクロールさせず高さ内に収める
        GeometryReader { geo in
        ScrollView(showsIndicators: false) {
        VStack(spacing: 0) {
            HStack {
                Button {
                    closeNowPlaying()
                } label: {
                    Image(systemName: "chevron.down")
                        .font(.title3.bold()).foregroundColor(.white)
                        .frame(width: 40, height: 40)
                }
                Spacer()
                HStack(spacing: 6) {
                    Text(verbatim: L("再生中")).font(.subheadline.bold())
                    // 歌詞表示中は提供元名を横に出し、押すと
                    // 手動で提供元を変えられる。歌詞を出して
                    // いない時は同じ場所に波形の切替チップを出す
                    if showLyrics {
                        lyricsProviderChip(track)
                    } else if !showMusicComments {
                        waveformChip
                    }
                }
                Spacer()
                Color.clear.frame(width: 40, height: 40)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            // 横画面は左にアートワーク／歌詞／コメント、
            // 右に操作系。縦画面は従来の縦並び
            (verticalSizeClass == .compact
             ? AnyLayout(HStackLayout(spacing: 24))
             : AnyLayout(VStackLayout(spacing: 0))) {
            VStack(spacing: 0) {
            if showLyrics, nowPlayingProgress > 0.01 {
                lyricsView(track)
                    .background { lyricsCommentsFrameReporter }
            } else if showMusicComments,
                      nowPlayingProgress > 0.01 {
                musicCommentsView(track)
                    .background { lyricsCommentsFrameReporter }
            } else if showLyrics || showMusicComments {
                Spacer()
            } else {
            Spacer()
            // 実物はオーバーレイが描く。ここは枠の実測用プレースホルダ。
            // 色を付けると一時停止でオーバーレイが縮んだ時や
            // 下プルでオーバーレイが移動・縮小した時に、背後に
            // 鼠色の枠として残って見えるため透明にする
            Color.clear
                // 「画像比率に合わせる」時は枠自体を
                // 画像の縦横比にする（未取得・OFFは1）
                .aspectRatio(artworkAspect(track),
                             contentMode: .fit)
                .overlay {
                    // アニメーションオフ時は移動レイヤーを
                    // 出さない代わりに、ここに静止した
                    // アートワークを出す（再生画面と一緒に
                    // フェードする）。波形でアートワークを
                    // 消している時は出さない
                    if !musicArtworkAnimation,
                       !waveformHidesArtwork {
                        GeometryReader { geo in
                        SwitchingArtworkImage(
                            trackID: track.id,
                            url: artwork(
                                track.thumbnailURL,
                                size: artworkHighRes
                                    ? expandedArtworkSize : 256),
                            fallbackURL: artworkHighRes
                                && expandedArtworkSize != 256
                                ? artwork(track.thumbnailURL,
                                          size: 256) : nil,
                            maxPixelSize: artworkHighRes
                                ? expandedArtworkSize : 256,
                            style: artworkTransition,
                            cropsBlackBars: !keepBlackBarIDs
                                .contains(track.id),
                            width: geo.size.width,
                            height: geo.size.height,
                            // 波形時は円形。ただし比率枠で
                            // 正方形でない時は角丸四角
                            // （円形にすると横長が楕円になる）
                            cornerRadius: waveformStyle == .off
                                || abs(geo.size.width
                                       - geo.size.height) > 2
                                ? 16 : geo.size.width / 2)
                            .frame(width: geo.size.width,
                                   height: geo.size.height)
                            // デフォルト（波形オフ）は基準
                            // 310pt、再生時そのまま310pt、
                            // 停止時270pt（270/310≒0.871）
                            // 判定は再生意図側。実rate由来の
                            // isPlayingだとスキップ直後の読み込み中
                            // に縮んでしまう
                            .scaleEffect(waveformStyle == .off
                                         ? (!artworkPaused
                                            ? 1.0 : 0.871)
                                         : (!artworkPaused
                                            ? 1.0 : 0.94))
                            .animation(
                                .spring(response: 0.42,
                                        dampingFraction: 0.9),
                                value: artworkPaused)
                            .onTapGesture {
                                player.togglePlayPause()
                            }
                        }
                    }
                }
                // 波形表示中は周りの棒／膜が画面からはみ出さない
                // ようアートワークを少し小さくする。膜の内側の
                // 波が見えるよう、波形の内側との間に隙間を取る
                // 従来の正方形（310／268）の中に比率枠を
                // 収める。横長は横幅いっぱい・縦は短く、
                // 縦長は高さいっぱい・横は狭くなる
                // 横画面で波形ONの時は、波形枠（長辺×1.42）が
                // 左欄高さ（画面372−ヘッダー48＝324pt）に
                // 収まるよう上限を210pt（枠約298pt）へ下げる
                .frame(maxWidth: verticalSizeClass == .compact
                       ? (waveformStyle == .off ? 260 : 210)
                       : waveformStyle == .off ? 310 : 268,
                       maxHeight: verticalSizeClass == .compact
                       ? (waveformStyle == .off ? 260 : 210)
                       : waveformStyle == .off ? 310 : 268)
                .animation(.easeInOut(duration: 0.3),
                           value: waveformStyle)
                .animation(.easeInOut(duration: 0.3),
                           value: artworkAspect(track))
                .cornerRadius(16)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: MusicArtworkFrameKey.self,
                            value: ["full": geo.frame(in: .global)])
                    }
                }
                .padding(.horizontal, 28)
            // 膜／棒の時はアートワーク下に出さない
            // （歯車メニュー内では出す）
            if musicAudioInfo, waveformStyle == .off,
               let info = audioInfoText {
                HStack(spacing: 4) {
                    // キャッシュ済みの曲だけ左に記号を出す。
                    // 再生中に保存が完了したらフェードインする
                    if musicCache.isCached(track.id) {
                        Image(systemName: "arrow.down.circle")
                            .transition(.opacity
                                .combined(with: .scale(
                                    scale: 0.6)))
                            .accessibilityLabel(LK("キャッシュ済み"))
                    }
                    Text(info)
                }
                .font(.caption2)
                .foregroundColor(.white.opacity(0.4))
                .padding(.top, 4)
                .animation(.spring(response: 0.35,
                                   dampingFraction: 0.85),
                           value: musicCache.isCached(track.id))
            }
            Spacer()
            }
            }
            .frame(maxWidth: verticalSizeClass == .compact
                   ? geo.size.width * 0.42 : .infinity)

            VStack(spacing: 0) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(track.title)
                        .font(.title3.bold()).foregroundColor(.white)
                        .lineLimit(1)
                    Text(track.channelTitle)
                        .font(.body)
                        .foregroundColor(.white.opacity(0.65))
                        .lineLimit(1)
                }
                Spacer()
                Button { toggleLike(track) } label: {
                    Image(systemName: likedIDs.contains(track.id)
                          ? "heart.fill" : "heart")
                        .foregroundColor(likedIDs.contains(track.id)
                                         ? YTColor.red : .white)
                        .frame(width: 36, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(L("いいね"))
                // プレイリストの曲行と同じメニュー
                trackMenu(MusicItem(
                    id: track.id, title: track.title,
                    subtitle: track.channelTitle,
                    thumbnailURL: track.thumbnailURL,
                    videoID: track.id,
                    durationText: track.durationText))
            }
            .padding(.horizontal, 28)

            MusicSeekBar(player: player, trackID: track.id,
                         fallbackDuration: track.durationSeconds
                             .map(Double.init) ?? 0)
                // 曲切替時に前曲の位置で伸びないよう作り直す
                .id(track.id)
                .padding(.horizontal, 24)
                .padding(.top, musicVolumeBar ? 10
                         : verticalSizeClass == .compact ? 8 : 18)

            HStack(spacing: 0) {
                Button {
                    state.nowPlaying.skipPreviousTrigger += 1
                    playPrevious()
                } label: {
                    SkipTrianglesView(
                        direction: -1,
                        trigger: state.nowPlaying
                            .skipPreviousTrigger)
                        .frame(width: 67, height: 43)
                        .contentShape(Rectangle())
                        .frame(maxWidth: .infinity)
                }
                .accessibilityLabel(L("前の曲"))
                .buttonStyle(.plain)
                Button {
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        Image(systemName: "play.fill")
                            .opacity(player.isPlaybackActive ? 0 : 1)
                            .scaleEffect(player.isPlaybackActive
                                         ? 0.85 : 1)
                        Image(systemName: "pause.fill")
                            .opacity(player.isPlaybackActive ? 1 : 0)
                            .scaleEffect(player.isPlaybackActive
                                         ? 1 : 0.85)
                    }
                    .font(.system(size: 54))
                    .foregroundColor(.white)
                    .frame(width: 75, height: 75)
                    .animation(.easeInOut(duration: 0.25),
                               value: player.isPlaybackActive)
                    .contentShape(Rectangle())
                    .frame(maxWidth: .infinity)
                }
                .accessibilityLabel(
                    L(player.isPlaybackActive ? "一時停止" : "再生"))
                .buttonStyle(.plain)
                Button {
                    state.nowPlaying.skipNextTrigger += 1
                    playNext(auto: false)
                } label: {
                    SkipTrianglesView(
                        direction: 1,
                        trigger: state.nowPlaying
                            .skipNextTrigger)
                        .frame(width: 67, height: 43)
                        .contentShape(Rectangle())
                        .frame(maxWidth: .infinity)
                }
                .accessibilityLabel(L("次の曲"))
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
            .padding(.top, musicVolumeBar ? 8
                     : verticalSizeClass == .compact ? 8 : 18)
            .padding(.bottom, musicVolumeBar ? 2
                     : verticalSizeClass == .compact ? 8 : 18)
            // 音量バーON時は再生ボタン類を14pt上げ、
            // シークバーと音量バーとの距離を揃える
            .offset(y: musicVolumeBar ? -18 : 0)

            // 音量バー分の高さは下側の余白を詰めて捻出し、
            // 歌詞・コメント・アートワークのスペースは
            // 変えない
            if musicVolumeBar {
                MusicVolumeBar(player: player)
                    .offset(y: -6)
                    .padding(.horizontal, 28)
                    .padding(.bottom, 6)
            }

            if let error = player.errorMessage {
                Text(error)
                    .font(.caption).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    // 横画面は高さ固定でスクロールも無い
                    // ため、エラー文で下段ボタンを押し
                    // 出さないよう2行までに抑える
                    .lineLimit(verticalSizeClass == .compact
                               ? 2 : nil)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }
            HStack(alignment: .top, spacing: 0) {
                Button {
                    // アートワークレイヤーの挿入・取り外しを
                    // フェードで切り替える
                    withAnimation(.easeInOut(duration: 0.3)) {
                        showLyrics.toggle()
                        // 歌詞とコメントは同じ枠の差し替え
                        // なので、片方を開いたら他方は閉じる
                        if showLyrics {
                            showMusicComments = false
                        }
                    }
                    if showLyrics { loadLyrics(track) }
                } label: {
                    ZStack {
                        if showLyrics {
                            // 白い角丸からアイコン形をくり抜く
                            RoundedRectangle(cornerRadius: 8)
                                .fill(Color.white)
                                .frame(width: 32, height: 32)
                                .overlay {
                                    Image(systemName: "quote.bubble")
                                        .blendMode(.destinationOut)
                                }
                                .compositingGroup()
                        } else {
                            Image(systemName: "quote.bubble")
                                .foregroundColor(.white)
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 32)
                }
                .accessibilityLabel(L("歌詞"))
                // コメント（設定でOFFならボタン自体を出さない。
                // 取得は開いた時だけで、表示は閲覧のみ）
                if musicCommentsEnabled {
                    Button {
                        withAnimation(.easeInOut(duration: 0.3)) {
                            showMusicComments.toggle()
                            if showMusicComments {
                                showLyrics = false
                            }
                        }
                        if showMusicComments {
                            loadMusicComments(track)
                        }
                    } label: {
                        ZStack {
                            if showMusicComments {
                                RoundedRectangle(cornerRadius: 8)
                                    .fill(Color.white)
                                    .frame(width: 32, height: 32)
                                    .overlay {
                                        Image(systemName: "text.bubble")
                                            .blendMode(.destinationOut)
                                    }
                                    .compositingGroup()
                            } else {
                                Image(systemName: "text.bubble")
                                    .foregroundColor(.white)
                            }
                        }
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .accessibilityLabel(L("コメント"))
                }
                // AirPlay／出力先（イヤホン接続時は
                // デバイス名を下に出す）
                AirPlayRouteView()
                    .frame(maxWidth: .infinity)
                Button {
                    showQueue = true
                } label: {
                    Image(systemName: "list.bullet")
                        .foregroundColor(.white)
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .accessibilityLabel(L("キュー"))
            }
            .padding(.horizontal, 24)
            .padding(.bottom, musicVolumeBar ? 12
                     : verticalSizeClass == .compact ? 8 : 18)
            }
            .frame(maxWidth: .infinity)
            // 横画面はスクロールさせない代わりに文字
            // サイズの上限を付け、音量バー・エラー表示
            // と重なっても右欄が欄高さに収まるように
            // する（縦画面は従来通り無制限）
            .dynamicTypeSize(verticalSizeClass == .compact
                             ? ...DynamicTypeSize.xxLarge
                             : ...DynamicTypeSize.accessibility5)
            }
            .frame(maxHeight: .infinity)
            .padding(.horizontal, verticalSizeClass == .compact
                     ? 24 : 0)
        }
        // 縦横とも高さを画面内に固定する。minHeightだけだと
        // ScrollView内では高さ提案が無制限になり、歌詞・
        // コメント欄（maxHeight: .infinity）が無限に伸びて
        // 操作系が画面外へ押し出される。横で歌詞を出して
        // 縦に戻した時に顕著だった
        .frame(height: geo.size.height)
        }
        // 縦横とも再生画面自体はスクロールさせない
        .scrollDisabled(true)
        .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(alignment: .bottomLeading) {
            // 横画面で膜の時だけ左下に全画面ボタン。
            // 膜レイヤーは展開完了後にしか挿入されないため、
            // 展開中に出すと押してもスライドせず後から
            // フェードインしてしまう。静止してから出す
            if verticalSizeClass == .compact,
               waveformStyle == .membrane,
               !showLyrics, !showMusicComments,
               !membraneFullscreen,
               nowPlayingExpandedSettled,
               nowPlayingProgress >= 0.999 {
                Button {
                    withAnimation(.easeInOut(duration: 0.45)) {
                        membraneFullscreen = true
                    }
                } label: {
                    Image(systemName:
                        "arrow.up.left.and.arrow.down.right")
                        .foregroundColor(.white)
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .padding(.leading, 16)
                .padding(.bottom, 12)
                .accessibilityLabel(L("膜を全画面表示"))
            }
        }
        // 背景はchromeBody側の1枚が担う（256pxは
        // アートワーク本体とキャッシュを共有できる）
        // 曲が変わる／抽出が終わると背景色が滑らかに移る
        .animation(.easeInOut(duration: 0.6),
                   value: artworkPalettes[track.id])
        .task(id: track.id) { await loadArtworkPalette(track) }
        // 下プルで閉じる（ボタン・シーク等の操作は同時判定で残す）
        .contentShape(Rectangle())
        .simultaneousGesture(nowPlayingPullGesture)
        .onChange(of: pullGestureActive) { _, active in
            // 通常終了はonEndedでロックを外すため、
            // ここで残っているのはキャンセル時だけ。
            // 途中位置で固まらないよう、引いた量に
            // 応じて閉じる／戻す（速度は使わない）
            guard !active, nowPlayingPullLocked != nil
            else { return }
            let wasPulling = nowPlayingPullLocked == true
            nowPlayingPullLocked = nil
            guard wasPulling else { return }
            if nowPlayingProgress < 0.805 {
                closeNowPlaying()
            } else {
                openNowPlaying()
            }
        }
    }

    /// 展開度をアニメーションで変える。モデル値
    /// （nowPlayingProgress）は目標値へ即座に変わり見た目
    /// だけ補間されるため、膜の描画開始はアニメーション
    /// 完了コールバックで立てるnowPlayingExpandedSettled
    /// で判定する。途中で逆向き遷移・プルが始まったら
    /// 世代が進んで古い完了通知は捨てられる
    private func animateNowPlayingProgress(
        to target: Double, animation: Animation) {
        state.nowPlaying.nowPlayingTransitionGeneration += 1
        let generation = state.nowPlaying.nowPlayingTransitionGeneration
        // 既に展開しきって静止している所への再指示
        // （曲行タップ等）では膜を止めない
        let alreadySettled = target >= 0.999
            && nowPlayingExpandedSettled
            && nowPlayingProgress >= 0.999
        if !alreadySettled {
            // 膜レイヤーをフェードアウトしてから外す
            // （遷移の残りはレイヤー無しで合成される）
            withAnimation(.easeOut(duration: 0.2)) {
                nowPlayingExpandedSettled = false
            }
        }
        // .removedでバネの余韻まで終わってから完了にする
        // （既定の.logicallyCompleteだと見た目がまだ
        // 動いている間に完了が来る場合がある）
        withAnimation(animation, completionCriteria: .removed) {
            nowPlayingProgress = target
        } completion: {
            Task { @MainActor in
                guard generation
                        == state.nowPlaying.nowPlayingTransitionGeneration,
                      nowPlayingPullLocked == nil,
                      target >= 0.999,
                      nowPlayingProgress >= 0.999
                else { return }
                // 膜レイヤーをフェードインで挿入する
                withAnimation(.easeOut(duration: 0.25)) {
                    nowPlayingExpandedSettled = true
                }
            }
        }
    }

    private func openNowPlaying() {
        nowPlayingPullLocked = nil
        state.nowPlaying.releaseSpring = nil
        animateNowPlayingProgress(
            to: 1,
            animation: musicArtworkAnimation
                ? .spring(response: 0.55,
                          dampingFraction: 0.92)
                : .easeInOut(duration: 0.25))
        // 高解像度アートワークの取得・デコードと、それに伴う
        // 共有状態の通知（全MusicView再評価）を遷移と重ねると
        // 時々カクつく。キャッシュ済みなら即出し、無ければ
        // 遷移が落ち着いてから取りに行く（それまでは従来通り
        // 256pxが表示される）
        if !artworkHighRes {
            let cached = currentTrack.flatMap {
                artwork($0.thumbnailURL, size: expandedArtworkSize)
            }.flatMap {
                ImageCache.shared.cached(
                    $0, maxPixelSize: expandedArtworkSize)
            }
            if cached != nil {
                artworkHighRes = true
            } else {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 450_000_000)
                    // 待っている間に閉じていたら有効化しない
                    // （閉じたまま高解像度が残り続けるため）
                    if nowPlayingProgress > 0.5 {
                        artworkHighRes = true
                    }
                }
            }
        }
    }

    private func closeNowPlaying(
        initialVelocity: Double? = nil) {
        // 閉じたら膜の全画面状態は持ち越さない
        // （次に開いた時に勝手に全画面にならない）
        membraneFullscreen = false
        // プルから離して閉じる時は指速度を初速度にする。
        // ボタン等から閉じる時は通常バネに戻す
        if musicArtworkAnimation, let initialVelocity {
            state.nowPlaying.releaseSpring =
                (response: 0.5, damping: 0.92,
                 velocity: initialVelocity)
        } else {
            state.nowPlaying.releaseSpring = nil
        }
        animateNowPlayingProgress(
            to: 0,
            animation: musicArtworkAnimation
                ? (initialVelocity.map {
                    springWithVelocity(
                        response: 0.5, dampingFraction: 0.92,
                        initialVelocity: $0)
                   } ?? .spring(response: 0.5,
                                dampingFraction: 0.92))
                : .easeInOut(duration: 0.25))
        // 縮み終わったら高解像度を戻す。一度開くと永久に
        // 有効なままだと、ミニ表示でも曲替わりのたびに
        // 高解像度を取りに行く。縮小アニメーション中に
        // 戻すと大きいまま粗くなるため、終わってから戻す。
        // 途中で開き直したら戻さない
        if artworkHighRes {
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 650_000_000)
                if nowPlayingProgress < 0.05 {
                    artworkHighRes = false
                }
            }
        }
    }

    /// 再生バーと再生画面の間を移動する単一のアートワーク。
    /// 両側で実測した枠の中心・大きさ・角丸を展開度で補間する
    private func artworkOverlay(_ track: VideoItem) -> some View {
        let progress = nowPlayingProgress
        let bar = barArtworkFrame == .zero ? fullArtworkFrame
            : barArtworkFrame
        let full = fullArtworkFrame == .zero ? barArtworkFrame
            : fullArtworkFrame
        let width = bar.width + (full.width - bar.width) * progress
        let height = bar.height
            + (full.height - bar.height) * progress
        let centerX = bar.midX + (full.midX - bar.midX) * progress
        let centerY = bar.midY + (full.midY - bar.midY) * progress
        // デフォルト（波形オフ）は基準310pt、再生時は
        // そのまま310pt、停止時は270pt（270/310≒0.871）。
        // 波形（棒／膜）は従来通り再生時1.0倍、停止時
        // 0.94倍。縮小は展開している分だけ効かせ、
        // ミニ表示は従来寸法
        let pauseScale: CGFloat
        if waveformStyle == .off {
            pauseScale = !artworkPaused
                ? 1.0
                : 1.0 - 0.129 * progress
        } else {
            pauseScale = !artworkPaused
                ? 1.0
                : 1.0 - 0.06 * progress
        }
        // 枠自体は全画面寸法で固定し、縮小はscaleEffect
        // （変換）でやる。以前はframeの幅・高さを直接
        // アニメーションしていたため、毎フレームレイアウトと
        // 画像の再サンプリングが走り、他の処理（曲切替・
        // 歌詞取得・ガラス描画等）と重なった時にカクついて
        // いた。変換ならGPU側で済む。角丸は縮小率で
        // 割って見た目の寸法を従来と合わせる
        let fullWidth = max(full.width, 1)
        let fullHeight = max(full.height, 1)
        // 比率枠（横長等）でも画像を歪ませない。枠を
        // 覆う倍率（cover）で等比縮小し、表示範囲は
        // 切り抜き枠（clipWidth×clipHeight）で絞る。
        // ミニでは従来通り正方形に中央切り抜きされ、
        // 展開に合わせて切り抜きが広がって全体が見える。
        // 正方形枠では従来と全く同じ計算になる
        let scale = max(width / fullWidth,
                        height / fullHeight, 0.01)
        let clipWidth = width / scale
        let clipHeight = height / scale
        // 波形（棒／膜）の時だけ、展開しきったアートワークを
        // 円形にして波形の内側に合わせる。ミニ表示は従来通り
        // 角丸四角のままで、プル遷移中は角丸を補間して
        // 円形のまま縮んでいき、ミニで四角に戻る。
        // 比率枠で正方形でない時は角丸四角のまま
        // （円形にすると横長が楕円になるため）
        let fullCornerRadius = waveformStyle == .off
            || abs(fullWidth - fullHeight) > 2
            ? 16 : fullWidth / 2
        let cornerRadius = (5 + (fullCornerRadius - 5)
                            * progress) / scale
        // アートワークオフ時・歌詞表示中はこの
        // オーバーレイ自体が挿入されない（chromeBody側で
        // 除外）。ここでの判定は取り外しフェード中の
        // 二重防御
        let expandedOpacity = hidesArtworkLayer
            ? min(max((1 - progress) / 0.4, 0), 1) : 1
        // 画像は1枚だけ。展開前は256px、展開後は設定画質
        // （256 / 544 / 720 / 1080px）に差し替える
        // （取得待ちの間は256pxを代わりに表示し、
        // 届いたら同じ1枚の中で入れ替える）。以前は256pxと
        // 高解像度を2枚重ねていたが、遷移中の合成がその分
        // 重かった。枠とclippedを直接付けて中央切り抜きを
        // 確定させる（横長サムネが枠より横に溢れても
        // 切り抜き位置がずれない）
        let artworkSize = artworkHighRes
            ? expandedArtworkSize : 256
        // 曲切替の切り替えアニメーションは前曲レイヤーを
        // 残して明示的に駆動する（SwitchingArtworkImage）
        return SwitchingArtworkImage(
            trackID: track.id,
            url: artwork(track.thumbnailURL, size: artworkSize),
            fallbackURL: artworkHighRes && artworkSize != 256
                ? artwork(track.thumbnailURL, size: 256) : nil,
            maxPixelSize: artworkSize,
            style: artworkTransition,
            cropsBlackBars: !keepBlackBarIDs
                .contains(track.id),
            width: fullWidth, height: fullHeight,
            cornerRadius: cornerRadius)
        .frame(width: fullWidth, height: fullHeight)
        // 切り抜き枠。中の画像（全画面寸法）を中央に置き、
        // この枠の外を下のclipShapeで切り落とす
        .frame(width: clipWidth, height: clipHeight)
        // 角丸は.circular。continuousは遷移中、角丸値が
        // 変わるたびマスク再生成が走りうるため、通常の
        // 円弧にして合成を軽くする（凌指示）
        // 展開しきっている間は切り抜き枠を広げ、曲切替で
        // 枠ごと動くアートワークが固定枠で切れないようにする
        .clipShape(RoundedRectangle(
            cornerRadius: cornerRadius,
            style: .circular)
            .inset(by: progress > 0.99 ? -80 : 0))
        // タッチ判定は縮小前の枠で定義し、scaleEffectで
        // 見た目と一緒に縮ませる（後で付けるとミニ表示時も
        // 全画面寸法の判定が残りかねない）
        .contentShape(RoundedRectangle(
            cornerRadius: cornerRadius, style: .circular))
        .scaleEffect(scale * pauseScale)
        .animation(.spring(response: 0.42,
                           dampingFraction: 0.9),
                   value: artworkPaused)
        // 棒／膜⇄オフの切替で四角⇄円形が滑らかに移る
        .animation(.easeInOut(duration: 0.3), value: waveformStyle)
        // アートワークのオン／オフも滑らかに移る
        .animation(.easeInOut(duration: 0.3),
                   value: waveformArtworkOn)
        // 枠の実測前は左上に一瞬出ないよう隠す
        .opacity(barArtworkFrame == .zero || fullArtworkFrame == .zero
                 ? 0 : expandedOpacity)
        // ジェスチャはpositionより前に付ける（後だと画面全体が
        // タッチ判定になって操作系を塞ぐ）
        .onTapGesture {
            // 歌詞表示中は判定を残さない（allowsHitTestingを
            // 最後に付け直した上で、ここでも二重に防ぐ）
            if (showLyrics || showMusicComments),
               progress > 0.5 { return }
            if progress > 0.5 {
                player.togglePlayPause()
            } else {
                openNowPlaying()
            }
        }
        .simultaneousGesture(nowPlayingPullGesture)
        .position(x: centerX, y: centerY)
        // 回転で実測枠が移ったら旧位置に残らず追従する。
        // 展開度（progress）の変化では発火しないため、
        // 開閉・プルの指追従は従来通り
        .animation(suppressArtworkFrameAnimation
                   ? nil : .easeInOut(duration: 0.3),
                   value: fullArtworkFrame)
        .animation(suppressArtworkFrameAnimation
                   ? nil : .easeInOut(duration: 0.3),
                   value: barArtworkFrame)
        // allowsHitTestingは最後に付ける。ジェスチャより前に
        // 付けると外側のタップ／ドラッグ判定が残り、歌詞表示中も
        // 見えないアートワークがタッチを奪っていた
        // アートワークを消している間は見えない判定を残さない
        // （下プルは再生画面全体のジェスチャで受ける）
        .allowsHitTesting(!(hidesArtworkLayer
                            && progress > 0.5))
    }

    /// 円形波形の色。アートワークの代表色を、
    /// 色味はそのままに最大成分0.95まで明るくし、白を少し
    /// 混ぜて背景に埋もれないようにする。
    /// モノクロのアートワークでは明るいグレーになる。
    /// 抽出前・失敗時は従来の白
    private func waveformColor(_ track: VideoItem) -> Color {
        guard let palette = artworkPalettes[track.id],
              palette.count == 6 else { return .white }
        let maxC = max(palette[0], palette[1], palette[2])
        guard maxC > 0.01 else { return .white }
        let scale = 0.95 / maxC
        func brightened(_ component: Double) -> Double {
            min(component * scale * 0.85 + 0.15, 1)
        }
        return Color(red: brightened(palette[0]),
                     green: brightened(palette[1]),
                     blue: brightened(palette[2]))
    }

    /// LRU順を更新し、上限を超えた分だけ古い順に落とす。
    /// 以前は61件目で全件消していたため、直近の曲まで
    /// 抽出し直しになっていた
    private func touchLRU(_ order: inout [String],
                          id: String) {
        order.removeAll { $0 == id }
        order.append(id)
    }

    private func loadArtworkPalette(_ track: VideoItem) async {
        // 背景色と一緒に、同じ256px画像（黒帯切り抜き後）
        // から縦横比も覚える。「画像比率に合わせる」時の
        // 枠の形用で、追加の取得は無い
        let needsPalette = artworkPalettes[track.id] == nil
        let needsAspect = artworkAspects[track.id] == nil
        let needsBlackBarCheck =
            !detectedBlackBarIDs.contains(track.id)
            && !keepBlackBarIDs.contains(track.id)
            && !state.nowPlaying.blackBarCheckedIDs
                .contains(track.id)
        if !needsPalette {
            touchLRU(&state.chrome.artworkPaletteOrder,
                     id: track.id)
        }
        if !needsAspect {
            touchLRU(&state.nowPlaying.artworkAspectOrder,
                     id: track.id)
        }
        guard needsPalette || needsAspect
                || needsBlackBarCheck,
              let url = artwork(track.thumbnailURL, size: 256),
              let rawImage = await ImageCache.shared.image(
                for: url, maxPixelSize: 256,
                cropsBlackBars: false)
        else { return }
        // 黒帯の有無を覚えて、メニューを黒帯のある
        // 曲だけに出す。保存済みが切り抜き済みの場合は
        // 検出できないため、オンライン時のみ判定する
        if needsBlackBarCheck, !musicCache.isOffline {
            state.nowPlaying.blackBarCheckedIDs
                .insert(track.id)
            let detected = ImageCache.hasBlackBars(rawImage)
            ArtworkBlackBars.setDetected(
                detected, videoID: track.id)
            if detected {
                detectedBlackBarIDs.insert(track.id)
            }
        }
        let image = keepBlackBarIDs.contains(track.id)
            ? rawImage
            : ImageCache.croppingBlackBars(rawImage)
                ?? rawImage
        if needsAspect, image.size.width > 0,
           image.size.height > 0 {
            // 極端な比率で枠が潰れないよう範囲を限る
            let aspect = min(max(
                Double(image.size.width / image.size.height),
                0.4), 2.5)
            var aspects = artworkAspects
            aspects[track.id] = aspect
            touchLRU(&state.nowPlaying.artworkAspectOrder,
                     id: track.id)
            while aspects.count > 60,
                  let oldest = state.nowPlaying
                      .artworkAspectOrder.first {
                state.nowPlaying.artworkAspectOrder.removeFirst()
                aspects[oldest] = nil
            }
            artworkAspects = aspects
        }
        guard needsPalette,
              let palette = Self.extractArtworkPalette(image)
        else { return }
        var palettes = artworkPalettes
        palettes[track.id] = palette
        touchLRU(&state.chrome.artworkPaletteOrder,
                 id: track.id)
        while palettes.count > 60,
              let oldest = state.chrome
                  .artworkPaletteOrder.first {
            state.chrome.artworkPaletteOrder.removeFirst()
            palettes[oldest] = nil
        }
        artworkPalettes = palettes
    }

    /// アートワークを24×24まで縮めて色を集計し、代表色2色を返す。
    /// 単純平均だと色が濁るため、RGBを粗く丸めたバケットごとに
    /// 彩度で重み付けして一番目立つ色を選び、2色目はそれと
    /// 離れた色を選ぶ。白文字が読めるよう明るさは抑えて返す
    /// （上段は最大成分0.28〜0.48、中段は0.22以下）。
    /// 戻り値は[上R,上G,上B,中R,中G,中B]
    private static func extractArtworkPalette(
        _ image: UIImage) -> [Double]? {
        guard let cgImage = image.cgImage else { return nil }
        let side = 24
        var pixels = [UInt8](repeating: 0, count: side * side * 4)
        guard let context = CGContext(
            data: &pixels, width: side, height: side,
            bitsPerComponent: 8, bytesPerRow: side * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0,
                                         width: side, height: side))

        // バケットキー（RGB各4bit）→ 重み合計と色の重み付き合計
        var buckets: [Int: (weight: Double, r: Double,
                            g: Double, b: Double)] = [:]
        var totalWeight = 0.0
        var sumR = 0.0, sumG = 0.0, sumB = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            guard alpha > 0.5 else { continue }
            let r = Double(pixels[index]) / 255 / alpha
            let g = Double(pixels[index + 1]) / 255 / alpha
            let b = Double(pixels[index + 2]) / 255 / alpha
            let maxC = max(r, g, b), minC = min(r, g, b)
            let saturation = maxC > 0 ? (maxC - minC) / maxC : 0
            // 鮮やかな色を優先し、真っ黒・真っ白は控えめに数える
            var weight = 0.25 + saturation * 1.75
            if maxC < 0.06 || maxC > 0.94 { weight *= 0.35 }
            totalWeight += weight
            sumR += r * weight; sumG += g * weight; sumB += b * weight
            let key = (Int(r * 15) << 8) | (Int(g * 15) << 4)
                | Int(b * 15)
            var bucket = buckets[key] ?? (0, 0, 0, 0)
            bucket.weight += weight
            bucket.r += r * weight
            bucket.g += g * weight
            bucket.b += b * weight
            buckets[key] = bucket
        }
        guard totalWeight > 0, !buckets.isEmpty else { return nil }

        let ranked = buckets.values
            .map { (weight: $0.weight,
                    r: $0.r / $0.weight,
                    g: $0.g / $0.weight,
                    b: $0.b / $0.weight) }
            .sorted { $0.weight > $1.weight }
        // 一番目立つ色がほぼ無彩色なら全体平均を使う
        // （モノクロのアートワークで変な色を拾わないため）
        var first = ranked[0]
        let firstMax = max(first.r, first.g, first.b)
        let firstMin = min(first.r, first.g, first.b)
        if firstMax - firstMin < 0.08 {
            first = (weight: totalWeight, r: sumR / totalWeight,
                     g: sumG / totalWeight, b: sumB / totalWeight)
        }
        // 2色目は1色目と十分離れた色。無ければ1色目を暗くする
        let second = ranked.first { candidate in
            let dr = candidate.r - first.r
            let dg = candidate.g - first.g
            let db = candidate.b - first.b
            return dr * dr + dg * dg + db * db > 0.09
        } ?? (weight: first.weight, r: first.r * 0.5,
              g: first.g * 0.5, b: first.b * 0.5)

        func adjusted(_ r: Double, _ g: Double, _ b: Double,
                      targetMax: ClosedRange<Double>) -> [Double] {
            let maxC = max(r, g, b)
            guard maxC > 0.01 else {
                let gray = targetMax.lowerBound * 0.6
                return [gray, gray, gray]
            }
            let scale = min(max(maxC, targetMax.lowerBound),
                            targetMax.upperBound) / maxC
            return [min(r * scale, 1), min(g * scale, 1),
                    min(b * scale, 1)]
        }
        return adjusted(first.r, first.g, first.b,
                        targetMax: 0.28...0.48)
            + adjusted(second.r, second.g, second.b,
                       targetMax: 0.10...0.22)
    }

    // MARK: - キュー／補助

    /// 再生画面上部「再生中」の横の提供元チップ。
    /// 取得中・歌詞なしの時も出し、押せば手動で変えられる
    private func lyricsProviderChip(_ track: VideoItem) -> some View {
        let loading = lyricsLoadingID == track.id
        let label = lyricsCache[track.id]?.providerName
            ?? manualLyricsProviders[track.id]?.shortName
            ?? (loading ? L("取得中…")
                : lyricsFailedIDs.contains(track.id)
                    ? L("歌詞なし")
                    : musicCache.isOffline
                        ? L("オフライン") : L("取得中…"))
        return Button {
            showLyricsProviderPicker = true
        } label: {
            HStack(spacing: 3) {
                if loading {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.gray)
                }
                Text(label)
                    .font(.caption)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundColor(Color.white.opacity(0.75))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.12))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LK("歌詞の提供元を変更"))
    }

    /// 再生画面上部「再生中」の横の波形チップ（歌詞表示中は
    /// 提供元チップに替わる）。押すとオフ／棒／膜と、
    /// 棒／膜の時のアートワークのオン／オフ、棒／膜の
    /// レインボーをすぐ変えられる
    private var waveformChip: some View {
        Button { showWaveformSettings = true } label: {
            HStack(spacing: 3) {
                Image(systemName: "waveform")
                    .font(.system(size: 10, weight: .semibold))
                Text(waveformStyle.label)
                    .font(.caption)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .semibold))
            }
            .foregroundColor(Color.white.opacity(0.75))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(Color.white.opacity(0.12))
            .clipShape(Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(LK("波形表示を変更"))
    }

    private var waveformSettingsView: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(LK("波形"), selection: Binding(
                        get: { waveformStyle },
                        set: { setWaveformStyle($0) })) {
                        ForEach(MusicWaveformStyle.allCases,
                                id: \.self) { style in
                            Text(style.label).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                }
                Section {
                    Toggle(LK("アートワーク"), isOn: Binding(
                        get: { waveformArtworkOn },
                        set: { setWaveformArtworkOn($0) }))
                    Picker(L("アートワーク位置"), selection: Binding(
                        get: { artworkPosition },
                        set: { setArtworkPosition($0) })) {
                        ForEach(WaveformArtworkPosition.allCases,
                                id: \.self) { position in
                            Text(position.label).tag(position)
                        }
                    }
                    Toggle(LK("棒レインボー"), isOn: Binding(
                        get: { waveformRainbowOn },
                        set: { setWaveformRainbowOn($0) }))
                    Toggle(LK("膜レインボー"), isOn: Binding(
                        get: { membraneRainbowOn },
                        set: { setMembraneRainbowOn($0) }))
                }
                Section {
                    Picker(L("膜の粒子数"), selection: Binding(
                        get: { membraneParticles },
                        set: { setMembraneParticles($0) })) {
                        ForEach(MembraneParticleLevel.allCases,
                                id: \.self) { level in
                            Text(level.label).tag(level)
                        }
                    }
                    Picker(L("膜の解像度"), selection: Binding(
                        get: { membraneResolution },
                        set: { setMembraneResolution($0) })) {
                        ForEach(MembraneResolutionLevel.allCases,
                                id: \.self) { level in
                            Text(level.label).tag(level)
                        }
                    }
                    Picker(L("膜のfps"), selection: Binding(
                        get: { membraneFPS },
                        set: { setMembraneFPS($0) })) {
                        ForEach(MembraneFPSLevel.allCases,
                                id: \.self) { level in
                            Text(level.label).tag(level)
                        }
                    }
                }
            }
            .navigationTitle(LK("波形"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("閉じる")) {
                        showWaveformSettings = false
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }

    private static let waveformStyleKey = "ytlite.musicWaveformStyle"
    private static let waveformArtworkKey =
        "ytlite.musicWaveformArtworkOn"
    private static let waveformRainbowKey =
        "ytlite.musicWaveformRainbowOn"
    private static let membraneRainbowKey =
        "ytlite.musicMembraneRainbowOn"
    private static let artworkPositionKey =
        "ytlite.musicArtworkPosition"
    private static let membraneParticlesKey =
        "ytlite.musicMembraneParticles"
    private static let membraneResolutionKey =
        "ytlite.musicMembraneResolution"
    private static let membraneFPSKey =
        "ytlite.musicMembraneFPS"

    private func setWaveformStyle(_ style: MusicWaveformStyle) {
        // 波形／アートワークのレイヤーの挿入・取り外しを
        // フェードで切り替える
        withAnimation(.easeInOut(duration: 0.3)) {
            waveformStyle = style
        }
        UserDefaults.standard.set(style.rawValue,
                                  forKey: Self.waveformStyleKey)
        updateWaveformAnalyzer()
    }

    /// FFT解析を回すか。波形が見えている時だけに限るが、
    /// 膜は遷移中レイヤー自体を外すため、解析は遷移の
    /// 間も続けて、展開しきった時に最新値から再開
    /// できるようにする。
    /// ミニ表示（展開度0）・歌詞表示中・Musicを離れて
    /// いる間は解析を止める。シート表示中は止めない
    /// （FFTは軽く、閉じた瞬間から最新値で動くため。
    /// 膜の描画だけシート中は止める）
    private var waveformAnalyzing: Bool {
        scenePhase == .active
            && isPresented && !showLyrics
            && !showMusicComments && player.isPlaying
            && (nowPlayingProgress > 0.55
                || (waveformStyle == .membrane
                    && nowPlayingProgress > 0.01))
    }

    /// 音声タップは常時付けっぱなしにし（棒→オフでも
    /// 外さない）、FFT解析だけwaveformAnalyzingの時に限る。
    /// audioMixには触らない（再生中に付け外しすると
    /// 一瞬無音になるため）。通常動画の再生中にその
    /// アイテムへタップを付けないよう、Musicの曲が
    /// 現在の時だけアイテムを渡す
    private func updateWaveformAnalyzer() {
        WaveformAnalyzer.shared.setEnabled(
            waveformStyle != .off,
            analyzing: waveformAnalyzing,
            currentItem: currentTrack != nil
                ? player.player.currentItem : nil)
    }

    private func setWaveformArtworkOn(_ on: Bool) {
        withAnimation(.easeInOut(duration: 0.3)) {
            waveformArtworkOn = on
        }
        UserDefaults.standard.set(on,
                                  forKey: Self.waveformArtworkKey)
    }

    private func setArtworkPosition(
        _ position: WaveformArtworkPosition) {
        withAnimation(.easeInOut(duration: 0.3)) {
            artworkPosition = position
        }
        UserDefaults.standard.set(
            position.rawValue,
            forKey: Self.artworkPositionKey)
    }

    private func setWaveformRainbowOn(_ on: Bool) {
        waveformRainbowOn = on
        UserDefaults.standard.set(on,
                                  forKey: Self.waveformRainbowKey)
    }

    private func setMembraneRainbowOn(_ on: Bool) {
        membraneRainbowOn = on
        UserDefaults.standard.set(on,
                                  forKey: Self.membraneRainbowKey)
    }

    private func setMembraneParticles(
        _ level: MembraneParticleLevel) {
        membraneParticles = level
        UserDefaults.standard.set(
            level.rawValue,
            forKey: Self.membraneParticlesKey)
    }

    private func setMembraneResolution(
        _ level: MembraneResolutionLevel) {
        membraneResolution = level
        UserDefaults.standard.set(
            level.rawValue,
            forKey: Self.membraneResolutionKey)
    }

    private func setMembraneFPS(_ level: MembraneFPSLevel) {
        membraneFPS = level
        UserDefaults.standard.set(level.rawValue,
                                  forKey: Self.membraneFPSKey)
    }

    /// 提供元の手動選択。設定順に全提供元を並べ、設定で
    /// OFFのものも手動なら取得できる（その旨を表示）。
    /// この曲で取得を試して取れなかった提供元は押せない。
    /// 先頭の「自動」で設定順の取得に戻る（取り直しもここ）
    private var lyricsProviderPickerView: some View {
        NavigationStack {
            List {
                if let track = currentTrack {
                    let manual = manualLyricsProviders[track.id]
                    let displayed = lyricsCache[track.id]?.provider
                    let autoDetail = manual == nil
                        ? lyricsCache[track.id]?.providerName
                            .map { Lf("現在: %@", "\($0)") }
                            ?? L("設定→歌詞の取得順で取得")
                        : L("設定→歌詞の取得順で取得")
                    Section {
                        interludeStylePicker
                            .listRowBackground(Color.clear)
                        Toggle(isOn: Binding(
                            get: { lyricsWordSyncOn },
                            set: { setLyricsWordSyncOn($0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: L("推定で単語同期"))
                                    .foregroundColor(.white)
                                Text(lyricsWordSyncOn
                                     ? L("単語時刻が無い行は推定で色を進める")
                                     : L("オフ：単語時刻がある行だけ文字追従"))
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                        }
                        .tint(YTColor.red)
                        .listRowBackground(Color.clear)
                    }
                    Section(LK("歌詞の誤差調整")) {
                        lyricsOffsetRow(track)
                    }
                    Section {
                        Button {
                            selectLyricsProvider(nil, track: track)
                        } label: {
                            lyricsProviderRow(
                                name: L("自動（設定順）"),
                                detail: autoDetail,
                                selected: manual == nil,
                                displayed: false,
                                loading: manual == nil
                                    && lyricsLoadingID == track.id)
                        }
                        .listRowBackground(Color.clear)
                    }
                    Section(LK("提供元")) {
                        ForEach(Settings.lyricsProviderOrder) {
                            provider in
                            let unavailable =
                                lyricsUnavailableProviders[track.id]?
                                    .contains(provider) == true
                                && displayed != provider
                            HStack(spacing: 2) {
                            Button {
                                selectLyricsProvider(provider,
                                                     track: track)
                            } label: {
                                lyricsProviderRow(
                                    name: provider.displayName,
                                    detail: provider.detail
                                        + (Settings
                                            .disabledLyricsProviders
                                            .contains(provider)
                                           ? L("・設定OFF") : "")
                                        + (unavailable
                                           ? L("・取得できませんでした")
                                           : ""),
                                    selected: manual == provider,
                                    displayed: manual == nil
                                        && displayed == provider,
                                    unavailable: unavailable,
                                    loading: manual == provider
                                        && lyricsLoadingID
                                            == track.id)
                            }
                            .disabled(unavailable)
                            SettingsInfoButton {
                                lyricsInfoProvider = provider
                            }
                            }
                            .listRowBackground(Color.clear)
                        }
                    }
                } else {
                    Text(verbatim: L("再生中の曲がありません"))
                        .foregroundColor(.gray)
                        .listRowBackground(Color.clear)
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .navigationTitle(LK("歌詞の提供元"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("閉じる")) {
                        showLyricsProviderPicker = false
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        .sheet(item: Binding(
            get: { lyricsInfoProvider },
            set: { lyricsInfoProvider = $0 })) { provider in
            LyricsProviderInfoSheet(provider: provider) {
                lyricsInfoProvider = nil
            }
            .ytSheetContentWidth()
            .preferredColorScheme(.dark)
        }
    }

    /// 提供元シート最上層の誤差調整。±0.1秒ずつ、
    /// 正で歌詞を早め、負で遅らせる。曲ごとに保存する
    private func lyricsOffsetRow(_ track: VideoItem) -> some View {
        let offset = lyricsOffsets[track.id] ?? 0
        let valueText = offset == 0
            ? L("0.0秒")
            : String(format: L("%+.1f秒（%@）"), offset,
                     offset > 0 ? L("早める") : L("遅らせる"))
        return HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: L("タイミング")).foregroundColor(.white)
                Text(verbatim: L("同期歌詞のずれを直す"))
                    .font(.caption).foregroundColor(.gray)
            }
            Spacer()
            Button {
                adjustLyricsOffset(track, by: -0.1)
            } label: {
                Image(systemName: "minus.circle.fill")
                    .font(.title2)
                    .foregroundColor(offset <= -10
                                     ? .gray : .white)
            }
            .buttonStyle(.borderless)
            .disabled(offset <= -10)
            .accessibilityLabel(LK("歌詞を0.1秒遅らせる"))
            Text(valueText)
                .font(.body.monospacedDigit())
                .foregroundColor(.white)
                .frame(minWidth: 92)
            Button {
                adjustLyricsOffset(track, by: 0.1)
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.title2)
                    .foregroundColor(offset >= 10
                                     ? .gray : .white)
            }
            .buttonStyle(.borderless)
            .disabled(offset >= 10)
            .accessibilityLabel(LK("歌詞を0.1秒早める"))
        }
        .listRowBackground(Color.clear)
    }

    private func adjustLyricsOffset(_ track: VideoItem,
                                    by delta: Double) {
        // 0.1刻みの浮動小数誤差を丸めて±10秒に収める
        let raw = ((lyricsOffsets[track.id] ?? 0) + delta) * 10
        let next = min(max(raw.rounded() / 10, -10), 10)
        if next == 0 {
            lyricsOffsets[track.id] = nil
        } else {
            lyricsOffsets[track.id] = next
        }
        saveLyricsOffsets()
    }

    private static let lyricsOffsetKey =
        "ytlite.musicLyricsOffsets"

    private func saveLyricsOffsets() {
        let excess = lyricsOffsets.count - 300
        if excess > 0 {
            for key in Array(lyricsOffsets.keys.prefix(excess)) {
                lyricsOffsets[key] = nil
            }
        }
        // ±0.1秒ボタンの連打で辞書全量を毎回書かない。
        // 0.6秒止まったら最後の状態だけ保存する
        state.lyricsState.lyricsOffsetSaveTask?.cancel()
        state.lyricsState.lyricsOffsetSaveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(
                lyricsOffsets, forKey: Self.lyricsOffsetKey)
        }
    }

    private static let lyricsWordSyncKey =
        "ytlite.musicLyricsWordSyncOn"

    private func setLyricsWordSyncOn(_ on: Bool) {
        lyricsWordSyncOn = on
        UserDefaults.standard.set(on,
                                  forKey: Self.lyricsWordSyncKey)
    }

    private func lyricsProviderRow(name: String, detail: String,
                                   selected: Bool,
                                   displayed: Bool,
                                   unavailable: Bool = false,
                                   loading: Bool = false)
        -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .foregroundColor(unavailable ? .gray : .white)
                Text(detail)
                    .font(.caption).foregroundColor(.gray)
            }
            Spacer()
            if loading {
                // シートは取得できた時だけ閉じるため、
                // 待ち時間はここで分かるようにする
                ProgressView()
                    .controlSize(.small)
                    .tint(.gray)
            } else if displayed {
                Text(verbatim: L("表示中"))
                    .font(.caption).foregroundColor(.gray)
            }
            if selected {
                Image(systemName: "checkmark")
                    .font(.body.bold())
                    .foregroundColor(YTColor.red)
            }
        }
        .opacity(unavailable ? 0.45 : 1)
        .contentShape(Rectangle())
    }

    /// 提供元を手動で切り替える（nilで自動に戻す）。
    /// 選択は曲ごとに保存し、次に聴く時もその提供元で取る。
    /// シートは押しただけでは閉じず、取得できた時だけ
    /// 閉じる（loadLyrics側で閉じる）。失敗したら開いた
    /// ままにして、別の提供元を選び直せるようにする
    private func selectLyricsProvider(_ provider: LyricsProvider?,
                                      track: VideoItem) {
        // 取得できなかった提供元は押せない（ボタン側でも
        // 無効化しているが、表示が古い場合の保険）
        if let provider,
           lyricsUnavailableProviders[track.id]?
               .contains(provider) == true,
           lyricsCache[track.id]?.provider != provider {
            return
        }
        let manual = manualLyricsProviders[track.id]
        if provider == manual {
            if lyricsLoadingID == track.id {
                // 取得中なら結果を待つ。成功したら閉じる
                state.lyricsState.lyricsPickerPendingTrackID = track.id
                return
            }
            if lyricsCache[track.id] != nil {
                // 同じ選択で取得済みなら取り直さず閉じる
                showLyricsProviderPicker = false
                return
            }
            // 取得失敗のままなら再試行する（下へ落ちる）
        }
        // オフラインでは切り替えず、取得も失敗記録もしない
        // （選択・表示は今のまま。オンラインに戻ってから
        // 選び直せば取れる）。シートは開いたままにする
        if musicCache.isOffline {
            showToast(L(Settings.offlineModeEnabled
                        ? "オフラインモードです"
                        : "オフラインです"))
            return
        }
        if let provider {
            manualLyricsProviders[track.id] = provider
        } else {
            manualLyricsProviders[track.id] = nil
        }
        saveManualLyricsProviders()
        lyricsFailedIDs.remove(track.id)
        state.lyricsState.lyricsPickerPendingTrackID = track.id
        loadLyrics(track, force: true)
    }

    private static let lyricsProviderKey =
        "ytlite.musicLyricsProviders"

    private func saveManualLyricsProviders() {
        // 無制限に溜めない（超えたら古い分から落とす。
        // 辞書の順は不定のため、落とす対象は任意）
        let excess = manualLyricsProviders.count - 300
        if excess > 0 {
            for key in Array(manualLyricsProviders.keys
                .prefix(excess)) {
                manualLyricsProviders[key] = nil
            }
        }
        state.lyricsState.lyricsProviderSaveTask?.cancel()
        state.lyricsState.lyricsProviderSaveTask = Task {
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            UserDefaults.standard.set(
                manualLyricsProviders.mapValues(\.rawValue),
                forKey: Self.lyricsProviderKey)
        }
    }

    /// 間奏表示の切替（オフ／ドット／進捗バー）。
    /// 歌詞シート内、推定で単語同期トグルの上に置く。
    /// 波形シートと同じPicker segmented形式
    private var interludeStylePicker: some View {
        Picker(LK("間奏"), selection: $interludeStyle) {
            Text(L("オフ")).tag("off")
            Text(L("ドット")).tag("dots")
            Text(L("進捗バー")).tag("bar")
        }
        .pickerStyle(.segmented)
    }

    @ViewBuilder
    private func lyricsView(_ track: VideoItem) -> some View {
        VStack(spacing: 0) {
        // ZStackで包んで外側の寸法を固定する。Groupのままだと
        // 中身が親VStackの子として扱われ、歌詞が出る時の
        // 高さ変化とアニメーションが曲名・操作系へ伝播する
        ZStack {
        if let lyrics = lyricsCache[track.id],
           !lyrics.lines.isEmpty {
            SyncedLyricsView(player: player, lines: lyrics.lines,
                             footer: lyrics.footer,
                             offset: lyricsOffsets[track.id] ?? 0,
                             wordSyncOn: lyricsWordSyncOn)
                // 曲ごとに作り直し、前曲のスクロール位置と
                // 現在行を持ち越さない
                .id(track.id)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
        } else if let lyrics = lyricsCache[track.id] {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(lyrics.text)
                        .font(.body)
                        .foregroundColor(.white)
                        .lineSpacing(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if let footer = lyrics.footer {
                        Text(footer)
                            .font(.caption).foregroundColor(.gray)
                    }
                }
                .padding(.horizontal, 28)
                .padding(.vertical, 20)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        } else if lyricsFailedIDs.contains(track.id) {
            VStack {
                Spacer()
                Text(verbatim: L("歌詞がありません"))
                    .font(.footnote).foregroundColor(.gray)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        } else if musicCache.isOffline {
            // オフラインでは取得しないため、スケルトンの
            // ままにせずオフライン表示にする（コメントと
            // 同じ文言）
            VStack {
                Spacer()
                Text(verbatim: L(Settings.offlineModeEnabled
                                 ? "オフラインモードです"
                                 : "オフラインです"))
                    .font(.footnote).foregroundColor(.gray)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .transition(.opacity)
        } else {
            // スケルトンは12行ぶんの最小高さを持つため、
            // そのまま置くと歌詞領域を超えて下の操作系を
            // 押してしまう。overlayにしてレイアウト寸法へ
            // 影響させず、はみ出しは切り取る
            Color.clear
                .overlay(alignment: .topLeading) {
                    LyricsLoadingSkeleton()
                }
                .clipped()
                .transition(.opacity)
        }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(.easeOut(duration: 0.35),
                   value: lyricsCache[track.id] == nil
                       ? (lyricsFailedIDs.contains(track.id)
                          ? "failed" : "loading")
                       : "loaded")
        }
    }

    /// コメント表示。歌詞と同じ枠へアートワークと
    /// 差し替えて出す。取得済み分は通常動画と同じ
    /// コメント一覧を閲覧のみ・背景透明で流用し、
    /// 再生画面の白文字に合わせてダーク配色へ固定する
    @ViewBuilder
    private func musicCommentsView(_ track: VideoItem)
        -> some View {
        ZStack {
            if state.commentsState.loadedTrackID == track.id,
               !state.commentsState.comments.isEmpty {
                CommentsSheetView(
                    comments: state.commentsState.comments,
                    countText: state.commentsState.countText,
                    videoID: track.id,
                    continuation: state.commentsState.continuation,
                    initialContinuation:
                        state.commentsState.initialContinuation,
                    initialSortTokens: state.commentsState.sortTokens,
                    onSeek: { player.seek(to: $0) },
                    readOnly: true,
                    transparentBackground: true,
                    edgeFade: true,
                    externalRetained:
                        state.commentsState.retained)
                    // 曲ごとに作り直す。スクロール位置・
                    // 追加取得分・チップ選択は保持箱側にあり、
                    // 同じ曲の開き直しではそのまま戻る
                    // （曲切替時は保持箱をリセット済み）
                    .id(track.id)
                    .environment(\.colorScheme, .dark)
                    .transition(.opacity)
            } else if state.commentsState.loadedTrackID == track.id
                        || state.commentsState.failedTrackIDs
                            .contains(track.id) {
                VStack {
                    Spacer()
                    Text(verbatim: L("コメントがありません"))
                        .font(.footnote).foregroundColor(.gray)
                    Spacer()
                }
                .transition(.opacity)
            } else if musicCache.isOffline {
                VStack {
                    Spacer()
                    Text(verbatim: L(Settings.offlineModeEnabled
                                     ? "オフラインモードです"
                                     : "オフラインです"))
                        .font(.footnote).foregroundColor(.gray)
                    Spacer()
                }
                .transition(.opacity)
            } else {
                // 取得中はくるくるではなく、コメント一覧と
                // 同じ形のスケルトン（取得完了時の跳ね防止）。
                // スケルトンは6行ぶんの最小高さを持つため、
                // そのまま置くとコメント領域を超えて下の
                // 操作系を押してしまう。歌詞スケルトンと
                // 同じくoverlayにしてレイアウト寸法へ影響
                // させず、はみ出しは切り取る
                Color.clear
                    .overlay(alignment: .topLeading) {
                        MusicCommentsLoadingSkeleton()
                    }
                    .clipped()
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .animation(.easeOut(duration: 0.35),
                   value: state.commentsState.loadedTrackID == track.id
                       ? "loaded"
                       : (state.commentsState.failedTrackIDs
                              .contains(track.id)
                          ? "failed" : "loading"))
    }

    /// コメント取得。開いた時（と開いたまま曲が
    /// 変わった時）だけ走る。watch（WEB next）で
    /// コメント用トークンを取り、続けて本文を取る
    /// 2通信で、同じ曲の開き直しでは保持分を使う
    private func loadMusicComments(_ track: VideoItem) {
        let commentsState = state.commentsState
        let id = track.id
        // 曲が変わっていたら表示状態を初期化する
        // （先頭・人気順から）。同じ曲の開き直しでは
        // スクロール位置・追加取得分・チップ選択を保つ
        if commentsState.retainedTrackID != id {
            commentsState.retained.reset()
            commentsState.retainedTrackID = id
        }
        // オフラインでは取得せず、失敗としても覚えない
        // （戻った時に開き直せば取れる）
        guard !musicCache.isOffline,
              commentsState.loadedTrackID != id,
              commentsState.loadingTrackID != id,
              !commentsState.failedTrackIDs.contains(id)
        else { return }
        commentsState.generation += 1
        let generation = commentsState.generation
        commentsState.loadingTrackID = id
        Task {
            var loaded: [CommentItem] = []
            var nextToken: String?
            var initialToken: String?
            var sortTokens: CommentSortTokens?
            var countText: String?
            var succeeded = false
            if let page = try? await dataAPI.watch(videoID: id) {
                initialToken = page.commentsContinuation
                sortTokens = page.commentsSortTokens
                if let token = page.commentsContinuation {
                    if let fetched = try? await dataAPI
                        .commentsPage(continuation: token) {
                        loaded = fetched.comments
                        nextToken = fetched.continuation
                        sortTokens = fetched.sortTokens
                            ?? sortTokens
                        countText = fetched.commentCount.map {
                            Format.compactCount($0)
                        }
                        succeeded = true
                    }
                } else {
                    // コメント無効の曲。トークンが無いこと
                    // 自体が答えなので失敗扱いにしない
                    succeeded = true
                }
            }
            // 曲送りで古くなった取得は捨てる
            guard commentsState.generation == generation
            else { return }
            if commentsState.loadingTrackID == id {
                commentsState.loadingTrackID = nil
            }
            if succeeded {
                commentsState.comments = loaded
                commentsState.loadedTrackID = id
                commentsState.continuation = nextToken
                commentsState.initialContinuation = initialToken
                commentsState.sortTokens = sortTokens
                commentsState.countText = countText
            } else {
                if commentsState.failedTrackIDs.count > 100 {
                    commentsState.failedTrackIDs = []
                }
                commentsState.failedTrackIDs.insert(id)
            }
        }
    }

    /// シャッフル切替でキュー自体を並び替える。オンでは
    /// 現在曲を先頭に固定し、残り全部を混ぜる（次曲は
    /// その並びの順送りで、シートの並び＝再生順になる）。
    /// オフではシャッフル前の並び（プレイリストの
    /// デフォルト順）に戻し、現在位置も元の位置へ移す
    private func toggleShuffleReorderingQueue() {
        shuffleOn.toggle()
        if !shuffleOn {
            restoreQueueBeforeShuffle()
            return
        }
        // 保存分が今のキューと対応しない（曲の追加・削除や
        // 別キューへの切替を挟んだ）場合は、今の並びで
        // 取り直す。古い保存分を残すとオフ時に戻せない
        if let saved = state.queueState.queueBeforeShuffle,
           saved.count != queue.count
               || Set(saved.map(\.id)) != Set(queue.map(\.id)) {
            state.queueState.queueBeforeShuffle = nil
            state.queueState.queueSourcesBeforeShuffle = nil
            state.queueState.queueOrderBeforeShuffle = nil
        }
        if state.queueState.queueBeforeShuffle == nil {
            state.queueState.queueBeforeShuffle = queue
            state.queueState.queueSourcesBeforeShuffle =
                queueSourceBrowseIDs
        }
        guard queue.indices.contains(queueIndex) else { return }
        withAnimation(.easeInOut(duration: 0.3)) {
            var rest = Array(queue.indices)
            rest.remove(at: queueIndex)
            rest.shuffle()
            let order = [queueIndex] + rest
            let oldQueue = queue
            let oldSources = queueSourceBrowseIDs
            queue = order.map { oldQueue[$0] }
            if oldSources.count == oldQueue.count {
                queueSourceBrowseIDs = order.map {
                    oldSources[$0]
                }
            }
            queueIndex = 0
            // 既にシャッフル済みのキューを混ぜ直した
            // 場合は、既存の対応表と合成して保存分
            // 基準の位置を保つ
            if let previous = state.queueState
                .queueOrderBeforeShuffle,
               previous.count == order.count {
                state.queueState.queueOrderBeforeShuffle =
                    order.map { previous[$0] }
            } else {
                state.queueState.queueOrderBeforeShuffle = order
            }
        }
    }

    private func restoreQueueBeforeShuffle() {
        guard let saved = state.queueState.queueBeforeShuffle,
              saved.count == queue.count,
              Set(saved.map(\.id)) == Set(queue.map(\.id))
        else {
            // 対応しない保存分は捨てる（残すと次に
            // シャッフルを入れた時に古い並びを掴む）
            state.queueState.queueBeforeShuffle = nil
            state.queueState.queueSourcesBeforeShuffle = nil
            state.queueState.queueOrderBeforeShuffle = nil
            return
        }
        let currentID = queue.indices.contains(queueIndex)
            ? queue[queueIndex].id : nil
        // 重複曲では対応表で元の位置を特定する。
        // キューが途中で変わって対応が崩れていたら
        // ID検索へ落とす
        let mappedIndex = state.queueState
            .queueOrderBeforeShuffle.flatMap { order -> Int? in
                guard order.count == queue.count,
                      order.indices.contains(queueIndex)
                else { return nil }
                let index = order[queueIndex]
                guard saved.indices.contains(index),
                      saved[index].id == currentID
                else { return nil }
                return index
            }
        withAnimation(.easeInOut(duration: 0.3)) {
            queue = saved
            if let sources =
                state.queueState.queueSourcesBeforeShuffle,
               sources.count == saved.count {
                queueSourceBrowseIDs = sources
            }
            if let mappedIndex {
                queueIndex = mappedIndex
            } else if let currentID,
               let index = saved.firstIndex(
                   where: { $0.id == currentID }) {
                queueIndex = index
            }
        }
        state.queueState.queueBeforeShuffle = nil
        state.queueState.queueSourcesBeforeShuffle = nil
        state.queueState.queueOrderBeforeShuffle = nil
    }

    private var queueView: some View {
        MusicQueueSheetView(
            queueState: state.queueState,
            player: player,
            artworkURL: { artwork($0, size: 256) },
            onSelect: { index in
                // キューから選んだ再生が最新。取得待ちの
                // シャッフル開始等で後から上書きしない
                invalidatePendingPlaybackRequest()
                showQueue = false
                if musicCache.isOffline,
                   queue.indices.contains(index),
                   musicCache.fileURL(
                       for: queue[index].id) == nil {
                    // オフライン時は未キャッシュ曲を選んでも
                    // キャッシュ済み曲だけ再生する
                    queueIndex = index
                    let hasCached = queue.indices.contains {
                        musicCache.fileURL(
                            for: queue[$0].id) != nil
                    }
                    guard hasCached else {
                        showToast(L(
                            "オフラインではキャッシュ済みの曲だけ再生できます"))
                        return
                    }
                    showToast(L(
                        "オフラインのためキャッシュ済みの曲を再生します"))
                    playNext(auto: false)
                    return
                }
                queueIndex = index
                startCurrent()
            },
            onDelete: { removeFromQueue(at: $0) },
            onShuffle: { toggleShuffleReorderingQueue() },
            onRepeat: { repeatMode = (repeatMode + 1) % 3 },
            onClose: { showQueue = false })
    }

    private func showToast(_ message: String) {
        toast = message
        // 同じ文言を続けて出した時、先のタイマーが
        // 後の表示を早く消さないよう世代で照合する
        state.chrome.toastGeneration += 1
        let generation = state.chrome.toastGeneration
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if state.chrome.toastGeneration == generation {
                toast = nil
            }
        }
    }

    private func playNextInQueue(_ item: MusicItem) {
        guard let video = item.asVideoItem else { return }
        if currentTrack == nil || queue.isEmpty {
            playQueue([item], startAt: 0)
            return
        }
        let currentID = queue[queueIndex].id
        // 再生元もqueueと並行に保つ。差し込む曲の再生元は
        // 不明（nil）で、自動キャッシュは従来判定になる
        let removedIndices = queue.indices.filter {
            queue[$0].id == video.id && queue[$0].id != currentID
        }
        queue.removeAll { $0.id == video.id && $0.id != currentID }
        // 現在曲より前を消すとキューが前に詰まるため
        // 現在位置も同じだけ戻す（戻さないと次の曲を指し、
        // 再生バーが消えて自動次曲も止まる）
        queueIndex -= removedIndices.filter {
            $0 < queueIndex
        }.count
        for index in removedIndices.reversed()
        where queueSourceBrowseIDs.indices.contains(index) {
            queueSourceBrowseIDs.remove(at: index)
        }
        let insertIndex = min(queueIndex + 1, queue.count)
        queue.insert(video, at: insertIndex)
        if queueSourceBrowseIDs.count == queue.count - 1 {
            queueSourceBrowseIDs.insert(nil, at: insertIndex)
        }
        showToast(L("次に再生します"))
    }

    private func addToQueue(_ item: MusicItem) {
        guard let video = item.asVideoItem else { return }
        if currentTrack == nil || queue.isEmpty {
            playQueue([item], startAt: 0)
            return
        }
        queue.append(video)
        if queueSourceBrowseIDs.count == queue.count - 1 {
            queueSourceBrowseIDs.append(nil)
        }
        showToast(L("キューに追加しました"))
    }

    private func removeFromQueue(at offsets: IndexSet) {
        // クロスフェード対象の次曲を消したら、その場で
        // フェードを中止して待機側も捨てる。監視の次回
        // 確認まで待つと、繰り上がった別曲が対象位置に
        // 来て変化に気付けず、消した曲へ昇格して
        // 現在曲と食い違ったまま操作できなくなる
        if player.musicCrossfadeActive,
           let targetIndex =
               state.queueState.crossfadeTargetIndex,
           offsets.contains(targetIndex) {
            player.cancelMusicCrossfade(
                discardStandby: true)
            state.queueState.crossfadeTargetIndex = nil
            state.queueState.crossfadeTargetID = nil
            state.queueState.crossfadeArmedIndex = nil
            musicCache.standbyProtectedID = nil
        }
        // 同IDの重複曲で位置を取り違えないよう、IDではなく
        // 添字で現在位置を追う
        let removedCurrent = offsets.contains(queueIndex)
        let removedBefore = offsets.filter {
            $0 < queueIndex
        }.count
        queue.remove(atOffsets: offsets)
        if queueSourceBrowseIDs.count
            == queue.count + offsets.count {
            queueSourceBrowseIDs.remove(atOffsets: offsets)
        }
        queueIndex -= removedBefore
        if queue.isEmpty {
            queueIndex = 0
            if removedCurrent {
                invalidatePendingPlaybackRequest()
                player.stop()
                musicCache.standbyProtectedID = nil
                session.currentVideo = nil
                session.isMusicTrack = false
            }
        } else if removedCurrent {
            // 再生中の曲を消したら、同じ位置に来た次の曲
            // （末尾なら前の曲）へ進める。消した曲を再生
            // し続けると現在位置と食い違いバーが消える
            invalidatePendingPlaybackRequest()
            queueIndex = min(queueIndex, queue.count - 1)
            startCurrent()
        }
    }

    private func saveToWatchLater(_ item: MusicItem) {
        guard let videoID = item.videoID else { return }
        guard Settings.isLoggedIn else {
            showToast(L("ログインが必要です"))
            return
        }
        Task {
            let ok = await dataAPI.saveToWatchLater(videoID: videoID)
            showToast(ok ? L("後で見るに保存しました") : L("保存できませんでした"))
        }
    }

    /// 曲行「…」からの手動キャッシュ追加。プレイリスト外の
    /// 曲も対象。再生中の曲は解決済み候補を再利用する
    /// キャッシュ済み曲を書き出して共有シートを出す
    private func exportCachedTrack(_ videoID: String) {
        Task { @MainActor in
            if let url = await musicCache.exportFile(
                for: videoID) {
                state.chrome.exportURL = url
            } else {
                showToast(L("書き出せませんでした"))
            }
        }
    }

    private func cacheManually(_ item: MusicItem) {
        guard let video = item.asVideoItem else {
            return
        }
        guard Settings.musicCacheEnabled else {
            showToast(L("キャッシュがオフです（設定→ダウンロード）"))
            return
        }
        showToast(L("キャッシュしています"))
        let playing = currentTrack?.id == video.id
            ? player.currentStreamCandidate : nil
        let candidate = playing?.audioOnlyFormat == true
            ? playing : nil
        Task {
            let ok = await musicCache.cacheManually(
                video: video, candidate: candidate)
            showToast(ok ? L("キャッシュしました")
                         : L("キャッシュできませんでした"))
        }
    }

    private func toggleLike(_ track: VideoItem) {
        guard !state.queueState.likeInFlightIDs.contains(track.id) else { return }
        guard Settings.isLoggedIn else {
            showToast(L("ログインが必要です"))
            return
        }
        state.queueState.likeInFlightIDs.insert(track.id)
        let liked = likedIDs.contains(track.id)
        if liked { likedIDs.remove(track.id) } else { likedIDs.insert(track.id) }
        UserDefaults.standard.set(Array(likedIDs), forKey: Self.likedKey)
        Task {
            // 付け外しは通常YouTube側と同じTVHTML5＋OAuth
            // 経路で送る。棚もTV取得
            // なので、取り消し後は棚を取り直して反映を確認する
            // 送信成功を信じる。確認取得はサーバー反映
            // 遅れで残って見え、失敗扱いに戻してしまう
            let ok = await dataAPI.rate(
                videoID: track.id, action: liked ? .remove : .like)
            state.queueState.likeInFlightIDs.remove(track.id)
            if ok {
                reflectLikeChange(track: track, liked: !liked)
            } else {
                if liked { likedIDs.insert(track.id) }
                else { likedIDs.remove(track.id) }
                UserDefaults.standard.set(Array(likedIDs),
                                          forKey: Self.likedKey)
                showToast(liked ? L("いいねを取り消せませんでした")
                                : L("いいねできませんでした"))
            }
        }
    }

    /// ハートの付け外し成功をライブラリ表示へ即座に反映する。
    /// 従来は棚・詳細一覧を更新する処理が無く、再生画面を
    /// 閉じても古い「いいねした曲」棚が残り続けた。最後の
    /// 1曲を外した場合は棚自体を消す（取得結果が空の時は
    /// 既存の棚を残す loadLibrary の仕様で消えないため）
    private func reflectLikeChange(track: VideoItem, liked: Bool) {
        // オフライン代替用の所属記録も即座に合わせる。
        // 取り消し分を残すと全件取得までオフラインの
        // 「いいねした曲」に出続ける
        if liked {
            musicCache.addLikedMembership(trackID: track.id)
        } else {
            musicCache.removeLikedMembership(
                trackID: track.id)
        }
        // クイックピック除外用の「いいねした曲」分も合わせる
        var likedTrackIDs =
            ownPlaylistTrackIDs[MusicCacheStore.likedBrowseID] ?? []
        if liked {
            if !likedTrackIDs.contains(track.id) {
                likedTrackIDs.insert(track.id, at: 0)
            }
        } else {
            likedTrackIDs.removeAll { $0 == track.id }
        }
        ownPlaylistTrackIDs[MusicCacheStore.likedBrowseID] = likedTrackIDs
        persistOwnPlaylistTrackIDs()
        var shelves = libraryShelves
        if liked, !shelves.contains(
            where: { isLikedShelf($0) }) {
            // 棚が無い状態でいいねしたら、プレイリスト行が
            // すぐ出るよう棚を作る（次回取得で置き換わる）
            shelves.insert(MusicShelf(
                title: "いいねした曲",
                items: [MusicItem(
                    id: track.id, title: track.title,
                    subtitle: track.channelTitle,
                    thumbnailURL: track.thumbnailURL,
                    videoID: track.id, browseID: nil,
                    durationText: track.durationText)]), at: 0)
            libraryShelves = shelves
        } else if let index = shelves.firstIndex(
            where: { isLikedShelf($0) }) {
            if liked {
                if !shelves[index].items.contains(
                    where: { $0.videoID == track.id }) {
                    shelves[index].items.insert(
                        MusicItem(id: track.id, title: track.title,
                                  subtitle: track.channelTitle,
                                  thumbnailURL: track.thumbnailURL,
                                  videoID: track.id, browseID: nil,
                                  durationText: track.durationText),
                        at: 0)
                    // 取得時の上限（30件）に合わせる
                    shelves[index].items = Array(
                        shelves[index].items.prefix(30))
                }
            } else {
                shelves[index].items.removeAll {
                    $0.videoID == track.id
                }
                if shelves[index].items.isEmpty {
                    shelves.remove(at: index)
                }
            }
            libraryShelves = shelves
        }
        // いいねした曲の詳細一覧を開いたまま外した場合も消す
        if !liked, let browseID = openedList?.browseID,
           browseID == MusicCacheStore.likedBrowseID
            || browseID == "VLLL" || browseID == "LL" {
            openedTracks.removeAll { $0.videoID == track.id }
        }
    }

    private static let likedKey = "ytlite.musicLikedIDs"
    private static let ownPlaylistTracksKey =
        "ytlite.musicOwnPlaylistTracks"
    private static let searchHistoryKey = "ytlite.musicSearchHistory"
    private static let myPlaylistsKey = "ytlite.musicMyPlaylists"

    /// 保存分を読み込む。表示のたびに全項目を上書きすると
    /// 共有状態の通知が飛んで全MusicViewが再評価されるため、
    /// 同じログイン状態では初回だけ読む。アカウントが
    /// 変わっていたら前アカウント分（いいね・所有曲・
    /// プレイリスト一覧）を残さず消してから読み直す。
    /// 保存キー自体はアカウント別ではないため、切替を
    /// 検知した時点で保存分も消す（次回取得で作り直る）
    private static let persistedScopeKey =
        "ytlite.musicPersistedScope"

    private func loadPersisted() {
        let scope = Auth.loginScope
        guard state.library.persistedLoadedScope != scope
        else { return }
        let savedScope = UserDefaults.standard.string(
            forKey: Self.persistedScopeKey)
        // 保存済みスコープが無い初回（移行時）は今の
        // アカウント分として扱い、既存データを消さない
        let accountChanged = savedScope != nil
            && savedScope != scope
        if accountChanged || !Settings.isLoggedIn {
            // ログアウト／切替後は前アカウントの一覧・
            // いいね・所有曲記録を残さない
            for key in [Self.myPlaylistsKey, Self.likedKey,
                        Self.ownPlaylistTracksKey] {
                UserDefaults.standard.removeObject(forKey: key)
            }
            if !myPlaylists.isEmpty { myPlaylists = [] }
            if !likedIDs.isEmpty { likedIDs = [] }
            if !ownPlaylistTrackIDs.isEmpty {
                ownPlaylistTrackIDs = [:]
            }
            if !libraryShelves.isEmpty { libraryShelves = [] }
            // 所属記録も前アカウント分を残さない
            // （オフラインのいいね／プレイリスト代替に
            // 混ざるため）。曲ファイル自体は消さない
            musicCache.clearPlaylistMemberships()
            state.library.lastLibraryLoadedAt = nil
        }
        UserDefaults.standard.set(
            scope, forKey: Self.persistedScopeKey)
        state.library.persistedLoadedScope = scope
        // 同値代入でも通知が飛ぶため、変わった時だけ書く
        func assign<T: Equatable>(
            _ value: T, get: () -> T, set: (T) -> Void) {
            if get() != value { set(value) }
        }
        if Settings.isLoggedIn {
            assign(Set(UserDefaults.standard.stringArray(
                forKey: Self.likedKey) ?? []), get: { likedIDs }, set: { likedIDs = $0 })
            assign(UserDefaults.standard.dictionary(
                forKey: Self.ownPlaylistTracksKey)
                as? [String: [String]] ?? [:],
                   get: { ownPlaylistTrackIDs }, set: { ownPlaylistTrackIDs = $0 })
            // プレイリスト一覧は保存分から出す。取得できれば
            // 更新され、失敗すればキャッシュ曲のある分だけに
            // 絞る。既に取得済みなら保存分で巻き戻さない
            if myPlaylists.isEmpty,
               let data = UserDefaults.standard.data(
                   forKey: Self.myPlaylistsKey),
               let saved = try? JSONDecoder().decode(
                   [PlaylistItem].self, from: data) {
                myPlaylists = saved
            }
        }
        assign(UserDefaults.standard.stringArray(
            forKey: Self.searchHistoryKey) ?? [],
               get: { musicSearchHistory }, set: { musicSearchHistory = $0 })
        assign(UserDefaults.standard.stringArray(
            forKey: Self.playlistOrderKey) ?? [],
               get: { playlistOrder }, set: { playlistOrder = $0 })
        assign(Set(UserDefaults.standard.stringArray(
            forKey: Self.manuallyHiddenPlaylistsKey) ?? []),
               get: { manuallyHiddenPlaylistIDs }, set: { manuallyHiddenPlaylistIDs = $0 })
        let savedProviders = UserDefaults.standard.dictionary(
            forKey: Self.lyricsProviderKey) as? [String: String]
            ?? [:]
        assign(savedProviders.compactMapValues(
            LyricsProvider.init(rawValue:)),
               get: { manualLyricsProviders }, set: { manualLyricsProviders = $0 })
        assign(UserDefaults.standard.dictionary(
            forKey: Self.lyricsOffsetKey) as? [String: Double]
            ?? [:], get: { lyricsOffsets }, set: { lyricsOffsets = $0 })
        if let savedWordSync = UserDefaults.standard.object(
            forKey: Self.lyricsWordSyncKey) as? Bool {
            assign(savedWordSync, get: { lyricsWordSyncOn }, set: { lyricsWordSyncOn = $0 })
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.waveformStyleKey) as? Int,
           let style = MusicWaveformStyle(rawValue: saved) {
            assign(style, get: { waveformStyle }, set: { waveformStyle = $0 })
        }
        if let savedArtwork = UserDefaults.standard.object(
            forKey: Self.waveformArtworkKey) as? Bool {
            assign(savedArtwork, get: { waveformArtworkOn }, set: { waveformArtworkOn = $0 })
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.artworkPositionKey) as? Int,
           let position = WaveformArtworkPosition(
               rawValue: saved) {
            assign(position, get: { artworkPosition }, set: { artworkPosition = $0 })
        }
        if let savedRainbow = UserDefaults.standard.object(
            forKey: Self.waveformRainbowKey) as? Bool {
            assign(savedRainbow, get: { waveformRainbowOn }, set: { waveformRainbowOn = $0 })
        }
        if let savedRainbow = UserDefaults.standard.object(
            forKey: Self.membraneRainbowKey) as? Bool {
            assign(savedRainbow, get: { membraneRainbowOn }, set: { membraneRainbowOn = $0 })
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.membraneParticlesKey) as? Int,
           let level = MembraneParticleLevel(rawValue: saved) {
            assign(level, get: { membraneParticles }, set: { membraneParticles = $0 })
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.membraneResolutionKey) as? Int,
           let level = MembraneResolutionLevel(
               rawValue: saved) {
            assign(level, get: { membraneResolution }, set: { membraneResolution = $0 })
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.membraneFPSKey) as? Int,
           let level = MembraneFPSLevel(rawValue: saved) {
            assign(level, get: { membraneFPS }, set: { membraneFPS = $0 })
        }
        updateWaveformAnalyzer()
        UserDefaults.standard.removeObject(
            forKey: "ytlite.musicRecentTracks")
        // 保存分から読んだ一覧（アカウント切替で消した分も
        // 含む）を小ウィジェットへ公開し直す。ライブラリ
        // 取得前でも編集候補とキャッシュ曲数が合うように
        MusicWidgetPlaylistPublisher.publish(
            playlists: myPlaylists,
            includeLiked: Settings.isLoggedIn)
    }

    /// アートワーク表示用URL。オフライン曲の保存済み
    /// アートワークがあればそれを使い、オフラインでも
    /// 表示できるようにする。保存画質が表示寸法に足りない
    /// 場合だけ、オンライン時はリモートを取り直す
    /// （寸法指定の書き換え自体はMusicArtworkURL共通）
    private func artwork(_ url: URL?, size: Int) -> URL? {
        guard let url else { return nil }
        if url.isFileURL { return url }
        if let local = musicCache.localArtwork(forRemoteURL: url),
           musicCache.isOffline || local.quality >= size {
            // 黒帯を残す曲は保存済みが切り抜き済みの
            // 可能性があるためオンライン時は取り直す
            let videoID = url.pathComponents
                .firstIndex(of: "vi")
                .flatMap { index in
                    url.pathComponents.indices
                        .contains(index + 1)
                        ? url.pathComponents[index + 1] : nil
                }
            if musicCache.isOffline
                || videoID.map({
                    !keepBlackBarIDs.contains($0)
                }) ?? true {
                return local.url
            }
        }
        return MusicArtworkURL.transform(url, size: size)
    }

    private static var lyricsCacheDir: URL {
        MusicCacheStore.lyricsCacheDirectory
    }

    private func diskLyrics(id: String) -> MusicLyrics? {
        let url = Self.lyricsCacheDir
            .appendingPathComponent(id + ".json")
        guard let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(
            MusicLyrics.self, from: data)
    }

    private func saveDiskLyrics(id: String,
                                lyrics: MusicLyrics) {
        let dir = Self.lyricsCacheDir
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(lyrics) {
            try? data.write(
                to: dir.appendingPathComponent(id + ".json"),
                options: .atomic)
            musicCache.invalidateLyricsCacheBytes()
        }
    }

    /// 歌詞メモリキャッシュへ入れる（上限30曲、LRU）。
    /// 無制限だと聴いた曲数分だけ歌詞全文が残り続ける。
    /// 現在曲は落とさない
    private func storeLyrics(_ lyrics: MusicLyrics,
                             id: String) {
        var cache = lyricsCache
        cache[id] = lyrics
        touchLRU(&state.lyricsState.lyricsCacheOrder, id: id)
        while cache.count > 30,
              let oldest = state.lyricsState
                  .lyricsCacheOrder.first(where: {
                      $0 != id && $0 != currentTrack?.id
                  }) {
            state.lyricsState.lyricsCacheOrder
                .removeAll { $0 == oldest }
            cache[oldest] = nil
            // 落とした曲の付随記録も溜めない
            lyricsFailedIDs.remove(oldest)
            lyricsUnavailableProviders[oldest] = nil
            state.lyricsState.lyricsGenerations[oldest] = nil
        }
        lyricsCache = cache
    }

    private func loadLyrics(_ track: VideoItem) {
        loadLyrics(track, force: false)
    }

    /// forceは提供元の手動切替時（キャッシュがあっても
    /// 取り直す）。手動で選んだ提供元があればその提供元
    /// だけで取り、無ければ設定順の自動取得
    private func loadLyrics(_ track: VideoItem, force: Bool) {
        let id = track.id
        let signature = Settings.lyricsProviderSignature
        if state.lyricsState.lyricsSettingsSignature != signature {
            state.lyricsState.lyricsSettingsSignature = signature
            lyricsCache = [:]
            state.lyricsState.lyricsCacheOrder = []
            lyricsFailedIDs = []
            lyricsUnavailableProviders = [:]
        }
        guard force || (lyricsCache[id] == nil
              && !lyricsFailedIDs.contains(id)
              && lyricsLoadingID != id) else { return }
        if !force, manualLyricsProviders[id] == nil,
           let cached = diskLyrics(id: id) {
            storeLyrics(cached, id: id)
            return
        }
        // オフラインでは取得せず、失敗としても覚えない
        // （ディスクキャッシュ分は上で表示済み。戻った時に
        // 開き直せば取れる）
        guard !musicCache.isOffline else {
            if state.lyricsState
                .lyricsPickerPendingTrackID == id {
                state.lyricsState
                    .lyricsPickerPendingTrackID = nil
            }
            return
        }
        let generation = (state.lyricsState.lyricsGenerations[id] ?? 0) + 1
        state.lyricsState.lyricsGenerations[id] = generation
        lyricsLoadingID = id
        // 長さは曲データ側を優先する。キューで曲が変わった
        // 直後はplayer.durationがまだ前の曲の値で、それで
        // 候補を選ぶと別バージョンの歌詞を掴んで同期が大きく
        // ずれる。player側は今の曲のものと確認できた時だけ使う
        let duration: Double
        if let seconds = track.durationSeconds, seconds > 0 {
            duration = Double(seconds)
        } else if player.currentVideoID == id, player.duration > 0 {
            duration = player.duration
        } else {
            duration = 0
        }
        // YouTube字幕は再生中動画の字幕トラックだけ使う
        // （追加のplayer取得をしないため）
        let captionTracks = player.currentVideoID == id
            ? player.captionTracks : []
        let manual = manualLyricsProviders[id]
        Task {
            let result: MusicLyrics?
            let unavailable: Set<LyricsProvider>
            if let manual {
                result = await api.lyrics(
                    provider: manual, track: track,
                    duration: duration,
                    captionTracks: captionTracks)
                unavailable = result == nil ? [manual] : []
            } else {
                let outcome = await api.lyrics(
                    track: track, duration: duration,
                    captionTracks: captionTracks)
                result = outcome.lyrics
                unavailable = outcome.unavailable
            }
            // 提供元を続けて切り替えた等で古くなった取得は捨てる
            guard state.lyricsState.lyricsGenerations[id] == generation
            else { return }
            // 取得中にオフラインになって失敗した分は、
            // 提供元の失敗として覚えない（手動選択も戻さず、
            // シートも開いたままにして選び直せるようにする）
            if result == nil, musicCache.isOffline {
                if state.lyricsState
                    .lyricsPickerPendingTrackID == id {
                    state.lyricsState
                        .lyricsPickerPendingTrackID = nil
                }
                if lyricsLoadingID == id { lyricsLoadingID = nil }
                return
            }
            // 取得できなかった提供元を覚え、手動選択シートで
            // 押せなくする。自動取得では有効な提供元分を
            // 今回の結果で置き換える（設定OFFで手動失敗した
            // 分は残す）。手動取得ではその提供元だけ更新する
            var knownUnavailable =
                lyricsUnavailableProviders[id] ?? []
            if manual == nil {
                knownUnavailable.subtract(
                    Settings.enabledLyricsProviders)
            }
            knownUnavailable.formUnion(unavailable)
            if let provider = result?.provider {
                knownUnavailable.remove(provider)
            }
            lyricsUnavailableProviders[id] =
                knownUnavailable.isEmpty ? nil : knownUnavailable
            if let result {
                storeLyrics(result, id: id)
                saveDiskLyrics(id: id, lyrics: result)
                lyricsFailedIDs.remove(id)
            } else if lyricsCache[id] != nil {
                // 切り替え先で見つからなければ今の歌詞を残す。
                // 手動選択も戻し、表示と選択を食い違わせない
                if manual != nil {
                    manualLyricsProviders[id] = nil
                    saveManualLyricsProviders()
                }
                showToast(Lf("%@では", "\(manual?.shortName ?? L("自動"))")
                          + L("歌詞が見つかりませんでした"))
            } else {
                if lyricsFailedIDs.count > 100 {
                    lyricsFailedIDs = []
                }
                lyricsFailedIDs.insert(id)
                if let manual {
                    showToast(Lf("%@では", "\(manual.shortName)")
                              + L("歌詞が見つかりませんでした"))
                }
            }
            // 提供元シートで選んで取得待ちだった場合は、
            // 取得できた時だけシートを閉じる。失敗したら
            // 開いたままにして選び直せるようにする
            // （取れなかった提供元は上の記録で押せなくなる）
            if state.lyricsState.lyricsPickerPendingTrackID == id {
                state.lyricsState.lyricsPickerPendingTrackID = nil
                if result != nil, currentTrack?.id == id {
                    showLyricsProviderPicker = false
                }
            }
            if lyricsLoadingID == id { lyricsLoadingID = nil }
        }
    }

    // MARK: - 操作

    private func open(_ item: MusicItem, siblings: [MusicItem],
                      index: Int? = nil,
                      sourceBrowseID: String? = nil) {
        if item.videoID != nil {
            // 同じ棚・一覧の曲をキューにして、選んだ曲から再生。
            // 同じ曲が複数ある一覧ではid検索だと1つ目に
            // 寄ってしまうため、タップ位置が分かればそれを使う
            let songs = siblings.filter { $0.videoID != nil }
            let start: Int
            if let index, siblings.indices.contains(index),
               siblings[index].id == item.id {
                start = siblings[..<index]
                    .filter { $0.videoID != nil }.count
            } else {
                start = songs.firstIndex { $0.id == item.id } ?? 0
            }
            playQueue(songs.isEmpty ? [item] : songs,
                      startAt: start,
                      sourceBrowseID: sourceBrowseID)
        } else if let browseID = item.browseID {
            openedList = item
            // 開き直し・閉じる・別の詳細を開くたびに進む世代。
            // 同じ詳細の開き直しでも古い取得を捨てられるよう
            // ID一致だけでなく世代でも照合する
            let generation = state.nav.openedListGeneration
            openedTracks = []
            isLoadingList = true
            Task {
                let tracks: [MusicItem]
                var likedComplete = false
                if browseID == MusicCacheStore.likedBrowseID {
                    let result = await api.likedTracks()
                    tracks = result.items
                    likedComplete = result.complete
                } else {
                    tracks = await api.tracks(browseID: browseID)
                }
                // 別のリストを開き直していたら古い結果を
                // 捨てる。表示だけでなく、キャッシュ登録・
                // 所有曲記録・いいねID更新も古い取得では
                // 行わない（新しい取得が後から上書きする）
                guard state.nav.openedListGeneration == generation,
                      openedList?.id == item.id else { return }
                registerPlaylistTracks(
                    browseID: browseID,
                    title: item.title,
                    tracks: tracks,
                    // いいね全件取得時だけ所属を置き換え、
                    // 外した曲・過去の混入を掃除する
                    replace: likedComplete)
                // 自分のプレイリスト／いいねした曲を開いた
                // 時は、クイックピック除外用の曲IDも更新する
                if browseID == MusicCacheStore.likedBrowseID {
                    recordOwnPlaylistTracks(
                        playlistID: browseID, tracks: tracks,
                        replace: likedComplete)
                    let ids = Set(tracks.compactMap { $0.videoID })
                    if likedComplete {
                        // 全件取得できた時だけサーバー一覧で
                        // 置き換える。公式側で外した曲や過去の
                        // 混入IDが残って関係ない曲にハートが
                        // 付くのを防ぐ
                        if likedIDs != ids {
                            likedIDs = ids
                            UserDefaults.standard.set(
                                Array(likedIDs),
                                forKey: Self.likedKey)
                        }
                    } else if !ids.isSubset(of: likedIDs) {
                        // 全件でない場合は追加のみ（消す方向に
                        // 使うと未取得分のハートが消える）
                        likedIDs.formUnion(ids)
                        UserDefaults.standard.set(
                            Array(likedIDs), forKey: Self.likedKey)
                    }
                } else if browseID.hasPrefix("VL"),
                          myPlaylists.contains(where: {
                              $0.id == String(browseID.dropFirst(2))
                          }) {
                    recordOwnPlaylistTracks(
                        playlistID: String(browseID.dropFirst(2)),
                        tracks: tracks)
                }
                // オフライン等で取得できなかった
                // プレイリスト／いいねした曲は、
                // キャッシュ済み曲だけで開く
                openedTracks = tracks.isEmpty && !likedComplete
                    ? cachedTracks(
                        forPlaylistBrowseID: browseID,
                        fresh: true)
                    : tracks
                isLoadingList = false
            }
        }
    }

    /// 自分のプレイリスト内の曲IDを覚えて保存する
    /// （クイックピックの除外用）。一覧取得は続きを
    /// 取っていないため、続きの分にある曲は除外できない
    private func recordOwnPlaylistTracks(
        playlistID: String, tracks: [MusicItem],
        replace: Bool = false) {
        // 取得失敗（空）で既存記録を消さない。全件取得
        // （replace）で空なら本当に空なので消す
        let ids = tracks.compactMap { $0.videoID }
        guard replace || !ids.isEmpty else { return }
        ownPlaylistTrackIDs[playlistID] = ids
        persistOwnPlaylistTrackIDs()
    }

    private func persistMyPlaylists() {
        if let data = try? JSONEncoder().encode(myPlaylists) {
            UserDefaults.standard.set(
                data, forKey: Self.myPlaylistsKey)
        }
        // 小ウィジェットの一覧・編集候補へも公開する
        MusicWidgetPlaylistPublisher.publish(
            playlists: myPlaylists,
            includeLiked: Settings.isLoggedIn)
    }

    private func persistOwnPlaylistTrackIDs() {
        UserDefaults.standard.set(
            ownPlaylistTrackIDs,
            forKey: Self.ownPlaylistTracksKey)
    }

    /// プレイリスト（いいねした曲を含む）の曲一覧を
    /// キャッシュ対象として覚える。アルバム／アーティストは
    /// プレイリストではないため対象にしない
    private func registerPlaylistTracks(browseID: String,
                                        title: String,
                                        tracks: [MusicItem],
                                        replace: Bool = false) {
        guard browseID.hasPrefix("VL") || browseID.hasPrefix("PL")
                || browseID.hasPrefix("OLAK")
                || browseID == MusicCacheStore.likedBrowseID else { return }
        musicCache.registerPlaylist(
            id: browseID,
            // いいねの所属表示名は表示言語で変わらないよう
            // 固定し、置き換え時の旧表示掃除と一致させる
            title: browseID == MusicCacheStore.likedBrowseID
                ? "いいねした曲" : title,
            trackIDs: tracks.compactMap { $0.videoID },
            replace: replace)
    }

    /// 再生が始まった曲がプレイリスト内ならキャッシュ保存を
    /// 予約する。開始直後のバッファ取得と帯域を取り合わない
    /// よう5秒置き、その間に曲が変わっていたらやめる
    /// （高速に飛ばした曲まで貯めないため）
    private func scheduleMusicCache() {
        guard let track = currentTrack else { return }
        // 保存済み曲はアートワーク未保存・画質変更分だけ補う
        if musicCache.isCached(track.id) {
            musicCache.refreshArtworkIfNeeded()
            return
        }
        // 再生元で判定する（キャッシュ保存を無効にした
        // プレイリストから
        // 再生した曲は保存せず、除外していないプレイリスト
        // からなら所属記録が無くても保存する）。
        // 早期終了は理由コードで予約診断へ残す
        // （候補なし・音声形式でない・除外・所属記録なしを
        // 区別する。ID・タイトルは含めない）
        let sourceBrowseID = currentQueueSourceBrowseID
        guard let candidate = player.currentStreamCandidate
        else {
            return
        }
        guard candidate.audioOnlyFormat else {
            return
        }
        if let skipReason = musicCache.autoCacheSkipReason(
            videoID: track.id, sourceBrowseID: sourceBrowseID) {
            let sourceKind: String
            if let sourceBrowseID {
                sourceKind = MusicCacheStore
                    .isPlaylistBrowseID(sourceBrowseID)
                    ? "playlist" : "non-playlist"
            } else {
                sourceKind = "none"
            }
            return
        }
        cacheScheduleTask?.cancel()
        cacheScheduleTask = Task {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            // 取り消しは次の曲の予約に置き換わった分なので
            // 記録せず、曲・再生元が変わった分だけ残す
            guard !Task.isCancelled else { return }
            guard currentTrack?.id == track.id,
                  player.currentVideoID == track.id,
                  currentQueueSourceBrowseID == sourceBrowseID
            else {
                return
            }
            musicCache.cacheIfEligible(
                video: track, candidate: candidate,
                sourceBrowseID: sourceBrowseID)
        }
    }

    /// 連打時は最後の1回だけ取得する（初回は即時）
    private func debounceShuffle(_ action: @escaping () -> Void) {
        let now = Date()
        let rapid = state.queueState.lastPressAt.map {
            now.timeIntervalSince($0) < 3
        } ?? false
        state.queueState.lastPressAt = now
        state.queueState.pendingShuffleTask?.cancel()
        if rapid {
            state.queueState.pendingShuffleTask = Task {
                try? await Task.sleep(
                    nanoseconds: 800_000_000)
                guard !Task.isCancelled else { return }
                state.queueState.lastShuffleAt = Date()
                action()
            }
        } else {
            state.queueState.lastShuffleAt = now
            action()
        }
    }

    private func shufflePlayPlaylist(_ playlist: PlaylistItem) {
        debounceShuffle { shufflePlayPlaylistNow(playlist) }
    }

    private func shufflePlayLiked() {
        debounceShuffle { shufflePlayLikedNow() }
    }

    /// ライブラリのプレイリストをその場でシャッフル再生する
    /// （詳細を開かずに曲一覧を取得してランダムな曲から開始）
    private func shufflePlayPlaylistNow(_ playlist: PlaylistItem) {
        // 取得待ちの間に別の再生を始めたら、この結果では
        // 再生しない（世代照合）
        let generation = beginPlaybackRequest()
        Task {
            let tracks = await api.tracks(browseID: "VL\(playlist.id)")
            guard isCurrentPlaybackRequest(generation)
            else { return }
            registerPlaylistTracks(browseID: "VL\(playlist.id)",
                                   title: playlist.title,
                                   tracks: tracks)
            recordOwnPlaylistTracks(playlistID: playlist.id,
                                    tracks: tracks)
            var songs = tracks.filter { $0.videoID != nil }
            if songs.isEmpty {
                // オフライン等で取得できない時は
                // キャッシュ済み曲だけでシャッフル再生する
                songs = cachedTracks(
                    forPlaylistBrowseID: "VL\(playlist.id)",
                    fresh: true)
            }
            guard !songs.isEmpty else {
                showToast(L("曲を取得できませんでした"))
                return
            }
            playQueue(songs,
                      startAt: Int.random(in: 0..<songs.count),
                      sourceBrowseID: "VL\(playlist.id)",
                      shuffle: true)
        }
    }

    /// 「いいねした曲」をその場でシャッフル再生する
    /// （詳細を開かずに曲一覧を取得してランダムな曲から開始。
    /// 棚表示は先頭30件までなので、行のシャッフルでは
    /// 一覧を取り直す）
    private func shufflePlayLikedNow() {
        let generation = beginPlaybackRequest()
        Task {
            let result = await api.likedTracks()
            let tracks = result.items
            guard isCurrentPlaybackRequest(generation)
            else { return }
            registerPlaylistTracks(
                browseID: Self.likedPlaylistID,
                title: "いいねした曲", tracks: tracks,
                replace: result.complete)
            recordOwnPlaylistTracks(
                playlistID: Self.likedPlaylistID, tracks: tracks,
                replace: result.complete)
            var songs = tracks.filter { $0.videoID != nil }
            if songs.isEmpty {
                songs = cachedTracks(
                    forPlaylistBrowseID: Self.likedPlaylistID,
                    fresh: true)
            }
            guard !songs.isEmpty else {
                showToast(L("曲を取得できませんでした"))
                return
            }
            playQueue(songs,
                      startAt: Int.random(in: 0..<songs.count),
                      sourceBrowseID: Self.likedPlaylistID,
                      shuffle: true)
        }
    }

    /// Music表示時の初期タブ取得。初期タブがライブラリの
    /// 間はホーム取得を始めず、ライブラリだけを取る
    /// （ホームはホームタブを開いた時に取る）。
    /// ショートカットのコールド起動では再生開始後に呼ばれる
    private func loadInitialMusicTabIfNeeded() {
        loadMusicHomeIfNeeded()
        if tab == 2 {
            Task { await loadLibrary() }
        }
    }

    /// Music表示時のホーム取得（初回だけ、ホームタブ
    /// 表示中のみ）。保存分の読み込み自体は初期タブが
    /// ライブラリでも必要なので常に行う
    private func loadMusicHomeIfNeeded() {
        // 旧キャッシュのアートワーク補完・画質変更分の
        // 取り直し（失敗分はセッション内で繰り返さない）
        musicCache.refreshArtworkIfNeeded()
        loadPersisted()
        if tab == 0, !didLoadHome {
            didLoadHome = true
            Task { await loadHome() }
        }
    }

    /// ショートカット（App Intents）からの操作を実行する。
    /// 再生系はRootViewがMusic画面を開いた上でここへ来る
    private func handleShortcutCommand() {
        guard let command = shortcutCenter.consume() else { return }
        switch command {
        case .playPlaylist(let id, let shuffle, _):
            if id == Self.cachedPlaylistID {
                // 「オフライン」はサーバー取得なしで
                // キャッシュ済み曲をそのまま再生する
                // （全件変換は1回だけ行う）
                let tracks = cachedTracks
                guard !tracks.isEmpty else {
                    shortcutCenter.notePlaybackStartFailed(
                        "キャッシュ済みの曲なし")
                    showToast(L("キャッシュ済みの曲がありません"))
                    return
                }
                playShortcutTracks(
                    tracks, shuffle: shuffle,
                    sourceBrowseID: Self.cachedPlaylistID)
            } else {
                // 「いいねした曲」はbrowseIDそのものがIDで、
                // VL接頭辞を付けない（取得経路・キャッシュ代替・
                // 保存元判定は従来の専用アクションと同じ）
                let browseID = id == Self.likedPlaylistID
                    ? id : "VL\(id)"
                // 取得待ちの間に別の再生を始めたら捨てる
                let generation = beginPlaybackRequest()
                Task {
                    var likedComplete = false
                    var tracks: [MusicItem]
                    if id == Self.likedPlaylistID {
                        let result = await api.likedTracks()
                        tracks = result.items
                        likedComplete = result.complete
                    } else {
                        tracks = await api.tracks(
                            browseID: browseID)
                    }
                    guard isCurrentPlaybackRequest(generation)
                    else {
                        shortcutCenter.notePlaybackStartFailed(
                            "別の再生に置き換え")
                        return
                    }
                    registerPlaylistTracks(
                        browseID: browseID,
                        title: id == Self.likedPlaylistID
                            ? "いいねした曲"
                            : myPlaylists.first { $0.id == id }?.title
                                ?? L("プレイリスト"),
                        tracks: tracks,
                        replace: likedComplete)
                    if tracks.isEmpty {
                        // オフライン等で取得できない時は
                        // キャッシュ済み曲だけで再生する
                        tracks = cachedTracks(
                            forPlaylistBrowseID: browseID,
                            fresh: true)
                    }
                    playShortcutTracks(
                        tracks, shuffle: shuffle,
                        sourceBrowseID: browseID)
                }
            }
        case .nextTrack:
            // 再生中でなければ捨てる（後でMusicを開いた時に
            // 遅れて効かないように）
            guard currentTrack != nil else { return }
            playNext(auto: false)
        case .previousTrack:
            guard currentTrack != nil else { return }
            playPrevious()
        }
    }

    private func playShortcutTracks(_ tracks: [MusicItem],
                                    shuffle: Bool,
                                    sourceBrowseID: String? = nil) {
        let songs = tracks.filter { $0.videoID != nil }
        guard !songs.isEmpty else {
            shortcutCenter.notePlaybackStartFailed(
                "曲を取得できず")
            showToast(L("曲を取得できませんでした"))
            return
        }
        playQueue(songs,
                  startAt: shuffle
                      ? Int.random(in: 0..<songs.count) : 0,
                  sourceBrowseID: sourceBrowseID,
                  shuffle: shuffle)
    }

    /// 取得待ちを伴う再生開始の世代を進めて、その世代を返す。
    /// 取得完了時に世代が変わっていたら、待機中に新しい
    /// 再生操作があったとして結果を捨てる
    private func beginPlaybackRequest() -> Int {
        state.queueState.playbackRequestGeneration += 1
        return state.queueState.playbackRequestGeneration
    }

    /// 取得待ちの再生開始を無効化する（新しい再生操作が
    /// 始まった時。曲終了による自動送りでは呼ばない。
    /// 明示的に頼んだシャッフル開始を、曲が終わっただけで
    /// 取り消さないため）
    private func invalidatePendingPlaybackRequest() {
        state.queueState.playbackRequestGeneration += 1
    }

    private func isCurrentPlaybackRequest(
        _ generation: Int) -> Bool {
        state.queueState.playbackRequestGeneration == generation
    }

    /// 新しいキューで再生を始める。シャッフル状態はここで
    /// 初期化する（shuffle指定時のみオン）。呼び出し側で
    /// shuffleOnを先に立てる方式だと、通常再生の経路で
    /// 前のプレイリストのシャッフルが持ち越された
    private func playQueue(_ items: [MusicItem], startAt: Int,
                           sourceBrowseID: String? = nil,
                           shuffle: Bool = false) {
        var videos = items.compactMap { $0.asVideoItem }
        guard videos.indices.contains(startAt) else { return }
        // この再生開始が最新。取得待ちの古い開始は捨てる
        invalidatePendingPlaybackRequest()
        shuffleOn = shuffle
        // 前キューのシャッフル前並びは持ち越さない
        state.queueState.queueBeforeShuffle = nil
        state.queueState.queueSourcesBeforeShuffle = nil
        state.queueState.queueOrderBeforeShuffle = nil
        var start = startAt
        if musicCache.isOffline {
            // オフライン時は未キャッシュ曲を解決できず
            // 止まるため、プレイリスト／いいねした曲を
            // 含めキューをキャッシュ済み曲だけに絞る。
            // 開始曲が未キャッシュならシャッフル時は
            // ランダムなキャッシュ済み曲、それ以外は
            // 最初のキャッシュ済み曲から始める
            let startID = videos[startAt].id
            // 同じ曲が複数ある場合は何番目かを保つ
            let startOccurrence = videos[..<startAt]
                .filter { $0.id == startID }.count
            videos = videos.filter {
                musicCache.fileURL(for: $0.id) != nil
            }
            // 再生元は全曲共通のため、絞り込み後も同じ値を
            // 並べ直すだけでよい（下のqueue代入時）
            guard !videos.isEmpty else {
                shortcutCenter.notePlaybackStartFailed(
                    "オフラインでキャッシュ済み曲なし")
                showToast(L("オフラインではキャッシュ済みの曲だけ再生できます"))
                return
            }
            if let index = videos.indices.filter(
                { videos[$0].id == startID })
                .dropFirst(startOccurrence).first {
                start = index
            } else {
                // 選んだ曲が未キャッシュで再生できない
                // ことを伝える（シャッフル開始時は除く）
                if !shuffleOn {
                    showToast(L("オフラインのためキャッシュ済みの曲を再生します"))
                }
                start = shuffleOn
                    ? Int.random(in: 0..<videos.count) : 0
            }
        }
        if shuffle {
            // 元の並びを保存し（オフで戻す用）、開始曲を
            // 先頭に固定して残りを混ぜる。次曲はこの並びの
            // 順送りで、シートの並び＝再生順になる
            state.queueState.queueBeforeShuffle = videos
            state.queueState.queueSourcesBeforeShuffle = Array(
                repeating: sourceBrowseID, count: videos.count)
            var restIndices = Array(videos.indices)
            restIndices.remove(at: start)
            restIndices.shuffle()
            let order = [start] + restIndices
            state.queueState.queueOrderBeforeShuffle = order
            videos = order.map { videos[$0] }
            start = 0
        }
        queue = videos
        queueSourceBrowseIDs = Array(
            repeating: sourceBrowseID, count: videos.count)
        queueIndex = start
        startCurrent()
    }

    private func startCurrent() {
        guard queue.indices.contains(queueIndex) else { return }
        // 新しい再生開始で待機側は捨てられる
        // （load／loadFileが破棄する）ため保護も解く。
        // 次の待機側は監視がプリロード時に改めて守る
        musicCache.standbyProtectedID = nil
        let video = queue[queueIndex]
        session.presentedVideo = nil
        session.currentVideo = video
        session.isMusicTrack = true
        // 曲にSponsorBlockは不要（区間スキップで曲が飛ばないように）
        player.sponsorBlockEnabled = false
        player.loopEnabled = false
        musicCache.protectedID = video.id
        if let cachedURL = musicCache.fileURL(for: video.id) {
            state.queueState.pendingResolveTask?.cancel()
            // プレイリスト曲キャッシュがあれば解決なしで再生する
            // （playerリクエストも通信も出ない）
            musicCache.touch(video.id)
            // オフライン一覧経由では曲情報に長さが無いため、
            // キャッシュに覚えた実長で2倍誤認を補正する
            if let seconds = video.durationSeconds {
                musicCache.recordDuration(videoID: video.id,
                                          seconds: seconds)
            }
            player.loadFile(
                url: cachedURL, videoID: video.id,
                audioOnly: true,
                expectedDuration: (video.durationSeconds
                    ?? musicCache.durationSeconds(for: video.id))
                    .map(Double.init) ?? 0)
        } else {
            // スキップ連打時は解決をまとめ、最後の1曲だけ
            // playerリクエストを出す（bot判定対策）。
            // 直近2秒以内に解決していたら0.8秒待ってから
            // 解決し、その間に次のスキップが来たら捨てる。
            // キャッシュ済み曲は上の分岐で即再生する
            let now = Date()
            let rapid = state.queueState.lastPressAt.map {
                now.timeIntervalSince($0) < 3
            } ?? false
            state.queueState.lastPressAt = now
            state.queueState.pendingResolveTask?.cancel()
            if rapid {
                let videoID = video.id
                state.queueState.pendingResolveTask = Task {
                    try? await Task.sleep(
                        nanoseconds: 800_000_000)
                    guard !Task.isCancelled,
                          queue.indices.contains(queueIndex),
                          queue[queueIndex].id == videoID
                    else { return }
                    state.queueState.lastResolveAt = Date()
                    player.load(
                        videoID: video.id, audioOnly: true,
                        expectedDuration: video.durationSeconds
                            .map(Double.init) ?? 0,
                        musicCacheVideo: video,
                        musicCacheSourceBrowseID:
                            currentQueueSourceBrowseID)
                }
            } else {
                state.queueState.lastResolveAt = now
                player.load(
                    videoID: video.id, audioOnly: true,
                    expectedDuration: video.durationSeconds
                        .map(Double.init) ?? 0,
                    musicCacheVideo: video,
                    musicCacheSourceBrowseID:
                        currentQueueSourceBrowseID)
            }
        }
    }

    /// 自動送りで次に来る曲の添字（playNext(auto: true)と
    /// 同じ判定。リピート1曲・キュー末尾ではnil）
    private func autoNextIndex() -> Int? {
        guard !queue.isEmpty, repeatMode != 2 else { return nil }
        if musicCache.isOffline {
            let cached = queue.indices.filter {
                musicCache.fileURL(for: queue[$0].id) != nil
            }
            if let next = cached.first(
                where: { $0 > queueIndex }) {
                return next
            }
            return repeatMode == 1 ? cached.first : nil
        }
        if queueIndex + 1 < queue.count {
            return queueIndex + 1
        }
        return repeatMode == 1 ? 0 : nil
    }

    /// クロスフェード／ギャップレス監視。どちらかONの間だけ
    /// 0.5秒ごとに残り時間を見て、30秒前から次曲を
    /// プリロードする。クロスフェードONなら5秒前から
    /// フェードし、ギャップレスだけなら終端で即切り替える。
    /// 両方OFF時は待機側も捨てて従来通りの切替に戻る
    private func startCrossfadeMonitorIfNeeded() {
        player.crossfadePromotionHandler = {
            [self] videoID, queueIndex in
            handleCrossfadePromotion(
                videoID: videoID, queueIndex: queueIndex)
        }
        // OFFの間は監視タスク自体を回さない
        guard UserDefaults.standard.bool(
                forKey: Settings.musicCrossfadeKey)
                || UserDefaults.standard.bool(
                    forKey: Settings.musicGaplessKey),
              state.queueState.crossfadeMonitorTask == nil
        else { return }
        state.queueState.crossfadeMonitorTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(
                    nanoseconds: 500_000_000)
                guard !Task.isCancelled else { return }
                crossfadeMonitorTick()
            }
        }
    }

    private func crossfadeMonitorTick() {
        let queueState = state.queueState
        // シーク直後は武装を解く（終端へのシークでは
        // フェードせず通常切替にする）
        if player.seekCounter
            != queueState.crossfadeLastSeekCounter {
            queueState.crossfadeLastSeekCounter =
                player.seekCounter
            queueState.crossfadeArmedIndex = nil
        }
        // 監視タスクが掴んだビューの@AppStorageに頼らず
        // 設定値を直接読む（オンオフが即効くように）
        let crossfadeEnabled = UserDefaults.standard.bool(
            forKey: Settings.musicCrossfadeKey)
        guard crossfadeEnabled
                || UserDefaults.standard.bool(
                    forKey: Settings.musicGaplessKey)
        else { return }
        // フェード中の条件崩れ（リピート1曲への変更・
        // キュー編集で次曲が変わった等）は中止する。
        // 対象曲を消すと別曲が同じ位置へ繰り上がるため、
        // 位置だけでなく曲IDでも照合する
        if player.musicCrossfadeActive {
            let targetStillNext: Bool
            if let targetIndex =
                queueState.crossfadeTargetIndex,
               autoNextIndex() == targetIndex,
               queue.indices.contains(targetIndex) {
                targetStillNext = queue[targetIndex].id
                    == queueState.crossfadeTargetID
            } else {
                targetStillNext = false
            }
            if repeatMode == 2 || !targetStillNext {
                player.cancelMusicCrossfade(
                    discardStandby: false)
                queueState.crossfadeTargetIndex = nil
                queueState.crossfadeTargetID = nil
                queueState.crossfadeArmedIndex = nil
            }
            return
        }
        guard let track = currentTrack,
              player.currentVideoID == track.id,
              player.isPlaying, player.duration > 0,
              let nextIndex = autoNextIndex()
        else { return }
        let remaining = player.duration - player.currentTime
        guard remaining > 0 else { return }
        let next = queue[nextIndex]
        if remaining > 6.5 {
            queueState.crossfadeArmedIndex = nextIndex
        }
        if remaining <= 30 {
            // 待機側に載せたキャッシュファイルが上限削除・
            // 手動削除で消えないよう、プリロードと同時に
            // 保護対象へ入れる
            musicCache.standbyProtectedID = next.id
            player.preloadNextMusicTrack(
                video: next, queueIndex: nextIndex,
                sourceBrowseID: queueSourceBrowseIDs.indices
                    .contains(nextIndex)
                    ? queueSourceBrowseIDs[nextIndex] : nil,
                fileURL: musicCache.fileURL(for: next.id),
                expectedDuration: (next.durationSeconds
                    ?? musicCache.durationSeconds(for: next.id))
                    .map(Double.init) ?? 0)
        }
        if crossfadeEnabled, player.rate == 1,
           player.duration > 12,
           remaining <= 5.2, remaining > 0.8,
           queueState.crossfadeArmedIndex == nextIndex,
           player.beginMusicCrossfade(
               videoID: next.id, queueIndex: nextIndex,
               fadeSeconds: min(5, remaining)) {
            queueState.crossfadeTargetIndex = nextIndex
            queueState.crossfadeTargetID = next.id
            queueState.crossfadeArmedIndex = nil
        }
    }

    /// クロスフェード昇格時のキュー側更新。再生自体は
    /// Player側で切り替わっているため、ここでは位置と
    /// 表示・キャッシュ予約だけを次曲へ合わせる
    private func handleCrossfadePromotion(
        videoID: String, queueIndex promotedIndex: Int) {
        state.queueState.crossfadeTargetIndex = nil
        state.queueState.crossfadeTargetID = nil
        state.queueState.crossfadeArmedIndex = nil
        // 待機側は本線へ昇格済み。保護はprotectedID側へ
        // 移るため待機側の保護は解く
        musicCache.standbyProtectedID = nil
        // 同じ曲が複数ある場合は昇格した位置をそのまま使う。
        // フェード直前のキュー編集で位置がずれた時だけ
        // 曲IDで探し直す
        let index: Int
        if queue.indices.contains(promotedIndex),
           queue[promotedIndex].id == videoID {
            index = promotedIndex
        } else if let found = queue.firstIndex(
            where: { $0.id == videoID }) {
            index = found
        } else {
            // 昇格した曲がキューに無い（削除を取りこぼした
            // 等）。そのまま戻ると再生中の曲と現在位置が
            // 食い違い、バーも自動次曲も止まるため、
            // 本来の次曲へ進めるか、無ければ停止して
            // 現在曲を消す
            if let nextIndex = autoNextIndex() {
                queueIndex = nextIndex
                startCurrent()
            } else {
                player.stop()
                session.currentVideo = nil
                session.isMusicTrack = false
            }
            return
        }
        queueIndex = index
        let video = queue[index]
        session.presentedVideo = nil
        session.currentVideo = video
        session.isMusicTrack = true
        player.sponsorBlockEnabled = false
        player.loopEnabled = false
        musicCache.protectedID = video.id
        state.queueState.consecutiveFailureCount = 0
        if musicCache.fileURL(for: video.id) != nil {
            musicCache.touch(video.id)
            if let seconds = video.durationSeconds {
                musicCache.recordDuration(
                    videoID: video.id, seconds: seconds)
            }
        }
        scheduleMusicCache()
    }

    private func playNext(auto: Bool) {
        // 手動の次曲は取得待ちの再生開始より新しい操作。
        // 自動送り（曲終了・失敗時）では無効化しない
        if !auto { invalidatePendingPlaybackRequest() }
        guard !queue.isEmpty else { return }
        if musicCache.isOffline {
            // 再生中にオフラインになった場合も
            // 未キャッシュ曲で止まらないよう飛ばす
            let cached = queue.indices.filter {
                musicCache.fileURL(for: queue[$0].id) != nil
            }
            guard !cached.isEmpty else { return }
            // シャッフル中も並び順の順送り。未キャッシュ曲は
            // 飛ばして次のキャッシュ済み曲へ進む
            if let next = cached.first(
                where: { $0 > queueIndex }) {
                queueIndex = next
            } else if repeatMode == 1 || !auto {
                queueIndex = cached[0]
            } else {
                return // キャッシュ済み曲の末尾で停止
            }
            startCurrent()
            return
        }
        // シャッフル中も並び順の順送り（シャッフルは
        // 開始・オン時に並び自体を混ぜてある）。末尾は
        // リピート全体／手動スキップで先頭へ戻り、
        // リピートオフの自動送りでは止まる
        if queueIndex + 1 < queue.count {
            queueIndex += 1
        } else if repeatMode == 1 || !auto {
            queueIndex = 0
        } else {
            return // キュー末尾で停止
        }
        startCurrent()
    }

    private func playPrevious() {
        invalidatePendingPlaybackRequest()
        // 3秒以上進んでいたら曲頭へ（公式方式）
        if player.currentTime > 3 || queueIndex == 0 {
            player.seek(to: 0)
            if !player.isPlaying { player.play() }
            return
        }
        if musicCache.isOffline {
            // オフライン時は未キャッシュ曲を飛ばして
            // 直前のキャッシュ済み曲へ戻る
            guard let previous = queue.indices.last(where: {
                $0 < queueIndex
                    && musicCache.fileURL(
                        for: queue[$0].id) != nil
            }) else {
                player.seek(to: 0)
                if !player.isPlaying { player.play() }
                return
            }
            queueIndex = previous
        } else {
            queueIndex -= 1
        }
        startCurrent()
    }

    private func loadHome(forceRefresh: Bool = false) async {
        state.home.homeLoadGeneration += 1
        let generation = state.home.homeLoadGeneration
        let scope = Auth.loginScope
        isLoadingHome = true
        homeError = nil
        // プル更新時はライブラリ（自分のプレイリスト棚・
        // クイックピック除外用の曲ID）も並行に取り直す。
        // 従来はプレイリストが空の時しか取得せず、ホームの
        // プルでは古いままだった
        let libraryTask: Task<Void, Never>? =
            (forceRefresh && Settings.isLoggedIn)
            ? Task { await loadLibrary(forceRefresh: true) }
            : nil
        do {
            let fetched = try await api.homeShelves()
            // 古い取得結果・アカウント切替前の結果で
            // 新しい表示を上書きしない
            guard generation == state.home.homeLoadGeneration,
                  scope == Auth.loginScope
            else { return }
            shelves = fetched
            // 取得できた＝オンラインなので、オフライン時の
            // プレイリスト絞り込みを解除する
            playlistsOfflineOnly = false
            if shelves.isEmpty { homeError = L("取得できませんでした") }
        } catch {
            guard generation == state.home.homeLoadGeneration,
                  scope == Auth.loginScope
            else { return }
            homeError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
            // 失敗したら次回表示時に再試行できるようにする
            // （didLoadHomeが立ったままだと再表示しても
            // 取り直さず、エラー画面のままになる）
            if shelves.isEmpty { didLoadHome = false }
            // オフライン（圏外／オフラインモード）では
            // ライブラリ取得を待たず、保存分プレイリストを
            // キャッシュ曲がある分だけに絞る。ホームは
            // 手元の内容（オフライン／いいね／保存分）を
            // 出し、エラーだけの画面にしない
            if musicCache.isOffline, !myPlaylists.isEmpty {
                playlistsOfflineOnly = true
            }
        }
        guard generation == state.home.homeLoadGeneration,
              scope == Auth.loginScope else { return }
        isLoadingHome = false
        if forceRefresh {
            // 追加棚は取得済みを保持して開き直しても取り直さない
            // 仕様のため、プル更新では破棄する。開いている棚だけ
            // 取り直し、閉じている棚は次に開いた時に取得する
            let expandedSpecs = extraShelfSpecs.filter {
                expandedExtraShelfTitles.contains($0.title)
            }
            // 破棄前に始めた追加棚取得が古い棚を
            // 復活させないよう世代を進める
            state.home.extraShelfGeneration += 1
            extraShelves = []
            extraShelfErrors = [:]
            for spec in expandedSpecs {
                await loadExtraShelf(spec)
                guard generation
                        == state.home.homeLoadGeneration
                else { return }
            }
        }
        await libraryTask?.value
        guard generation == state.home.homeLoadGeneration,
              scope == Auth.loginScope,
              !shelves.isEmpty else { return }
        // 追加棚は、クイックピックの元曲がホーム棚だけでは
        // 足りない時だけ裏で読み込む（足りないと棚を開くまで
        // クイックピックが出なかったため）。足りている時は
        // 棚を開いた時に取得する
        if !homeShelvesFillQuickPicks {
            Task {
                for spec in extraShelfSpecs {
                    await loadExtraShelf(spec)
                }
            }
        }
        if Settings.isLoggedIn, myPlaylists.isEmpty {
            Task { await loadLibrary() }
        }
    }

    /// 追加棚1つ分の取得。折りたたみを開いた時だけ呼ばれ、
    /// その棚の検索1回分だけ通信する。取得済みの棚は
    /// 保持するので、閉じて開き直しても取り直さない
    private func loadExtraShelf(_ spec: ExtraShelfSpec) async {
        guard !loadingExtraShelfTitles.contains(spec.title),
              !extraShelves.contains(where: {
                  $0.title == spec.title
              }) else { return }
        let generation = state.home.extraShelfGeneration
        loadingExtraShelfTitles.insert(spec.title)
        extraShelfErrors[spec.title] = nil
        defer { loadingExtraShelfTitles.remove(spec.title) }
        guard let items = try? await api.search(spec.query),
              !items.isEmpty else {
            if generation == state.home.extraShelfGeneration {
                extraShelfErrors[spec.title] =
                    L("取得できませんでした")
            }
            return
        }
        // プル更新で破棄された後に古い棚を復活させない
        guard generation == state.home.extraShelfGeneration
        else { return }
        let chosen: [MusicItem]
        if spec.kind == .songs {
            let songs = items.filter { $0.videoID != nil }
            chosen = songs.count >= 4 ? songs : items
        } else if spec.kind == .albums {
            // アルバム／シングル（browse側）を優先する
            let albums = items.filter { $0.videoID == nil }
            chosen = albums.count >= 4 ? albums : items
        } else {
            let artists = items.filter { isArtistItem($0) }
            chosen = artists.count >= 4 ? artists : items
        }
        var seen = Set<String>()
        let unique = chosen.filter {
            seen.insert($0.id).inserted
        }
        guard !unique.isEmpty else {
            extraShelfErrors[spec.title] = L("取得できませんでした")
            return
        }
        extraShelves.append(MusicShelf(
            title: spec.title,
            items: Array(unique.prefix(12))))
    }

    private func suggestionRow(_ term: String) -> some View {
        HStack(spacing: 16) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(YTColor.primaryText)
                .frame(width: 22)
            Text(term)
                .font(.subheadline.bold())
                .foregroundColor(YTColor.primaryText)
                .lineLimit(1)
            Spacer()
            Image(systemName: "arrow.up.left")
                .font(.caption)
                .foregroundColor(.gray)
                .onTapGesture { query = term }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .contentShape(Rectangle())
        .onTapGesture {
            query = term
            startSearch()
        }
    }

    /// 入力中の検索候補取得（250msデバウンス、通常検索と同じ）。
    /// Music専用候補が取れない時は通常YouTubeの候補へ落とす
    private func scheduleSuggestions(for text: String) {
        suggestionTask?.cancel()
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            searchSuggestions = []
            suggestionItems = []
            suggestionsActive = false
            searchResults = []
            return
        }
        suggestionsActive = true
        suggestionTask = Task {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            let fetched = await api.suggestions(trimmed)
            guard !Task.isCancelled else { return }
            if fetched.terms.isEmpty && fetched.items.isEmpty {
                let fallback = await dataAPI.suggestions(query: trimmed)
                guard !Task.isCancelled else { return }
                searchSuggestions = fallback
                suggestionItems = []
            } else {
                searchSuggestions = fetched.terms
                suggestionItems = fetched.items
            }
        }
    }

    /// 検索開始。前の検索通信は止めてから始める。
    /// チップ連打切り替えはdebounceで最後の1回だけ送る
    private func startSearch(debounceMs: Int = 0) {
        state.search.searchTask?.cancel()
        state.search.searchTask = Task {
            if debounceMs > 0 {
                try? await Task.sleep(
                    nanoseconds: UInt64(debounceMs)
                        * 1_000_000)
                guard !Task.isCancelled else { return }
            }
            await runSearch()
        }
    }

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        // 世代を進めて、前の検索やリセット前の取得が
        // 後から結果を書き戻さないようにする
        state.search.searchGeneration += 1
        let generation = state.search.searchGeneration
        suggestionTask?.cancel()
        suggestionsActive = false
        isSearching = true
        searchError = nil
        musicSearchHistory.removeAll { $0 == text }
        musicSearchHistory.insert(text, at: 0)
        musicSearchHistory = Array(musicSearchHistory.prefix(20))
        UserDefaults.standard.set(musicSearchHistory,
                                  forKey: Self.searchHistoryKey)
        searchFocused = false
        do {
            let results = try await api.search(
                text, filter: searchFilter)
            // 取得中にリセット／再検索されていたら捨てる
            guard generation == state.search.searchGeneration else { return }
            searchResults = results
            if searchResults.isEmpty {
                searchError = L("見つかりませんでした")
            }
        } catch {
            guard generation == state.search.searchGeneration else { return }
            searchError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        if generation == state.search.searchGeneration {
            isSearching = false
        }
    }

    private func loadLibrary(forceRefresh: Bool = false) async {
        if isLoadingLibrary {
            // 取得中の強制更新（プル更新等）は捨てずに
            // 保留し、終わったら取り直す
            if forceRefresh {
                state.library.libraryRefreshPending = true
            }
            return
        }
        // タブ移動のたびに全件取り直さない。60秒以内は
        // 既存表示のまま（プル更新はforceRefreshで通る）
        if !forceRefresh,
           let last = state.library.lastLibraryLoadedAt,
           Date().timeIntervalSince(last) < 60,
           !myPlaylists.isEmpty || !libraryShelves.isEmpty {
            return
        }
        isLoadingLibrary = true
        let scope = Auth.loginScope
        defer {
            isLoadingLibrary = false
            if state.library.libraryRefreshPending {
                state.library.libraryRefreshPending = false
                Task { await loadLibrary(forceRefresh: true) }
            }
        }
        // 設定→その他で削除されたリンク追加分は先に消す
        // （サーバー分が空だと下の空上書き防止で残るため）
        let currentLinkedIDs = LinkedPlaylists.ids
        myPlaylists.removeAll {
            knownLinkedPlaylistIDs.contains($0.id)
                && !currentLinkedIDs.contains($0.id)
        }
        // 取得失敗（nil）や、既存の一覧があるのに空が返った
        // 時は既存の一覧を残す。以前は失敗も空配列で上書き
        // していたため、プル更新で一覧が消えて再度プルすると
        // 戻る、という出たり消えたりになった。
        // 曲なし等の自動非表示判定はしない（非表示は
        // ライブラリの「選択」での手動指定だけ）。中身確認の
        // 通信も無くなるため、一覧は取得でき次第そのまま出す
        var fetchedNewPlaylists = false
        // いいねした曲はプレイリスト一覧と並行に取得する
        let apiForShelves = api
        let shelvesTask = Task {
            await apiForShelves.libraryShelves()
        }
        let fetchedPlaylists = await dataAPI.myPlaylists(
            forceRefresh: forceRefresh)
        // アカウント切替前の結果で上書きしない。
        // 棚取得タスクの結果も下で同じ照合をする
        guard scope == Auth.loginScope else {
            _ = await shelvesTask.value
            return
        }
        // オフライン時だけ保存分の一覧をキャッシュ曲が
        // あるプレイリストに絞る。オンラインでの取得失敗
        // （一時的な空応答等）で絞ると、キャッシュが無い
        // プレイリストが全部消えて見えるため
        playlistsOfflineOnly = fetchedPlaylists == nil
            && musicCache.isOffline
            && !myPlaylists.isEmpty
        if let fetched = fetchedPlaylists,
           !fetched.isEmpty || myPlaylists.isEmpty {
            myPlaylists = fetched
            fetchedNewPlaylists = true
            // 削除されたプレイリスト分の除外用曲IDを掃除する
            // （いいねした曲分は残す）
            if !fetched.isEmpty {
                let currentIDs = Set(fetched.map { $0.id })
                    .union([MusicCacheStore.likedBrowseID])
                ownPlaylistTrackIDs =
                    ownPlaylistTrackIDs.filter {
                        currentIDs.contains($0.key)
                    }
            }
        }
        if fetchedNewPlaylists {
            knownLinkedPlaylistIDs = currentLinkedIDs
            // Siriが新しいプレイリスト名を認識できるよう
            // 候補一覧を取り直させる（取得結果は
            // 応答キャッシュに残っているため追加通信なし）
            SiriShortcutUpdater.refresh()
        }
        persistOwnPlaylistTrackIDs()
        persistMyPlaylists()
        let shelvesResult = await shelvesTask.value
        guard scope == Auth.loginScope else { return }
        if let shelvesResult,
           !shelvesResult.shelves.isEmpty
               || libraryShelves.isEmpty
               || shelvesResult.likedIDs != nil {
            libraryShelves = shelvesResult.shelves
        }
        if let syncedIDs = shelvesResult?.likedIDs,
           likedIDs != syncedIDs {
            // ライブラリ取得は既にいいね全件を取っている
            // （棚表示は先頭30件）ので、追加通信なしで
            // ハート記録をサーバー一覧へ合わせる
            likedIDs = syncedIDs
            UserDefaults.standard.set(
                Array(likedIDs), forKey: Self.likedKey)
        }
        // いいね全件が取れていれば所属記録を置き換えて
        // 外した曲・過去の混入を掃除する（棚が空＝本当に
        // 0件の場合も含む）。全件でなければ棚分だけ
        // マージし、いいねした曲の棚から再生した曲も
        // キャッシュ対象にする
        if let likedItems = shelvesResult?.likedItems {
            registerPlaylistTracks(
                browseID: MusicCacheStore.likedBrowseID,
                title: "いいねした曲", tracks: likedItems,
                replace: true)
            recordOwnPlaylistTracks(
                playlistID: MusicCacheStore.likedBrowseID,
                tracks: likedItems, replace: true)
        }
        if let liked = libraryShelves.first(
            where: { isLikedShelf($0) }) {
            if shelvesResult?.likedItems == nil {
                registerPlaylistTracks(
                    browseID: MusicCacheStore.likedBrowseID,
                    title: "いいねした曲", tracks: liked.items)
                recordOwnPlaylistTracks(
                    playlistID: MusicCacheStore.likedBrowseID,
                    tracks: liked.items)
            }
            // ハート表示はローカル記録だけで決まっていた
            // ため、公式側でいいねした曲は空ハートになり、
            // 押しても取り消しではなく再いいねが送られて
            // いた。棚にある曲はいいね済みとして合わせる
            // （棚は先頭30件までなので消す方向には使わない）
            let shelfIDs = Set(liked.items.compactMap { $0.videoID })
            if shelvesResult?.likedIDs == nil,
               !shelfIDs.isSubset(of: likedIDs) {
                likedIDs.formUnion(shelfIDs)
                UserDefaults.standard.set(Array(likedIDs),
                                          forKey: Self.likedKey)
            }
        }
        // TTLは取得に成功した時だけ進める。失敗でも
        // 進めると60秒間タブ移動で再試行できなくなる
        if fetchedPlaylists != nil || shelvesResult != nil {
            state.library.lastLibraryLoadedAt = Date()
        }
    }

}

/// 再生バー下端の細い進捗線（PlaybackClockだけ購読）
private struct MusicBarProgress: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock

    init(player: PlayerController) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
    }

    var body: some View {
        GeometryReader { geo in
            let ratio = player.duration > 0
                ? min(max(clock.currentTime / player.duration, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.ultraThinMaterial)
                Capsule().fill(YTColor.red)
                    .frame(width: geo.size.width * ratio)
            }
        }
        .frame(height: 2.5)
    }
}

/// 再生画面のシークバー（位置更新はPlaybackClockだけを購読し、
/// 画面全体を再描画しない）。
/// SwiftUIのSliderは、再生位置の定期更新（0.25秒）で値が
/// 書き戻される／親の下プルジェスチャと競合するなどで
/// 動かしても位置が変わらなかったため、動画ページの
/// SeekBarViewと同じ自前ドラッグ方式にする。
/// タップした位置・ドラッグした位置へそのままシークする
/// （Music方式。動画ページの相対シークとは別）。
/// 縦方向が勝ったドラッグは無視して下プルで閉じる側に任せる
/// スキップボタン。二つの三角が進行方向へ流れ、端が
/// 早く縮んで消え、内側から新しい三角がズームして出てくる
struct SkipTrianglesView: View {
    var direction: CGFloat
    var trigger: Int
    @AppStorage(Settings.skipDurationKey) private var skipDuration = 0.45
    @AppStorage(Settings.skipDelayKey) private var skipDelay = 0.65
    // 設定側に間隔の項目があるのに固定値で無視していた。
    // 未設定時の見た目は従来の8.6のままにする
    @AppStorage(Settings.skipSpacingKey)
    private var storedSkipSpacing = 8.6
    @AppStorage(Settings.skipMoveDelayKey) private var skipMoveDelay = 0.0
    @AppStorage(Settings.skipMoveSpeedKey) private var skipMoveSpeed = 1.0
    @AppStorage(Settings.skipInnerFadeDurationKey) private var skipInnerFadeDuration = 0.35
    @AppStorage(Settings.skipEdgeFadeStartKey) private var skipEdgeFadeStart = 0.0
    @AppStorage(Settings.skipEdgeFadeDurationKey) private var skipEdgeFadeDuration = 0.08
    @State private var phase: CGFloat = 0
    /// 連打時に古いリセットが新しいアニメーションを
    /// 途中で止めないための世代
    @State private var triggerGeneration = 0

    // 設定値は範囲外（負値等）でも壊れないよう丸める。
    // 負のdurationはUInt64変換で落ちる
    private var duration: Double {
        min(max(skipDuration, 0.05), 2)
    }
    private var delay: Double { min(max(skipDelay, 0), 0.95) }
    private var moveDelay: Double {
        min(max(skipMoveDelay, 0), 0.95)
    }
    private var moveSpeed: Double {
        min(max(skipMoveSpeed, 0.1), 4)
    }
    private var innerFadeDuration: Double {
        min(max(skipInnerFadeDuration, 0.01), 1)
    }
    private var edgeFadeStart: Double {
        min(max(skipEdgeFadeStart, 0), 0.95)
    }
    private var edgeFadeDuration: Double {
        min(max(skipEdgeFadeDuration, 0.01), 1)
    }
    private var skipSpacing: Double {
        min(max(storedSkipSpacing, 0), 20)
    }

    var body: some View {
        ZStack {
            // 端はその場で縮んで消え、内側が進み、新しい三角が
            // 内側から遅れてズームして現れる（フェードなし）
            triangle(offset: -direction * CGFloat(skipSpacing),
                     scale: min(1, max(0, (phase - CGFloat(delay)) / CGFloat(innerFadeDuration))))
            triangle(offset: -direction * CGFloat(skipSpacing)
                        + direction * CGFloat(skipSpacing * 2) * pow(max(0, (phase - CGFloat(moveDelay)) / max(0.05, 1 - CGFloat(moveDelay))), CGFloat(moveSpeed)),
                     scale: 1)
            triangle(offset: direction * CGFloat(skipSpacing),
                     scale: 1 - min(1, max(0, (phase - CGFloat(edgeFadeStart)) / CGFloat(edgeFadeDuration))))
        }
        .frame(width: 56, height: 36)
        .onChange(of: trigger) {
            triggerGeneration += 1
            let generation = triggerGeneration
            phase = 0
            withAnimation(.easeOut(duration: duration)) {
                phase = 1
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: UInt64(
                        (duration + 0.02) * 1_000_000_000))
                guard generation == triggerGeneration
                else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { phase = 0 }
            }
        }
    }

    private func triangle(offset: CGFloat,
                          scale: CGFloat) -> some View {
        Image(systemName: "play.fill")
            .font(.system(size: 24))
            .foregroundColor(.white)
            .rotationEffect(.degrees(direction > 0 ? 0 : 180))
            .scaleEffect(max(scale, 0))
            .offset(x: offset)
    }
}

/// 音量バー。見た目はシークバーと同じ自前バー
/// （触ってる間膨らむ）で、音量の読みは
/// AVAudioSession、書き込みは隠したMPVolumeViewの
/// スライダー経由（公式APIに音量設定が無いため。
/// AirPlay先の音量にも追従する）
private struct MusicVolumeBar: View {
    @ObservedObject var player: PlayerController
    @State private var volume: Double =
        Double(AVAudioSession.sharedInstance().outputVolume)
    @State private var scrubbing: Double?
    @State private var dragStartFraction: Double?
    @State private var setter = VolumeSetter()
    @AppStorage(Settings.musicFineVolumeKey)
    private var fine = false
    @AppStorage(Settings.musicAppVolumeKey)
    private var appOnly = false
    @AppStorage(Settings.musicAppVolumeValueKey)
    private var appVolumeValue = 1.0
    @GestureState private var volumeGestureActive = false

    /// 実効音量を反映する。細かい音量ON時はシステム音量を
    /// 刻み（16段階）の上側へ合わせ、残りをアプリ側
    /// ゲインで下げる。OFF時はシステム音量だけを動かす
    private func apply(_ effective: Double) {
        let value = min(max(effective, 0), 1)
        // アプリ内音量の間はシステム音量に触らず、
        // アプリ側ゲインだけを動かして値を覚える
        if appOnly {
            appVolumeValue = value
            player.setAppVolumeGain(Float(value))
            return
        }
        guard fine else {
            player.setAppVolumeGain(1)
            setter.set(Float(value))
            return
        }
        if value <= 0 {
            player.setAppVolumeGain(0)
            setter.set(0)
            return
        }
        let step = (value * 16).rounded(.up) / 16
        setter.set(Float(step))
        player.setAppVolumeGain(Float(value / step))
    }

    /// 音量→バー位置
    private func barFraction(for volume: Double) -> Double {
        volume
    }

    /// バー位置→音量
    private func volumeValue(for fraction: Double) -> Double {
        min(max(fraction, 0), 1)
    }

    var body: some View {
        let fraction = scrubbing ?? barFraction(for: volume)
        HStack(spacing: 10) {
            Image(systemName: "speaker.fill")
                .font(.caption2)
                .foregroundColor(.white.opacity(0.55))
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(.ultraThinMaterial)
                        .frame(height: scrubbing != nil ? 12 : 7)
                    Capsule().fill(Color.white)
                        .frame(width: width * fraction,
                               height: scrubbing != nil ? 12 : 7)
                }
                .frame(maxWidth: .infinity,
                       maxHeight: .infinity)
                .animation(.spring(response: 0.35,
                                   dampingFraction: 0.85),
                           value: scrubbing != nil)
                .contentShape(Rectangle())
                .gesture(
                    // 相対ドラッグ。誤タップで音量が
                    // 跳ねないよう、置いた位置では
                    // 動かさず移動量だけ反映する
                    DragGesture(minimumDistance: 0)
                        .updating($volumeGestureActive) {
                            _, state, _ in state = true
                        }
                        .onChanged { value in
                            if dragStartFraction == nil {
                                dragStartFraction =
                                    barFraction(for: volume)
                            }
                            guard let start = dragStartFraction
                            else { return }
                            let target = min(max(
                                start + Double(
                                    value.translation.width
                                        / width),
                                0), 1)
                            scrubbing = target
                            apply(volumeValue(for: target))
                        }
                        .onEnded { _ in
                            // 反映待ちで戻らないよう
                            // 終了位置を先に表示へ入れる
                            if let scrubbing {
                                volume = volumeValue(
                                    for: scrubbing)
                            }
                            scrubbing = nil
                            dragStartFraction = nil
                        }
                )
            }
            .frame(height: 28)
            Image(systemName: "speaker.wave.3.fill")
                .font(.caption2)
                .foregroundColor(.white.opacity(0.55))
        }
        .background {
            // 1×1だと中のスライダーが作られず
            // 音量が書けないため、実寸で置いて
            // ほぼ透明にする
            HiddenVolumeView(setter: setter)
                // 透明度が低すぎると「表示されていない」と
                // 判定され、標準の音量表示が出てしまう
                .opacity(0.1)
                .allowsHitTesting(false)
        }
        .onReceive(AVAudioSession.sharedInstance()
            .publisher(for: \.outputVolume)) { value in
            // アプリ内音量の間はバーの位置はシステム
            // 音量に追従しない
            if scrubbing == nil, !appOnly {
                // 細かい音量ON時は実効音量で表示する
                volume = Double(value)
                    * (fine
                        ? Double(player.appVolumeGain) : 1)
            }
        }
        .onChange(of: volumeGestureActive) { _, active in
            // キャンセル時はonEndedが来ない。スクラブ
            // 状態を捨て、表示を実音量へ戻す
            guard !active, scrubbing != nil else { return }
            scrubbing = nil
            dragStartFraction = nil
            volume = appOnly
                ? appVolumeValue
                : Double(AVAudioSession
                    .sharedInstance().outputVolume)
                    * (fine ? Double(player.appVolumeGain) : 1)
        }
        .onChange(of: appOnly) { _, enabled in
            // 切替で音量が跳ねないよう、実効音量を保つ。
            // ON時は現在のアプリ側ゲインをバーの値にし、
            // OFF時は実効音量をシステム音量へ移してから
            // ゲインを1へ戻す
            if enabled {
                appVolumeValue =
                    Double(player.appVolumeGain)
                volume = appVolumeValue
            } else {
                let effective = Double(AVAudioSession
                    .sharedInstance().outputVolume)
                    * Double(player.appVolumeGain)
                setter.set(Float(effective))
                player.setAppVolumeGain(1)
                volume = effective
            }
        }
        .onChange(of: fine) { _, enabled in
            if !enabled, !appOnly {
                player.setAppVolumeGain(1)
                volume = Double(AVAudioSession
                    .sharedInstance().outputVolume)
            }
        }
        .onAppear {
            if appOnly {
                volume = appVolumeValue
                player.setAppVolumeGain(
                    Float(appVolumeValue))
            } else if !fine {
                player.setAppVolumeGain(1)
            }
            if fine, !appOnly {
                volume = Double(AVAudioSession
                    .sharedInstance().outputVolume)
                    * Double(player.appVolumeGain)
            }
        }
    }
}

/// 隠したMPVolumeViewのスライダーへ音量を書く受け口
private final class VolumeSetter {
    weak var slider: UISlider?
    func set(_ value: Float) {
        slider?.setValue(value, animated: false)
        slider?.sendActions(for: .valueChanged)
    }
}

private struct HiddenVolumeView: UIViewRepresentable {
    let setter: VolumeSetter

    final class Coordinator {
        weak var window: UIWindow?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> MPVolumeView {
        let view = MPVolumeView(
            frame: CGRect(x: 0, y: 0,
                          width: 200, height: 40))
        view.showsRouteButton = false
        view.isUserInteractionEnabled = false
        captureSlider(in: view)
        // 配置直後に表示判定をやり直させ、標準の
        // 音量表示を抑える（配置時は親がまだ
        // 表示されていないことがある）
        DispatchQueue.main.async { [weak view] in
            guard let view, let parent = view.superview
            else { return }
            view.willMove(toSuperview: parent)
            view.didMoveToSuperview()
        }
        return view
    }

    func updateUIView(_ view: MPVolumeView,
                      context: Context) {
        if setter.slider == nil {
            captureSlider(in: view)
        }
        // 階層へ入り直すたびに表示判定をやり直させる。
        // 配置直後だけだと、遷移や再生成の後に標準の
        // 音量表示が復活することがある
        if let window = view.window,
           context.coordinator.window !== window {
            context.coordinator.window = window
            DispatchQueue.main.async { [weak view] in
                guard let view,
                      let parent = view.superview
                else { return }
                view.willMove(toSuperview: parent)
                view.didMoveToSuperview()
            }
        }
    }

    /// スライダーは配置後に作られることがあるため、
    /// 少し待って再帰的に探す
    private func captureSlider(in view: MPVolumeView) {
        for delay in [0.0, 0.1, 0.5] {
            DispatchQueue.main.asyncAfter(
                deadline: .now() + delay) { [weak view] in
                guard let view, setter.slider == nil
                else { return }
                setter.slider = Self.findSlider(in: view)
                // 見た目は消す（透明度だけ残す）
                setter.slider?.minimumTrackTintColor = .clear
                setter.slider?.maximumTrackTintColor = .clear
                setter.slider?.thumbTintColor = .clear
            }
        }
    }

    private static func findSlider(
        in view: UIView) -> UISlider? {
        for subview in view.subviews {
            if let slider = subview as? UISlider {
                return slider
            }
            if let found = findSlider(in: subview) {
                return found
            }
        }
        return nil
    }
}

private struct MusicSeekBar: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    /// player.durationが取れない時の曲の長さ（秒）
    var fallbackDuration: Double = 0
    var trackID: String = ""
    @State private var scrubbing: Double?
    @State private var dragStartPosition: Double?
    @AppStorage(Settings.musicRelativeSeekKey)
    private var relativeSeek = false
    /// 横ドラッグと判定してシーク中か
    @State private var dragActive = false
    /// 縦ドラッグと判定して無視中か（離すまでシークしない）
    @State private var dragIgnored = false
    @GestureState private var seekGestureActive = false

    init(player: PlayerController, trackID: String = "",
         fallbackDuration: Double = 0) {
        self.player = player
        self.trackID = trackID
        self.fallbackDuration = fallbackDuration
        _clock = ObservedObject(wrappedValue: player.clock)
    }

    var body: some View {
        let duration = player.duration > 0
            ? player.duration : max(fallbackDuration, 0)
        // 曲切替直後はclockが前曲の位置のままなので、
        // 今の曲と一致する時だけ位置を使う
        let clockTime = player.currentVideoID == trackID
            ? clock.currentTime : 0
        let position = scrubbing
            ?? (duration > 0 ? min(clockTime, duration)
                             : clockTime)
        let fraction = duration > 0
            ? min(max(position / duration, 0), 1) : 0
        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(.ultraThinMaterial)
                        .frame(height: scrubbing != nil ? 12 : 7)
                    // 読み込み済み区間は薄い白
                    Capsule().fill(Color.white.opacity(0.18))
                        .frame(width: width * min(
                            max(max(player.currentVideoID == trackID ? clock.bufferedFraction : 0, fraction), 0),
                            1), height: scrubbing != nil ? 12 : 7)
                    Capsule().fill(Color.white)
                        .frame(width: width * fraction,
                               height: scrubbing != nil ? 12 : 7)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.spring(response: 0.35,
                                   dampingFraction: 0.85),
                           value: scrubbing != nil)
                .animation(player.currentVideoID == trackID
                           ? .linear(duration: scrubbing == nil
                                     ? 0.25 : 0.08) : nil,
                           value: fraction)
                .contentShape(Rectangle())
                // simultaneous: 親の下プル（閉じる）と方向で分ける。
                // 横判定ならシーク、縦判定ならプル側が動く
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
                        .updating($seekGestureActive) {
                            _, state, _ in state = true
                        }
                        .onChanged { value in
                            guard duration > 0, !dragIgnored
                            else { return }
                            if !dragActive {
                                let w = abs(value.translation.width)
                                let h = abs(value.translation.height)
                                // 判定が決まるまでは動かさない。
                                // タップはonEnded側で処理する
                                guard max(w, h) > 6 else { return }
                                guard w > h else {
                                    dragIgnored = true
                                    return
                                }
                                dragActive = true
                            }
                            if relativeSeek {
                                if dragStartPosition == nil {
                                    dragStartPosition = position
                                }
                                let start = dragStartPosition
                                    ?? position
                                scrubbing = min(max(
                                    start + Double(
                                        value.translation.width
                                            / width) * duration,
                                    0), duration)
                            } else {
                                scrubbing = min(
                                    max(Double(value.location.x
                                               / width)
                                        * duration, 0),
                                    duration)
                            }
                        }
                        .onEnded { value in
                            let wasActive = dragActive
                            let wasIgnored = dragIgnored
                            dragActive = false
                            dragIgnored = false
                            guard duration > 0, !wasIgnored else {
                                scrubbing = nil
                                dragStartPosition = nil
                                return
                            }
                            // ドラッグ終了位置、タップなら
                            // タップ位置へシークする
                            // 相対時はタップで動かさない
                            let target = wasActive
                                ? (scrubbing ?? position)
                                : relativeSeek
                                ? position
                                : min(max(Double(value.location.x
                                                 / width) * duration,
                                          0),
                                      duration)
                            scrubbing = nil
                            dragStartPosition = nil
                            player.seek(to: target)
                        }
                )
            }
            .frame(height: 28)
            .onChange(of: seekGestureActive) { _, active in
                // キャンセル時はonEndedが来ない。残った
                // スクラブ状態を捨てる（シークは確定
                // しない。通常終了はonEndedで掃除済み）
                guard !active,
                      scrubbing != nil || dragActive
                          || dragIgnored
                else { return }
                scrubbing = nil
                dragStartPosition = nil
                dragActive = false
                dragIgnored = false
            }
            HStack {
                Text(Format.timeLabel(position))
                Spacer()
                Text(Format.timeLabel(duration))
            }
            .font(.caption).foregroundColor(.gray)
        }
    }
}

// MARK: - Musicデータ

/// AirPlay／音声出力先ピッカー。接続中デバイス名を
/// 下に出し、タップで出力先変更シートが開く
private struct AirPlayRouteView: View {
    @State private var routeName = ""

    var body: some View {
        // タップで直接標準ピッカー
        // デバイス名はレイアウト外（overlay）に置く。
        // 出入りで下段ボタンの高さと位置が変わらない
        RoutePickerRepresentable(tint: .white)
            .frame(width: 32, height: 32)
            .overlay(alignment: .top) {
                if !routeName.isEmpty {
                    Text(routeName)
                        .font(.caption2)
                        .foregroundColor(.gray)
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        // 横へ溢れないよう幅を区切って省略。
                        // 縦横ともアイコンの下に出す
                        .frame(width: 96)
                        .offset(y: 34)
                        .transition(.opacity)
                }
            }
            .animation(.easeInOut(duration: 0.25),
                       value: routeName)
        .contentShape(Rectangle())
        .onAppear { updateRoute() }
        .onReceive(NotificationCenter.default.publisher(
            for: AVAudioSession.routeChangeNotification)) { _ in
            updateRoute()
        }
        .accessibilityLabel(L("AirPlay"))
    }

    private func updateRoute() {
        let outputs = AVAudioSession.sharedInstance()
            .currentRoute.outputs
        guard let output = outputs.first else {
            routeName = ""
            return
        }
        routeName = output.portType == .builtInSpeaker
            ? "" : output.portName
    }

    private struct RoutePickerRepresentable: UIViewRepresentable {
        var tint: UIColor = .gray
        func makeUIView(context: Context) -> AVRoutePickerView {
            let view = AVRoutePickerView()
            view.activeTintColor = .white
            view.tintColor = tint
            view.prioritizesVideoDevices = false
            return view
        }
        func updateUIView(_ uiView: AVRoutePickerView,
                          context: Context) {}
    }
}

/// キューシート。queueStateを直接購読する専用ビューにする
/// （親のシート内容として置くと曲が進んでも再評価されず、
/// 追従スクロールが発火しなかった）
private struct MusicQueueSheetView: View {
    @ObservedObject var queueState: MusicQueueState
    /// 再生中表示にだけ使うため、player全体を購読せず
    /// isPlayingの変化だけ受ける（位置更新等で
    /// シート全体が再評価されないように）
    let player: PlayerController
    @State private var isPlaying: Bool
    var artworkURL: (URL?) -> URL?
    var onSelect: (Int) -> Void
    var onDelete: (IndexSet) -> Void
    var onShuffle: () -> Void
    var onRepeat: () -> Void
    var onClose: () -> Void
    /// 表示する行の範囲（キュー全体を一度に生成せず、
    /// 現在曲周辺だけ先に出して端で広げる）
    @State private var lowerBound: Int
    @State private var upperBound: Int
    /// 開いた直後の中央スクロールが済むまでは範囲を
    /// 広げない（先頭行の出現で即広がってしまうため）
    @State private var didInitialScroll = false

    init(queueState: MusicQueueState,
         player: PlayerController,
         artworkURL: @escaping (URL?) -> URL?,
         onSelect: @escaping (Int) -> Void,
         onDelete: @escaping (IndexSet) -> Void,
         onShuffle: @escaping () -> Void,
         onRepeat: @escaping () -> Void,
         onClose: @escaping () -> Void) {
        self.queueState = queueState
        self.player = player
        _isPlaying = State(initialValue: player.isPlaying)
        self.artworkURL = artworkURL
        self.onSelect = onSelect
        self.onDelete = onDelete
        self.onShuffle = onShuffle
        self.onRepeat = onRepeat
        self.onClose = onClose
        let count = queueState.queue.count
        let center = min(max(0, queueState.queueIndex),
                         max(0, count - 1))
        _lowerBound = State(
            initialValue: max(0, center - 40))
        _upperBound = State(
            initialValue: min(count, center + 41))
    }

    private var windowLower: Int {
        min(max(0, lowerBound), queueState.queue.count)
    }

    private var windowUpper: Int {
        min(max(windowLower, upperBound),
            queueState.queue.count)
    }

    private struct QueueRow: Identifiable {
        let index: Int
        let video: VideoItem
        var id: Int { index }
    }

    private var rows: [QueueRow] {
        (windowLower..<windowUpper).map {
            QueueRow(index: $0,
                     video: queueState.queue[$0])
        }
    }

    /// 端に近づいたら表示範囲を広げる
    private func expandWindowIfNeeded(around index: Int) {
        guard didInitialScroll else { return }
        if index - windowLower < 10, windowLower > 0 {
            lowerBound = max(0, windowLower - 50)
        }
        if windowUpper - 1 - index < 10,
           windowUpper < queueState.queue.count {
            upperBound = min(queueState.queue.count,
                             windowUpper + 50)
        }
    }

    /// 追従先が範囲外・端なら範囲を寄せる
    private func ensureWindowContains(_ index: Int) {
        let count = queueState.queue.count
        guard count > 0 else { return }
        if index < windowLower || index >= windowUpper {
            lowerBound = max(0, index - 40)
            upperBound = min(count, index + 41)
            return
        }
        if index - windowLower < 5, windowLower > 0 {
            lowerBound = max(0, windowLower - 50)
        }
        if windowUpper - 1 - index < 5,
           windowUpper < count {
            upperBound = min(count, windowUpper + 50)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
            List {
                ForEach(rows) { row in
                    let index = row.index
                    let video = row.video
                    Button {
                        onSelect(index)
                    } label: {
                        HStack(spacing: 12) {
                            CachedImage(
                                url: artworkURL(video.thumbnailURL),
                                maxPixelSize: 256,
                                cropsBlackBars:
                                    !ArtworkBlackBars.keeps(
                                        videoID: video.id))
                                .id(ArtworkBlackBars.keeps(
                                    videoID: video.id))
                                .frame(width: 44, height: 44)
                                .background(Color(white: 0.15))
                                .cornerRadius(6)
                                .clipped()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(video.title)
                                    .foregroundColor(
                                        index == queueState.queueIndex
                                        ? YTColor.red : .white)
                                    .lineLimit(1)
                                Text(video.channelTitle)
                                    .font(.caption).foregroundColor(.gray)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if index == queueState.queueIndex {
                                EqualizerBarsView(
                                    playing: isPlaying,
                                    color: YTColor.red)
                            }
                        }
                    }
                    .listRowBackground(Color.clear)
                    .id(index)
                    .onAppear {
                        expandWindowIfNeeded(around: index)
                    }
                }
                .onDelete { offsets in
                    // offsetsは表示範囲内の位置なので
                    // キュー全体の添字へ戻す
                    onDelete(IndexSet(
                        offsets.map { $0 + windowLower }))
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            // 中央スクロールが済むまで隠す。遅らせて見せると
            // 表示範囲の先頭が見えてから現在曲へ飛んでしまう。
            // 範囲は現在曲前後に絞ってあるので、開く
            // アニメーション中に送っても生成範囲は広がらない
            .opacity(didInitialScroll ? 1 : 0)
            .animation(.easeOut(duration: 0.15),
                       value: didInitialScroll)
            .onAppear {
                guard !didInitialScroll else { return }
                // レイアウト後に送り、もう1回送ってから出す
                // （1回目で位置が定まらない場合の保険）
                DispatchQueue.main.async {
                    proxy.scrollTo(queueState.queueIndex,
                                   anchor: .center)
                    DispatchQueue.main.async {
                        proxy.scrollTo(queueState.queueIndex,
                                       anchor: .center)
                        didInitialScroll = true
                    }
                }
            }
            .onReceive(player.$isPlaying) { playing in
                if isPlaying != playing { isPlaying = playing }
            }
            .onChange(of: queueState.queue.count) { _, _ in
                // キューの追加・削除・差し替えで現在曲が
                // 表示範囲から外れたら範囲を寄せる
                ensureWindowContains(queueState.queueIndex)
            }
            .onChange(of: queueState.queueIndex) { _, newIndex in
                // 開いてる間に曲が進んだら追従する。
                // scrollPositionはListで効かないことがあるため
                // ScrollViewReaderで明示的に送る。追従先が
                // 表示範囲外なら先に範囲を寄せてから送る
                ensureWindowContains(newIndex)
                DispatchQueue.main.async {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo(newIndex,
                                       anchor: .center)
                    }
                }
            }
            }
            .navigationTitle(LK("キュー"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onShuffle()
                    } label: {
                        Image(systemName: "shuffle")
                            .foregroundColor(queueState.shuffleOn
                                             ? YTColor.red : .gray)
                    }
                    .accessibilityLabel(L("シャッフル"))
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        onRepeat()
                    } label: {
                        Image(systemName: queueState.repeatMode == 2
                              ? "repeat.1" : "repeat")
                            .foregroundColor(queueState.repeatMode == 0
                                             ? .gray : YTColor.red)
                    }
                    .accessibilityLabel(L("リピート"))
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("閉じる")) { onClose() }
                }
            }
        }
        .preferredColorScheme(.dark)
        .ytSheetBackground()
    }
}

struct MusicItem: Identifiable, Hashable, Codable {
    var id: String
    var title: String
    var subtitle: String
    var thumbnailURL: URL?
    var videoID: String?
    var browseID: String?
    var durationText: String? = nil
    /// プレイリスト内の項目ID（削除時にその1件を指定する。
    /// 取れない形式ではnilで、動画ID指定の削除になる）
    var playlistSetVideoID: String? = nil

    var asVideoItem: VideoItem? {
        guard let videoID else { return nil }
        return VideoItem(id: videoID, title: title, channelID: "",
                         channelTitle: subtitle,
                         thumbnailURL: thumbnailURL,
                         durationSeconds: Self.parseDuration(durationText),
                         durationText: durationText)
    }

    /// "3:45"／"1:02:03"形式の長さを秒へ（取れなければnil）。
    /// 再生画面シークバーの長さフォールバックに使う
    private static func parseDuration(_ text: String?) -> Int? {
        guard let text else { return nil }
        let parts = text.split(separator: ":")
            .map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard (2...3).contains(parts.count),
              parts.allSatisfy({ $0 != nil }) else { return nil }
        return parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
    }
}

struct SyncedLyricWord: Codable {
    var time: Double
    var end: Double
    var text: String
}

struct SyncedLyricLine: Identifiable, Codable {
    var id: Int
    var time: Double
    var text: String
    /// 提供先が単語／音節時刻を持つ場合だけ入る
    var words: [SyncedLyricWord] = []
}

struct MusicLyrics: Codable {
    var text: String
    var footer: String?
    /// 同期歌詞（LRCLIB）。空ならプレーンテキスト表示
    var lines: [SyncedLyricLine] = []
    /// 取得した提供元名（再生画面上部「再生中」の横に表示）
    var providerName: String?
    /// 取得した提供元（手動選択画面の「表示中」判定用）
    var provider: LyricsProvider?
}

/// 同期歌詞表示。再生位置の行をハイライトし自動スクロール。
/// 単語同期オンでは現在行の行の開始〜次行の時間から文字位置を
/// 推定し、歌い終わった分だけ色を進める（BitChord風の文字追従。
/// LRCLIBは行単位の時刻しか持たないため文字単位は推定）。
/// オフでは文字追従せず、現在行全体を光らせる行同期表示にする。
/// 行タップでその位置へシーク。位置更新はPlaybackClockだけ購読
private struct MusicArtworkFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect],
                       nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}

/// 曲切替時のアートワーク本体とぼかし背景。
/// SwiftUIのアニメーションは周りに伝播したり開始状態と
/// 相殺されたりして安定しなかったため、UIKitのレイヤーで
/// 明示的にアニメーションする（付けたビューだけが動く）

private final class ArtworkSwitchUIView: UIView {
    // 画像だけでなく角丸の枠ごと動かすため、
    // 前曲・新曲それぞれカード（コンテナ）に入れる
    let backCard = UIView()
    let frontCard = UIView()
    let backImageView = UIImageView()
    let frontImageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        clipsToBounds = false
        for (card, imageView) in [(backCard, backImageView),
                                  (frontCard, frontImageView)] {
            card.backgroundColor = UIColor(white: 0.15, alpha: 1)
            card.clipsToBounds = true
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            card.addSubview(imageView)
            addSubview(card)
        }
    }

    required init?(coder: NSCoder) { nil }

    private var lastLayoutSize: CGSize = .zero

    override func layoutSubviews() {
        super.layoutSubviews()
        // サイズが変わっていないのにcenter/boundsを
        // 触ると、切り替えアニメーション中のtransformが
        // 打ち消されて前曲カードが動かなくなる
        guard bounds.size != lastLayoutSize else { return }
        lastLayoutSize = bounds.size
        // transform中はframe設定が不定になるため
        // centerとboundsで置く
        for card in [backCard, frontCard] {
            card.bounds = CGRect(origin: .zero, size: bounds.size)
            card.center = CGPoint(x: bounds.midX, y: bounds.midY)
        }
        backImageView.frame = backCard.bounds
        frontImageView.frame = frontCard.bounds
    }
}

private struct SwitchingArtworkImage: UIViewRepresentable {
    let trackID: String
    let url: URL?
    let fallbackURL: URL?
    let maxPixelSize: Int
    let style: String
    var cropsBlackBars = true
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat

    final class Coordinator {
        var shownID: String?
        var shownURL: URL?
        // 表示中画像のデコード寸法。保存済みアートワークは
        // 寸法によらず同じローカルファイルURLになるため、
        // URLだけでは256px→高解像度の差し替えを検知できない
        var shownMaxPixelSize = 0
        var shownCropsBlackBars = true
        var generation = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ArtworkSwitchUIView {
        ArtworkSwitchUIView()
    }

    func updateUIView(_ view: ArtworkSwitchUIView,
                      context: Context) {
        view.backCard.layer.cornerRadius = cornerRadius
        view.frontCard.layer.cornerRadius = cornerRadius
        let coordinator = context.coordinator
        if coordinator.shownID == nil {
            coordinator.shownID = trackID
            coordinator.shownURL = url
            coordinator.shownMaxPixelSize = maxPixelSize
            coordinator.shownCropsBlackBars = cropsBlackBars
            load(into: view.frontImageView,
                 coordinator: coordinator)
            return
        }
        if coordinator.shownID != trackID {
            coordinator.shownID = trackID
            coordinator.shownURL = url
            coordinator.shownMaxPixelSize = maxPixelSize
            coordinator.shownCropsBlackBars = cropsBlackBars
            coordinator.generation += 1
            let generation = coordinator.generation
            // 前曲を後ろに残し、新曲を前でアニメーションさせる
            view.backImageView.image = view.frontImageView.image
            view.backCard.alpha = 1
            view.backCard.transform = .identity
            view.frontImageView.image = syncImage()
            if view.frontImageView.image != nil
                || style == "existing" {
                animateSwitch(view, coordinator: coordinator,
                              generation: generation)
            } else {
                // 届くまでは前曲を出したまま待つ
                view.frontCard.alpha = 0
            }
            // 画像が未取得なら、届いてからアニメーションする。
            // 先に動かすと空のカードがフェードして、
            // 画像到着時に即時表示になる
            load(into: view.frontImageView,
                 coordinator: coordinator,
                 generation: generation, view: view)
            return
        }
        if coordinator.shownURL != url
            || coordinator.shownCropsBlackBars
                != cropsBlackBars
            || maxPixelSize > coordinator.shownMaxPixelSize {
            // 同じ曲で画質だけ変わった時はアニメーションなし。
            // 保存済みアートワークはURLが変わらないため、
            // 寸法が増えた場合もここで再読み込みする
            // （寸法が減る時は高解像度のまま残してよい）
            coordinator.shownURL = url
            coordinator.shownCropsBlackBars = cropsBlackBars
            coordinator.shownMaxPixelSize =
                max(coordinator.shownMaxPixelSize, maxPixelSize)
            coordinator.generation += 1
            load(into: view.frontImageView,
                 coordinator: coordinator,
                 generation: coordinator.generation)
        }
    }

    private func animateSwitch(_ view: ArtworkSwitchUIView,
                               coordinator: Coordinator,
                               generation: Int) {
        // SwiftUIの更新トランザクション内でUIView.animateを
        // 始めるとアニメーションが無効化され即時適用になる
        // ことがあるため、次ランループで始める
        guard style != "existing" else {
            view.bringSubviewToFront(view.frontCard)
            view.frontCard.alpha = 1
            view.frontCard.transform = .identity
            view.backCard.alpha = 0
            return
        }
        view.frontCard.alpha = 0
        DispatchQueue.main.async { [self] in
            // 速い曲替わりで古いアニメーションが
            // 新曲カードを隠さないよう世代で照合する
            guard coordinator.generation == generation
            else { return }
            if style == "existing" {
                view.bringSubviewToFront(view.frontCard)
                view.frontCard.alpha = 1
                view.frontCard.transform = .identity
                view.backCard.alpha = 0
            } else if style == "shuffle" {
                // 新曲を後ろに少し小さく重ね、前曲が左下へ
                // 抜けると新曲が前に収まる（傾きなし）
                view.bringSubviewToFront(view.backCard)
                view.frontCard.alpha = 0.85
                view.frontCard.transform =
                    CGAffineTransform(scaleX: 0.9, y: 0.9)
                    .translatedBy(x: 16, y: 18)
                UIView.animate(
                    withDuration: 0.5, delay: 0,
                    usingSpringWithDamping: 0.88,
                    initialSpringVelocity: 0,
                    options: [.allowUserInteraction,
                              .beginFromCurrentState]) {
                    view.frontCard.alpha = 1
                    view.frontCard.transform = .identity
                    view.backCard.alpha = 0
                    view.backCard.transform =
                        CGAffineTransform(scaleX: 0.92, y: 0.92)
                        .translatedBy(x: -140, y: 32)
                } completion: { _ in
                    guard coordinator.generation == generation
                    else { return }
                    view.bringSubviewToFront(view.frontCard)
                    view.backCard.transform = .identity
                }
            } else {
                view.bringSubviewToFront(view.frontCard)
                view.frontCard.alpha = 0
                view.frontCard.transform =
                    CGAffineTransform(
                        scaleX: style == "slide" ? 0.92 : 0.96,
                        y: style == "slide" ? 0.92 : 0.96)
                    .translatedBy(
                        x: style == "slide" ? 46 : 0, y: 0)
                // 角丸の枠ごと動かす。前曲カードは縮んで
                // 消え、新曲カードが大きくなって収まる
                let animations = {
                    view.frontCard.alpha = 1
                    view.frontCard.transform = .identity
                    view.backCard.alpha = 0
                    view.backCard.transform =
                        CGAffineTransform(scaleX: 0.96, y: 0.96)
                        .translatedBy(
                            x: self.style == "slide" ? -34 : 0,
                            y: 0)
                }
                if style == "slide" {
                    UIView.animate(
                        withDuration: 0.45, delay: 0,
                        usingSpringWithDamping: 0.88,
                        initialSpringVelocity: 0,
                        options: [.allowUserInteraction,
                                  .beginFromCurrentState],
                        animations: animations)
                } else {
                    // クロスフェードはバネだと変化が前半に
                    // 寄ってフェードに見えないため均等に
                    UIView.animate(
                        withDuration: 0.64, delay: 0,
                        options: [.curveEaseInOut,
                                  .allowUserInteraction,
                                  .beginFromCurrentState],
                        animations: animations)
                }
            }
        }
    }

    private func syncImage() -> UIImage? {
        if let url,
           let image = ImageCache.shared.cached(
               url, maxPixelSize: maxPixelSize,
               allowSmaller: true,
               cropsBlackBars: cropsBlackBars) {
            return image
        }
        if let fallbackURL {
            return ImageCache.shared.cached(
                fallbackURL, maxPixelSize: 256,
                allowSmaller: true,
                cropsBlackBars: cropsBlackBars)
        }
        return nil
    }

    private func load(into imageView: UIImageView,
                      coordinator: Coordinator,
                      generation: Int? = nil,
                      view: ArtworkSwitchUIView? = nil) {
        if let image = syncImage(),
           imageView.image == nil {
            imageView.image = image
        }
        guard let url else {
            // URLが無い新曲は前曲を残さず空カードを出す
            if let view {
                view.frontCard.alpha = 1
                view.backCard.alpha = 0
                view.backImageView.image = nil
            }
            return
        }
        let maxPixelSize = self.maxPixelSize
        let fallbackURL = self.fallbackURL
        let generation = generation ?? coordinator.generation
        Task { @MainActor in
            var image = await ImageCache.shared.image(
                for: url, maxPixelSize: maxPixelSize,
                cropsBlackBars: cropsBlackBars)
            if image == nil, let fallbackURL {
                image = await ImageCache.shared.image(
                    for: fallbackURL, maxPixelSize: 256,
                    cropsBlackBars: cropsBlackBars)
            }
            guard coordinator.generation == generation
            else { return }
            guard let image else {
                // 取得失敗時は前曲を残し続けない。
                // 同曲の画質変更（viewなし）では今の画像を残す
                if let view {
                    imageView.image = nil
                    view.frontCard.alpha = 1
                    view.backCard.alpha = 0
                    view.backImageView.image = nil
                }
                return
            }
            imageView.image = image
            if let view, view.backCard.alpha > 0,
               view.frontCard.alpha < 1 {
                animateSwitch(view, coordinator: coordinator,
                              generation: generation)
            }
        }
    }
}

/// プレイリストアイコン。URLが変わっても旧アイコンを
/// 下に残し、新画像の取得が完了してから上に重ねて
/// クロスフェードする。URL変更時点で旧を捨てる形だと、
/// キャッシュ未命中時に旧が先に消えてグレー地になり、
/// フェードに見えないため
private struct PlaylistArtworkView: View {
    let url: URL?
    let size: Int
    let dimension: CGFloat
    let cornerRadius: CGFloat
    let isCircular: Bool
    var cropsBlackBars = true

    @State private var shownURL: URL?
    @State private var shownCropsBlackBars = true
    @State private var shownImage: UIImage?
    @State private var shownOpacity: Double = 1
    @State private var incomingURL: URL?
    @State private var incomingImage: UIImage?
    @State private var incomingOpacity: Double = 0

    init(url: URL?, size: Int, dimension: CGFloat,
         cornerRadius: CGFloat, isCircular: Bool,
         cropsBlackBars: Bool = true) {
        self.url = url
        self.size = size
        self.dimension = dimension
        self.cornerRadius = cornerRadius
        self.isCircular = isCircular
        self.cropsBlackBars = cropsBlackBars
        // キャッシュ済みなら初回描画から出す
        let cached = url.flatMap {
            ImageCache.shared.cached(
                $0, maxPixelSize: size, allowSmaller: true,
                cropsBlackBars: cropsBlackBars)
        }
        _shownURL = State(initialValue: cached == nil ? nil : url)
        _shownCropsBlackBars = State(
            initialValue: cropsBlackBars)
        _shownImage = State(initialValue: cached)
    }

    var body: some View {
        ZStack {
            if let shownImage {
                Image(uiImage: shownImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .opacity(shownOpacity)
            }
            if let incomingImage {
                Image(uiImage: incomingImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .opacity(incomingOpacity)
            }
        }
        .frame(width: dimension, height: dimension)
        .background(Color(white: 0.15))
        .clipShape(isCircular
                   ? AnyShape(Circle())
                   : AnyShape(RoundedRectangle(
                        cornerRadius: cornerRadius)))
        .clipped()
        .task(id: "\(url?.absoluteString ?? "")|\(cropsBlackBars)") {
            await transition(to: url)
        }
    }

    private func transition(to target: URL?) async {
        // フェード途中の新アイコンがあれば、それを
        // 表示中として確定してから次へ移る
        // （古いアイコンへ跳ね戻らないため）
        if let incomingImage, let incomingURL {
            shownImage = incomingImage
            shownURL = incomingURL
            shownOpacity = 1
            self.incomingImage = nil
            self.incomingURL = nil
            incomingOpacity = 0
        }
        if target == shownURL,
           cropsBlackBars == shownCropsBlackBars {
            if shownImage != nil, shownOpacity < 1 {
                withAnimation(.easeInOut(duration: 0.25)) {
                    shownOpacity = 1
                }
            }
            if let target { await refine(target) }
            return
        }
        guard let target else {
            await fadeOutShown()
            return
        }
        if let cached = ImageCache.shared.cached(
            target, maxPixelSize: size, allowSmaller: true,
            cropsBlackBars: cropsBlackBars) {
            await crossfade(to: cached, url: target)
            await refine(target)
            return
        }
        // 取得が終わるまで旧アイコンを出したまま待つ
        let fetched = await ImageCache.shared.image(
            for: target, maxPixelSize: size,
            cropsBlackBars: cropsBlackBars)
        guard !Task.isCancelled else { return }
        guard let fetched else {
            await fadeOutShown()
            return
        }
        await crossfade(to: fetched, url: target)
    }

    /// 新画像を旧アイコンの上に重ねてフェードインし、
    /// 終わったら表示中へ昇格させる
    private func crossfade(to image: UIImage,
                           url target: URL) async {
        incomingImage = image
        incomingURL = target
        incomingOpacity = 0
        // alpha 0のフレームを確実に提示してから始める
        // （挿入とアニメーション開始が合体すると
        // 即時表示に見えるため）
        try? await Task.sleep(nanoseconds: 30_000_000)
        guard !Task.isCancelled, incomingURL == target
        else { return }
        withAnimation(.easeInOut(duration: 0.25)) {
            incomingOpacity = 1
            shownOpacity = 1
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled, incomingURL == target
        else { return }
        shownImage = image
        shownURL = target
        shownCropsBlackBars = cropsBlackBars
        shownOpacity = 1
        incomingImage = nil
        incomingURL = nil
        incomingOpacity = 0
    }

    /// 表示先が無い／取得失敗時はグレー地へフェードする
    private func fadeOutShown() async {
        guard shownImage != nil else {
            shownURL = nil
            return
        }
        withAnimation(.easeInOut(duration: 0.25)) {
            shownOpacity = 0
        }
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard !Task.isCancelled else { return }
        shownImage = nil
        shownURL = nil
        shownOpacity = 1
    }

    /// 小さい寸法で表示した分は、本来の寸法を取り直して
    /// 同じ絵のまま鮮明化する（CachedImage従来挙動）
    private func refine(_ target: URL) async {
        guard ImageCache.shared.cached(
            target, maxPixelSize: size,
            cropsBlackBars: cropsBlackBars) == nil
        else { return }
        let fetched = await ImageCache.shared.image(
            for: target, maxPixelSize: size,
            cropsBlackBars: cropsBlackBars)
        guard !Task.isCancelled, let fetched else { return }
        if incomingURL == target {
            incomingImage = fetched
        } else if shownURL == target {
            shownImage = fetched
        }
    }
}

private final class PlayerBackgroundUIView: UIView {
    let backImageView = UIImageView()
    let frontImageView = UIImageView()
    // ぼかしはUIVisualEffectViewで重ねず、画像自体へ
    // 焼き込む。親の透明度アニメーションでぼかしだけ
    // 先に消えたり後から出たりして、素の画像が見えるため
    private let dimView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        // 下地は不透明な黒。後ろのタブが透けない
        backgroundColor = .black
        isOpaque = true
        clipsToBounds = true
        for imageView in [backImageView, frontImageView] {
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            addSubview(imageView)
        }
        dimView.backgroundColor =
            UIColor.black.withAlphaComponent(0.35)
        addSubview(dimView)
    }

    required init?(coder: NSCoder) { nil }

    /// 非表示中に来た切替。表示された時にフェードを始める
    /// （詳細背景用。タブ・再生画面の背景は
    /// fadesWhileHiddenで裏でも同時にフェードさせる）
    var pendingFade = false

    /// この画面自体が見えていなくてもフェードしてよいか。
    /// 各タブと再生画面の背景を同時にフェードさせ、
    /// 画面を切り替えた時に二重にフェードしないため。
    /// Music表示中かどうか・シートに覆われているかは
    /// fadeVisibilityCheck側で判定する
    var fadesWhileHidden = false

    /// SwiftUI側の実態可視判定（プレーヤー展開・詳細・
    /// シート等で覆われていないか）。alphaとwindowだけでは
    /// 覆われている状態を見分けられないため外から渡す
    var fadeVisibilityCheck: (() -> Bool)?

    /// 保留フェードの確認ループが走っているか
    /// （updateUIViewのたびに多重に予約しないため）
    private var pendingFadeScheduled = false

    var isEffectivelyVisible: Bool {
        guard window != nil else { return false }
        var view: UIView? = self
        while let current = view {
            if current.isHidden || current.alpha < 0.01 {
                return false
            }
            view = current.superview
        }
        return true
    }

    /// 今フェードを始めて見えるか。覆われている・
    /// バックグラウンドの間は始めず、表示されてから
    /// フェードさせる（強制完了はしない）
    var canFadeNow: Bool {
        (fadesWhileHidden || isEffectivelyVisible)
            && UIApplication.shared.applicationState == .active
            && (fadeVisibilityCheck?() ?? true)
    }

    func runFade() {
        pendingFade = false
        // 背面は不透明のまま残し、前面だけをフェードイン
        // させる。両方を同時に薄くすると中間で黒い下地が
        // 透けて、切り替わりが一瞬暗く見える
        UIView.animate(
            withDuration: 0.6, delay: 0,
            options: [.curveEaseInOut, .allowUserInteraction,
                      .beginFromCurrentState]) {
            self.frontImageView.alpha = 1
        } completion: { finished in
            // 完了したら背面の残像を消す（割り込み時は
            // 新しいフェードの背面を消さないよう触らない）
            if finished {
                self.backImageView.alpha = 0
                self.backImageView.image = nil
            }
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, pendingFade {
            schedulePendingFade()
        }
    }

    /// 表示されるまで待ってフェードを始める。
    /// 覆われている間は強制完了させず保留し続け、
    /// 見えるようになった時点でフェードさせる。
    /// 表示開始の通知が来ない経路（プレーヤーを閉じる等で
    /// タブ側が再評価されない）でも拾えるよう、
    /// 保留中は定期的に可視判定を確認する
    func schedulePendingFade(attempt: Int = 0) {
        guard pendingFade, !pendingFadeScheduled else { return }
        // 無期限に確認し続けない。約60秒で打ち切り、
        // 次に表示更新（updateUIView／windowへ入る）が
        // 来た時に改めて予約する
        guard attempt < 240 else { return }
        pendingFadeScheduled = true
        // 表示直後は細かく、長く隠れている間は間引く
        let interval = attempt < 30 ? 0.1 : 0.25
        DispatchQueue.main.asyncAfter(
            deadline: .now() + interval) { [weak self] in
            guard let self else { return }
            self.pendingFadeScheduled = false
            guard self.pendingFade else { return }
            // windowから外れている間は確認しない
            // （戻った時にdidMoveToWindowが予約し直す）
            guard self.window != nil else { return }
            if self.canFadeNow {
                self.runFade()
            } else {
                self.schedulePendingFade(attempt: attempt + 1)
            }
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        // ぼかしの端で透けないよう画像を少し大きく敷く
        let expanded = bounds.insetBy(
            dx: -bounds.width * 0.06,
            dy: -bounds.height * 0.06)
        backImageView.frame = expanded
        frontImageView.frame = expanded
        dimView.frame = bounds
    }
}

/// 再生中表示のイコライザーバー（公式風の見せかけ。
/// 音には連動しない）。停止中は低いまま静止する。
/// 一時停止・再開は振幅を0.45秒かけて畳む／開くので、
/// 即静止・即全開にならない。畳み終わったら
/// TimelineViewを止めるため、停止中の負荷は従来通り
private struct EqualizerBarsView: View {
    let playing: Bool
    var color: Color = .white

    /// 振幅の遷移（0=静止、1=全開）。表示開始時は
    /// 現在の再生状態に合わせ、スクロールで生成される
    /// たびにアニメーションしない
    @State private var envelopeFrom: Double
    @State private var envelopeTo: Double
    @State private var envelopeStart: Date?
    /// 畳んでいる間だけTimelineViewを回し続ける
    @State private var decaying = false
    @State private var transitionID = 0

    private static let envelopeDuration = 0.45

    init(playing: Bool, color: Color = .white) {
        self.playing = playing
        self.color = color
        _envelopeFrom = State(initialValue: playing ? 1 : 0)
        _envelopeTo = State(initialValue: playing ? 1 : 0)
    }

    private func envelope(at date: Date) -> Double {
        guard let envelopeStart else { return envelopeTo }
        let progress = min(
            max(date.timeIntervalSince(envelopeStart)
                / Self.envelopeDuration, 0), 1)
        // smoothstepで両端の速度を落とす
        let eased = progress * progress * (3 - 2 * progress)
        return envelopeFrom
            + (envelopeTo - envelopeFrom) * eased
    }

    var body: some View {
        TimelineView(.animation(
            minimumInterval: playing || decaying
                ? 1.0 / 30.0 : nil,
            paused: !playing && !decaying)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            let amplitude = envelope(at: context.date)
            HStack(alignment: .bottom, spacing: 2.5) {
                ForEach(0..<3, id: \.self) { index in
                    let phase = Double(index) * 2.1
                    let wave = 0.35
                        + 0.65 * abs(sin(t * 4.0 + phase))
                    let level = 0.25
                        + amplitude * (wave - 0.25)
                    Capsule()
                        .fill(color)
                        .frame(width: 3, height: 16 * level)
                }
            }
            .frame(width: 20, height: 16, alignment: .bottom)
        }
        .onChange(of: playing) { _, newValue in
            let now = Date()
            envelopeFrom = envelope(at: now)
            envelopeTo = newValue ? 1 : 0
            envelopeStart = now
            decaying = !newValue
            transitionID += 1
        }
        .task(id: transitionID) {
            guard transitionID > 0, !playing else { return }
            try? await Task.sleep(nanoseconds: 450_000_000)
            guard !Task.isCancelled, !playing else { return }
            decaying = false
            envelopeStart = nil
            envelopeFrom = 0
        }
    }
}

private struct MusicPlayerBackground: UIViewRepresentable {
    let trackID: String
    let url: URL?
    /// 実際に見えているかの判定。覆われている間は
    /// フェードを保留し、表示されてから始める
    var isVisible: () -> Bool = { true }
    /// この画面自体が見えていなくても同時にフェード
    /// させるか（各タブ・再生画面の背景用）
    var fadesWhileHidden = false
    /// 上下黒帯の切り抜き。nilなら従来通りMusic寸法は
    /// 切り抜く。再生画面側は「黒帯を残す」曲でfalseを
    /// 渡し、全画面のくっきり背景と構図を揃える
    var cropsBlackBars: Bool? = nil

    /// どこかの画面で表示（フェード開始）済みの曲。
    /// 後から生成された画面（未訪問タブ等）が同じ曲を
    /// もう一度フェードしないよう、初回だけ即時出す。
    /// 曲が無くなったら消すため、前セッションの背景が
    /// 再再生時に残ることはない
    private static var sharedShownTrackID: String?

    final class Coordinator {
        var shownID: String?
        var shownCropsBlackBars: Bool?
        var generation = 0
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PlayerBackgroundUIView {
        PlayerBackgroundUIView()
    }

    static func dismantleUIView(
        _ uiView: PlayerBackgroundUIView,
        coordinator: Coordinator) {
        uiView.pendingFade = false
        uiView.fadeVisibilityCheck = nil
        uiView.frontImageView.image = nil
        uiView.backImageView.image = nil
    }

    func updateUIView(_ view: PlayerBackgroundUIView,
                      context: Context) {
        // 可視判定は毎回最新のものを渡す（保留中の
        // フェードが表示開始を検知できるように）
        view.fadeVisibilityCheck = isVisible
        view.fadesWhileHidden = fadesWhileHidden
        let coordinator = context.coordinator
        // 同じ曲でも黒帯の扱いが変わったら作り直す
        guard coordinator.shownID != trackID
                || coordinator.shownCropsBlackBars
                    != cropsBlackBars else {
            // 非表示中に保留したフェードは、表示されて
            // 更新が来た時点で始める
            if view.pendingFade {
                view.schedulePendingFade()
            }
            return
        }
        // 初回だけ、他の画面で表示済みの曲なら即時出す。
        // まだどこでも出ていない曲（詳細を開いたまま
        // 初回再生した時など）は通常通りフェードさせる
        let instant = coordinator.shownID == nil
            && !trackID.isEmpty
            && Self.sharedShownTrackID == trackID
        coordinator.shownID = trackID
        coordinator.shownCropsBlackBars = cropsBlackBars
        coordinator.generation += 1
        let generation = coordinator.generation
        guard let url else {
            if trackID.isEmpty {
                Self.sharedShownTrackID = nil
            }
            view.pendingFade = false
            // 曲を閉じた時は即座に消さず、背景フェード
            // （0.6秒）に合わせて薄れて黒へ戻す
            if view.frontImageView.image != nil
                || view.backImageView.image != nil {
                DispatchQueue.main.async { [weak view] in
                    guard let view,
                          coordinator.generation == generation
                    else { return }
                    UIView.animate(
                        withDuration: 0.6, delay: 0,
                        options: [.curveEaseInOut,
                                  .beginFromCurrentState]) {
                        view.frontImageView.alpha = 0
                        view.backImageView.alpha = 0
                    } completion: { _ in
                        guard coordinator.generation
                                == generation else { return }
                        view.frontImageView.image = nil
                        view.backImageView.image = nil
                    }
                }
            }
            return
        }
        if let image = ImageCache.shared.cached(
            url, maxPixelSize: 256, allowSmaller: true,
            cropsBlackBars: cropsBlackBars) {
            apply(image, to: view, instant: instant,
                  coordinator: coordinator,
                  generation: generation)
            return
        }
        // 新曲の背景が届くまでは前曲の背景を出したまま待つ。
        // 先に消すと後ろが透けて点滅する
        Task { @MainActor in
            guard let image = await ImageCache.shared.image(
                for: url, maxPixelSize: 256,
                cropsBlackBars: cropsBlackBars),
                  coordinator.generation == generation
            else { return }
            apply(image, to: view, instant: instant,
                  coordinator: coordinator,
                  generation: generation)
        }
    }

    private static let ciContext = CIContext(
        options: [.useSoftwareRenderer: false])

    private static let blurredCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        // 無制限に溜めない（256pxぼかし画像を最大12曲分）
        cache.countLimit = 12
        cache.totalCostLimit = 12 * 256 * 256 * 4
        return cache
    }()

    private static func blurred(_ image: UIImage) -> UIImage {
        guard let ciImage = CIImage(image: image),
              let filter = CIFilter(
                  name: "CIGaussianBlur") else { return image }
        filter.setValue(ciImage.clampedToExtent(),
                        forKey: kCIInputImageKey)
        filter.setValue(28, forKey: kCIInputRadiusKey)
        guard let output = filter.outputImage?
                .cropped(to: ciImage.extent),
              let cgImage = Self.ciContext.createCGImage(
                  output, from: ciImage.extent)
        else { return image }
        return UIImage(cgImage: cgImage, scale: image.scale,
                       orientation: image.imageOrientation)
    }

    private func apply(_ rawImage: UIImage,
                       to view: PlayerBackgroundUIView,
                       instant: Bool,
                       coordinator: Coordinator,
                       generation: Int) {
        // 黒帯の扱いが違うぼかしを混ぜない
        let cacheKey = "\(trackID)|\(cropsBlackBars == false ? "keep" : "crop")" as NSString
        if let cached = Self.blurredCache.object(
            forKey: cacheKey) {
            // 即時表示の時は同期に出す。asyncにすると
            // 最初の1フレームだけ黒地＋黒幕が見えて、
            // 詳細を開く時に背景が一瞬暗くなる
            if instant {
                present(cached, to: view, instant: true)
                return
            }
            // キャッシュ命中でもSwiftUI更新の中で同期に
            // presentしない。alpha=0の描画とフェード開始が
            // 同じトランザクションへ合体し、透明→不透明が
            // 無変化として即時適用されてフェードが消えるため、
            // 常に更新の外でpresentする
            let trackID = self.trackID
            DispatchQueue.main.async { [weak view] in
                guard let view,
                      coordinator.generation == generation,
                      coordinator.shownID == trackID
                else { return }
                present(cached, to: view, instant: instant)
            }
            return
        }
        // ぼかし生成はメインスレッドでやらない
        // （曲替わりの遷移と重なると引っかかる）。
        // 生成中に曲が変わっていたら捨てる
        let trackID = self.trackID
        Task.detached(priority: .userInitiated) {
            let image = Self.blurred(rawImage)
            let cost = Int(image.size.width * image.scale)
                * Int(image.size.height * image.scale) * 4
            Self.blurredCache.setObject(
                image, forKey: cacheKey,
                cost: cost)
            await MainActor.run {
                guard coordinator.generation == generation,
                      coordinator.shownID == trackID
                else { return }
                present(image, to: view, instant: instant)
            }
        }
    }

    private func present(_ image: UIImage,
                         to view: PlayerBackgroundUIView,
                         instant: Bool) {
        Self.sharedShownTrackID = trackID
        // 前曲は前面に残っている分がそのまま背面になる
        // （初回・曲なしの後はnil＝黒からのフェード）
        let previous = view.frontImageView.image
        guard !instant, previous !== image else {
            view.pendingFade = false
            view.frontImageView.image = image
            view.frontImageView.alpha = 1
            view.backImageView.image = nil
            view.backImageView.alpha = 0
            return
        }
        view.backImageView.image = previous
        view.backImageView.alpha = previous == nil ? 0 : 1
        view.frontImageView.image = image
        view.frontImageView.alpha = 0
        if view.canFadeNow {
            // alpha=0が実際に1フレーム提示されてから
            // フェードを始める。同一ランループ周期内の
            // asyncでは提示前に開始が合体し、透明→不透明が
            // 無変化として即時適用されることがあるため、
            // 1フレーム分（60Hzで約16.7ms）より長く置く。
            // 置いている間に覆われたら保留へ回す
            DispatchQueue.main.asyncAfter(
                deadline: .now() + 0.02) { [weak view] in
                guard let view,
                      view.frontImageView.image === image
                else { return }
                if view.canFadeNow {
                    view.runFade()
                } else {
                    view.pendingFade = true
                    view.schedulePendingFade()
                }
            }
        } else {
            view.pendingFade = true
            view.schedulePendingFade()
        }
    }
}

private struct LyricsLoadingSkeleton: View {
    @State private var phase: CGFloat = -1
    // 読み込みが速い時にチラつかないよう、出すまで少し待つ
    @State private var shown = false
    var body: some View {
        // 表示領域の実寸で枠を固定する。中身が領域より
        // 高いとマスクのフェード範囲が領域外へ出てしまう
        GeometryReader { geo in
        VStack(alignment: .leading, spacing: 18) {
            ForEach([0.72, 0.52, 0.84, 0.44, 0.66, 0.58,
                     0.78, 0.48, 0.62, 0.88, 0.54, 0.70], id: \.self) { ratio in
                Capsule()
                    .fill(Color.white.opacity(0.14))
                    .overlay {
                        GeometryReader { geo in
                            LinearGradient(colors: [.clear, .white.opacity(0.28), .clear],
                                           startPoint: .leading, endPoint: .trailing)
                                .offset(x: phase * geo.size.width)
                        }
                        .clipShape(Capsule())
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: 18)
                    .scaleEffect(x: ratio, anchor: .leading)
            }
            Spacer()
        }
        .padding(.horizontal, 28)
        .padding(.top, 64)
        .frame(width: geo.size.width, height: geo.size.height,
               alignment: .topLeading)
        // 歌詞本体と同じ上下10%フェード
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
        }
        .opacity(shown ? 1 : 0)
        .onAppear {
            withAnimation(.linear(duration: 1.2).repeatForever(autoreverses: false)) {
                phase = 1
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: 350_000_000)
                withAnimation(.easeOut(duration: 0.25)) {
                    shown = true
                }
            }
        }
    }
}

/// Musicコメント取得中のスケルトン。取得後の
/// コメント一覧（見出し＋並び替えチップ＋
/// アイコン32ptの行、余白16・行間20）と同じ
/// 寸法にして、取得完了時のレイアウト跳ねを
/// 小さくする。背景はアートワークが透けるため
/// 歌詞スケルトンと同じ白の半透明＋シマー
private struct MusicCommentsLoadingSkeleton: View {
    @State private var phase: CGFloat = -1

    /// 行ごとの本文行の幅割合（行数もばらつかせる）
    private let lineRatios: [[CGFloat]] = [
        [0.96, 0.72],
        [0.88, 0.94, 0.46],
        [0.92, 0.58],
        [0.98, 0.84, 0.64],
        [0.76, 0.42],
        [0.94, 0.68],
    ]
    /// 行ごとの名前バーの幅
    private let nameWidths: [CGFloat] =
        [92, 64, 118, 76, 104, 58]

    var body: some View {
        // 表示領域の実寸で枠を固定する。中身が領域より
        // 高いと下の操作系を押し下げてしまい、マスクの
        // フェード範囲も領域外へ出てしまう（歌詞
        // スケルトンと同じ方式）
        GeometryReader { geo in
        VStack(spacing: 0) {
            // 見出し＋並び替えチップは中身が決まって
            // いるので本物を出す（件数は取得後）。
            // 取得直後は人気順が選択中
            HStack(spacing: 8) {
                Text(verbatim: L("コメント"))
                    .font(.headline)
                    .foregroundColor(.white)
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        chip(L("人気順"), selected: true)
                        chip(L("新しい順"), selected: false)
                        chip(L("いいね順"), selected: false)
                        chip(L("時間指定"), selected: false)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            VStack(alignment: .leading, spacing: 20) {
                ForEach(lineRatios.indices, id: \.self) { row in
                    HStack(alignment: .top, spacing: 10) {
                        Circle()
                            .fill(Color.white.opacity(0.14))
                            .frame(width: 32, height: 32)
                        VStack(alignment: .leading, spacing: 6) {
                            bar(width: nameWidths[row],
                                height: 12)
                            ForEach(lineRatios[row].indices,
                                    id: \.self) { line in
                                bar(width: nil, height: 14)
                                    .scaleEffect(
                                        x: lineRatios[row][line],
                                        anchor: .leading)
                            }
                            bar(width: 44, height: 12)
                        }
                        .frame(maxWidth: .infinity,
                               alignment: .leading)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            // 上は取得後の一覧（先頭アンカー1pt＋
            // 行間20pt）と先頭行の位置を揃える。
            // 下は一覧と同じく40pt残す
            .padding(.top, 21)
            .padding(.bottom, 40)
            // 見出し（高さ24＋上下余白12×2＝48pt）を
            // 除いた残りの高さに固定し、はみ出す行は
            // 切り取る。フェードは固定後の高さに掛ける
            // ので、下端フェードが表示領域内に入る
            .frame(height: max(0, geo.size.height - 48),
                   alignment: .top)
            .clipped()
            // 取得後の一覧と同じ上下端フェード（上4%・下10%）
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .clear, location: 0),
                        .init(color: .black, location: 0.04),
                        .init(color: .black, location: 0.90),
                        .init(color: .clear, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom)
            }
        }
        .frame(width: geo.size.width, height: geo.size.height,
               alignment: .topLeading)
        .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            withAnimation(.linear(duration: 1.2)
                .repeatForever(autoreverses: false)) {
                phase = 1
            }
        }
    }

    /// 取得後の一覧（Musicはダーク固定・未選択は
    /// 白半透明）と同じ見た目のチップ
    private func chip(_ title: String,
                      selected: Bool) -> some View {
        Text(title)
            .font(.caption.bold())
            .foregroundColor(selected ? .black : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(selected
                        ? Color.white
                        : Color.white.opacity(0.18))
            .cornerRadius(12)
    }

    /// 幅指定ありは固定幅、なしは列いっぱい
    @ViewBuilder
    private func bar(width: CGFloat?, height: CGFloat)
        -> some View {
        let shape = RoundedRectangle(cornerRadius: 4)
        if let width {
            shape.fill(Color.white.opacity(0.14))
                .overlay { shimmer }
                .clipShape(shape)
                .frame(width: width, height: height)
        } else {
            shape.fill(Color.white.opacity(0.14))
                .overlay { shimmer }
                .clipShape(shape)
                .frame(maxWidth: .infinity)
                .frame(height: height)
        }
    }

    private var shimmer: some View {
        GeometryReader { geo in
            LinearGradient(
                colors: [.clear, .white.opacity(0.28), .clear],
                startPoint: .leading, endPoint: .trailing)
                .offset(x: phase * geo.size.width)
        }
    }
}
