import SwiftUI
import UIKit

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
/// MusicState自体は購読対象ではない入れ物で、従来の
/// state.xxx参照を各グループへ転送する

/// タブ・詳細表示など、Rootも見るナビゲーション状態
final class MusicNavigationState: ObservableObject {
    @Published var tab: Int = 0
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
    @Published var shelves: [MusicShelf] = []
    @Published var extraShelves: [MusicShelf] = []
    @Published var loadingExtraShelfTitles: Set<String> = []
    @Published var extraShelfErrors: [String: String] = [:]
    @Published var isLoadingHome: Bool = false
    @Published var homeError: String?
    @Published var didLoadHome: Bool = false
}

/// 棚の開閉状態。ホーム棚とライブラリ棚（いいねした曲／
/// 登録アーティスト）で共用するため、ホーム状態とは分ける。
/// ライブラリがホーム状態を購読しない構成でも、見出し
/// タップで即座に再描画されるようにする
final class MusicShelfExpansionState: ObservableObject {
    @Published var expandedExtraShelfTitles: Set<String> = []
    @Published var expandedHomeShelfKeys: Set<String> = []
}

/// 探すタブの検索
final class MusicSearchState: ObservableObject {
    @Published var query: String = ""
    @Published var searchResults: [MusicItem] = []
    @Published var isSearching: Bool = false
    @Published var searchError: String?
    @Published var searchSuggestions: [String] = []
    @Published var suggestionItems: [MusicItem] = []
    @Published var suggestionsActive: Bool = false
    @Published var suggestionTask: Task<Void, Never>?
    @Published var musicSearchHistory: [String] = []
    @Published var searchFocusRequest: Int = 0
    /// 検索の世代。リセットや新しい検索で進め、古い取得が
    /// 後から結果を書き戻さないようにする
    var searchGeneration: Int = 0

    /// 最初の検索画面（検索語なし・履歴表示）へ戻す。
    /// 探すタブの再タップと検索欄の×で使う
    func resetSearch() {
        searchGeneration += 1
        suggestionTask?.cancel()
        suggestionTask = nil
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
    /// ライブラリで並び替えたプレイリスト順（ID一覧）。
    /// 端末に保存して次回も使う。ここに無い新しい
    /// プレイリストは取得順で後ろに付く
    @Published var playlistOrder: [String] = []
    @Published var hiddenPlaylistIDs: Set<String> = []
    @Published var checkedPlaylistIDs: Set<String> = []
    /// hidden／checkedがどの取得経路（cookie／tv）で
    /// 判定した結果か。ログイン状態が変わって経路が
    /// 変わったら、前経路の判定結果は使わず判定し直す
    /// （表示には使わないため購読対象外）
    var playlistContentCheckRoute: String?
    /// 前回一覧へ統合したリンク追加分のID。設定→その他で
    /// 削除された分を、サーバー分が空の時でも一覧から
    /// 消せるように覚える（表示には使わない）
    var knownLinkedPlaylistIDs: Set<String> = []
    @Published var libraryShelves: [MusicShelf] = []
    /// 自分のプレイリスト（いいねした曲を含む）内の曲ID。
    /// クイックピックから既に持っている曲を除くため。
    /// プレイリストID→曲ID一覧で、端末に保存して
    /// 起動直後から除外に使う（loadLibraryで更新）
    @Published var ownPlaylistTrackIDs: [String: [String]] = [:]
    @Published var isLoadingLibrary: Bool = false
}

/// キュー再生（曲行の現在曲・いいね表示でも使う）
final class MusicQueueState: ObservableObject {
    @Published var queue: [VideoItem] = []
    /// queueと並行する各曲の再生元browseID（プレイリスト
    /// 詳細・いいねした曲等から再生した場合だけ入る。
    /// クイックピック／検索等はnil）。自動キャッシュの
    /// 「保存しないプレイリスト」判定に使う。表示には
    /// 使わないため購読対象外で、queueの変更と一緒に保つ
    var queueSourceBrowseIDs: [String?] = []
    @Published var queueIndex: Int = 0
    @Published var shuffleOn: Bool = false
    @Published var repeatMode: Int = 0
    @Published var likedIDs: Set<String> = []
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
    @Published var artworkHighRes: Bool = false
    @Published var nowPlayingPullLocked: Bool?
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
    @Published var saveTarget: VideoItem?
    @Published var toast: String?
    @Published var sleepMinutes: Int = 0
    @Published var sleepTask: Task<Void, Never>?
    @Published var cacheScheduleTask: Task<Void, Never>?
    @Published var artworkPalettes: [String: [Double]] = [:]
}

/// 波形（棒／膜）の表示設定。端末に保存して次回も使う
final class MusicWaveformState: ObservableObject {
    /// 円形波形表示（オフ／棒／膜）。初期値はオフ
    @Published var waveformStyle: MusicWaveformStyle = .off
    /// 波形（棒／膜）の時にアートワークを出すか。
    /// オフでもミニ表示のアートワークは従来通り出る
    @Published var waveformArtworkOn: Bool = true
    /// 膜に対するアートワークの位置（最前面／粒の前・
    /// 輪の後ろ／最後面）。初期値は従来通り最後面
    @Published var artworkPosition:
        WaveformArtworkPosition = .back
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

    /// navはRootが購読するため外から渡す
    init(nav: MusicNavigationState = MusicNavigationState()) {
        self.nav = nav
    }

    func resetSearch() { search.resetSearch() }

    // 各グループへの転送（従来のstate.xxx参照を保つため）
    var tab: Int {
        get { nav.tab }
        set { nav.tab = newValue }
    }
    var openedList: MusicItem? {
        get { nav.openedList }
        set { nav.openedList = newValue }
    }
    var openedListGeneration: Int { nav.openedListGeneration }
    var openedTracks: [MusicItem] {
        get { nav.openedTracks }
        set { nav.openedTracks = newValue }
    }
    var removingPlaylistTrackKeys: Set<String> {
        get { nav.removingPlaylistTrackKeys }
        set { nav.removingPlaylistTrackKeys = newValue }
    }
    var isLoadingList: Bool {
        get { nav.isLoadingList }
        set { nav.isLoadingList = newValue }
    }
    var libraryLoadRequest: Int {
        get { nav.libraryLoadRequest }
        set { nav.libraryLoadRequest = newValue }
    }
    var shelves: [MusicShelf] {
        get { home.shelves }
        set { home.shelves = newValue }
    }
    var extraShelves: [MusicShelf] {
        get { home.extraShelves }
        set { home.extraShelves = newValue }
    }
    var expandedExtraShelfTitles: Set<String> {
        get { shelfExpansion.expandedExtraShelfTitles }
        set { shelfExpansion.expandedExtraShelfTitles = newValue }
    }
    var loadingExtraShelfTitles: Set<String> {
        get { home.loadingExtraShelfTitles }
        set { home.loadingExtraShelfTitles = newValue }
    }
    var extraShelfErrors: [String: String] {
        get { home.extraShelfErrors }
        set { home.extraShelfErrors = newValue }
    }
    var expandedHomeShelfKeys: Set<String> {
        get { shelfExpansion.expandedHomeShelfKeys }
        set { shelfExpansion.expandedHomeShelfKeys = newValue }
    }
    var isLoadingHome: Bool {
        get { home.isLoadingHome }
        set { home.isLoadingHome = newValue }
    }
    var homeError: String? {
        get { home.homeError }
        set { home.homeError = newValue }
    }
    var didLoadHome: Bool {
        get { home.didLoadHome }
        set { home.didLoadHome = newValue }
    }
    var query: String {
        get { search.query }
        set { search.query = newValue }
    }
    var searchResults: [MusicItem] {
        get { search.searchResults }
        set { search.searchResults = newValue }
    }
    var isSearching: Bool {
        get { search.isSearching }
        set { search.isSearching = newValue }
    }
    var searchError: String? {
        get { search.searchError }
        set { search.searchError = newValue }
    }
    var searchSuggestions: [String] {
        get { search.searchSuggestions }
        set { search.searchSuggestions = newValue }
    }
    var suggestionItems: [MusicItem] {
        get { search.suggestionItems }
        set { search.suggestionItems = newValue }
    }
    var suggestionsActive: Bool {
        get { search.suggestionsActive }
        set { search.suggestionsActive = newValue }
    }
    var suggestionTask: Task<Void, Never>? {
        get { search.suggestionTask }
        set { search.suggestionTask = newValue }
    }
    var musicSearchHistory: [String] {
        get { search.musicSearchHistory }
        set { search.musicSearchHistory = newValue }
    }
    var searchFocusRequest: Int {
        get { search.searchFocusRequest }
        set { search.searchFocusRequest = newValue }
    }
    var searchGeneration: Int {
        get { search.searchGeneration }
        set { search.searchGeneration = newValue }
    }
    var myPlaylists: [PlaylistItem] {
        get { library.myPlaylists }
        set { library.myPlaylists = newValue }
    }
    var playlistOrder: [String] {
        get { library.playlistOrder }
        set { library.playlistOrder = newValue }
    }
    var hiddenPlaylistIDs: Set<String> {
        get { library.hiddenPlaylistIDs }
        set { library.hiddenPlaylistIDs = newValue }
    }
    var checkedPlaylistIDs: Set<String> {
        get { library.checkedPlaylistIDs }
        set { library.checkedPlaylistIDs = newValue }
    }
    var knownLinkedPlaylistIDs: Set<String> {
        get { library.knownLinkedPlaylistIDs }
        set { library.knownLinkedPlaylistIDs = newValue }
    }
    var libraryShelves: [MusicShelf] {
        get { library.libraryShelves }
        set { library.libraryShelves = newValue }
    }
    var ownPlaylistTrackIDs: [String: [String]] {
        get { library.ownPlaylistTrackIDs }
        set { library.ownPlaylistTrackIDs = newValue }
    }
    var isLoadingLibrary: Bool {
        get { library.isLoadingLibrary }
        set { library.isLoadingLibrary = newValue }
    }
    var queue: [VideoItem] {
        get { queueState.queue }
        set { queueState.queue = newValue }
    }
    var queueSourceBrowseIDs: [String?] {
        get { queueState.queueSourceBrowseIDs }
        set { queueState.queueSourceBrowseIDs = newValue }
    }
    var queueIndex: Int {
        get { queueState.queueIndex }
        set { queueState.queueIndex = newValue }
    }
    var shuffleOn: Bool {
        get { queueState.shuffleOn }
        set { queueState.shuffleOn = newValue }
    }
    var repeatMode: Int {
        get { queueState.repeatMode }
        set { queueState.repeatMode = newValue }
    }
    var likedIDs: Set<String> {
        get { queueState.likedIDs }
        set { queueState.likedIDs = newValue }
    }
    var nowPlayingProgress: Double {
        get { nowPlaying.nowPlayingProgress }
        set { nowPlaying.nowPlayingProgress = newValue }
    }
    var nowPlayingExpandedSettled: Bool {
        get { nowPlaying.nowPlayingExpandedSettled }
        set { nowPlaying.nowPlayingExpandedSettled = newValue }
    }
    var nowPlayingTransitionGeneration: Int {
        get { nowPlaying.nowPlayingTransitionGeneration }
        set { nowPlaying.nowPlayingTransitionGeneration = newValue }
    }
    var barArtworkFrame: CGRect {
        get { nowPlaying.barArtworkFrame }
        set { nowPlaying.barArtworkFrame = newValue }
    }
    var fullArtworkFrame: CGRect {
        get { nowPlaying.fullArtworkFrame }
        set { nowPlaying.fullArtworkFrame = newValue }
    }
    var artworkHighRes: Bool {
        get { nowPlaying.artworkHighRes }
        set { nowPlaying.artworkHighRes = newValue }
    }
    var nowPlayingPullLocked: Bool? {
        get { nowPlaying.nowPlayingPullLocked }
        set { nowPlaying.nowPlayingPullLocked = newValue }
    }
    var showSettings: Bool {
        get { chrome.showSettings }
        set { chrome.showSettings = newValue }
    }
    var settingsLoginScope: String? {
        get { chrome.settingsLoginScope }
        set { chrome.settingsLoginScope = newValue }
    }
    var showQueue: Bool {
        get { chrome.showQueue }
        set { chrome.showQueue = newValue }
    }
    var saveTarget: VideoItem? {
        get { chrome.saveTarget }
        set { chrome.saveTarget = newValue }
    }
    var toast: String? {
        get { chrome.toast }
        set { chrome.toast = newValue }
    }
    var sleepMinutes: Int {
        get { chrome.sleepMinutes }
        set { chrome.sleepMinutes = newValue }
    }
    var sleepTask: Task<Void, Never>? {
        get { chrome.sleepTask }
        set { chrome.sleepTask = newValue }
    }
    var cacheScheduleTask: Task<Void, Never>? {
        get { chrome.cacheScheduleTask }
        set { chrome.cacheScheduleTask = newValue }
    }
    var artworkPalettes: [String: [Double]] {
        get { chrome.artworkPalettes }
        set { chrome.artworkPalettes = newValue }
    }
    var waveformStyle: MusicWaveformStyle {
        get { waveform.waveformStyle }
        set { waveform.waveformStyle = newValue }
    }
    var waveformArtworkOn: Bool {
        get { waveform.waveformArtworkOn }
        set { waveform.waveformArtworkOn = newValue }
    }
    var artworkPosition: WaveformArtworkPosition {
        get { waveform.artworkPosition }
        set { waveform.artworkPosition = newValue }
    }
    var waveformRainbowOn: Bool {
        get { waveform.waveformRainbowOn }
        set { waveform.waveformRainbowOn = newValue }
    }
    var membraneRainbowOn: Bool {
        get { waveform.membraneRainbowOn }
        set { waveform.membraneRainbowOn = newValue }
    }
    var membraneParticles: MembraneParticleLevel {
        get { waveform.membraneParticles }
        set { waveform.membraneParticles = newValue }
    }
    var membraneResolution: MembraneResolutionLevel {
        get { waveform.membraneResolution }
        set { waveform.membraneResolution = newValue }
    }
    var membraneFPS: MembraneFPSLevel {
        get { waveform.membraneFPS }
        set { waveform.membraneFPS = newValue }
    }
    var showLyrics: Bool {
        get { lyricsState.showLyrics }
        set { lyricsState.showLyrics = newValue }
    }
    var lyricsCache: [String: MusicLyrics] {
        get { lyricsState.lyricsCache }
        set { lyricsState.lyricsCache = newValue }
    }
    var lyricsLoadingID: String? {
        get { lyricsState.lyricsLoadingID }
        set { lyricsState.lyricsLoadingID = newValue }
    }
    var lyricsFailedIDs: Set<String> {
        get { lyricsState.lyricsFailedIDs }
        set { lyricsState.lyricsFailedIDs = newValue }
    }
    var showLyricsProviderPicker: Bool {
        get { lyricsState.showLyricsProviderPicker }
        set { lyricsState.showLyricsProviderPicker = newValue }
    }
    var lyricsUnavailableProviders: [String: Set<LyricsProvider>] {
        get { lyricsState.lyricsUnavailableProviders }
        set { lyricsState.lyricsUnavailableProviders = newValue }
    }
    var manualLyricsProviders: [String: LyricsProvider] {
        get { lyricsState.manualLyricsProviders }
        set { lyricsState.manualLyricsProviders = newValue }
    }
    var lyricsOffsets: [String: Double] {
        get { lyricsState.lyricsOffsets }
        set { lyricsState.lyricsOffsets = newValue }
    }
    var lyricsWordSyncOn: Bool {
        get { lyricsState.lyricsWordSyncOn }
        set { lyricsState.lyricsWordSyncOn = newValue }
    }
    var lyricsGenerations: [String: Int] {
        get { lyricsState.lyricsGenerations }
        set { lyricsState.lyricsGenerations = newValue }
    }
    var lyricsPickerPendingTrackID: String? {
        get { lyricsState.lyricsPickerPendingTrackID }
        set { lyricsState.lyricsPickerPendingTrackID = newValue }
    }
    var lyricsSettingsSignature: String {
        get { lyricsState.lyricsSettingsSignature }
        set { lyricsState.lyricsSettingsSignature = newValue }
    }
}

/// Music画面の入口。担当部分ごとに必要な状態グループ
/// だけを購読するホストへ振り分ける（検索入力でホームや
/// Rootが、再生画面プルでタブ中身が再評価されないように）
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
        /// iOS 17用（タブ中身とオーバーレイを重ねた全体）
        case all
    }

    var body: some View {
        switch part {
        case .tab(let index):
            switch index {
            case 1:
                MusicSearchTabHost(isPresented: $isPresented,
                                   player: player, state: state,
                                   part: part)
            case 2:
                MusicLibraryTabHost(isPresented: $isPresented,
                                    player: player, state: state,
                                    part: part)
            default:
                MusicHomeTabHost(isPresented: $isPresented,
                                 player: player, state: state,
                                 part: part)
            }
        case .chrome:
            MusicChromeHost(isPresented: $isPresented,
                            player: player, state: state,
                            part: part)
        case .all:
            MusicAllHost(isPresented: $isPresented,
                         player: player, state: state,
                         part: part)
        }
    }
}

/// ホームタブの購読範囲（検索・再生画面・波形・歌詞は購読しない）
private struct MusicHomeTabHost: View {
    @Binding var isPresented: Bool
    let player: PlayerController
    let state: MusicState
    let part: MusicView.Part
    @ObservedObject private var nav: MusicNavigationState
    @ObservedObject private var home: MusicHomeState
    @ObservedObject private var shelfExpansion:
        MusicShelfExpansionState
    @ObservedObject private var library: MusicLibraryState
    @ObservedObject private var queueState: MusicQueueState

    init(isPresented: Binding<Bool>, player: PlayerController,
         state: MusicState, part: MusicView.Part) {
        _isPresented = isPresented
        self.player = player
        self.state = state
        self.part = part
        _nav = ObservedObject(wrappedValue: state.nav)
        _home = ObservedObject(wrappedValue: state.home)
        _shelfExpansion = ObservedObject(
            wrappedValue: state.shelfExpansion)
        _library = ObservedObject(wrappedValue: state.library)
        _queueState = ObservedObject(wrappedValue: state.queueState)
    }

    var body: some View {
        MusicViewContent(isPresented: $isPresented,
                         player: player, state: state, part: part)
    }
}

/// 探すタブの購読範囲（ホーム・再生画面・波形・歌詞は購読しない。
/// 詳細表示がライブラリ情報を見るためlibraryも含める）
private struct MusicSearchTabHost: View {
    @Binding var isPresented: Bool
    let player: PlayerController
    let state: MusicState
    let part: MusicView.Part
    @ObservedObject private var nav: MusicNavigationState
    @ObservedObject private var search: MusicSearchState
    @ObservedObject private var library: MusicLibraryState
    @ObservedObject private var queueState: MusicQueueState

    init(isPresented: Binding<Bool>, player: PlayerController,
         state: MusicState, part: MusicView.Part) {
        _isPresented = isPresented
        self.player = player
        self.state = state
        self.part = part
        _nav = ObservedObject(wrappedValue: state.nav)
        _search = ObservedObject(wrappedValue: state.search)
        _library = ObservedObject(wrappedValue: state.library)
        _queueState = ObservedObject(wrappedValue: state.queueState)
    }

    var body: some View {
        MusicViewContent(isPresented: $isPresented,
                         player: player, state: state, part: part)
    }
}

/// ライブラリタブの購読範囲（ホーム・検索・再生画面・
/// 波形・歌詞は購読しない。棚開閉は専用グループを購読する）
private struct MusicLibraryTabHost: View {
    @Binding var isPresented: Bool
    let player: PlayerController
    let state: MusicState
    let part: MusicView.Part
    @ObservedObject private var nav: MusicNavigationState
    @ObservedObject private var shelfExpansion:
        MusicShelfExpansionState
    @ObservedObject private var library: MusicLibraryState
    @ObservedObject private var queueState: MusicQueueState

    init(isPresented: Binding<Bool>, player: PlayerController,
         state: MusicState, part: MusicView.Part) {
        _isPresented = isPresented
        self.player = player
        self.state = state
        self.part = part
        _nav = ObservedObject(wrappedValue: state.nav)
        _shelfExpansion = ObservedObject(
            wrappedValue: state.shelfExpansion)
        _library = ObservedObject(wrappedValue: state.library)
        _queueState = ObservedObject(wrappedValue: state.queueState)
    }

    var body: some View {
        MusicViewContent(isPresented: $isPresented,
                         player: player, state: state, part: part)
    }
}

/// 再生バー／再生画面オーバーレイの購読範囲（検索は購読しない。
/// 設定シートを閉じた時の再取得判定でhome、キュー・保存先で
/// libraryも見る）
private struct MusicChromeHost: View {
    @Binding var isPresented: Bool
    let player: PlayerController
    let state: MusicState
    let part: MusicView.Part
    @ObservedObject private var nav: MusicNavigationState
    @ObservedObject private var home: MusicHomeState
    @ObservedObject private var library: MusicLibraryState
    @ObservedObject private var queueState: MusicQueueState
    @ObservedObject private var nowPlaying: MusicNowPlayingState
    @ObservedObject private var chrome: MusicChromeState
    @ObservedObject private var waveform: MusicWaveformState
    @ObservedObject private var lyricsState: MusicLyricsState

    init(isPresented: Binding<Bool>, player: PlayerController,
         state: MusicState, part: MusicView.Part) {
        _isPresented = isPresented
        self.player = player
        self.state = state
        self.part = part
        _nav = ObservedObject(wrappedValue: state.nav)
        _home = ObservedObject(wrappedValue: state.home)
        _library = ObservedObject(wrappedValue: state.library)
        _queueState = ObservedObject(wrappedValue: state.queueState)
        _nowPlaying = ObservedObject(wrappedValue: state.nowPlaying)
        _chrome = ObservedObject(wrappedValue: state.chrome)
        _waveform = ObservedObject(wrappedValue: state.waveform)
        _lyricsState = ObservedObject(wrappedValue: state.lyricsState)
    }

    var body: some View {
        MusicViewContent(isPresented: $isPresented,
                         player: player, state: state, part: part)
    }
}

/// iOS 17用（タブ中身とオーバーレイを重ねた全体）。
/// 一つの画面で全部表示するため全グループを購読する
private struct MusicAllHost: View {
    @Binding var isPresented: Bool
    let player: PlayerController
    let state: MusicState
    let part: MusicView.Part
    @ObservedObject private var nav: MusicNavigationState
    @ObservedObject private var home: MusicHomeState
    @ObservedObject private var shelfExpansion:
        MusicShelfExpansionState
    @ObservedObject private var search: MusicSearchState
    @ObservedObject private var library: MusicLibraryState
    @ObservedObject private var queueState: MusicQueueState
    @ObservedObject private var nowPlaying: MusicNowPlayingState
    @ObservedObject private var chrome: MusicChromeState
    @ObservedObject private var waveform: MusicWaveformState
    @ObservedObject private var lyricsState: MusicLyricsState

    init(isPresented: Binding<Bool>, player: PlayerController,
         state: MusicState, part: MusicView.Part) {
        _isPresented = isPresented
        self.player = player
        self.state = state
        self.part = part
        _nav = ObservedObject(wrappedValue: state.nav)
        _home = ObservedObject(wrappedValue: state.home)
        _shelfExpansion = ObservedObject(
            wrappedValue: state.shelfExpansion)
        _search = ObservedObject(wrappedValue: state.search)
        _library = ObservedObject(wrappedValue: state.library)
        _queueState = ObservedObject(wrappedValue: state.queueState)
        _nowPlaying = ObservedObject(wrappedValue: state.nowPlaying)
        _chrome = ObservedObject(wrappedValue: state.chrome)
        _waveform = ObservedObject(wrappedValue: state.waveform)
        _lyricsState = ObservedObject(wrappedValue: state.lyricsState)
    }

    var body: some View {
        MusicViewContent(isPresented: $isPresented,
                         player: player, state: state, part: part)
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

    /// 左端28pt以内から始まった横優勢のドラッグだけ
    /// 追従する（縦スクロールや曲行タップと競合させない
    /// ため同時ジェスチャにする）。90pt以上、または
    /// 勢いよく離したら閉じる
    private var gesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                tapSuppressor.noteDragChanged()
                if lockedHorizontal == nil {
                    lockedHorizontal =
                        value.startLocation.x <= 28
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
    @Environment(\.ytOfficialLiquidGlass) private var officialGlass
    /// 再生画面アートワークの画質（設定→表示、長辺px）
    @AppStorage(Settings.musicArtworkQualityKey)
    private var musicArtworkQuality = 720
    /// アートワーク移動アニメーション（設定→表示）。
    /// オフでは移動レイヤーを出さず、ミニ画像常時＋
    /// 再生画面フェードの別処理にする
    @AppStorage(Settings.musicArtworkAnimationKey)
    private var musicArtworkAnimation = true
    /// タブ中身とオーバーレイで共有する状態
    /// 購読はホスト側が担当し、こちらは入れ物だけ持つ
    let state: MusicState
    /// このMusicViewが担う部分
    let part: Part

    typealias Part = MusicView.Part

    private var isAllPart: Bool {
        if case .all = part { return true }
        return false
    }

    // 共有状態への転送（本文側の参照を従来通り保つため）
    private var tab: Int {
        get { state.tab }
        nonmutating set { state.tab = newValue }
    }
    private var shelves: [MusicShelf] {
        get { state.shelves }
        nonmutating set { state.shelves = newValue }
    }
    private var extraShelves: [MusicShelf] {
        get { state.extraShelves }
        nonmutating set { state.extraShelves = newValue }
    }
    private var expandedExtraShelfTitles: Set<String> {
        get { state.expandedExtraShelfTitles }
        nonmutating set { state.expandedExtraShelfTitles = newValue }
    }
    private var loadingExtraShelfTitles: Set<String> {
        get { state.loadingExtraShelfTitles }
        nonmutating set { state.loadingExtraShelfTitles = newValue }
    }
    private var extraShelfErrors: [String: String] {
        get { state.extraShelfErrors }
        nonmutating set { state.extraShelfErrors = newValue }
    }
    private var expandedHomeShelfKeys: Set<String> {
        get { state.expandedHomeShelfKeys }
        nonmutating set { state.expandedHomeShelfKeys = newValue }
    }
    private var isLoadingHome: Bool {
        get { state.isLoadingHome }
        nonmutating set { state.isLoadingHome = newValue }
    }
    private var homeError: String? {
        get { state.homeError }
        nonmutating set { state.homeError = newValue }
    }
    private var didLoadHome: Bool {
        get { state.didLoadHome }
        nonmutating set { state.didLoadHome = newValue }
    }
    private var query: String {
        get { state.query }
        nonmutating set { state.query = newValue }
    }
    private var searchResults: [MusicItem] {
        get { state.searchResults }
        nonmutating set { state.searchResults = newValue }
    }
    private var isSearching: Bool {
        get { state.isSearching }
        nonmutating set { state.isSearching = newValue }
    }
    private var searchError: String? {
        get { state.searchError }
        nonmutating set { state.searchError = newValue }
    }
    private var searchSuggestions: [String] {
        get { state.searchSuggestions }
        nonmutating set { state.searchSuggestions = newValue }
    }
    private var suggestionItems: [MusicItem] {
        get { state.suggestionItems }
        nonmutating set { state.suggestionItems = newValue }
    }
    private var suggestionsActive: Bool {
        get { state.suggestionsActive }
        nonmutating set { state.suggestionsActive = newValue }
    }
    private var suggestionTask: Task<Void, Never>? {
        get { state.suggestionTask }
        nonmutating set { state.suggestionTask = newValue }
    }
    private var myPlaylists: [PlaylistItem] {
        get { state.myPlaylists }
        nonmutating set { state.myPlaylists = newValue }
    }
    private var playlistOrder: [String] {
        get { state.playlistOrder }
        nonmutating set { state.playlistOrder = newValue }
    }
    private var hiddenPlaylistIDs: Set<String> {
        get { state.hiddenPlaylistIDs }
        nonmutating set { state.hiddenPlaylistIDs = newValue }
    }
    private var checkedPlaylistIDs: Set<String> {
        get { state.checkedPlaylistIDs }
        nonmutating set { state.checkedPlaylistIDs = newValue }
    }
    private var knownLinkedPlaylistIDs: Set<String> {
        get { state.knownLinkedPlaylistIDs }
        nonmutating set { state.knownLinkedPlaylistIDs = newValue }
    }
    private var libraryShelves: [MusicShelf] {
        get { state.libraryShelves }
        nonmutating set { state.libraryShelves = newValue }
    }
    private var ownPlaylistTrackIDs: [String: [String]] {
        get { state.ownPlaylistTrackIDs }
        nonmutating set { state.ownPlaylistTrackIDs = newValue }
    }
    private var isLoadingLibrary: Bool {
        get { state.isLoadingLibrary }
        nonmutating set { state.isLoadingLibrary = newValue }
    }
    private var openedList: MusicItem? {
        get { state.openedList }
        nonmutating set { state.openedList = newValue }
    }
    private var openedTracks: [MusicItem] {
        get { state.openedTracks }
        nonmutating set { state.openedTracks = newValue }
    }
    private var removingPlaylistTrackKeys: Set<String> {
        get { state.removingPlaylistTrackKeys }
        nonmutating set {
            state.removingPlaylistTrackKeys = newValue
        }
    }
    private var isLoadingList: Bool {
        get { state.isLoadingList }
        nonmutating set { state.isLoadingList = newValue }
    }
    private var queue: [VideoItem] {
        get { state.queue }
        nonmutating set { state.queue = newValue }
    }
    private var queueSourceBrowseIDs: [String?] {
        get { state.queueSourceBrowseIDs }
        nonmutating set { state.queueSourceBrowseIDs = newValue }
    }
    /// 現在の曲の再生元browseID（不明ならnil）
    private var currentQueueSourceBrowseID: String? {
        queueSourceBrowseIDs.indices.contains(queueIndex)
            ? queueSourceBrowseIDs[queueIndex] : nil
    }
    private var queueIndex: Int {
        get { state.queueIndex }
        nonmutating set { state.queueIndex = newValue }
    }
    private var shuffleOn: Bool {
        get { state.shuffleOn }
        nonmutating set { state.shuffleOn = newValue }
    }
    private var repeatMode: Int {
        get { state.repeatMode }
        nonmutating set { state.repeatMode = newValue }
    }
    private var nowPlayingProgress: Double {
        get { state.nowPlayingProgress }
        nonmutating set { state.nowPlayingProgress = newValue }
    }
    private var nowPlayingExpandedSettled: Bool {
        get { state.nowPlayingExpandedSettled }
        nonmutating set {
            state.nowPlayingExpandedSettled = newValue
        }
    }
    private var barArtworkFrame: CGRect {
        get { state.barArtworkFrame }
        nonmutating set { state.barArtworkFrame = newValue }
    }
    private var fullArtworkFrame: CGRect {
        get { state.fullArtworkFrame }
        nonmutating set { state.fullArtworkFrame = newValue }
    }
    private var artworkHighRes: Bool {
        get { state.artworkHighRes }
        nonmutating set { state.artworkHighRes = newValue }
    }
    /// 展開時のアートワーク寸法（設定値が候補外なら720）
    private var expandedArtworkSize: Int {
        [256, 544, 720, 1080].contains(musicArtworkQuality)
            ? musicArtworkQuality : 720
    }
    private var nowPlayingPullLocked: Bool? {
        get { state.nowPlayingPullLocked }
        nonmutating set { state.nowPlayingPullLocked = newValue }
    }
    private var showSettings: Bool {
        get { state.showSettings }
        nonmutating set { state.showSettings = newValue }
    }
    private var settingsLoginScope: String? {
        get { state.settingsLoginScope }
        nonmutating set { state.settingsLoginScope = newValue }
    }
    private var showQueue: Bool {
        get { state.showQueue }
        nonmutating set { state.showQueue = newValue }
    }
    private var saveTarget: VideoItem? {
        get { state.saveTarget }
        nonmutating set { state.saveTarget = newValue }
    }
    private var toast: String? {
        get { state.toast }
        nonmutating set { state.toast = newValue }
    }
    private var likedIDs: Set<String> {
        get { state.likedIDs }
        nonmutating set { state.likedIDs = newValue }
    }
    private var musicSearchHistory: [String] {
        get { state.musicSearchHistory }
        nonmutating set { state.musicSearchHistory = newValue }
    }
    private var waveformStyle: MusicWaveformStyle {
        get { state.waveformStyle }
        nonmutating set { state.waveformStyle = newValue }
    }
    private var waveformArtworkOn: Bool {
        get { state.waveformArtworkOn }
        nonmutating set { state.waveformArtworkOn = newValue }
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
            || !musicArtworkAnimation
    }
    private var artworkPosition: WaveformArtworkPosition {
        get { state.artworkPosition }
        nonmutating set { state.artworkPosition = newValue }
    }
    private var waveformRainbowOn: Bool {
        get { state.waveformRainbowOn }
        nonmutating set { state.waveformRainbowOn = newValue }
    }
    private var membraneRainbowOn: Bool {
        get { state.membraneRainbowOn }
        nonmutating set { state.membraneRainbowOn = newValue }
    }
    private var membraneParticles: MembraneParticleLevel {
        get { state.membraneParticles }
        nonmutating set { state.membraneParticles = newValue }
    }
    private var membraneResolution: MembraneResolutionLevel {
        get { state.membraneResolution }
        nonmutating set { state.membraneResolution = newValue }
    }
    private var membraneFPS: MembraneFPSLevel {
        get { state.membraneFPS }
        nonmutating set { state.membraneFPS = newValue }
    }
    private var showLyrics: Bool {
        get { state.showLyrics }
        nonmutating set { state.showLyrics = newValue }
    }
    private var lyricsCache: [String: MusicLyrics] {
        get { state.lyricsCache }
        nonmutating set { state.lyricsCache = newValue }
    }
    private var lyricsLoadingID: String? {
        get { state.lyricsLoadingID }
        nonmutating set { state.lyricsLoadingID = newValue }
    }
    private var lyricsFailedIDs: Set<String> {
        get { state.lyricsFailedIDs }
        nonmutating set { state.lyricsFailedIDs = newValue }
    }
    private var showLyricsProviderPicker: Bool {
        get { state.showLyricsProviderPicker }
        nonmutating set { state.showLyricsProviderPicker = newValue }
    }
    private var lyricsUnavailableProviders:
        [String: Set<LyricsProvider>] {
        get { state.lyricsUnavailableProviders }
        nonmutating set {
            state.lyricsUnavailableProviders = newValue
        }
    }
    private var manualLyricsProviders: [String: LyricsProvider] {
        get { state.manualLyricsProviders }
        nonmutating set { state.manualLyricsProviders = newValue }
    }
    private var lyricsOffsets: [String: Double] {
        get { state.lyricsOffsets }
        nonmutating set { state.lyricsOffsets = newValue }
    }
    private var lyricsWordSyncOn: Bool {
        get { state.lyricsWordSyncOn }
        nonmutating set { state.lyricsWordSyncOn = newValue }
    }
    private var sleepMinutes: Int {
        get { state.sleepMinutes }
        nonmutating set { state.sleepMinutes = newValue }
    }
    private var sleepTask: Task<Void, Never>? {
        get { state.sleepTask }
        nonmutating set { state.sleepTask = newValue }
    }
    private var cacheScheduleTask: Task<Void, Never>? {
        get { state.cacheScheduleTask }
        nonmutating set { state.cacheScheduleTask = newValue }
    }
    private var artworkPalettes: [String: [Double]] {
        get { state.artworkPalettes }
        nonmutating set { state.artworkPalettes = newValue }
    }
    private var searchFocusRequest: Int {
        get { state.searchFocusRequest }
        nonmutating set { state.searchFocusRequest = newValue }
    }
    private var libraryLoadRequest: Int {
        get { state.libraryLoadRequest }
        nonmutating set { state.libraryLoadRequest = newValue }
    }
    @FocusState private var searchFocused: Bool

    private let api = MusicAPI()
    private let dataAPI = InnerTubeData()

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
        case .all:
            // iOS 17用。タブ中身の上に再生バー等を重ねる
            // （ボタンはRoot側の従来型タブバーが担う）
            ZStack {
                tabBody(tab)
                chromeBody
            }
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
    private func tabBody(_ index: Int) -> some View {
        // ヘッダーはsafeAreaInsetで浮かせ、中身がその下を
        // スクロールする形にする。YTLite側ホーム上部と
        // 同じく全デザインですりガラス（被せも他と同じ
        // 背景色。黒被せだと他より暗く見えたため揃えた）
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
                if index == tab, let openedList {
                    // 追従量はラッパー側に閉じ込める（指の
                    // 移動でタブ中身全体を再評価させない）
                    MusicListBackSwipe(
                        generation: state.openedListGeneration,
                        onClose: { [state] generation in
                            guard state.openedListGeneration
                                    == generation else { return }
                            state.openedList = nil
                            state.openedTracks = []
                        },
                        tapSuppressor: state.nav.detailTapSuppressor) {
                        listView(openedList)
                            .background(
                                YTColor.background
                                    .ignoresSafeArea())
                    }
                }
            }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                header
            }
            .background {
                YTFrostedBackground()
                    .ignoresSafeArea(edges: .top)
            }
        }
        // 背景はYTLiteと同じ単色。暗赤グラデーションだと
        // 上部すりガラスの後ろが固定色で透けて見えなかった
        .background(YTColor.background.ignoresSafeArea())
        .foregroundColor(.white)
        // Musicは白文字前提の常時ダーク配色。ライトテーマでも
        // 背景と上部すりガラスの被せが白にならないよう固定する
        .environment(\.colorScheme, .dark)
        // iOS 17（.all）では従来型バーがこの下に敷かれるため、
        // その分だけ中身を上げてバーを覆わないようにする
        .padding(.bottom, isAllPart ? tabBarFootprint : 0)
        // システムタブバー時はコンテンツを画面下端まで伸ばし、
        // カプセルの後ろをスクロールさせる。キーボード分は
        // 避けたままにするため.containerだけ無視する。
        // 従来型バー（Root側で重ねる）時はセーフエリアのまま
        // （探す／詳細のスクロールだけ個別に後ろへ伸ばす）
        .ignoresSafeArea(.container,
                         edges: useFloatingTabBar ? .bottom : [])
        .onChange(of: searchFocusRequest) { _, _ in
            // ヘッダーの検索アイコン（別タブのMusicView）から
            // 探すタブへ移った時にキーボードを出す
            if index == 1 {
                searchFocused = true
            }
        }
        .onChange(of: tab) { _, newTab in
            if index == 1, newTab != 1 {
                searchFocused = false
            }
        }
    }

    /// 再生バー／再生画面／トースト／シートのオーバーレイ。
    /// Root側でタブ中身の上に重ねる。背景を持たないため、
    /// 再生バー等の無い場所のタッチはタブ中身へ通る
    private var chromeBody: some View {
        GeometryReader { geo in
        ZStack(alignment: .bottom) {
            if currentTrack != nil {
                nowPlayingBar
                    .padding(.horizontal, 8)
                    // タブバーの占有高さ＋隙間8
                    .padding(.bottom, tabBarFootprint + 8)
                    // 展開に合わせて早めに消す（アートワークだけが
                    // オーバーレイで残って大きくなっていく）
                    .opacity(max(0, 1 - nowPlayingProgress * 2.2))
                    .allowsHitTesting(nowPlayingProgress < 0.5)
            }
            if let track = currentTrack {
                // 常駐させてアートワーク枠を実測しておく。
                // 表示は展開度でフェードし、閉じている間は
                // タッチを受けない
                nowPlayingView(track)
                    .opacity(min(1, nowPlayingProgress * 1.6))
                    .allowsHitTesting(nowPlayingProgress > 0.5)
                    .zIndex(2)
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
                   fullArtworkFrame != .zero,
                   waveformStyle != .membrane
                       || nowPlayingExpandedSettled {
                    CircularWaveformView(
                        style: waveformStyle,
                        color: waveformColor(track),
                        // アートワークを消すと膜の中心の
                        // 粒子まで見える
                        showsArtwork: waveformArtworkOn,
                        artworkPosition: artworkPosition,
                        artworkScale: player.isPlaying
                            ? 1 : 0.94,
                        rainbow: waveformRainbowOn,
                        membraneRainbow: membraneRainbowOn,
                        membraneParticles: membraneParticles,
                        membraneResolution: membraneResolution,
                        membraneFPS: membraneFPS,
                        // 膜は展開しきって静止した時だけ挿入
                        // されるので常時描画。棒は展開途中から
                        // 描き、閉じている間は60fps描画を止める
                        isActive: waveformStyle == .membrane
                            ? nowPlayingExpandedSettled
                                && nowPlayingProgress >= 0.999
                            : nowPlayingProgress > 0.55)
                        // アートワークを小さくした分、波形の
                        // 外側の広がりは従来と同程度に保つ
                        // （268×1.42≒381）
                        .frame(width: fullArtworkFrame.width * 1.42,
                               height: fullArtworkFrame.width * 1.42)
                        .position(x: fullArtworkFrame.midX,
                                  y: fullArtworkFrame.midY)
                        .opacity(min(max(
                            (nowPlayingProgress - 0.6) / 0.4, 0), 1))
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
                        .zIndex(artworkPosition == .front
                                ? 2.5 : 3.5)
                }
                // アートワークオフ時・歌詞表示中・
                // アニメーションオフ時は移動レイヤー自体を
                // 出さない。ミニ画像は再生バーの枠に常時
                // 残るため、遷移はプレーヤーのフェードだけ
                // になる
                if !hidesArtworkLayer {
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
        .overlay(alignment: .bottom) {
            if let toast {
                Text(toast)
                    .font(.footnote.bold()).foregroundColor(.white)
                    .padding(.horizontal, 16).padding(.vertical, 10)
                    .background(Color(white: 0.22))
                    .clipShape(Capsule())
                    .padding(.bottom, tabBarFootprint
                             + (currentTrack == nil ? 13 : 81))
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: toast)
        .sheet(isPresented: Binding(
            get: { showSettings },
            set: { showSettings = $0 }), onDismiss: {
            // 設定を開いた時からログイン状態が変わった時だけ
            // 個人向け表示を取り直す。変わっていなければ
            // クイックピック等の棚をそのまま残す
            let scopeAtOpen = settingsLoginScope
            settingsLoginScope = nil
            guard scopeAtOpen != Auth.loginScope else { return }
            Task {
                await loadHome()
                await loadLibrary()
            }
        }) {
            SettingsSheetView { }
                .ytSheetBackground()
        }
        .sheet(isPresented: Binding(
            get: { showQueue },
            set: { showQueue = $0 })) { queueView }
        .sheet(isPresented: Binding(
            get: { showLyricsProviderPicker },
            set: { showLyricsProviderPicker = $0 }),
               onDismiss: {
                   state.lyricsPickerPendingTrackID = nil
               }) {
            lyricsProviderPickerView
        }
        .sheet(item: Binding(
            get: { saveTarget },
            set: { saveTarget = $0 })) { target in
            SaveToPlaylistSheet(video: target)
                .ytSheetBackground()
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .onChange(of: isPresented) { _, presented in
            updateWaveformAnalyzer()
            if presented {
                // 旧キャッシュのアートワーク補完・画質変更分の
                // 取り直し（失敗分はセッション内で繰り返さない）
                musicCache.refreshArtworkIfNeeded()
                loadPersisted()
                if !didLoadHome {
                    didLoadHome = true
                    Task { await loadHome() }
                }
            }
        }
        .onChange(of: tab) { _, newTab in
            // ライブラリタブへ移るたびに取り直す
            // （従来のタブボタンと同じ挙動）
            if newTab == 2 {
                Task { await loadLibrary() }
            }
        }
        .onChange(of: libraryLoadRequest) { _, _ in
            Task { await loadLibrary() }
        }
        .onChange(of: session.currentVideo?.id) { _, _ in
            if let track = currentTrack {
                // 再生画面を開いた時に背景色が遅れて切り替わらないよう、
                // 曲が変わった時点で先に抽出しておく（小さい画像で済む）
                Task { await loadArtworkPalette(track) }
                if showLyrics {
                    loadLyrics(track)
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
            // 一時停止中は波形が固まらないよう畳む
            if !playing, waveformStyle != .off {
                WaveformAnalyzer.shared.decayToZero()
            }
        }
        .onChange(of: showLyrics) { _, _ in
            updateWaveformAnalyzer()
        }
        .onChange(of: waveformAnalyzing) { _, _ in
            updateWaveformAnalyzer()
        }
        .onChange(of: player.ended) { _, ended in
            // Musicのキュー再生中だけ次曲へ（通常動画の終了で
            // 勝手にMusicが鳴り出さないよう現在曲一致を条件にする）
            guard ended, currentTrack != nil else { return }
            if repeatMode == 2 {
                player.play()
            } else {
                playNext(auto: true)
            }
        }
        .onAppear {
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
            // ホームを取得する
            if isPresented {
                loadPersisted()
                if !didLoadHome {
                    didLoadHome = true
                    Task { await loadHome() }
                }
            }
        }
        .onChange(of: shortcutCenter.counter) { _, _ in
            handleShortcutCommand()
        }
        .onChange(of: player.playbackStarted) { _, started in
            // プレイリスト内の曲なら、再生が始まった時点で
            // キャッシュ保存を予約する（対象判定はストア側）
            if started { scheduleMusicCache() }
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
                if openedList != nil {
                    openedList = nil
                    openedTracks = []
                } else {
                    // 入る時（RootView側）と同じ0.25秒でフェードアウト
                    withAnimation(.easeInOut(duration: 0.25)) {
                        isPresented = false
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    ZStack {
                        Circle().fill(LinearGradient(
                            colors: [Color(red: 1, green: 0.25, blue: 0.3),
                                     YTColor.red],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing))
                            .frame(width: 28, height: 28)
                        Image(systemName: "play.fill")
                            .font(.system(size: 12))
                            .foregroundColor(.white)
                            .offset(x: 1)
                    }
                    Text("Music")
                        .font(.title3.bold())
                        .foregroundColor(.white)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            if openedList == nil {
                Button {
                    tab = 1
                    // 検索欄は探すタブ側のMusicViewにあるため、
                    // 信号でフォーカスを依頼する
                    searchFocusRequest += 1
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.title3)
                        .foregroundColor(.white)
                }
                .buttonStyle(.plain)
            }
            // 旧「YTLiteへ」の場所に歯車（設定）
            Button {
                // 閉じた時にログイン変更があったか比べるため、
                // 開く直前のログイン状態を覚えておく
                settingsLoginScope = Auth.loginScope
                showSettings = true
            } label: {
                Image(systemName: "gearshape")
                    .font(.title3)
                    .foregroundColor(.white)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    /// タブバーがシステム製（YTLite側と共有）かどうか。
    /// 既存／公式風（iOS 26）はRoot側の自前バーに替わり、
    /// それ以外（通常Liquid Glass・旧iOS）はシステム
    /// タブバーで、Music表示中はボタンだけが切り替わる
    private var useFloatingTabBar: Bool {
        // iOS 17（.all）はシステムバーではなく従来型バー
        if isAllPart { return false }
        #if compiler(>=6.2)
        if (!liquidGlass || officialGlass),
           #available(iOS 26.0, *) {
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
        #if compiler(>=6.2)
        if officialGlass, #available(iOS 26.0, *) {
            return 54
        }
        #endif
        return 42
    }

    /// スクロール末尾の余白。システム型はタブバー分の
    /// セーフエリアがコンテンツへ渡るためそのまま。
    /// 従来型はRoot側でバーを重ねるだけでセーフエリアが
    /// タブ中身へ伝わらないため、バー高さ分を足す
    /// （最下部がバーの後ろに隠れて出し切れなくなるため）
    private func contentBottomPadding(_ base: CGFloat) -> CGFloat {
        // .allはtabBody側でバー分を空けているため足さない
        (useFloatingTabBar || isAllPart)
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
        guard !useFloatingTabBar, !isAllPart else { return 0 }
        return UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first?.safeAreaInsets.bottom ?? 0
    }

    // MARK: - ホーム

    @ViewBuilder
    private var homeView: some View {
        if isLoadingHome && shelves.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    ForEach(0..<3, id: \.self) { _ in
                        VStack(alignment: .leading, spacing: 12) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.white.opacity(0.12))
                                .frame(width: 160, height: 20)
                                .padding(.horizontal, 14)
                            HStack(spacing: 14) {
                                ForEach(0..<3, id: \.self) { _ in
                                    VStack(alignment: .leading,
                                           spacing: 6) {
                                        RoundedRectangle(cornerRadius: 12)
                                            .fill(Color.white.opacity(0.10))
                                            .frame(width: 150, height: 150)
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(Color.white.opacity(0.10))
                                            .frame(width: 120, height: 14)
                                        RoundedRectangle(cornerRadius: 4)
                                            .fill(Color.white.opacity(0.08))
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
        } else if shelves.isEmpty {
            Spacer()
            VStack(spacing: 12) {
                Text(homeError ?? L("取得できませんでした"))
                    .font(.footnote).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
                Button(L("再試行")) { Task { await loadHome() } }
                    .font(.subheadline.bold()).foregroundColor(.black)
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(Color.white).cornerRadius(20)
            }
            Spacer()
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 26) {
                    greetingHeader
                    // 個人向けホームに本物のクイックピック棚が
                    // ある時は、合成したものと重ねない
                    if !quickPicks.isEmpty,
                       !shelves.contains(where: {
                           $0.title.contains("クイック")
                               || $0.title.contains("Quick")
                       }) {
                        quickPicksSection
                    }
                    if !visibleMyPlaylists.isEmpty {
                        myPlaylistsShelf
                    }
                    ForEach(Array(shelves.enumerated()),
                            id: \.offset) { index, shelf in
                        // 自分のプレイリスト（上）とクイック
                        // ピック以外は折りたたみ表示にする。
                        // 公式棚は取得済みなので、開閉で通信は
                        // 増えない（カード表示だけ止める）。
                        // 公式クイックピック棚は自分のプレイ
                        // リスト内の曲を除き、残らなければ出さない
                        if !isQuickPicksShelf(shelf)
                            || !excludingOwnPlaylistTracks(
                                shelf.items).isEmpty {
                            shelfSection(
                                shelf, large: index == 0,
                                collapsible: !isQuickPicksShelf(shelf))
                        }
                    }
                    ForEach(extraShelfSpecs) { spec in
                        extraShelfSection(spec)
                    }
                }
                .padding(.vertical, 14)
                .padding(.bottom, contentBottomPadding(
                    currentTrack == nil ? 0 : 72))
            }
            .refreshable { await loadHome(forceRefresh: true) }
        }
    }

    /// ホームに並んでいる曲（棚＋追加棚から重複を除いたもの）。
    /// クイックピックと一括シャッフル再生に使う
    private var homeSongs: [MusicItem] {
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

    /// 自分のプレイリスト（いいねした曲を含む）内の曲を
    /// 除く。クイックピックは既に持っている曲ではなく
    /// 個人向けの新しい曲を出すため
    private func excludingOwnPlaylistTracks(
        _ items: [MusicItem]) -> [MusicItem] {
        let owned = Set(ownPlaylistTrackIDs.values.flatMap { $0 })
        guard !owned.isEmpty else { return items }
        return items.filter { item in
            guard let videoID = item.videoID else { return true }
            return !owned.contains(videoID)
        }
    }

    private var quickPicks: [MusicItem] {
        Array(excludingOwnPlaylistTracks(homeSongs).prefix(6))
    }

    /// 公式ホーム側のクイックピック棚か（折りたたみの例外）
    private func isQuickPicksShelf(_ shelf: MusicShelf) -> Bool {
        shelf.title.contains("クイック")
            || shelf.title.contains("Quick")
    }

    private var greetingHeader: some View {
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
                    .foregroundColor(.white)
                Text(verbatim: L("今日は何を聴く？"))
                    .font(.subheadline)
                    .foregroundColor(.gray)
            }
            Spacer()
            if homeSongs.count > 1 {
                Button {
                    // ホームの曲をまとめてシャッフル再生
                    shuffleOn = false
                    playQueue(homeSongs.shuffled(), startAt: 0)
                } label: {
                    Label(L("シャッフル再生"), systemImage: "shuffle")
                        .font(.subheadline.bold())
                        .foregroundColor(.black)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(Color.white)
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 14)
    }

    private var quickPicksSection: some View {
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
                        .foregroundColor(.black)
                        .frame(width: 34, height: 34)
                        .background(Color.white)
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
                Button {
                    shuffleOn = true
                    playQueue(quickPicks,
                              startAt: Int.random(
                                in: 0..<quickPicks.count))
                } label: {
                    Image(systemName: "shuffle")
                        .foregroundColor(.white)
                        .frame(width: 34, height: 34)
                        .background(Color(white: 0.18))
                        .clipShape(Circle())
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 14)
            ForEach(quickPicks) { item in
                trackRow(item, siblings: quickPicks)
            }
        }
    }

    private var myPlaylistsShelf: some View {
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
                    ForEach(Array(visibleMyPlaylists.enumerated()),
                                    id: \.element.id) { index, playlist in
                        Button {
                            open(MusicItem(
                                id: "VL\(playlist.id)",
                                title: playlist.title,
                                subtitle: playlist.videoCountText ?? "",
                                thumbnailURL: playlist.thumbnailURL,
                                videoID: nil,
                                browseID: "VL\(playlist.id)"),
                                 siblings: [])
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                CachedImage(
                                    url: artwork(playlist.thumbnailURL,
                                                 size: 720),
                                    maxPixelSize: 720)
                                    .frame(width: 150, height: 150)
                                    .background(Color(white: 0.15))
                                    .cornerRadius(12)
                                    .clipped()
                                Text(playlist.title)
                                    .font(.subheadline.bold())
                                    .foregroundColor(.white)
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
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 14)
            }
        }
    }

    /// 棚の再生元browseID。いいねした曲の棚だけ分かり、
    /// 他の棚（クイックピック等）は不明として従来判定
    private func shelfSourceBrowseID(
        _ shelf: MusicShelf) -> String? {
        shelf.title == "いいねした曲"
            ? MusicCacheStore.likedBrowseID : nil
    }

    /// 棚1つ分。見出しの右に、その棚の曲だけを再生／
    /// シャッフル再生するボタンを置く（曲が無い棚では出さない）。
    /// collapsibleの棚（ホームの公式棚、ライブラリの
    /// いいねした曲／登録アーティスト）は最初は見出しだけを
    /// 出し、見出しタップで開閉する。それ以外の棚は
    /// 従来通り開いたまま。collapseKeyを渡すと開閉状態の
    /// キーを固定できる（ライブラリ棚は先頭項目が変わっても
    /// 開閉状態を保つため）
    private func shelfSection(_ shelf: MusicShelf,
                              large: Bool,
                              collapsible: Bool = false,
                              collapseKey: String? = nil)
        -> some View {
        // 公式クイックピック棚だけ、自分のプレイリスト内の
        // 曲を除いて表示・再生する（他の棚は従来通り）
        let items = isQuickPicksShelf(shelf)
            ? excludingOwnPlaylistTracks(shelf.items)
            : shelf.items
        let songs = items.filter { $0.videoID != nil }
        // 同名の棚が並んでも別々に開閉できるよう、先頭の
        // 項目まで含めてキーにする
        let key = collapseKey ?? shelf.title + "|"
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
                            .foregroundColor(.black)
                            .frame(width: 34, height: 34)
                            .background(Color.white)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    if songs.count > 1 {
                        Button {
                            shuffleOn = true
                            playQueue(songs,
                                      startAt: Int.random(
                                        in: 0..<songs.count),
                                      sourceBrowseID:
                                          shelfSourceBrowseID(shelf))
                        } label: {
                            Image(systemName: "shuffle")
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(Color(white: 0.18))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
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
        let title: String
        let query: String
        let songsOnly: Bool
        var id: String { title }
    }

    private var extraShelfSpecs: [ExtraShelfSpec] {
        [
            ExtraShelfSpec(title: "日本のトップソング",
                           query: "日本のトップソング",
                           songsOnly: true),
            ExtraShelfSpec(title: "新着リリース",
                           query: "最新リリース アルバム",
                           songsOnly: false),
            ExtraShelfSpec(title: "人気のアーティスト",
                           query: "人気 アーティスト",
                           songsOnly: false),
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
                            .foregroundColor(.black)
                            .frame(width: 34, height: 34)
                            .background(Color.white)
                            .clipShape(Circle())
                    }
                    .buttonStyle(.plain)
                    if songs.count > 1 {
                        Button {
                            shuffleOn = true
                            playQueue(songs,
                                      startAt: Int.random(
                                        in: 0..<songs.count))
                        } label: {
                            Image(systemName: "shuffle")
                                .foregroundColor(.white)
                                .frame(width: 34, height: 34)
                                .background(Color(white: 0.18))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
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
                        ProgressView().tint(.white)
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
                        .foregroundColor(.white)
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
        let isArtist = item.videoID == nil
            && item.subtitle.contains("アーティスト")
        return Button {
            open(item, siblings: items,
                 sourceBrowseID: sourceBrowseID)
        } label: {
            VStack(alignment: isArtist ? .center : .leading,
                   spacing: 6) {
                CachedImage(url: artwork(item.thumbnailURL, size: 720),
                            maxPixelSize: 720)
                    .frame(width: size, height: size)
                    .background(Color(white: 0.15))
                    .clipShape(isArtist
                               ? AnyShape(Circle())
                               : AnyShape(RoundedRectangle(
                                    cornerRadius: 12)))
                    .clipped()
                    .overlay(alignment: .bottomTrailing) {
                        if let videoID = item.videoID,
                           musicCache.isCached(videoID) {
                            // プレイリスト曲キャッシュ済みの目印。
                            // 棚カードではアートワーク右下に小さく
                            Image(systemName:
                                    "arrow.down.circle.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.6),
                                        radius: 2)
                                .padding(6)
                                .accessibilityLabel(LK("キャッシュ済み"))
                        }
                    }
                Text(item.title)
                    .font(.subheadline.bold())
                    .foregroundColor(.white)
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

    private var searchView: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundColor(.gray)
                TextField(LK("曲、アーティスト、アルバムを検索"), text: Binding(get: { query },
                              set: { query = $0 }))
                    .foregroundColor(.white)
                    .submitLabel(.search)
                    .focused($searchFocused)
                    .autocorrectionDisabled()
                    .onSubmit { Task { await runSearch() } }
                    .onChange(of: query) { _, newValue in
                        // 履歴／候補タップ等のプログラム的な代入では
                        // 候補を出さない（フォーカス中＝入力中だけ）
                        guard searchFocused else { return }
                        scheduleSuggestions(for: newValue)
                    }
                if !query.isEmpty {
                    Button {
                        state.resetSearch()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundColor(.gray)
                    }
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 44)
            .background(Color(white: 0.15))
            .cornerRadius(10)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            if isSearching {
                Spacer()
                ProgressView().tint(.white)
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
                                 edges: useFloatingTabBar || isAllPart
                                     ? [] : .bottom)
            } else if searchResults.isEmpty {
                if musicSearchHistory.isEmpty {
                    Spacer()
                    Text(searchError ?? L("曲名やアーティスト名で検索"))
                        .font(.footnote).foregroundColor(.gray)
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
                                    Task { await runSearch() }
                                } label: {
                                    HStack(spacing: 12) {
                                        Image(systemName: "clock.arrow.circlepath")
                                            .foregroundColor(.gray)
                                        Text(term).foregroundColor(.white)
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                            if let searchError {
                                Text(searchError)
                                    .font(.footnote).foregroundColor(.gray)
                            }
                        }
                        .padding(14)
                        .padding(.bottom, contentBottomPadding(0)
                                 + searchScrollBottomExtra)
                    }
                    .ignoresSafeArea(.container,
                                     edges: useFloatingTabBar || isAllPart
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
                                 edges: useFloatingTabBar || isAllPart
                                     ? [] : .bottom)
            }
        }
    }

    // MARK: - ライブラリ

    /// 曲なしプレイリストの中身確認経路。
    /// 判定・詳細ともWEB_REMIXで統一する（TV文脈では
    /// 曲もTV形式で返り、Music形式で拾えない分まで
    /// 曲なし扱いになったため。実機報告2026-12-23）。
    /// Cookie認証が実際に付く場合はWEB_REMIX＋Cookie、
    /// デバイスコードのみ（Cookie認証が付かない場合を
    /// 含む）の場合はWEB_REMIXゲストで確認する。
    /// ゲストでは非公開プレイリストが空に見える可能性が
    /// ある。併用時はCookie側アカウントとTV側アカウント
    /// が同一とは限らないため判定しない（表示側に倒す）。
    /// 未ログインも判定しない
    private enum PlaylistContentCheckRoute: String {
        case webRemix = "WEB_REMIX"
    }

    private var playlistContentCheckRoute:
        PlaylistContentCheckRoute? {
        if OAuth.isLoggedIn == Auth.hasCookieAuth {
            return nil
        }
        return .webRemix
    }

    private var canHideByContentCheck: Bool {
        playlistContentCheckRoute != nil
    }

    /// Musicに表示する自分のプレイリスト（ライブラリと
    /// ホームの棚で共通）。件数0と確定したものと、中身確認で
    /// 曲が1件も取れないと確定したものは除く。通常動画が
    /// 混ざっていても、曲として取れる項目があれば表示する。
    /// 中身確認できないログイン状態では非表示判定を適用
    /// しない（表示側に倒す）
    private var visibleMyPlaylists: [PlaylistItem] {
        // リンクから追加した分は曲なし・中身確認不可でも
        // 消さない（限定公開・共同制作者分を明示的に
        // 追加したもののため）
        let linkedIDs = LinkedPlaylists.ids
        let visible = myPlaylists.filter {
            linkedIDs.contains($0.id)
                || (!isEmptyPlaylist($0)
                    && (!canHideByContentCheck
                        || !hiddenPlaylistIDs.contains($0.id)))
        }
        // ライブラリで並び替えた順を優先し、順番に無い
        // 新しいプレイリストは取得順のまま後ろに付ける
        guard !playlistOrder.isEmpty else { return visible }
        let rank = Dictionary(
            playlistOrder.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first })
        return visible.enumerated().sorted {
            let a = rank[$0.element.id] ?? Int.max
            let b = rank[$1.element.id] ?? Int.max
            return a != b ? a < b : $0.offset < $1.offset
        }.map { $0.element }
    }

    /// ライブラリのプレイリスト一覧の並び（自動プレイリスト
    /// 「オフライン」と「いいねした曲」も含む）。並び替えた
    /// 順を優先し、順番に無い「オフライン」は従来通り先頭、
    /// 「いいねした曲」はその次、新しいプレイリストは
    /// 取得順のまま後ろに付ける
    private var libraryPlaylistIDs: [String] {
        var base: [String] = []
        if !musicCache.items.isEmpty {
            base.append(Self.cachedPlaylistID)
        }
        if let likedShelf, !likedShelf.items.isEmpty {
            base.append(Self.likedPlaylistID)
        }
        base += visibleMyPlaylists.map { $0.id }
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

    private static let playlistOrderKey =
        "ytlite.musicPlaylistOrder"
    /// プレイリスト行右端の上下シェブロンで1つ移動する。
    /// 端ではボタン自体を押せなくする。「オフライン」も
    /// 同じ並びの中で移動し、順番は保存される
    private func movePlaylist(id: String, by delta: Int) {
        var ids = libraryPlaylistIDs
        guard let index = ids.firstIndex(of: id)
        else { return }
        let target = index + delta
        guard ids.indices.contains(target) else { return }
        ids.swapAt(index, target)
        // 表示されていない分（空・非表示・キャッシュが
        // 空の間の「オフライン」）の順番は元の位置に
        // 残して保持する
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
                                     ? Color(white: 0.3)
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
                                     ? Color(white: 0.3)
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

    /// 件数が0と明示されたプレイリストを空とみなす。
    /// それ以外は loadLibrary で中身を確認し、曲が1件も
    /// 取れなかったものが hiddenPlaylistIDs に入る
    private func isEmptyPlaylist(_ playlist: PlaylistItem) -> Bool {
        guard let raw = playlist.videoCountText else { return false }
        var normalized = raw
        for (full, half) in zip("０１２３４５６７８９",
                                "0123456789") {
            normalized = normalized.replacingOccurrences(
                of: String(full), with: String(half))
        }
        let text = normalized.lowercased()
            .filter { !$0.isWhitespace && $0 != "," }
        if text == "0" || text.contains("動画なし")
            || text.contains("曲なし")
            || text.contains("novideos")
            || text.contains("nosongs") {
            return true
        }
        // 「0本」「0曲」「0videos」等。10本等の途中にある0は除く
        let units = ["本の動画", "videos", "video", "songs",
                     "song", "tracks", "track", "items",
                     "item", "episodes", "episode",
                     "本", "曲", "件", "個"]
        let chars = Array(text)
        for i in chars.indices where chars[i] == "0" {
            if i > 0, chars[i - 1].isNumber { continue }
            guard i + 1 < chars.count else { continue }
            let rest = String(chars[(i + 1)...])
            if units.contains(where: { rest.hasPrefix($0) }) {
                return true
            }
        }
        return false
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
        libraryShelves.first { $0.title == "いいねした曲" }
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
        forPlaylistBrowseID browseID: String) -> [MusicItem] {
        musicCache.cachedItems(forPlaylistID: browseID).map {
            MusicItem(id: $0.id, title: $0.title,
                      subtitle: $0.artist,
                      thumbnailURL: musicCache.displayThumbnailURL(for: $0),
                      videoID: $0.id, browseID: nil,
                      durationText: Format.duration(
                          $0.durationSeconds))
        }
    }

    /// ライブラリのプレイリスト一覧に出す
    /// キャッシュ済み自動プレイリストの行
    private func cachedPlaylistRow(index: Int,
                                   count: Int) -> some View {
        HStack(spacing: 12) {
            Button {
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
                    CachedImage(
                        url: artwork(musicCache.items.first.flatMap {
                                         musicCache
                                             .displayThumbnailURL(
                                                 for: $0)
                                     }, size: 256),
                        maxPixelSize: 256)
                        .frame(width: 64, height: 64)
                        .background(Color(white: 0.15))
                        .cornerRadius(8)
                        .clipped()
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName:
                                  "arrow.down.circle.fill")
                                .font(.system(size: 16))
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.6),
                                        radius: 2)
                                .padding(4)
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: L("オフライン"))
                            .font(.callout.bold())
                            .foregroundColor(.white)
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
            // 右端は他のプレイリストと同じシャッフル再生
            Button {
                let songs = cachedTracks
                guard !songs.isEmpty else { return }
                shuffleOn = true
                playQueue(songs,
                          startAt: Int.random(in: 0..<songs.count))
            } label: {
                Image(systemName: "shuffle")
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Color(white: 0.18))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            // シェブロン側へ少し寄せる（当たり判定は36ptのまま）
            .padding(.trailing, -6)
            .accessibilityLabel(LK("シャッフル再生"))
            // 上下シェブロンで1つ移動。端では押せない
            playlistMoveButtons(id: Self.cachedPlaylistID,
                                index: index, count: count)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
    }

    /// ライブラリのプレイリスト一覧に出す
    /// 「いいねした曲」の行。開くとプレイリスト詳細
    /// （曲一覧）になり、再生元は従来の棚と同じ
    /// FEmusic_liked_videos なのでキャッシュ保存元判定・
    /// 「保存しないプレイリスト」指定もそのまま効く
    private func likedPlaylistRow(index: Int,
                                  count: Int) -> some View {
        let items = likedShelf?.items ?? []
        return HStack(spacing: 12) {
            Button {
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
                    CachedImage(
                        url: artwork(items.first?.thumbnailURL,
                                     size: 256),
                        maxPixelSize: 256)
                        .frame(width: 64, height: 64)
                        .background(Color(white: 0.15))
                        .cornerRadius(8)
                        .clipped()
                        .overlay(alignment: .bottomTrailing) {
                            Image(systemName: "heart.fill")
                                .font(.system(size: 14))
                                .foregroundColor(.white)
                                .shadow(color: .black.opacity(0.6),
                                        radius: 2)
                                .padding(4)
                        }
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: L("いいねした曲"))
                            .font(.callout.bold())
                            .foregroundColor(.white)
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
            // 右端は他のプレイリストと同じシャッフル再生
            Button {
                shufflePlayLiked()
            } label: {
                Image(systemName: "shuffle")
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Color(white: 0.18))
                    .clipShape(Circle())
            }
            .buttonStyle(.plain)
            // シェブロン側へ少し寄せる（当たり判定は36ptのまま）
            .padding(.trailing, -6)
            .accessibilityLabel(LK("シャッフル再生"))
            playlistMoveButtons(id: Self.likedPlaylistID,
                                index: index, count: count)
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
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
                ProgressView().tint(.white)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 200)
            } else if visibleMyPlaylists.isEmpty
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
                    if !visibleMyPlaylists.isEmpty
                        || !musicCache.items.isEmpty
                        || !(likedShelf?.items.isEmpty ?? true) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(verbatim: L("プレイリスト"))
                                .font(.title3.bold())
                                .padding(.horizontal, 14)
                                .padding(.bottom, 6)
                            ForEach(Array(libraryPlaylistIDs.enumerated()),
                                    id: \.element) { index, playlistID in
                                if playlistID == Self.cachedPlaylistID {
                                    cachedPlaylistRow(
                                        index: index,
                                        count: libraryPlaylistIDs.count)
                                } else if playlistID
                                    == Self.likedPlaylistID {
                                    likedPlaylistRow(
                                        index: index,
                                        count: libraryPlaylistIDs.count)
                                } else if let playlist =
                                    visibleMyPlaylists.first(
                                        where: { $0.id == playlistID }) {
                                HStack(spacing: 12) {
                                    Button {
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
                                            CachedImage(
                                                url: artwork(playlist.thumbnailURL,
                                                             size: 256),
                                                maxPixelSize: 256)
                                                .frame(width: 64, height: 64)
                                                .background(Color(white: 0.15))
                                                .cornerRadius(8)
                                                .clipped()
                                            VStack(alignment: .leading, spacing: 4) {
                                                Text(playlist.title)
                                                    .font(.callout.bold())
                                                    .foregroundColor(.white)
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
                                    // 右端は矢印ではなくシャッフル再生
                                    Button {
                                        shufflePlayPlaylist(playlist)
                                    } label: {
                                        Image(systemName: "shuffle")
                                            .foregroundColor(.white)
                                            .frame(width: 36, height: 36)
                                            .background(Color(white: 0.18))
                                            .clipShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                    // シェブロン側へ少し寄せる（当たり判定は36ptのまま）
                                    .padding(.trailing, -6)
                                    .accessibilityLabel(LK("シャッフル再生"))
                                    // 上下シェブロンで1つ移動。
                                    // 端では押せない
                                    playlistMoveButtons(
                                        id: playlist.id,
                                        index: index,
                                        count: libraryPlaylistIDs.count)
                                }
                                .padding(.leading, 14)
                                .padding(.trailing, 6)
                                .padding(.vertical, 10)
                                }
                            }
                        }
                    }
                    // 個人向け棚（アルバム／登録アーティスト）。
                    // 「いいねした曲」は上のプレイリスト一覧の
                    // 行として出すため、ここでは出さない。
                    // 登録アーティストは最初は見出しだけの
                    // 折りたたみにし、アルバムは従来通り開く
                    ForEach(libraryShelves.filter {
                        $0.title != "いいねした曲"
                    }) { shelf in
                        let collapsible =
                            shelf.title == "登録アーティスト"
                        shelfSection(
                            shelf, large: false,
                            collapsible: collapsible,
                            collapseKey: collapsible
                                ? "library|" + shelf.title
                                : nil)
                    }
                    if Settings.isLoggedIn, !Auth.hasCookieAuth {
                        Text(verbatim: L("個人向け表示（いいねした曲・登録アーティスト等）にはCookieログインが必要です"))
                            .font(.caption).foregroundColor(.gray)
                            .padding(.horizontal, 14)
                    }
                }
                .padding(.vertical, 14)
                .padding(.bottom, contentBottomPadding(
                    currentTrack == nil ? 8 : 80))
            }
        }
        .refreshable { await loadLibrary(forceRefresh: true) }
    }

    // MARK: - プレイリスト／アルバム詳細

    private func listView(_ list: MusicItem) -> some View {
        // キャッシュ済み自動プレイリストは開いた時点の
        // 一覧ではなく今のキャッシュ内容をそのまま出す
        // （曲行「…」で削除したら一覧からも消える）
        let isCachedList = list.id == Self.cachedPlaylistID
        let tracks = isCachedList ? cachedTracks : openedTracks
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
        return VStack(spacing: 0) {
            HStack(spacing: 14) {
                CachedImage(url: artwork(
                                isCachedList
                                    ? tracks.first?.thumbnailURL
                                    : list.thumbnailURL,
                                size: 544),
                            maxPixelSize: 544)
                    .frame(width: 110, height: 110)
                    .background(Color(white: 0.15))
                    .cornerRadius(8)
                    .clipped()
                VStack(alignment: .leading, spacing: 6) {
                    Text(list.title)
                        .font(.headline)
                        .foregroundColor(.white)
                        .lineLimit(3)
                    if isCachedList || !list.subtitle.isEmpty {
                        Text(isCachedList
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
                                          sourceBrowseID: list.browseID)
                            } label: {
                                Label(L("再生"), systemImage: "play.fill")
                                    .font(.subheadline.bold())
                                    .foregroundColor(.black)
                                    .padding(.horizontal, 16)
                                    .padding(.vertical, 8)
                                    .background(Color.white)
                                    .cornerRadius(18)
                            }
                            Button {
                                guard !state.nav.detailTapSuppressor
                                    .shouldSuppressTap
                                else { return }
                                shuffleOn = true
                                playQueue(tracks,
                                          startAt: Int.random(
                                            in: 0..<tracks.count),
                                          sourceBrowseID: list.browseID)
                            } label: {
                                Image(systemName: "shuffle")
                                    .foregroundColor(.white)
                                    .frame(width: 36, height: 36)
                                    .background(Color(white: 0.18))
                                    .clipShape(Circle())
                            }
                        }
                    }
                }
                Spacer()
            }
            .padding(14)

            if isLoadingList {
                Spacer()
                ProgressView().tint(.white)
                Spacer()
            } else if tracks.isEmpty {
                Spacer()
                Text(isCachedList
                     ? L("キャッシュ済みの曲がありません")
                     : L("曲を取得できませんでした"))
                    .font(.footnote).foregroundColor(.gray)
                Spacer()
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(tracks) { item in
                            trackRow(item, siblings: tracks,
                                         playlistID: removablePlaylistID,
                                         sourceBrowseID: list.browseID,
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
                    .padding(.bottom, contentBottomPadding(144)
                        + searchScrollBottomExtra)
                    // 横ドラッグ時に縦スクロールと曲タップを
                    // 止める方向ロックを実物へ当てる
                    .background(
                        MusicDetailScrollLockConfigurator())
                }
                .ignoresSafeArea(.container,
                                 edges: useFloatingTabBar || isAllPart
                                     ? [] : .bottom)
            }
        }
    }

    private func trackRow(_ item: MusicItem,
                          siblings: [MusicItem],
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
            open(item, siblings: siblings,
                 sourceBrowseID: sourceBrowseID)
          } label: {
            HStack(spacing: 12) {
                CachedImage(url: artwork(item.thumbnailURL, size: 256),
                            maxPixelSize: 256)
                    .frame(width: 52, height: 52)
                    .background(Color(white: 0.15))
                    .cornerRadius(6)
                    .clipped()
                    .overlay {
                        if isCurrent {
                            Image(systemName: player.isPlaying
                                  ? "speaker.wave.2.fill" : "pause.fill")
                                .foregroundColor(.white)
                                .shadow(radius: 3)
                        }
                    }
                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .font(.subheadline)
                        .foregroundColor(isCurrent ? YTColor.red : .white)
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
                    Button(role: .destructive) {
                        musicCache.delete(videoID: videoID)
                        showToast(L("キャッシュを削除しました"))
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

    /// 自分のプレイリストから曲を1件削除してサーバーへ
    /// 反映する。Cookie時はライブラリ取得と同じ
    /// WEB_REMIX＋Cookie経路（同じアカウント）で送り、
    /// Cookieが無い時だけ通常経路（OAuth）を使う。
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
            if Auth.hasCookieAuth {
                ok = await api.removeFromPlaylist(
                    playlistID: playlistID, videoID: videoID,
                    setVideoID: item.playlistSetVideoID)
            } else if var video = item.asVideoItem {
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

    private var nowPlayingBar: some View {
        let track = currentTrack
        return HStack(spacing: 10) {
            // 実物はオーバーレイが描く。ここは枠の実測用プレースホルダ。
            // 色を付けると一時停止でオーバーレイが縮んだ時に
            // 背後に黒い枠として残って見えるため透明にする。
            // ただしアートワークオフ時・歌詞表示中・
            // アニメーションオフ時は移動レイヤー自体を
            // 出さないため、ミニ枠自体に画像を常時残す
            // （展開時はバーごと透明）
            Color.clear
                .frame(width: 44, height: 44)
                .cornerRadius(5)
                .overlay {
                    if hidesArtworkLayer, let track {
                        CachedImage(
                            url: artwork(track.thumbnailURL,
                                         size: 256),
                            maxPixelSize: 256, fadesIn: false)
                            .frame(width: 44, height: 44)
                            .clipped()
                            .clipShape(RoundedRectangle(
                                cornerRadius: 5,
                                style: .circular))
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
                    .font(.subheadline.bold()).foregroundColor(.white)
                    .lineLimit(1)
                Text(track?.channelTitle ?? "")
                    .font(.caption).foregroundColor(.gray)
                    .lineLimit(1)
            }
            Spacer()
            Button {
                player.togglePlayPause()
            } label: {
                Image(systemName: player.isPlaying
                      ? "pause.fill" : "play.fill")
                    .font(.title2).foregroundColor(.white)
                    .frame(width: 40, height: 44)
            }
            Button {
                playNext(auto: false)
            } label: {
                Image(systemName: "forward.fill")
                    .font(.title3).foregroundColor(.white)
                    .frame(width: 40, height: 44)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .ytGlassRounded(14, fallback: Color(white: 0.16))
        .overlay(alignment: .bottom) {
            MusicBarProgress(player: player)
                .padding(.horizontal, 14)
        }
        .contentShape(Rectangle())
        .onTapGesture { openNowPlaying() }
    }

    /// 再生画面の下プルで閉じる。指に追従し、一定量下げるか
    /// 下向きに弾いて離したら閉じ、それ以外は元の位置へ戻る。
    /// グローバル座標で測る（ローカル座標だと画面自体が下がる分だけ
    /// 移動量が減って戻り、ガクガク振動するため）。
    /// 歌詞表示中はスクロールと競合しないよう、上部バー付近から
    /// 始めたプルだけを対象にする
    private var nowPlayingPullGesture: some Gesture {
        DragGesture(minimumDistance: 12, coordinateSpace: .global)
            .onChanged { value in
                let isFirst = nowPlayingPullLocked == nil
                if isFirst {
                    nowPlayingPullLocked =
                        value.translation.height > 0
                        && abs(value.translation.height)
                            > abs(value.translation.width) * 1.2
                        && (!showLyrics || value.startLocation.y < 120)
                }
                guard nowPlayingPullLocked == true else { return }
                if isFirst {
                    // プル開始で膜レイヤーをフェードアウトして
                    // 外し、進行中だった展開アニメーションの
                    // 完了通知も無効化する
                    state.nowPlayingTransitionGeneration += 1
                    withAnimation(.easeOut(duration: 0.15)) {
                        nowPlayingExpandedSettled = false
                    }
                }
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
                if value.translation.height > 90
                    || (value.translation.height > 40
                        && value.predictedEndTranslation.height > 160) {
                    closeNowPlaying()
                } else {
                    animateNowPlayingProgress(
                        to: 1,
                        animation: musicArtworkAnimation
                            ? .spring(response: 0.4,
                                      dampingFraction: 0.86)
                            : .easeInOut(duration: 0.25))
                }
            }
    }

    private func nowPlayingView(_ track: VideoItem) -> some View {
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
                    } else {
                        waveformChip
                    }
                }
                Spacer()
                Color.clear.frame(width: 40, height: 40)
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)

            if showLyrics, nowPlayingProgress > 0.01 {
                lyricsView(track)
            } else if showLyrics {
                Spacer()
            } else {
            Spacer()
            // 実物はオーバーレイが描く。ここは枠の実測用プレースホルダ。
            // 色を付けると一時停止でオーバーレイが縮んだ時や
            // 下プルでオーバーレイが移動・縮小した時に、背後に
            // 鼠色の枠として残って見えるため透明にする
            Color.clear
                .aspectRatio(1, contentMode: .fit)
                .overlay {
                    // アニメーションオフ時は移動レイヤーを
                    // 出さない代わりに、ここに静止した
                    // アートワークを出す（再生画面と一緒に
                    // フェードする）。波形でアートワークを
                    // 消している時は出さない
                    if !musicArtworkAnimation,
                       !waveformHidesArtwork {
                        GeometryReader { geo in
                        CachedImage(
                            url: artwork(
                                track.thumbnailURL,
                                size: artworkHighRes
                                    ? expandedArtworkSize : 256),
                            maxPixelSize: artworkHighRes
                                ? expandedArtworkSize : 256,
                            fadesIn: false,
                            fallbackURL: artworkHighRes
                                && expandedArtworkSize != 256
                                ? artwork(track.thumbnailURL,
                                          size: 256) : nil,
                            fallbackMaxPixelSize: 256)
                            .id(expandedArtworkSize)
                            .frame(width: geo.size.width,
                                   height: geo.size.height)
                            .clipped()
                            .background(Color(white: 0.15))
                            .clipShape(RoundedRectangle(
                                cornerRadius: waveformStyle == .off
                                    ? 16 : geo.size.width / 2,
                                style: .circular))
                            // デフォルト（波形オフ）は基準
                            // 310pt、再生時そのまま310pt、
                            // 停止時270pt（270/310≒0.871）
                            .scaleEffect(waveformStyle == .off
                                         ? (player.isPlaying
                                            ? 1.0 : 0.871)
                                         : (player.isPlaying
                                            ? 1.0 : 0.94))
                            .animation(
                                .easeInOut(duration: 0.35),
                                value: player.isPlaying)
                            .onTapGesture {
                                player.togglePlayPause()
                            }
                        }
                    }
                }
                // 波形表示中は周りの棒／膜が画面からはみ出さない
                // ようアートワークを少し小さくする。膜の内側の
                // 波が見えるよう、波形の内側との間に隙間を取る
                .frame(maxWidth: waveformStyle == .off ? 310 : 268)
                .animation(.easeInOut(duration: 0.3),
                           value: waveformStyle)
                .cornerRadius(16)
                .background {
                    GeometryReader { geo in
                        Color.clear.preference(
                            key: MusicArtworkFrameKey.self,
                            value: ["full": geo.frame(in: .global)])
                    }
                }
                .padding(.horizontal, 28)
            Spacer()
            }

            VStack(spacing: 4) {
                Text(track.title)
                    .font(.title3.bold()).foregroundColor(.white)
                    .lineLimit(2).multilineTextAlignment(.center)
                Text(track.channelTitle)
                    .font(.subheadline).foregroundColor(.gray)
                    .lineLimit(1)
            }
            .padding(.horizontal, 24)

            MusicSeekBar(player: player,
                         fallbackDuration: track.durationSeconds
                             .map(Double.init) ?? 0)
                .padding(.horizontal, 24)
                .padding(.top, 18)

            HStack(spacing: 0) {
                Button {
                    shuffleOn.toggle()
                } label: {
                    Image(systemName: "shuffle")
                        .foregroundColor(shuffleOn ? YTColor.red : .gray)
                        .frame(maxWidth: .infinity)
                }
                Button { playPrevious() } label: {
                    Image(systemName: "backward.fill")
                        .font(.title).foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                }
                Button {
                    player.togglePlayPause()
                } label: {
                    ZStack {
                        Circle().fill(Color.white)
                            .frame(width: 68, height: 68)
                        Image(systemName: player.isPlaying
                              ? "pause.fill" : "play.fill")
                            .font(.title).foregroundColor(.black)
                            .offset(x: player.isPlaying ? 0 : 2)
                    }
                    .frame(maxWidth: .infinity)
                }
                Button { playNext(auto: false) } label: {
                    Image(systemName: "forward.fill")
                        .font(.title).foregroundColor(.white)
                        .frame(maxWidth: .infinity)
                }
                Button {
                    repeatMode = (repeatMode + 1) % 3
                } label: {
                    Image(systemName: repeatMode == 2
                          ? "repeat.1" : "repeat")
                        .foregroundColor(repeatMode == 0
                                         ? .gray : YTColor.red)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 22)

            if let error = player.errorMessage {
                Text(error)
                    .font(.caption).foregroundColor(.gray)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
            }
            HStack(spacing: 0) {
                Button { toggleLike(track) } label: {
                    Image(systemName: likedIDs.contains(track.id)
                          ? "heart.fill" : "heart")
                        .foregroundColor(likedIDs.contains(track.id)
                                         ? YTColor.red : .gray)
                        .frame(maxWidth: .infinity)
                }
                Button {
                    // アートワークレイヤーの挿入・取り外しを
                    // フェードで切り替える
                    withAnimation(.easeInOut(duration: 0.3)) {
                        showLyrics.toggle()
                    }
                    if showLyrics { loadLyrics(track) }
                } label: {
                    Image(systemName: "quote.bubble")
                        .foregroundColor(showLyrics ? YTColor.red : .gray)
                        .frame(maxWidth: .infinity)
                }
                Button { showQueue = true } label: {
                    Image(systemName: "list.bullet")
                        .foregroundColor(.gray)
                        .frame(maxWidth: .infinity)
                }
                Menu {
                    ForEach([15, 30, 45, 60], id: \.self) { minutes in
                        Button(Lf("%@分", "\(minutes)")) { setSleepTimer(minutes) }
                    }
                    if sleepMinutes > 0 {
                        Button(L("オフ"), role: .destructive) {
                            setSleepTimer(0)
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "moon.zzz")
                        if sleepMinutes > 0 {
                            Text(verbatim: Lf("%@分", "\(sleepMinutes)")).font(.caption)
                        }
                    }
                    .foregroundColor(sleepMinutes > 0
                                     ? YTColor.red : .gray)
                    .frame(maxWidth: .infinity)
                }
                Menu {
                    ForEach([Float(0.5), 0.75, 1.0, 1.25, 1.5, 2.0],
                            id: \.self) { rate in
                        Button {
                            player.setRate(rate)
                        } label: {
                            if player.rate == rate {
                                Label(String(format: L("%g倍"), rate),
                                      systemImage: "checkmark")
                            } else {
                                Text(String(format: L("%g倍"), rate))
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "gauge.with.dots.needle.50percent")
                        if player.rate != 1 {
                            Text(String(format: L("%g倍"), player.rate))
                                .font(.caption)
                        }
                    }
                    .foregroundColor(player.rate != 1
                                     ? YTColor.red : .gray)
                    .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 18)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(nowPlayingBackground(track).ignoresSafeArea())
        // 曲が変わる／抽出が終わると背景色が滑らかに移る
        .animation(.easeInOut(duration: 0.6),
                   value: artworkPalettes[track.id])
        .task(id: track.id) { await loadArtworkPalette(track) }
        // 下プルで閉じる（ボタン・シーク等の操作は同時判定で残す）
        .contentShape(Rectangle())
        .simultaneousGesture(nowPlayingPullGesture)
    }

    /// 展開度をアニメーションで変える。モデル値
    /// （nowPlayingProgress）は目標値へ即座に変わり見た目
    /// だけ補間されるため、膜の描画開始はアニメーション
    /// 完了コールバックで立てるnowPlayingExpandedSettled
    /// で判定する。途中で逆向き遷移・プルが始まったら
    /// 世代が進んで古い完了通知は捨てられる
    private func animateNowPlayingProgress(
        to target: Double, animation: Animation) {
        state.nowPlayingTransitionGeneration += 1
        let generation = state.nowPlayingTransitionGeneration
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
                        == state.nowPlayingTransitionGeneration,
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
                    artworkHighRes = true
                }
            }
        }
    }

    private func closeNowPlaying() {
        animateNowPlayingProgress(
            to: 0,
            animation: musicArtworkAnimation
                ? .spring(response: 0.5,
                          dampingFraction: 0.92)
                : .easeInOut(duration: 0.25))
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
        let centerX = bar.midX + (full.midX - bar.midX) * progress
        let centerY = bar.midY + (full.midY - bar.midY) * progress
        // デフォルト（波形オフ）は基準310pt、再生時は
        // そのまま310pt、停止時は270pt（270/310≒0.871）。
        // 波形（棒／膜）は従来通り再生時1.0倍、停止時
        // 0.94倍。縮小は展開している分だけ効かせ、
        // ミニ表示は従来寸法
        let pauseScale: CGFloat
        if waveformStyle == .off {
            pauseScale = player.isPlaying
                ? 1.0
                : 1.0 - 0.129 * progress
        } else {
            pauseScale = player.isPlaying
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
        let scale = max(width / fullWidth, 0.01)
        // 波形（棒／膜）の時だけ、展開しきったアートワークを
        // 円形にして波形の内側に合わせる。ミニ表示は従来通り
        // 角丸四角のままで、プル遷移中は角丸を補間して
        // 円形のまま縮んでいき、ミニで四角に戻る
        let fullCornerRadius = waveformStyle == .off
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
        return CachedImage(
            url: artwork(track.thumbnailURL, size: artworkSize),
            maxPixelSize: artworkSize, fadesIn: false,
            fallbackURL: artworkHighRes && artworkSize != 256
                ? artwork(track.thumbnailURL, size: 256) : nil,
            fallbackMaxPixelSize: 256)
        // 設定で画質を変えた時に取り直す（横長サムネは
        // 寸法が変わってもURLが同じため、同一ビューだと
        // 取得タスクが再実行されない）
        .id(expandedArtworkSize)
        .frame(width: fullWidth, height: fullHeight)
        .clipped()
        .background(Color(white: 0.15))
        // 角丸は.circular。continuousは遷移中、角丸値が
        // 変わるたびマスク再生成が走りうるため、通常の
        // 円弧にして合成を軽くする（凌指示）
        .clipShape(RoundedRectangle(
            cornerRadius: cornerRadius,
            style: .circular))
        // タッチ判定は縮小前の枠で定義し、scaleEffectで
        // 見た目と一緒に縮ませる（後で付けるとミニ表示時も
        // 全画面寸法の判定が残りかねない）
        .contentShape(RoundedRectangle(
            cornerRadius: cornerRadius, style: .circular))
        .scaleEffect(scale * pauseScale)
        .animation(.easeInOut(duration: 0.35), value: player.isPlaying)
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
            if showLyrics, progress > 0.5 { return }
            if progress > 0.5 {
                player.togglePlayPause()
            } else {
                openNowPlaying()
            }
        }
        .simultaneousGesture(nowPlayingPullGesture)
        .position(x: centerX, y: centerY)
        // allowsHitTestingは最後に付ける。ジェスチャより前に
        // 付けると外側のタップ／ドラッグ判定が残り、歌詞表示中も
        // 見えないアートワークがタッチを奪っていた
        // アートワークを消している間は見えない判定を残さない
        // （下プルは再生画面全体のジェスチャで受ける）
        .allowsHitTesting(!(hidesArtworkLayer
                            && progress > 0.5))
    }

    /// 再生画面の背景。アートワークの代表色2色から
    /// 上→中段→黒のグラデーションを作る。
    /// 抽出前・失敗時は従来の固定の赤グラデーション
    private func nowPlayingBackground(_ track: VideoItem) -> LinearGradient {
        guard let palette = artworkPalettes[track.id],
              palette.count == 6 else {
            return LinearGradient(
                stops: [
                    .init(color: Color(red: 0.18, green: 0.04,
                                       blue: 0.06), location: 0),
                    .init(color: .black, location: 0.95),
                ],
                startPoint: .top, endPoint: .bottom)
        }
        return LinearGradient(
            stops: [
                .init(color: Color(red: palette[0], green: palette[1],
                                   blue: palette[2]), location: 0),
                .init(color: Color(red: palette[3], green: palette[4],
                                   blue: palette[5]), location: 0.6),
                .init(color: .black, location: 1),
            ],
            startPoint: .top, endPoint: .bottom)
    }

    /// 円形波形の色。アートワークの代表色（背景グラデーション
    /// 上段の色。白文字が読めるよう暗く抑えてある）を、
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

    private func loadArtworkPalette(_ track: VideoItem) async {
        guard artworkPalettes[track.id] == nil,
              let url = artwork(track.thumbnailURL, size: 256),
              let image = await ImageCache.shared.image(
                for: url, maxPixelSize: 256),
              let palette = Self.extractArtworkPalette(image)
        else { return }
        if artworkPalettes.count > 60 {
            artworkPalettes = [track.id: palette]
        } else {
            artworkPalettes[track.id] = palette
        }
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
                    ? L("歌詞なし") : L("取得中…"))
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
        Menu {
            ForEach(MusicWaveformStyle.allCases, id: \.self) { style in
                Button {
                    setWaveformStyle(style)
                } label: {
                    if waveformStyle == style {
                        Label(style.label, systemImage: "checkmark")
                    } else {
                        Text(style.label)
                    }
                }
            }
            Divider()
            Toggle(LK("アートワーク"), isOn: Binding(
                get: { waveformArtworkOn },
                set: { setWaveformArtworkOn($0) }))
            Menu(L("アートワーク位置")) {
                ForEach(WaveformArtworkPosition.allCases,
                        id: \.self) { position in
                    Button {
                        setArtworkPosition(position)
                    } label: {
                        if artworkPosition == position {
                            Label(position.label,
                                  systemImage: "checkmark")
                        } else {
                            Text(position.label)
                        }
                    }
                }
            }
            Toggle(LK("棒レインボー"), isOn: Binding(
                get: { waveformRainbowOn },
                set: { setWaveformRainbowOn($0) }))
            Toggle(LK("膜レインボー"), isOn: Binding(
                get: { membraneRainbowOn },
                set: { setMembraneRainbowOn($0) }))
            Divider()
            // 膜の負荷設定。下げるほど軽くなる
            Menu(L("膜の粒子数")) {
                ForEach(MembraneParticleLevel.allCases,
                        id: \.self) { level in
                    Button {
                        setMembraneParticles(level)
                    } label: {
                        if membraneParticles == level {
                            Label(level.label,
                                  systemImage: "checkmark")
                        } else {
                            Text(level.label)
                        }
                    }
                }
            }
            Menu(L("膜の解像度")) {
                ForEach(MembraneResolutionLevel.allCases,
                        id: \.self) { level in
                    Button {
                        setMembraneResolution(level)
                    } label: {
                        if membraneResolution == level {
                            Label(level.label,
                                  systemImage: "checkmark")
                        } else {
                            Text(level.label)
                        }
                    }
                }
            }
            Menu(L("膜のfps")) {
                ForEach(MembraneFPSLevel.allCases,
                        id: \.self) { level in
                    Button {
                        setMembraneFPS(level)
                    } label: {
                        if membraneFPS == level {
                            Label(level.label,
                                  systemImage: "checkmark")
                        } else {
                            Text(level.label)
                        }
                    }
                }
            }
        } label: {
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
        .accessibilityLabel(LK("波形表示を変更"))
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
    /// いる間は解析を止める
    private var waveformAnalyzing: Bool {
        isPresented && !showLyrics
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
                        Toggle(isOn: Binding(
                            get: { lyricsWordSyncOn },
                            set: { setLyricsWordSyncOn($0) })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(verbatim: L("単語同期"))
                                    .foregroundColor(.white)
                                Text(lyricsWordSyncOn
                                     ? L("文字ごとに色を進める")
                                     : L("オフ：プレーン／行同期で表示"))
                                    .font(.caption)
                                    .foregroundColor(.gray)
                            }
                        }
                        .tint(YTColor.red)
                        .listRowBackground(Color.black)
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
                        .listRowBackground(Color.black)
                    }
                    Section(LK("提供元")) {
                        ForEach(Settings.lyricsProviderOrder) {
                            provider in
                            let unavailable =
                                lyricsUnavailableProviders[track.id]?
                                    .contains(provider) == true
                                && displayed != provider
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
                            .listRowBackground(Color.black)
                        }
                    }
                } else {
                    Text(verbatim: L("再生中の曲がありません"))
                        .foregroundColor(.gray)
                        .listRowBackground(Color.black)
                }
            }
            .listStyle(.plain)
            .background(Color.black)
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
        .listRowBackground(Color.black)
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
        UserDefaults.standard.set(lyricsOffsets,
                                  forKey: Self.lyricsOffsetKey)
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
                state.lyricsPickerPendingTrackID = track.id
                return
            }
            if lyricsCache[track.id] != nil {
                // 同じ選択で取得済みなら取り直さず閉じる
                showLyricsProviderPicker = false
                return
            }
            // 取得失敗のままなら再試行する（下へ落ちる）
        }
        if let provider {
            manualLyricsProviders[track.id] = provider
        } else {
            manualLyricsProviders[track.id] = nil
        }
        saveManualLyricsProviders()
        lyricsFailedIDs.remove(track.id)
        state.lyricsPickerPendingTrackID = track.id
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
        UserDefaults.standard.set(
            manualLyricsProviders.mapValues(\.rawValue),
            forKey: Self.lyricsProviderKey)
    }

    @ViewBuilder
    private func lyricsView(_ track: VideoItem) -> some View {
        if let lyrics = lyricsCache[track.id],
           !lyrics.lines.isEmpty {
            SyncedLyricsView(player: player, lines: lyrics.lines,
                             footer: lyrics.footer,
                             offset: lyricsOffsets[track.id] ?? 0,
                             wordSyncOn: lyricsWordSyncOn)
                .frame(maxHeight: .infinity)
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
            .frame(maxHeight: .infinity)
        } else if lyricsFailedIDs.contains(track.id) {
            Spacer()
            Text(verbatim: L("歌詞がありません"))
                .font(.footnote).foregroundColor(.gray)
            Spacer()
        } else {
            Spacer()
            ProgressView().tint(.white)
            Spacer()
        }
    }

    private var queueView: some View {
        NavigationStack {
            List {
                ForEach(Array(queue.enumerated()), id: \.offset) { index, video in
                    Button {
                        queueIndex = index
                        startCurrent()
                        showQueue = false
                    } label: {
                        HStack(spacing: 12) {
                            CachedImage(
                                url: artwork(video.thumbnailURL, size: 256),
                                maxPixelSize: 256)
                                .frame(width: 44, height: 44)
                                .background(Color(white: 0.15))
                                .cornerRadius(6)
                                .clipped()
                            VStack(alignment: .leading, spacing: 2) {
                                Text(video.title)
                                    .foregroundColor(index == queueIndex
                                                     ? YTColor.red : .white)
                                    .lineLimit(1)
                                Text(video.channelTitle)
                                    .font(.caption).foregroundColor(.gray)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if index == queueIndex {
                                Image(systemName: player.isPlaying
                                      ? "speaker.wave.2.fill" : "pause.fill")
                                    .foregroundColor(YTColor.red)
                            }
                        }
                    }
                    .listRowBackground(Color.black)
                }
                .onDelete { offsets in
                    removeFromQueue(at: offsets)
                }
            }
            .listStyle(.plain)
            .background(Color.black)
            .scrollContentBackground(.hidden)
            .navigationTitle(LK("キュー"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(L("閉じる")) { showQueue = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func showToast(_ message: String) {
        toast = message
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if toast == message { toast = nil }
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
        let currentID = queue.indices.contains(queueIndex)
            ? queue[queueIndex].id : nil
        queue.remove(atOffsets: offsets)
        if queueSourceBrowseIDs.count
            == queue.count + offsets.count {
            queueSourceBrowseIDs.remove(atOffsets: offsets)
        }
        if let currentID,
           let index = queue.firstIndex(where: { $0.id == currentID }) {
            queueIndex = index
        } else if !queue.isEmpty {
            queueIndex = min(queueIndex, queue.count - 1)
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
    private func cacheManually(_ item: MusicItem) {
        guard let video = item.asVideoItem else {
            musicCache.recordCacheReserveDiagnostic(
                "manual=no-video-item stage=menu")
            return
        }
        guard Settings.musicCacheEnabled else {
            musicCache.recordCacheReserveDiagnostic(
                "manual=cache-off stage=menu")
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
        guard Settings.isLoggedIn else {
            showToast(L("ログインが必要です"))
            return
        }
        let liked = likedIDs.contains(track.id)
        if liked { likedIDs.remove(track.id) } else { likedIDs.insert(track.id) }
        UserDefaults.standard.set(Array(likedIDs), forKey: Self.likedKey)
        Task {
            // 「いいねした曲」棚はCookie必須でWEB_REMIX＋Cookie
            // 経路で取るため、付け外しも同じ経路・同じアカウント
            // で送る。従来は通常YouTube側経路で、OAuthがあると
            // TV文脈＋Bearerが優先され、解除がMusic側の一覧に
            // 反映されず残ることがあった（実機報告2026-12-18、
            // プル更新でも消えなかった）。Cookieが無い時だけ
            // 従来経路（OAuth）を使う
            var ok: Bool
            if Auth.hasCookieAuth {
                ok = await api.rate(videoID: track.id, liked: !liked)
                // 取り消しは応答が成功でもサーバー側に残り、
                // 再起動で棚に復活することがある（実機報告
                // 2026-12-19）。いいねした曲の棚を取り直し、
                // 残っている／確認できない場合は通常
                // YouTube側のWEB＋Cookie経路でも送る。
                // 最後にもう一度棚を確認し、まだ残って
                // いたら成功扱いにせず失敗として知らせる
                // （棚は先頭30件までなので、確認できる
                // 範囲に残っている場合だけ失敗にする）
                if liked {
                    var ids = await api.likedVideoIDs()
                    if ids == nil || ids!.contains(track.id) {
                        let webOk = await dataAPI.rate(
                            videoID: track.id, action: .remove,
                            forceWebAuth: true)
                        ok = ok || webOk
                        // サーバー反映の遅れで残って見える
                        // 場合があるため少し待って確認する
                        try? await Task.sleep(
                            nanoseconds: 1_000_000_000)
                        ids = await api.likedVideoIDs()
                        if let ids, ids.contains(track.id) {
                            ok = false
                        }
                    }
                }
            } else {
                ok = await dataAPI.rate(
                    videoID: track.id, action: liked ? .remove : .like)
            }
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
        // クイックピック除外用の「いいねした曲」分も合わせる
        var likedTrackIDs =
            ownPlaylistTrackIDs["FEmusic_liked_videos"] ?? []
        if liked {
            if !likedTrackIDs.contains(track.id) {
                likedTrackIDs.insert(track.id, at: 0)
            }
        } else {
            likedTrackIDs.removeAll { $0 == track.id }
        }
        ownPlaylistTrackIDs["FEmusic_liked_videos"] = likedTrackIDs
        persistOwnPlaylistTrackIDs()
        var shelves = libraryShelves
        if liked, !shelves.contains(
            where: { $0.title == "いいねした曲" }) {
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
            where: { $0.title == "いいねした曲" }) {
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
           browseID == "FEmusic_liked_videos"
            || browseID == "VLLL" || browseID == "LL" {
            openedTracks.removeAll { $0.videoID == track.id }
        }
    }

    private func setSleepTimer(_ minutes: Int) {
        sleepTask?.cancel()
        sleepMinutes = minutes
        guard minutes > 0 else {
            showToast(L("スリープタイマーをオフにしました"))
            return
        }
        showToast(Lf("%@分後に停止します", "\(minutes)"))
        sleepTask = Task {
            try? await Task.sleep(
                nanoseconds: UInt64(minutes) * 60 * 1_000_000_000)
            guard !Task.isCancelled else { return }
            player.pause()
            sleepMinutes = 0
        }
    }

    private static let likedKey = "ytlite.musicLikedIDs"
    private static let ownPlaylistTracksKey =
        "ytlite.musicOwnPlaylistTracks"
    private static let searchHistoryKey = "ytlite.musicSearchHistory"

    private func loadPersisted() {
        likedIDs = Set(UserDefaults.standard.stringArray(
            forKey: Self.likedKey) ?? [])
        ownPlaylistTrackIDs = UserDefaults.standard.dictionary(
            forKey: Self.ownPlaylistTracksKey)
            as? [String: [String]] ?? [:]
        musicSearchHistory = UserDefaults.standard.stringArray(
            forKey: Self.searchHistoryKey) ?? []
        playlistOrder = UserDefaults.standard.stringArray(
            forKey: Self.playlistOrderKey) ?? []
        let savedProviders = UserDefaults.standard.dictionary(
            forKey: Self.lyricsProviderKey) as? [String: String]
            ?? [:]
        manualLyricsProviders = savedProviders.compactMapValues(
            LyricsProvider.init(rawValue:))
        lyricsOffsets = UserDefaults.standard.dictionary(
            forKey: Self.lyricsOffsetKey) as? [String: Double]
            ?? [:]
        if let savedWordSync = UserDefaults.standard.object(
            forKey: Self.lyricsWordSyncKey) as? Bool {
            lyricsWordSyncOn = savedWordSync
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.waveformStyleKey) as? Int,
           let style = MusicWaveformStyle(rawValue: saved) {
            waveformStyle = style
        }
        if let savedArtwork = UserDefaults.standard.object(
            forKey: Self.waveformArtworkKey) as? Bool {
            waveformArtworkOn = savedArtwork
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.artworkPositionKey) as? Int,
           let position = WaveformArtworkPosition(
               rawValue: saved) {
            artworkPosition = position
        }
        if let savedRainbow = UserDefaults.standard.object(
            forKey: Self.waveformRainbowKey) as? Bool {
            waveformRainbowOn = savedRainbow
        }
        if let savedRainbow = UserDefaults.standard.object(
            forKey: Self.membraneRainbowKey) as? Bool {
            membraneRainbowOn = savedRainbow
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.membraneParticlesKey) as? Int,
           let level = MembraneParticleLevel(rawValue: saved) {
            membraneParticles = level
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.membraneResolutionKey) as? Int,
           let level = MembraneResolutionLevel(
               rawValue: saved) {
            membraneResolution = level
        }
        if let saved = UserDefaults.standard.object(
            forKey: Self.membraneFPSKey) as? Int,
           let level = MembraneFPSLevel(rawValue: saved) {
            membraneFPS = level
        }
        updateWaveformAnalyzer()
        UserDefaults.standard.removeObject(
            forKey: "ytlite.musicRecentTracks")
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
            return local.url
        }
        return MusicArtworkURL.transform(url, size: size)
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
        if state.lyricsSettingsSignature != signature {
            state.lyricsSettingsSignature = signature
            lyricsCache = [:]
            lyricsFailedIDs = []
            lyricsUnavailableProviders = [:]
        }
        guard force || (lyricsCache[id] == nil
              && !lyricsFailedIDs.contains(id)
              && lyricsLoadingID != id) else { return }
        let generation = (state.lyricsGenerations[id] ?? 0) + 1
        state.lyricsGenerations[id] = generation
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
            guard state.lyricsGenerations[id] == generation
            else { return }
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
                lyricsCache[id] = result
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
            if state.lyricsPickerPendingTrackID == id {
                state.lyricsPickerPendingTrackID = nil
                if result != nil, currentTrack?.id == id {
                    showLyricsProviderPicker = false
                }
            }
            if lyricsLoadingID == id { lyricsLoadingID = nil }
        }
    }

    // MARK: - 操作

    private func open(_ item: MusicItem, siblings: [MusicItem],
                      sourceBrowseID: String? = nil) {
        if item.videoID != nil {
            // 同じ棚・一覧の曲をキューにして、選んだ曲から再生
            let songs = siblings.filter { $0.videoID != nil }
            let start = songs.firstIndex { $0.id == item.id } ?? 0
            playQueue(songs.isEmpty ? [item] : songs,
                      startAt: start,
                      sourceBrowseID: sourceBrowseID)
        } else if let browseID = item.browseID {
            openedList = item
            openedTracks = []
            isLoadingList = true
            Task {
                let tracks = await api.tracks(browseID: browseID)
                registerPlaylistTracks(browseID: browseID,
                                       title: item.title,
                                       tracks: tracks)
                // 自分のプレイリスト／いいねした曲を開いた
                // 時は、クイックピック除外用の曲IDも更新する
                if browseID == "FEmusic_liked_videos" {
                    recordOwnPlaylistTracks(
                        playlistID: browseID, tracks: tracks)
                    let ids = Set(tracks.compactMap { $0.videoID })
                    if !ids.isSubset(of: likedIDs) {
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
                // 別のリストを開き直していたら古い結果を捨てる
                if openedList?.id == item.id {
                    // オフライン等で取得できなかった
                    // プレイリスト／いいねした曲は、
                    // キャッシュ済み曲だけで開く
                    openedTracks = tracks.isEmpty
                        ? cachedTracks(
                            forPlaylistBrowseID: browseID)
                        : tracks
                    isLoadingList = false
                }
            }
        }
    }

    /// 自分のプレイリスト内の曲IDを覚えて保存する
    /// （クイックピックの除外用）。一覧取得は続きを
    /// 取っていないため、続きの分にある曲は除外できない
    private func recordOwnPlaylistTracks(
        playlistID: String, tracks: [MusicItem]) {
        ownPlaylistTrackIDs[playlistID] =
            tracks.compactMap { $0.videoID }
        persistOwnPlaylistTrackIDs()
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
                                        tracks: [MusicItem]) {
        guard browseID.hasPrefix("VL") || browseID.hasPrefix("PL")
                || browseID.hasPrefix("OLAK")
                || browseID == "FEmusic_liked_videos" else { return }
        musicCache.registerPlaylist(
            id: browseID, title: title,
            trackIDs: tracks.compactMap { $0.videoID })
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
        // 再生元で判定する（保存しないプレイリストから
        // 再生した曲は保存せず、除外していないプレイリスト
        // からなら所属記録が無くても保存する）。
        // 早期終了は理由コードで予約診断へ残す
        // （候補なし・音声形式でない・除外・所属記録なしを
        // 区別する。ID・タイトルは含めない）
        let sourceBrowseID = currentQueueSourceBrowseID
        guard let candidate = player.currentStreamCandidate
        else {
            musicCache.recordCacheReserveDiagnostic(
                "reason=no-candidate stage=schedule")
            return
        }
        guard candidate.audioOnlyFormat else {
            musicCache.recordCacheReserveDiagnostic(
                "reason=not-audio-format stage=schedule kind="
                    + "\(String(describing: candidate.streamKind))")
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
            musicCache.recordCacheReserveDiagnostic(
                "reason=\(skipReason) stage=schedule"
                    + " source=\(sourceKind)")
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
                musicCache.recordCacheReserveDiagnostic(
                    "reason=track-or-source-changed"
                        + " stage=schedule-wait")
                return
            }
            musicCache.cacheIfEligible(
                video: track, candidate: candidate,
                sourceBrowseID: sourceBrowseID)
        }
    }

    /// ライブラリのプレイリストをその場でシャッフル再生する
    /// （詳細を開かずに曲一覧を取得してランダムな曲から開始）
    private func shufflePlayPlaylist(_ playlist: PlaylistItem) {
        Task {
            let tracks = await api.tracks(browseID: "VL\(playlist.id)")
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
                    forPlaylistBrowseID: "VL\(playlist.id)")
            }
            guard !songs.isEmpty else {
                showToast(L("曲を取得できませんでした"))
                return
            }
            shuffleOn = true
            playQueue(songs,
                      startAt: Int.random(in: 0..<songs.count),
                      sourceBrowseID: "VL\(playlist.id)")
        }
    }

    /// 「いいねした曲」をその場でシャッフル再生する
    /// （詳細を開かずに曲一覧を取得してランダムな曲から開始。
    /// 棚表示は先頭30件までなので、行のシャッフルでは
    /// 一覧を取り直す）
    private func shufflePlayLiked() {
        Task {
            let tracks = await api.tracks(
                browseID: Self.likedPlaylistID)
            registerPlaylistTracks(
                browseID: Self.likedPlaylistID,
                title: "いいねした曲", tracks: tracks)
            recordOwnPlaylistTracks(
                playlistID: Self.likedPlaylistID, tracks: tracks)
            var songs = tracks.filter { $0.videoID != nil }
            if songs.isEmpty {
                songs = cachedTracks(
                    forPlaylistBrowseID: Self.likedPlaylistID)
            }
            guard !songs.isEmpty else {
                showToast(L("曲を取得できませんでした"))
                return
            }
            shuffleOn = true
            playQueue(songs,
                      startAt: Int.random(in: 0..<songs.count),
                      sourceBrowseID: Self.likedPlaylistID)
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
                guard !cachedTracks.isEmpty else {
                    showToast(L("キャッシュ済みの曲がありません"))
                    return
                }
                playShortcutTracks(cachedTracks, shuffle: shuffle)
            } else {
                // 「いいねした曲」はbrowseIDそのものがIDで、
                // VL接頭辞を付けない（取得経路・キャッシュ代替・
                // 保存元判定は従来の専用アクションと同じ）
                let browseID = id == Self.likedPlaylistID
                    ? id : "VL\(id)"
                Task {
                    var tracks = await api.tracks(browseID: browseID)
                    registerPlaylistTracks(
                        browseID: browseID,
                        title: id == Self.likedPlaylistID
                            ? "いいねした曲"
                            : myPlaylists.first { $0.id == id }?.title
                                ?? L("プレイリスト"),
                        tracks: tracks)
                    if tracks.isEmpty {
                        // オフライン等で取得できない時は
                        // キャッシュ済み曲だけで再生する
                        tracks = cachedTracks(
                            forPlaylistBrowseID: browseID)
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
            showToast(L("曲を取得できませんでした"))
            return
        }
        shuffleOn = shuffle
        playQueue(songs,
                  startAt: shuffle
                      ? Int.random(in: 0..<songs.count) : 0,
                  sourceBrowseID: sourceBrowseID)
    }

    private func playQueue(_ items: [MusicItem], startAt: Int,
                           sourceBrowseID: String? = nil) {
        var videos = items.compactMap { $0.asVideoItem }
        guard videos.indices.contains(startAt) else { return }
        var start = startAt
        if musicCache.isOffline {
            // オフライン時は未キャッシュ曲を解決できず
            // 止まるため、プレイリスト／いいねした曲を
            // 含めキューをキャッシュ済み曲だけに絞る。
            // 開始曲が未キャッシュならシャッフル時は
            // ランダムなキャッシュ済み曲、それ以外は
            // 最初のキャッシュ済み曲から始める
            let startID = videos[startAt].id
            videos = videos.filter {
                musicCache.fileURL(for: $0.id) != nil
            }
            // 再生元は全曲共通のため、絞り込み後も同じ値を
            // 並べ直すだけでよい（下のqueue代入時）
            guard !videos.isEmpty else {
                showToast(L("オフラインではキャッシュ済みの曲だけ再生できます"))
                return
            }
            if let index = videos.firstIndex(
                where: { $0.id == startID }) {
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
        queue = videos
        queueSourceBrowseIDs = Array(
            repeating: sourceBrowseID, count: videos.count)
        queueIndex = start
        startCurrent()
    }

    private func startCurrent() {
        guard queue.indices.contains(queueIndex) else { return }
        let video = queue[queueIndex]
        session.presentedVideo = nil
        session.currentVideo = video
        session.isMusicTrack = true
        // 曲にSponsorBlockは不要（区間スキップで曲が飛ばないように）
        player.sponsorBlockEnabled = false
        player.loopEnabled = false
        musicCache.protectedID = video.id
        if let cachedURL = musicCache.fileURL(for: video.id) {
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
            // Music再生は音声のみ形式を取得する（映像は取らない）。
            // 曲情報の実長も渡し、長さ2倍誤認の補正予備にする
            player.load(
                videoID: video.id, audioOnly: true,
                expectedDuration: video.durationSeconds
                    .map(Double.init) ?? 0)
        }
        // 次曲を先読み（既存の先読み機構を流用。
        // キャッシュ済みの次曲は解決が要らないので先読みしない）
        if queue.indices.contains(queueIndex + 1),
           !musicCache.isCached(queue[queueIndex + 1].id) {
            player.prefetch(videoID: queue[queueIndex + 1].id,
                            audioOnly: true)
        }
    }

    private func playNext(auto: Bool) {
        guard !queue.isEmpty else { return }
        if musicCache.isOffline {
            // 再生中にオフラインになった場合も
            // 未キャッシュ曲で止まらないよう飛ばす
            let cached = queue.indices.filter {
                musicCache.fileURL(for: queue[$0].id) != nil
            }
            guard !cached.isEmpty else { return }
            if shuffleOn, cached.count > 1 {
                var next = queueIndex
                while next == queueIndex {
                    next = cached[Int.random(
                        in: 0..<cached.count)]
                }
                queueIndex = next
            } else if let next = cached.first(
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
        if shuffleOn, queue.count > 1 {
            var next = queueIndex
            while next == queueIndex {
                next = Int.random(in: 0..<queue.count)
            }
            queueIndex = next
        } else if queueIndex + 1 < queue.count {
            queueIndex += 1
        } else if repeatMode == 1 || !auto {
            queueIndex = 0
        } else {
            return // キュー末尾で停止
        }
        startCurrent()
    }

    private func playPrevious() {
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
            shelves = try await api.homeShelves()
            if shelves.isEmpty { homeError = L("取得できませんでした") }
        } catch {
            homeError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        isLoadingHome = false
        if forceRefresh {
            // 追加棚は取得済みを保持して開き直しても取り直さない
            // 仕様のため、プル更新では破棄する。開いている棚だけ
            // 取り直し、閉じている棚は次に開いた時に取得する
            let expandedSpecs = extraShelfSpecs.filter {
                expandedExtraShelfTitles.contains($0.title)
            }
            extraShelves = []
            extraShelfErrors = [:]
            for spec in expandedSpecs {
                await loadExtraShelf(spec)
            }
        }
        await libraryTask?.value
        guard !shelves.isEmpty else { return }
        // 追加棚は折りたたみ表示で、開いた時だけ取得する
        // （ホーム表示だけでは追加棚の通信をしない）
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
        loadingExtraShelfTitles.insert(spec.title)
        extraShelfErrors[spec.title] = nil
        defer { loadingExtraShelfTitles.remove(spec.title) }
        guard let items = try? await api.search(spec.query),
              !items.isEmpty else {
            extraShelfErrors[spec.title] = L("取得できませんでした")
            return
        }
        let chosen: [MusicItem]
        if spec.songsOnly {
            let songs = items.filter { $0.videoID != nil }
            chosen = songs.count >= 4 ? songs : items
        } else if spec.title == "新着リリース" {
            // アルバム／シングル（browse側）を優先する
            let albums = items.filter { $0.videoID == nil }
            chosen = albums.count >= 4 ? albums : items
        } else {
            let artists = items.filter {
                $0.videoID == nil
                    && $0.subtitle.contains("アーティスト")
            }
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
                .foregroundColor(.white)
                .frame(width: 22)
            Text(term)
                .font(.subheadline.bold())
                .foregroundColor(.white)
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
            Task { await runSearch() }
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

    private func runSearch() async {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        // 世代を進めて、前の検索やリセット前の取得が
        // 後から結果を書き戻さないようにする
        state.searchGeneration += 1
        let generation = state.searchGeneration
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
            let results = try await api.search(text)
            // 取得中にリセット／再検索されていたら捨てる
            guard generation == state.searchGeneration else { return }
            searchResults = results
            if searchResults.isEmpty {
                searchError = L("見つかりませんでした")
            }
        } catch {
            guard generation == state.searchGeneration else { return }
            searchError = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
        if generation == state.searchGeneration {
            isSearching = false
        }
    }

    private func loadLibrary(forceRefresh: Bool = false) async {
        guard !isLoadingLibrary else { return }
        isLoadingLibrary = true
        defer { isLoadingLibrary = false }
        // 設定→その他で削除されたリンク追加分は先に消す
        // （サーバー分が空だと下の空上書き防止で残るため）
        let currentLinkedIDs = LinkedPlaylists.ids
        myPlaylists.removeAll {
            knownLinkedPlaylistIDs.contains($0.id)
                && !currentLinkedIDs.contains($0.id)
        }
        // 取得した一覧はすぐ描画へ出さず、曲なし判定
        // （仕分け）が終わってから判定結果と一緒に公開する。
        // 先に一覧だけ出すと、曲なしプレイリストが一瞬
        // 見えてから消えるため。初回は既存の読み込み表示
        // （ProgressView）のまま待ち、更新時は仕分け済みの
        // 既存一覧を表示したまま裏で仕分けて差し替える。
        // 取得失敗（nil）や、既存の一覧があるのに空が返った
        // 時は既存の一覧を残す。以前は失敗も空配列で上書き
        // していたため、プル更新で一覧が消えて再度プルすると
        // 戻る、という出たり消えたりになった
        var candidatePlaylists = myPlaylists
        var fetchedNewPlaylists = false
        if let fetched = await dataAPI.myPlaylists(
            forceRefresh: forceRefresh),
           !fetched.isEmpty || candidatePlaylists.isEmpty {
            candidatePlaylists = fetched
            fetchedNewPlaylists = true
        }
        // 削除されたプレイリスト分の除外用曲IDを掃除する
        // （いいねした曲分は残す）。公開までは手元の
        // コピーだけを更新し、描画側へは出さない
        var nextOwnPlaylistTrackIDs = ownPlaylistTrackIDs
        if !candidatePlaylists.isEmpty {
            let currentIDs = Set(candidatePlaylists.map { $0.id })
                .union(["FEmusic_liked_videos"])
            nextOwnPlaylistTrackIDs =
                nextOwnPlaylistTrackIDs.filter {
                    currentIDs.contains($0.key)
                }
        }
        // 個人向け棚の取得は仕分けと並行に進めるが、公開は
        // プレイリスト一覧の公開後にし、ライブラリ全体が
        // 仕分け前に描画されないようにする
        let apiForShelves = api
        let shelvesTask = Task {
            await apiForShelves.libraryShelves()
        }
        // プレイリストの中身を確認し、曲が1件も取れない
        // もの（開いても「曲を取得できませんでした」になる
        // ゲーム系等）は非表示にする。曲系の通常動画の
        // ように曲として取れる項目があれば、通常動画が
        // 混ざっていても表示する。一覧側の件数だけでは
        // 取れるかどうか分からない（件数は取れている）ため、
        // 件数0と明示されたもの以外は全部確認する。確認済み
        // は保持し、プル更新時だけ再確認する。取得失敗・
        // 形式不明・タイムアウトは曲なしと決めつけず
        // 表示側に倒し、確認済みにもしない（次回再試行）。
        // 判定はWEB_REMIXで統一する（Cookie認証時は認証
        // 付き、デバイスコードのみ時はゲスト。ゲストでは
        // 非公開分が空に見える可能性がある）。併用時・
        // 未ログイン時は判定せず表示側に倒す
        let route = playlistContentCheckRoute
        // 保持キーは経路名だけでなく認証有無とログイン範囲
        // まで含める。Cookie単独（認証付き判定）から
        // デバイスコードのみ（ゲスト判定）へ直接切り替えた
        // 場合に、前経路のhidden/checkedが残って再判定
        // されない形を防ぐ
        let routeKey = route.map {
            $0.rawValue
                + "|cookieAuth=\(Auth.hasCookieAuth)"
                + "|scope=" + Auth.loginScope
        }
        var nextHiddenPlaylistIDs = hiddenPlaylistIDs
        var nextCheckedPlaylistIDs = checkedPlaylistIDs
        if state.library.playlistContentCheckRoute
            != routeKey {
            // 経路が変わったら前経路の判定結果は使わない
            nextHiddenPlaylistIDs = []
            nextCheckedPlaylistIDs = []
        }
        let linkedIDs = LinkedPlaylists.ids
        // 件数0のプレイリストは除外用曲IDも空にする
        // （リンクから追加した分は非表示判定の対象外）
        for playlist in candidatePlaylists
        where isEmptyPlaylist(playlist)
            && !linkedIDs.contains(playlist.id) {
            nextOwnPlaylistTrackIDs[playlist.id] = []
        }
        if let route {
            let candidateIDs =
                Set(candidatePlaylists.map { $0.id })
            nextHiddenPlaylistIDs.formIntersection(candidateIDs)
            nextCheckedPlaylistIDs.formIntersection(candidateIDs)
            // リンクから追加した分は判定対象外で、常に表示
            nextHiddenPlaylistIDs.subtract(linkedIDs)
            nextCheckedPlaylistIDs.subtract(linkedIDs)
            let unchecked = candidatePlaylists.filter {
                !linkedIDs.contains($0.id)
                    && !isEmptyPlaylist($0)
                    && (forceRefresh
                        || !nextCheckedPlaylistIDs
                            .contains($0.id))
            }
            let results = await classifyPlaylists(
                unchecked, route: route)
            // 判定診断（タイトル・IDは含めず、順番と
            // 分類理由だけ。設定→診断）
            var checkDebugLines = [
                "route=\(route.rawValue)"
                + " oauth=\(OAuth.isLoggedIn)"
                + " cookieAuth=\(Auth.hasCookieAuth)"
                + " total=\(candidatePlaylists.count)"
                + " checked=\(unchecked.count)"]
            // visibleは件数だけ1行に集約し、hidden／不明は
            // 理由が切り分けに要るため個別に出す
            var visibleCounts: [String] = []
            for (index, playlist) in unchecked.enumerated() {
                let result = results[playlist.id]
                if let tracks = result?.tracks,
                   !tracks.isEmpty {
                    visibleCounts.append("\(tracks.count)")
                    continue
                }
                let verdict = result?.tracks != nil
                    ? "hidden" : "unknown-visible"
                checkDebugLines.append(
                    "[\(index)] \(verdict)"
                    + " \(result?.reason ?? "unknown")")
            }
            if !visibleCounts.isEmpty {
                checkDebugLines.insert(
                    "visible="
                        + visibleCounts.joined(separator: ","),
                    at: 1)
            }
            Settings.musicPlaylistCheckDebug =
                checkDebugLines.joined(separator: "\n")
            for playlist in unchecked {
                guard let tracks = results[playlist.id]?.tracks
                else {
                    // 不明（失敗・形式不明・タイムアウト）は
                    // 表示側に倒し、次回また確認する
                    nextHiddenPlaylistIDs.remove(playlist.id)
                    nextCheckedPlaylistIDs.remove(playlist.id)
                    continue
                }
                nextCheckedPlaylistIDs.insert(playlist.id)
                // 中身確認で取れた曲IDをクイックピック
                // 除外用に覚える（追加の通信はしない）
                nextOwnPlaylistTrackIDs[playlist.id] =
                    tracks.compactMap { $0.videoID }
                if tracks.isEmpty {
                    nextHiddenPlaylistIDs.insert(playlist.id)
                } else {
                    nextHiddenPlaylistIDs.remove(playlist.id)
                }
            }
        } else {
            // 判定しない場合（併用・未ログイン）も毎回記録し、
            // 前回の判定結果が今回の結果に見えないようにする
            Settings.musicPlaylistCheckDebug =
                "route=none"
                + " reason="
                + (OAuth.isLoggedIn && Auth.hasCookieAuth
                    ? "both-auth" : "no-auth")
                + " oauth=\(OAuth.isLoggedIn)"
                + " cookieAuth=\(Auth.hasCookieAuth)"
                + " hasCookies=\(Settings.hasCookies)"
                + " total=\(candidatePlaylists.count)"
                + " checked=0"
            nextHiddenPlaylistIDs = []
            nextCheckedPlaylistIDs = []
        }
        // 仕分け済み一覧と判定結果を、awaitを挟まず
        // 一括で公開する（途中の状態を描画させない）
        myPlaylists = candidatePlaylists
        hiddenPlaylistIDs = nextHiddenPlaylistIDs
        checkedPlaylistIDs = nextCheckedPlaylistIDs
        ownPlaylistTrackIDs = nextOwnPlaylistTrackIDs
        state.library.playlistContentCheckRoute = routeKey
        if fetchedNewPlaylists {
            knownLinkedPlaylistIDs = currentLinkedIDs
            // Siriが新しいプレイリスト名を認識できるよう
            // 候補一覧を取り直させる（取得結果は
            // 応答キャッシュに残っているため追加通信なし）
            SiriShortcutUpdater.refresh()
        }
        persistOwnPlaylistTrackIDs()
        if let fetchedShelves = await shelvesTask.value,
           !fetchedShelves.isEmpty || libraryShelves.isEmpty {
            libraryShelves = fetchedShelves
        }
        // いいねした曲の棚から再生した曲もキャッシュ対象にする
        if let liked = libraryShelves.first(
            where: { $0.title == "いいねした曲" }) {
            registerPlaylistTracks(
                browseID: "FEmusic_liked_videos",
                title: "いいねした曲", tracks: liked.items)
            recordOwnPlaylistTracks(
                playlistID: "FEmusic_liked_videos",
                tracks: liked.items)
            // ハート表示はローカル記録だけで決まっていた
            // ため、公式側でいいねした曲は空ハートになり、
            // 押しても取り消しではなく再いいねが送られて
            // いた。棚にある曲はいいね済みとして合わせる
            // （棚は先頭30件までなので消す方向には使わない）
            let shelfIDs = Set(liked.items.compactMap { $0.videoID })
            if !shelfIDs.isSubset(of: likedIDs) {
                likedIDs.formUnion(shelfIDs)
                UserDefaults.standard.set(Array(likedIDs),
                                          forKey: Self.likedKey)
            }
        }
    }

    /// 曲なし判定を最大4件並行で行う。1件あたり6秒、
    /// 全体で12秒を上限にし、間に合わなかった分は
    /// 結果に含めない（呼び出し側で不明＝表示側に倒す）。
    /// 仕分け待ちで一覧表示が固まらないようにするため
    private func classifyPlaylists(
        _ playlists: [PlaylistItem],
        route: PlaylistContentCheckRoute
    ) async -> [String: (tracks: [MusicItem]?, reason: String)] {
        guard !playlists.isEmpty else { return [:] }
        let api = self.api
        let deadline = Date().addingTimeInterval(12)
        var results: [String: (tracks: [MusicItem]?,
                               reason: String)] = [:]
        await withTaskGroup(
            of: (String, (tracks: [MusicItem]?,
                          reason: String)).self
        ) { group in
            var nextIndex = 0
            while nextIndex < min(4, playlists.count) {
                let playlist = playlists[nextIndex]
                nextIndex += 1
                let timeout = min(
                    6, max(0, deadline.timeIntervalSinceNow))
                group.addTask {
                    (playlist.id,
                     await Self.playlistTracksForContentCheck(
                        api: api, playlist: playlist,
                        route: route, timeout: timeout))
                }
            }
            for await (playlistID, result) in group {
                results[playlistID] = result
                guard nextIndex < playlists.count else {
                    continue
                }
                let playlist = playlists[nextIndex]
                nextIndex += 1
                let timeout = min(
                    6, max(0, deadline.timeIntervalSinceNow))
                group.addTask {
                    (playlist.id,
                     await Self.playlistTracksForContentCheck(
                        api: api, playlist: playlist,
                        route: route, timeout: timeout))
                }
            }
        }
        return results
    }

    /// 判定1件分。タイムアウトしたら取得タスクを取り消し、
    /// 不明（nil）として返す。取り消しに応じない取得が
    /// 残っても、描画側は待たずに先へ進めるよう
    /// continuationの競合で先に確定した方だけを採用する
    private static func playlistTracksForContentCheck(
        api: MusicAPI, playlist: PlaylistItem,
        route: PlaylistContentCheckRoute,
        timeout: TimeInterval
    ) async -> (tracks: [MusicItem]?, reason: String) {
        guard timeout > 0 else {
            return (nil, "unknown-timeout")
        }
        return await withCheckedContinuation {
            (continuation: CheckedContinuation<
                (tracks: [MusicItem]?, reason: String),
                Never>) in
            let gate = PlaylistContentCheckGate(continuation)
            let checkTask = Task {
                let result: (tracks: [MusicItem]?,
                             reason: String)
                _ = route
                result = await api.tracksOptional(
                    browseID: "VL\(playlist.id)")
                gate.resume(result)
            }
            Task {
                try? await Task.sleep(
                    nanoseconds: UInt64(
                        timeout * 1_000_000_000))
                checkTask.cancel()
                gate.resume((nil, "unknown-timeout"))
            }
        }
    }

    /// タイムアウト競合でcontinuationを二重に再開
    /// しないための門。先に確定した結果だけを通す
    private final class PlaylistContentCheckGate:
        @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<
            (tracks: [MusicItem]?, reason: String), Never>?

        init(_ continuation: CheckedContinuation<
            (tracks: [MusicItem]?, reason: String), Never>) {
            self.continuation = continuation
        }

        func resume(_ result: (tracks: [MusicItem]?,
                               reason: String)) {
            lock.lock()
            let continuation = self.continuation
            self.continuation = nil
            lock.unlock()
            continuation?.resume(returning: result)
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
                Capsule().fill(Color.white.opacity(0.25))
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
private struct MusicSeekBar: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    /// player.durationが取れない時の曲の長さ（秒）
    var fallbackDuration: Double = 0
    @State private var scrubbing: Double?
    /// 横ドラッグと判定してシーク中か
    @State private var dragActive = false
    /// 縦ドラッグと判定して無視中か（離すまでシークしない）
    @State private var dragIgnored = false

    init(player: PlayerController, fallbackDuration: Double = 0) {
        self.player = player
        self.fallbackDuration = fallbackDuration
        _clock = ObservedObject(wrappedValue: player.clock)
    }

    var body: some View {
        let duration = player.duration > 0
            ? player.duration : max(fallbackDuration, 0)
        let position = scrubbing
            ?? (duration > 0 ? min(clock.currentTime, duration)
                             : clock.currentTime)
        let fraction = duration > 0
            ? min(max(position / duration, 0), 1) : 0
        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = max(geo.size.width, 1)
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.25))
                        .frame(height: 4)
                    // 読み込み済み区間は薄い白
                    Capsule().fill(Color.white.opacity(0.55))
                        .frame(width: width * min(
                            max(max(clock.bufferedFraction, fraction), 0),
                            1), height: 4)
                    Capsule().fill(Color.white)
                        .frame(width: width * fraction, height: 4)
                    Circle().fill(Color.white)
                        .frame(width: scrubbing != nil ? 16 : 12,
                               height: scrubbing != nil ? 16 : 12)
                        .offset(x: min(max(width * fraction
                                           - (scrubbing != nil ? 8 : 6),
                                           0),
                                       width
                                           - (scrubbing != nil ? 16 : 12)))
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                // simultaneous: 親の下プル（閉じる）と方向で分ける。
                // 横判定ならシーク、縦判定ならプル側が動く
                .simultaneousGesture(
                    DragGesture(minimumDistance: 0)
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
                            scrubbing = min(
                                max(Double(value.location.x / width)
                                    * duration, 0),
                                duration)
                        }
                        .onEnded { value in
                            let wasActive = dragActive
                            let wasIgnored = dragIgnored
                            dragActive = false
                            dragIgnored = false
                            guard duration > 0, !wasIgnored else {
                                scrubbing = nil
                                return
                            }
                            // ドラッグ終了位置、タップなら
                            // タップ位置へシークする
                            let target = wasActive
                                ? (scrubbing ?? position)
                                : min(max(Double(value.location.x
                                                 / width) * duration,
                                          0),
                                      duration)
                            scrubbing = nil
                            player.seek(to: target)
                        }
                )
            }
            .frame(height: 28)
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

struct SyncedLyricLine: Identifiable {
    var id: Int
    var time: Double
    var text: String
}

struct MusicLyrics {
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
private struct SyncedLyricsView: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    let lines: [SyncedLyricLine]
    let footer: String?
    /// 誤差調整（秒）。正で歌詞を早める
    let offset: Double
    /// 単語同期（文字追従）。オフなら現在行全体を光らせる
    let wordSyncOn: Bool
    /// 手動スクロール直後は自動スクロールを止める（秒）
    @State private var manualScrollAt: Date?

    init(player: PlayerController, lines: [SyncedLyricLine],
         footer: String?, offset: Double, wordSyncOn: Bool) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
        self.lines = lines
        self.footer = footer
        self.offset = offset
        self.wordSyncOn = wordSyncOn
    }

    private var currentIndex: Int {
        // linesは時刻昇順。二分探索で現在行を求める
        var lo = 0
        var hi = lines.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if lines[mid].time <= clock.currentTime + offset {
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
                            if isCurrent, wordSyncOn,
                               !line.text.isEmpty {
                                KaraokeLyricLineView(
                                    player: player,
                                    text: line.text,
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
                .padding(.vertical, 24)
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
            .onAppear {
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
private struct KaraokeLyricLineView: View {
    @ObservedObject var player: PlayerController
    @ObservedObject private var clock: PlaybackClock
    let text: String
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
         start: Double, end: Double) {
        self.player = player
        _clock = ObservedObject(wrappedValue: player.clock)
        self.text = text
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

    /// 空白・句読点は短く、通常の文字は1として重み付けする
    private static func weight(of character: Character) -> Double {
        if character.isWhitespace { return 0.4 }
        if "。、！？!?.,…・「」『』（）()".contains(character) {
            return 0.4
        }
        return 1
    }

    private func attributed(at now: Double) -> AttributedString {
        guard totalWeight > 0 else { return AttributedString(text) }
        // 次行まで間奏等で長く空く行は、文字数から見た上限で
        // 歌い終わらせる（無音区間を色が這い続けないように）。
        // 上限より短い行は次行開始までの実時間で割る
        let span = max(end - start, 0.1)
        let duration = min(span, max(1.2, totalWeight * 0.4))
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

struct MusicShelf: Identifiable {
    var id: String { title }
    var title: String
    var items: [MusicItem]
}

/// WEB_REMIX文脈のInnerTube（music.youtube.com）。
/// ゲストでホーム／検索／プレイリストが取れる（VM実測2026-12-16）。
/// Cookieログイン時はSAPISIDHASH認証を付け、ホームが個人向け
/// （よく聴く曲等）になり、ライブラリのいいねした曲／
/// アルバム／登録アーティストも取れる想定（実アカウント未確認）。
/// TV用OAuthトークンはWEB_REMIX文脈と組み合わせると400に
/// なるため付けない（OAuthのみのログインではゲスト取得）。
/// 認証付きで失敗したらゲストで再試行し、無効Cookieでも
/// Music自体は使えるようにする。
struct MusicAPI {
    private static let clientVersion = "1.20241202.01.00"

    /// 診断用のエラー表記。localizedDescriptionは
    /// サーバー側文言を含み得るため、種別とコードだけ出す
    static func diagError(_ error: Error) -> String {
        if let apiError = error as? InnerTubeData.APIError {
            switch apiError {
            case .network:
                return "network"
            case .http(let code, _):
                return "http-\(code)"
            case .badResponse:
                return "bad-response"
            case .loginRequired:
                return "login-required"
            case .notificationsUnavailable:
                return "notifications-unavailable"
            }
        }
        if let urlError = error as? URLError {
            return "urlError-\(urlError.code.rawValue)"
        }
        let nsError = error as NSError
        return "\(nsError.domain):\(nsError.code)"
    }

    func homeShelves() async throws -> [MusicShelf] {
        let json = try await post("browse", body: ["browseId": "FEmusic_home"])
        var shelves: [MusicShelf] = []
        Self.walk(json) { dict in
            // カルーセル棚と通常棚（個人向けホームで混在し得る）
            let carousel = dict["musicCarouselShelfRenderer"]
                as? [String: Any]
            let plain = dict["musicShelfRenderer"]
                as? [String: Any]
            guard let shelf = carousel ?? plain else { return }
            let header = ((shelf["header"] as? [String: Any])?[
                "musicCarouselShelfBasicHeaderRenderer"]
                as? [String: Any])
            let title = Self.text(header?["title"])
                ?? Self.text(shelf["title"]) ?? ""
            var items: [MusicItem] = []
            var seen = Set<String>()
            Self.walk(shelf["contents"]) { inner in
                // 棚の中身はカード形式とリスト形式（クイック
                // ピック等）の両方がある
                let item = Self.twoRowItem(inner)
                    ?? Self.listItem(inner)
                if let item, !seen.contains(item.id) {
                    seen.insert(item.id)
                    items.append(item)
                }
            }
            if !title.isEmpty, !items.isEmpty {
                shelves.append(MusicShelf(title: title, items: items))
            }
        }
        return shelves
    }

    func search(_ query: String) async throws -> [MusicItem] {
        let json = try await post("search", body: ["query": query])
        var items: [MusicItem] = []
        var seen = Set<String>()
        Self.walk(json) { dict in
            if let item = Self.listItem(dict), !seen.contains(item.id) {
                seen.insert(item.id)
                items.append(item)
            }
        }
        // 曲（videoIDあり）を先に、アルバム／プレイリストを後ろに
        return items.sorted {
            ($0.videoID == nil ? 1 : 0) < ($1.videoID == nil ? 1 : 0)
        }
    }

    /// 検索候補。music/get_search_suggestions（WEB_REMIX、
    /// ゲスト取得可をVM実測2026-12-17）からテキスト候補と
    /// 曲／アーティスト項目を取る。失敗時は両方空
    func suggestions(_ query: String)
        async -> (terms: [String], items: [MusicItem]) {
        guard let json = try? await post(
            "music/get_search_suggestions", body: ["input": query])
        else { return ([], []) }
        var terms: [String] = []
        var items: [MusicItem] = []
        var seenTerms = Set<String>()
        var seenItems = Set<String>()
        Self.walk(json["contents"]) { dict in
            if let renderer = dict["searchSuggestionRenderer"]
                as? [String: Any] {
                let endpoint = (renderer["navigationEndpoint"]
                    as? [String: Any])?["searchEndpoint"]
                    as? [String: Any]
                if let term = endpoint?["query"] as? String,
                   !term.isEmpty, !seenTerms.contains(term) {
                    seenTerms.insert(term)
                    terms.append(term)
                }
            }
            if let item = Self.listItem(dict),
               !seenItems.contains(item.id) {
                seenItems.insert(item.id)
                items.append(item)
            }
        }
        return (terms, items)
    }

    /// 歌詞取得。提供元と取得順・有効/無効は設定
    /// （設定→歌詞）に従う（既定は動画ID一致→単語同期→
    /// 行同期→YouTube字幕→公式→Genius）。上から4件ずつ
    /// 並行に問い合わせ、同期歌詞があればその中で最上位の
    /// ものを採用する。プレーンしか無ければ候補として
    /// 保持し、後の提供元で同期が見つかればそちらを優先
    /// する（プレーン同士は最上位を採用）。
    /// unavailableは試して取得できなかった提供元（手動選択
    /// シートで押せなくする）。成功して下位を試していない
    /// 提供元は含めない
    func lyrics(track: VideoItem, duration: Double,
                captionTracks: [InnerTube.CaptionTrackInfo] = [])
        async -> (lyrics: MusicLyrics?,
                  unavailable: Set<LyricsProvider>) {
        let providers = Settings.enabledLyricsProviders
        guard !providers.isEmpty else { return (nil, []) }
        let candidates = Self.titleArtistCandidates(track: track)
        guard let primary = candidates.first else {
            // 曲名・アーティストが引けない時は、検索不要な
            // 字幕と公式だけを設定順に試す。検索が要る提供元は
            // この曲では取得できないためunavailableに入れる
            var unavailable = Set(providers.filter {
                $0 != .youtubeCaptions && $0 != .official
            })
            for provider in providers
            where provider == .youtubeCaptions
                || provider == .official {
                if let hit = await lyricsResult(
                    provider: provider, query: nil, track: track,
                    duration: duration,
                    captionTracks: captionTracks) {
                    return (hit, unavailable)
                }
                unavailable.insert(provider)
            }
            return (nil, unavailable)
        }
        let query = LyricsQuery(title: primary.0,
                                artist: primary.1,
                                duration: duration,
                                videoID: track.id)
        var plainCandidate: MusicLyrics?
        var unavailable: Set<LyricsProvider> = []
        var index = 0
        while index < providers.count {
            let batch = Array(providers[index..<min(index + 4,
                                                     providers.count)])
            index += batch.count
            let outcome = await raceLyrics(batch.map { provider in
                { await self.lyricsResult(
                    provider: provider, query: query, track: track,
                    duration: duration,
                    captionTracks: captionTracks) }
            })
            unavailable.formUnion(
                outcome.failed.map { batch[$0] })
            if plainCandidate == nil {
                plainCandidate = outcome.plain
            }
            if let hit = outcome.synced {
                return (hit, unavailable)
            }
        }
        return (plainCandidate, unavailable)
    }

    /// 提供元を1件だけ指定して取得する（再生画面上部の
    /// 提供元名を押して手動で変えた時）。設定でOFFの
    /// 提供元でも、手動指定なら取得する
    func lyrics(provider: LyricsProvider, track: VideoItem,
                duration: Double,
                captionTracks: [InnerTube.CaptionTrackInfo] = [])
        async -> MusicLyrics? {
        let query = Self.titleArtistCandidates(track: track).first
            .map { LyricsQuery(title: $0.0, artist: $0.1,
                               duration: duration,
                               videoID: track.id) }
        return await lyricsResult(
            provider: provider, query: query, track: track,
            duration: duration, captionTracks: captionTracks)
    }

    /// 提供元1件分の取得。query が nil の時は検索が要る
    /// 提供元は取得しない。取得できた場合は提供元名を
    /// 付けて返す（再生画面上部に表示するため）
    private func lyricsResult(
        provider: LyricsProvider, query: LyricsQuery?,
        track: VideoItem, duration: Double,
        captionTracks: [InnerTube.CaptionTrackInfo]
    ) async -> MusicLyrics? {
        var result = await lyricsResultInner(
            provider: provider, query: query, track: track,
            duration: duration, captionTracks: captionTracks)
        result?.providerName = provider.shortName
        result?.provider = provider
        return result
    }

    private func lyricsResultInner(
        provider: LyricsProvider, query: LyricsQuery?,
        track: VideoItem, duration: Double,
        captionTracks: [InnerTube.CaptionTrackInfo]
    ) async -> MusicLyrics? {
        switch provider {
        case .youtubeCaptions:
            guard !captionTracks.isEmpty else { return nil }
            return await captionLyrics(tracks: captionTracks)
        case .official:
            return await officialLyrics(videoID: track.id)
        case .lrclib:
            guard query != nil else { return nil }
            return await syncedLyrics(track: track,
                                      duration: duration)
        case .unison:
            guard let query else { return nil }
            return await unisonLyrics(query)
        case .simpMusic:
            guard let query else { return nil }
            return await simpMusicLyrics(query)
        case .lrcRed:
            guard let query else { return nil }
            return await lrcRedLyrics(query)
        case .biniLyrics:
            guard let query else { return nil }
            return await biniLyrics(query)
        case .betterLyrics:
            guard let query else { return nil }
            return await betterLyrics(query)
        case .lyricsPlus:
            guard let query else { return nil }
            return await lyricsPlusLyrics(query)
        case .paxSenix:
            guard let query else { return nil }
            return await paxSenixLyrics(query)
        case .musixmatch:
            guard let query else { return nil }
            return await musixmatchLyrics(query)
        case .kuGou:
            guard let query else { return nil }
            return await kuGouLyrics(query)
        case .megalobiz:
            guard let query else { return nil }
            return await megalobizLyrics(query)
        case .genius:
            guard let query else { return nil }
            return await geniusLyrics(query)
        }
    }

    /// LRCLIB（lrclib.net）の同期歌詞。曲名＋アーティスト名で
    /// 検索し、長さが近い候補のsyncedLyrics（LRC形式）を採用。
    /// 同期が無い候補しか無ければプレーン歌詞を返す
    /// （呼び出し側で公式を優先する）
    private func syncedLyrics(track: VideoItem,
                              duration: Double) async -> MusicLyrics? {
        let candidates = Self.titleArtistCandidates(track: track)
        var plain: MusicLyrics?
        for (title, artist) in candidates {
            guard let results = await lrclibSearch(title: title,
                                                   artist: artist)
            else { continue }
            let ranked = results.sorted { a, b in
                Self.lrclibScore(a, title: title, artist: artist,
                                 duration: duration)
                    > Self.lrclibScore(b, title: title, artist: artist,
                                       duration: duration)
            }
            for result in ranked {
                // 曲名・アーティストが合わない候補は同名の別曲
                // として除く（検索はあいまいで、同名曲の歌詞を
                // 掴むと同期が激しくずれる）
                guard Self.lrclibMatches(result, title: title,
                                         artist: artist)
                else { continue }
                // 長さが数秒以上違う候補は別バージョン（MVの
                // イントロ付き等）として除く。以前は15秒まで
                // 許していたため、ずれた版を掴んでいた
                if duration > 0,
                   let length = result["duration"] as? Double,
                   abs(length - duration) > 4 {
                    continue
                }
                if result["instrumental"] as? Bool == true {
                    continue
                }
                if let synced = result["syncedLyrics"] as? String,
                   !synced.isEmpty {
                    let lines = Self.parseLRC(synced)
                    if lines.count >= 3 {
                        return MusicLyrics(
                            text: lines.map(\.text)
                                .joined(separator: "\n"),
                            footer: L("同期歌詞: LRCLIB"),
                            lines: lines)
                    }
                }
                if plain == nil,
                   let text = result["plainLyrics"] as? String,
                   !text.isEmpty {
                    plain = MusicLyrics(text: text,
                                        footer: L("歌詞: LRCLIB"))
                }
            }
            if plain != nil { break }
        }
        return plain
    }

    private func lrclibSearch(title: String,
                              artist: String) async -> [[String: Any]]? {
        // raceで確定して取り消された後は検索を出さない
        guard !Task.isCancelled else { return nil }
        var components = URLComponents(
            string: "https://lrclib.net/api/search")
        var query = [URLQueryItem(name: "track_name", value: title)]
        if !artist.isEmpty {
            query.append(URLQueryItem(name: "artist_name",
                                      value: artist))
        }
        components?.queryItems = query
        guard let url = components?.url else { return nil }
        var request = AppNetwork.request(url: url)
        request.timeoutInterval = 12
        request.setValue("YTLite/0.4.0 (https://github.com/386612/yt-lite)",
                         forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await AppNetwork.session
                .data(for: request)
            guard let http = response as? HTTPURLResponse else {
                Diag.record(Diag.lyrics,
                    "LRCLIB 応答不正")
                return nil
            }
            guard http.statusCode == 200 else {
                Diag.record(Diag.lyrics,
                    "LRCLIB HTTP \(http.statusCode)")
                return nil
            }
            guard let json = (try? JSONSerialization
                    .jsonObject(with: data))
                    as? [[String: Any]] else {
                Diag.record(Diag.lyrics,
                    "LRCLIB 解析失敗 bytes=\(data.count)")
                return nil
            }
            return json
        } catch {
            let nsError = error as NSError
            if nsError.code != NSURLErrorCancelled {
                Diag.record(Diag.lyrics,
                    "LRCLIB 通信失敗 \(nsError.domain)"
                        + " \(nsError.code)")
            }
            return nil
        }
    }

    /// 候補の採点。同期歌詞あり・曲名/アーティスト一致・
    /// 長さの近さを優先する
    private static func lrclibScore(_ result: [String: Any],
                                    title: String, artist: String,
                                    duration: Double) -> Double {
        var score = 0.0
        if let synced = result["syncedLyrics"] as? String,
           !synced.isEmpty {
            score += 100
        }
        let name = normalize(result["trackName"] as? String ?? "")
        if name == normalize(title) { score += 30 }
        else if name.contains(normalize(title))
                    || normalize(title).contains(name) { score += 10 }
        let resultArtist = normalize(result["artistName"] as? String ?? "")
        if !artist.isEmpty {
            if resultArtist == normalize(artist) { score += 30 }
            else if resultArtist.contains(normalize(artist))
                        || normalize(artist).contains(resultArtist) {
                score += 10
            }
        }
        if duration > 0, let length = result["duration"] as? Double {
            let diff = abs(length - duration)
            // 長さの近さを最優先する（数秒の差でも別版の疑い）
            score += max(0, 60 - diff * 10)
            if diff > 4 { score -= 60 }
        }
        if result["instrumental"] as? Bool == true { score -= 200 }
        return score
    }

    /// LRCLIB候補が探している曲そのものか。曲名が一致し、
    /// アーティストが分かる場合はそちらも一致するものだけ通す。
    /// featuring表記等の揺れは包含で許す
    private static func lrclibMatches(_ result: [String: Any],
                                      title: String,
                                      artist: String) -> Bool {
        func matches(_ a: String, _ b: String) -> Bool {
            let x = normalize(a)
            let y = normalize(b)
            guard !x.isEmpty, !y.isEmpty else { return false }
            if x == y { return true }
            // 短すぎる包含は誤判定するので長さの下限を置く
            let shorter = min(x.count, y.count)
            return shorter >= 3 && (x.contains(y) || y.contains(x))
        }
        guard matches(result["trackName"] as? String ?? "", title)
        else { return false }
        if artist.isEmpty { return true }
        let resultArtist = result["artistName"] as? String ?? ""
        if matches(resultArtist, artist) { return true }
        // 「A、B」「A & B」等の複数アーティスト表記は
        // どれか1つ合えば通す
        let parts = artist.components(
            separatedBy: CharacterSet(charactersIn: "、,&／/"))
        return parts.contains {
            matches(resultArtist,
                    $0.trimmingCharacters(in: .whitespaces))
        }
    }

    static func normalize(_ text: String) -> String {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics
                .union(CharacterSet(charactersIn: "ぁ-んァ-ヶ一-龠々ー"))
                .inverted)
            .joined()
    }

    /// 曲名・アーティスト名の候補を作る。タイトルは
    /// 「アーティスト - 曲名」形式や括弧付き注記を落とし、
    /// チャンネル名（subtitle）は「•」以降と「- Topic」を落とす
    private static func titleArtistCandidates(
        track: VideoItem) -> [(String, String)] {
        // subtitleは「曲 • アーティスト」「アーティスト •
        // アルバム • 2018年」「アーティスト • 521万回視聴 •
        // 4:44」等の形式。先頭をそのままアーティストにすると
        // 「曲」をアーティストとして検索し、結果ゼロ→曲名だけ
        // 検索で同名の別曲を掴んで同期が激しくずれていた。
        // 種別ラベル・再生回数・年・長さの要素を落として
        // 最初に残ったものをアーティストとする
        let typeLabels: Set<String> = [
            "曲", "動画", "アルバム", "シングル", "ep",
            "プレイリスト", "アーティスト", "ポッドキャスト",
            "song", "video", "album", "single", "playlist",
            "artist", "podcast",
        ]
        var artist = ""
        for component in track.channelTitle
            .components(separatedBy: "•") {
            let part = component
                .trimmingCharacters(in: .whitespaces)
            if part.isEmpty { continue }
            if typeLabels.contains(part.lowercased()) { continue }
            if part.contains("回視聴") || part.contains("再生回数")
                || part.contains("月間視聴者数") { continue }
            // 年（2018年）と長さ（4:44）はアーティストではない
            let digits = part.filter { $0.isNumber }
            if part.hasSuffix("年"), digits.count == 4 { continue }
            if part.contains(":"),
               part.allSatisfy({ $0.isNumber || $0 == ":" }) {
                continue
            }
            artist = part
            break
        }
        if artist.hasSuffix("- Topic") {
            artist = String(artist.dropLast(8))
                .trimmingCharacters(in: .whitespaces)
        }
        let title = cleanTitle(track.title)
        var candidates: [(String, String)] = []
        // 「アーティスト - 曲名」形式
        for separator in [" - ", " – ", " — "] {
            if let range = title.range(of: separator) {
                let head = String(title[..<range.lowerBound])
                    .trimmingCharacters(in: .whitespaces)
                let tail = String(title[range.upperBound...])
                    .trimmingCharacters(in: .whitespaces)
                if !head.isEmpty, !tail.isEmpty {
                    candidates.append((tail, head))
                    candidates.append((head, tail))
                }
                break
            }
        }
        candidates.append((title, artist))
        // アーティストが分かる時は曲名だけの検索をしない。
        // 同名の別曲の歌詞を掴む原因になるためで、見つから
        // なければ公式歌詞へフォールバックする方がまし
        // 重複を除く
        var seen = Set<String>()
        return candidates.filter {
            seen.insert($0.0 + "\u{1}" + $0.1).inserted
        }
    }

    private static func cleanTitle(_ title: String) -> String {
        var result = title
        // 括弧内の注記（Official Video等）を落とす
        for (open, close) in [("(", ")"), ("[", "]"),
                              ("【", "】"), ("（", "）")] {
            while let start = result.range(of: open),
                  let end = result.range(
                    of: close,
                    range: start.upperBound..<result.endIndex) {
                let inner = result[start.upperBound..<end.lowerBound]
                    .lowercased()
                let keywords = ["official", "video", "audio", "mv",
                                "lyric", "歌詞", "字幕", "hd", "4k",
                                "full", "ver.", "version", "remaster",
                                "visualizer", "topic"]
                if keywords.contains(where: { inner.contains($0) }) {
                    result.removeSubrange(start.lowerBound..<end.upperBound)
                } else {
                    break
                }
            }
        }
        return result.trimmingCharacters(in: .whitespaces)
    }

    /// LRC形式（[mm:ss.xx] 本文）をパースする。
    /// 1行に複数タイムスタンプがある形式にも対応
    static func parseLRC(_ text: String) -> [SyncedLyricLine] {
        var entries: [(Double, String)] = []
        // [offset:+500]（ミリ秒、正で歌詞を早める）の全体ずらし
        var offset = 0.0
        for rawLine in text.components(separatedBy: "\n") {
            var rest = Substring(rawLine)
            var times: [Double] = []
            while rest.hasPrefix("["),
                  let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if tag.hasPrefix("offset:"),
                   let ms = Double(tag.dropFirst(7)
                       .trimmingCharacters(in: .whitespaces)) {
                    offset = ms / 1000
                    rest = rest[rest.index(after: close)...]
                    continue
                }
                let parts = tag.split(separator: ":")
                guard parts.count == 2,
                      let minutes = Double(parts[0]),
                      let seconds = Double(parts[1]) else { break }
                times.append(minutes * 60 + seconds)
                rest = rest[rest.index(after: close)...]
            }
            guard !times.isEmpty else { continue }
            // 拡張LRCの単語時刻タグ<mm:ss.xx>は表示から除く
            var body = String(rest)
            while let open = body.firstIndex(of: "<"),
                  let close = body.firstIndex(of: ">"),
                  open < close {
                body.removeSubrange(open...close)
            }
            body = body.trimmingCharacters(in: .whitespaces)
            for time in times {
                entries.append((time, body))
            }
        }
        entries.sort { $0.0 < $1.0 }
        return entries.enumerated().map { index, entry in
            SyncedLyricLine(id: index,
                            time: max(entry.0 - offset, 0),
                            text: entry.1)
        }
    }

    /// 公式歌詞。next応答の歌詞タブ（browseIdがMPLYt…）を
    /// browseするとmusicDescriptionShelfRendererに本文と
    /// 提供元（Musixmatch等）が入る（ゲスト取得可、2026-12-17
    /// VM実測）。同期歌詞ではなくプレーンテキストのみ。
    /// 歌詞が無い曲はnil
    private func officialLyrics(videoID: String) async -> MusicLyrics? {

        guard let next = try? await post(
            "next", body: ["videoId": videoID, "isAudioOnly": true])
        else { return nil }
        var browseID: String?
        Self.walk(next) { dict in
            if browseID == nil,
               let id = dict["browseId"] as? String,
               id.hasPrefix("MPLYt") {
                browseID = id
            }
        }
        guard let browseID,
              let json = try? await post(
                "browse", body: ["browseId": browseID])
        else { return nil }
        var result: MusicLyrics?
        Self.walk(json) { dict in
            guard result == nil,
                  let shelf = dict["musicDescriptionShelfRenderer"]
                      as? [String: Any],
                  let body = Self.text(shelf["description"])
            else { return }
            result = MusicLyrics(text: body,
                                 footer: Self.text(shelf["footer"]))
        }
        return result
    }

    func tracks(browseID: String) async -> [MusicItem] {
        let isLiked = browseID == "FEmusic_liked_videos"
        // いいねした曲はCookieが無いとWEB_REMIXゲストでは
        // 空になるため、デバイスコード時はTV文脈で試す
        // （詳細一覧・ショートカット再生も同じ経路）
        if isLiked, !Auth.hasCookieAuth, OAuth.isLoggedIn {
            let items = await tvLikedItems()
            Settings.musicTracksDebug =
                "route=TV liked=true items=\(items.count)"
            return items
        }
        // プレイリスト詳細も曲なし判定と同じWEB_REMIX
        // 経路で統一する。Music形式だけを拾うため通常動画
        // は出ない。Cookie認証が付かない場合（デバイス
        // コードのみ等）はゲスト取得になり、非公開
        // プレイリストは空に見える可能性がある
        let json: [String: Any]
        do {
            json = try await post(
                "browse", body: ["browseId": browseID])
        } catch {
            // 初回取得失敗も毎回記録し、古い成功が今回の
            // 結果に見えないようにする（IDは含めない）
            Settings.musicTracksDebug =
                "route=WEB_REMIX stage=first-fetch"
                + " liked=\(isLiked)"
                + " cookieAuth=\(Auth.hasCookieAuth)"
                + " error=\(Self.diagError(error))"
            if isLiked {
                Settings.musicLikedDebug =
                    "route=WEB_REMIX stage=tracks"
                    + " cookieAuth=\(Auth.hasCookieAuth)"
                    + " items=0"
                    + " error=\(Self.diagError(error))"
            }
            return []
        }
        // 初回ページ分だけだと長いプレイリストが途中で
        // 切れるため、continuationを辿って全件取る
        let followed = await followTrackContinuation(
            firstJSON: json,
            extract: { Self.trackItems(in: $0) }
        ) { token in
            try? await self.post(
                "browse", body: ["continuation": token])
        }
        Settings.musicTracksDebug =
            "route=WEB_REMIX pages=\(followed.pages)"
            + " items=\(followed.items.count)"
            + " exhausted=\(followed.exhausted)"
            + " liked=\(isLiked)"
            + " cookieAuth=\(Auth.hasCookieAuth)"
        if isLiked {
            // Cookie経路（ゲスト含む）のいいねした曲も
            // 毎回記録する。TV経路の古い値が残らないように
            Settings.musicLikedDebug =
                "route=WEB_REMIX stage=tracks"
                + " cookieAuth=\(Auth.hasCookieAuth)"
                + " items=\(followed.items.count)"
                + " pages=\(followed.pages)"
                + " exhausted=\(followed.exhausted)"
        }
        return followed.items
    }

    /// デバイスコードログイン時の「いいねした曲」取得。
    /// TVHTML5＋Bearerでプレイリスト形式（VLLM）を先に叩き、
    /// 本体リスト（playlistVideoListRenderer）の中だけを
    /// 拾う。応答全体を走査すると、おすすめ等の別棚や
    /// 別棚のcontinuation先まで混ざるため、抽出も続き
    /// トークンも本体コンテナ内に限定する。VLLMで本体が
    /// 特定できない場合だけMusic用browseId
    /// （FEmusic_liked_videos）へ落とし、そちらも本体棚
    /// だけを見る。失敗は無言で空にし、結果だけ診断
    /// （設定→診断）に残す
    private func tvLikedItems() async -> [MusicItem] {
        guard OAuth.isLoggedIn, !Auth.hasCookieAuth else {
            // 対象外（Cookie経路が担当／未ログイン）も毎回
            // 記録し、前回のTV結果が残らないようにする
            Settings.musicLikedDebug =
                "route=TV skipped reason="
                + (Auth.hasCookieAuth
                    ? "cookie-route" : "no-oauth")
                + " oauth=\(OAuth.isLoggedIn)"
                + " cookieAuth=\(Auth.hasCookieAuth)"
            return []
        }
        var lines: [String] = []
        for browseID in ["VLLM", "FEmusic_liked_videos"] {
            do {
                let json = try await InnerTubeData()
                    .tvBrowse(browseID: browseID)
                let firstPage = Self.tvLikedPage(in: json)
                // renderer集計は0件の切り分け用だけに出す
                let renderers = ITParse.rendererCounts(in: json)
                    .prefix(5)
                    .map { "\($0.key):\($0.value)" }
                    .joined(separator: ",")
                if !firstPage.items.isEmpty {
                    // 詳細・シャッフル・ショートカット再生が
                    // 初回ページ分だけにならないよう続きも取る。
                    // 続きトークンも本体コンテナ内のものだけ
                    // 使い、別棚の続きを辿らない
                    let followed = await followTrackContinuation(
                        firstJSON: json,
                        extract: {
                            Self.tvLikedPage(in: $0).items
                        },
                        continuation: {
                            Self.tvLikedPage(in: $0).continuation
                        }
                    ) { token in
                        try? await InnerTubeData().tvBrowse(
                            browseID: browseID,
                            continuation: token)
                    }
                    lines.append(
                        "\(browseID): items=\(followed.items.count)"
                        + " first=\(firstPage.items.count)"
                        + " scope=\(firstPage.scope)"
                        + " pages=\(followed.pages)"
                        + " exhausted=\(followed.exhausted)")
                    Settings.musicLikedDebug =
                        lines.joined(separator: "\n")
                    return followed.items
                }
                lines.append(
                    "\(browseID): items=0"
                    + " scope=\(firstPage.scope)"
                    + " contents=\(firstPage.contentsCount)"
                    + " renderers=[\(renderers)]")
                if firstPage.found,
                   firstPage.contentsCount == 0 {
                    // 本体リスト自体が空なら本当に0件。
                    // 別経路のおすすめ等で埋めない
                    Settings.musicLikedDebug =
                        lines.joined(separator: "\n")
                    return []
                }
            } catch {
                lines.append(
                    "\(browseID): error="
                    + "\(Self.diagError(error))")
            }
        }
        Settings.musicLikedDebug = lines.joined(separator: "\n")
        return []
    }

    /// TV文脈「いいねした曲」1ページ分の抽出結果。
    /// foundは本体コンテナを特定できたか、contentsCountは
    /// その直下要素数（0件と抽出失敗の区別に使う）
    private struct TVLikedPage {
        var items: [MusicItem] = []
        var continuation: String?
        var scope = "none"
        var contentsCount = 0
        var found = false
    }

    /// TV文脈応答から「いいねした曲」本体だけを拾う。
    /// 応答全体の動画走査はしない（おすすめ等の別棚が
    /// 混ざるため）。本体は次の順で特定する:
    /// ①playlistVideoListRenderer／同Continuation
    /// ②continuation応答のappend先／continuationContents
    /// ③musicPlaylistShelfRenderer
    /// ④TV棚（shelfRenderer）のうち、いいね棚らしいもの
    /// ⑤Music形式の本体棚
    /// TV形式の曲はtileRendererで返るため、Music形式
    /// だけに絞ると全部消える。本体コンテナ直下のtileは
    /// 動画として拾う
    private static func tvLikedPage(
        in json: [String: Any]) -> TVLikedPage {
        for key in ["playlistVideoListRenderer",
                    "playlistVideoListContinuation"] {
            if let container = findRenderer(key, in: json) {
                let contents =
                    container["contents"] as? [Any] ?? []
                return TVLikedPage(
                    items: tvScopedTrackItems(contents),
                    continuation: tvScopedContinuation(
                        container: container,
                        contents: contents),
                    scope: key,
                    contentsCount: contents.count,
                    found: true)
            }
        }
        if let action = findRenderer(
            "appendContinuationItemsAction", in: json),
           let contents =
               action["continuationItems"] as? [Any] {
            return TVLikedPage(
                items: tvScopedTrackItems(contents),
                continuation: tvScopedContinuation(
                    container: action, contents: contents),
                scope: "appendContinuationItemsAction",
                contentsCount: contents.count,
                found: true)
        }
        if let continuationContents = findRenderer(
            "continuationContents", in: json) {
            let preferred = [
                "playlistVideoListContinuation",
                "sectionListContinuation",
                "musicPlaylistShelfContinuation",
                "shelfContinuation",
            ]
            let keys = preferred.filter {
                continuationContents[$0] != nil
            } + continuationContents.keys.sorted().filter {
                !preferred.contains($0)
            }
            for key in keys {
                guard let container =
                        continuationContents[key]
                            as? [String: Any],
                      let contents =
                        (container["contents"] as? [Any])
                            ?? (container["items"] as? [Any])
                else { continue }
                return TVLikedPage(
                    items: tvScopedTrackItems(contents),
                    continuation: tvScopedContinuation(
                        container: container,
                        contents: contents),
                    scope: key,
                    contentsCount: contents.count,
                    found: true)
            }
        }
        if let shelf = findRenderer(
            "musicPlaylistShelfRenderer", in: json),
           let contents = shelf["contents"] as? [Any] {
            return TVLikedPage(
                items: tvScopedTrackItems(contents),
                continuation: tvScopedContinuation(
                    container: shelf, contents: contents),
                scope: "musicPlaylistShelfRenderer",
                contentsCount: contents.count,
                found: true)
        }
        if let shelfPage = tvShelfLikedPage(in: json) {
            return shelfPage
        }
        if let contents = mainShelfContents(in: json) {
            return TVLikedPage(
                items: tvScopedTrackItems(contents),
                continuation: tvScopedContinuation(
                    container: [:], contents: contents),
                scope: "musicShelf",
                contentsCount: contents.count,
                found: true)
        }
        return TVLikedPage()
    }

    /// 本体コンテナ直下の要素だけから曲を拾う。要素が
    /// ラッパー形式でも、その要素内の先頭1件だけを取る
    /// （棚ごと入った要素から別棚分まで広げない）
    private static func tvScopedTrackItems(
        _ contents: [Any]) -> [MusicItem] {
        var items: [MusicItem] = []
        var seen = Set<String>()
        for element in contents {
            guard let dict = element as? [String: Any]
            else { continue }
            var item = listItem(dict) ?? twoRowItem(dict)
            if item?.videoID == nil {
                item = nil
            }
            if item == nil,
               let video = ITParse.videos(in: dict).first {
                item = MusicItem(
                    id: video.id, title: video.title,
                    subtitle: video.channelTitle,
                    thumbnailURL: video.thumbnailURL,
                    videoID: video.id, browseID: nil,
                    durationText: video.durationText,
                    playlistSetVideoID:
                        video.playlistSetVideoID)
            }
            if item == nil {
                item = tvTileItem(in: dict)
            }
            guard let item, item.videoID != nil,
                  seen.insert(item.id).inserted
            else { continue }
            items.append(item)
        }
        return items
    }

    /// tileRendererから曲を拾う受け皿。contentIdが動画ID
    /// 形式でない応答でも、タイトル等のwatchEndpointから
    /// 動画IDを取る（本体直下のtileだけが対象）
    private static func tvTileItem(
        in dict: [String: Any]) -> MusicItem? {
        guard let tile = findRenderer(
            "tileRenderer", in: dict) else { return nil }
        let contentType =
            tile["contentType"] as? String ?? ""
        guard contentType.isEmpty
                || contentType.contains("VIDEO")
        else { return nil }
        var videoID = tile["contentId"] as? String
        if videoID?.count != 11 {
            videoID = nil
            walk(tile) { inner in
                guard videoID == nil,
                      let watch = inner["watchEndpoint"]
                          as? [String: Any],
                      let id = watch["videoId"] as? String,
                      id.count == 11 else { return }
                videoID = id
            }
        }
        guard let videoID else { return nil }
        var metadata: [String: Any]?
        if let outer = tile["metadata"] as? [String: Any] {
            metadata = outer["tileMetadataRenderer"]
                as? [String: Any]
        }
        let title = text(metadata?["title"])
            ?? text(tile["title"]) ?? ""
        guard !title.isEmpty else { return nil }
        var subtitle = ""
        if let lines = metadata?["lines"] as? [Any],
           let first = lines.first as? [String: Any],
           let line = first["lineRenderer"]
               as? [String: Any],
           let lineItems = line["items"] as? [Any] {
            for lineItem in lineItems {
                guard let itemDict =
                        lineItem as? [String: Any],
                      let renderer =
                        itemDict["lineItemRenderer"]
                            as? [String: Any],
                      let value = text(renderer["text"])
                else { continue }
                subtitle = value
                break
            }
        }
        var header: [String: Any] = [:]
        if let outer = tile["header"] as? [String: Any] {
            header = outer["tileHeaderRenderer"]
                as? [String: Any] ?? outer
        }
        var duration: String?
        walk(header) { inner in
            guard duration == nil,
                  let overlay =
                    inner["thumbnailOverlayTimeStatusRenderer"]
                        as? [String: Any]
            else { return }
            duration = text(overlay["text"])
        }
        return MusicItem(
            id: videoID, title: title, subtitle: subtitle,
            thumbnailURL: thumbnailURL(in: header),
            videoID: videoID, browseID: nil,
            durationText: duration,
            playlistSetVideoID: setVideoID(in: tile))
    }

    /// 本体コンテナ／その直下要素にあるcontinuation
    /// トークンだけを拾う。応答全体から最後／最初の
    /// トークンを拾うと別棚の続きを辿ってしまう
    private static func tvScopedContinuation(
        container: [String: Any],
        contents: [Any]) -> String? {
        func token(in dict: [String: Any]) -> String? {
            if let item = dict["continuationItemRenderer"]
                    as? [String: Any],
               let endpoint = item["continuationEndpoint"]
                    as? [String: Any],
               let command = endpoint["continuationCommand"]
                    as? [String: Any],
               let token = command["token"] as? String,
               !token.isEmpty {
                return token
            }
            for key in ["nextContinuationData",
                        "reloadContinuationData"] {
                if let data = dict[key] as? [String: Any],
                   let token = data["continuation"]
                       as? String,
                   !token.isEmpty {
                    return token
                }
            }
            if let command = dict["continuationCommand"]
                    as? [String: Any],
               let token = command["token"] as? String,
               !token.isEmpty {
                return token
            }
            return nil
        }
        if let continuations =
                container["continuations"] as? [Any] {
            for entry in continuations {
                if let dict = entry as? [String: Any],
                   let token = token(in: dict) {
                    return token
                }
            }
        }
        if let token = token(in: container) {
            return token
        }
        for element in contents {
            if let dict = element as? [String: Any],
               let token = token(in: dict) {
                return token
            }
        }
        return nil
    }

    /// TV棚（sectionList内のshelfRenderer）から、いいね
    /// した曲の本体棚だけを選ぶ。見出し・遷移先が
    /// いいね棚らしい棚を優先し、無ければ曲が取れる
    /// 最初の棚を使う。おすすめ等の後続棚は拾わない
    private static func tvShelfLikedPage(
        in json: [String: Any]) -> TVLikedPage? {
        guard let sections = sectionListContents(in: json)
        else { return nil }
        var best: (score: Int, page: TVLikedPage)?
        var candidateCount = 0
        for section in sections {
            guard let sectionDict =
                    section as? [String: Any],
                  let shelf = sectionDict["shelfRenderer"]
                      as? [String: Any]
            else { continue }
            let content =
                shelf["content"] as? [String: Any] ?? [:]
            var list: [String: Any]?
            var contents: [Any]?
            for key in ["verticalListRenderer",
                        "gridRenderer",
                        "horizontalListRenderer",
                        "listRenderer"] {
                guard let candidate =
                        content[key] as? [String: Any],
                      let items =
                        (candidate["items"] as? [Any])
                            ?? (candidate["contents"]
                                as? [Any])
                else { continue }
                list = candidate
                contents = items
                break
            }
            if contents == nil,
               let direct = shelf["contents"] as? [Any] {
                contents = direct
                list = shelf
            }
            guard let contents else { continue }
            candidateCount += 1
            let items = tvScopedTrackItems(contents)
            var score = items.isEmpty ? 0 : 10
            let headerText = tvShelfHeaderText(shelf)
                .lowercased()
            if ["いいね", "高評価", "liked"]
                .contains(where: {
                    headerText.contains($0)
                }) {
                score += 100
            }
            if tvShelfEndpointIsLiked(shelf) {
                score += 100
            }
            let page = TVLikedPage(
                items: items,
                continuation: tvScopedContinuation(
                    container: list ?? shelf,
                    contents: contents)
                    ?? tvScopedContinuation(
                        container: shelf, contents: []),
                scope: "shelfRenderer",
                contentsCount: contents.count,
                found: true)
            if let current = best {
                if score > current.score {
                    best = (score, page)
                }
            } else {
                best = (score, page)
            }
        }
        guard let best else { return nil }
        // 曲が取れず、いいね棚とも特定できない棚が
        // 複数ある場合は本体と断定しない（別棚を
        // 本体として空／混入させない）
        if best.page.items.isEmpty, best.score < 100,
           candidateCount > 1 {
            return nil
        }
        return best.page
    }

    private static func tvShelfHeaderText(
        _ shelf: [String: Any]) -> String {
        var parts: [String] = []
        for key in ["headerRenderer", "header", "title"] {
            walk(shelf[key]) { dict in
                if let value = text(dict["title"])
                    ?? text(dict["text"])
                    ?? text(dict["simpleText"]) {
                    parts.append(value)
                }
            }
        }
        return parts.joined(separator: " ")
    }

    private static func tvShelfEndpointIsLiked(
        _ shelf: [String: Any]) -> Bool {
        for key in ["endpoint", "navigationEndpoint",
                    "headerRenderer", "header"] {
            var found = false
            walk(shelf[key]) { dict in
                guard let browse = dict["browseEndpoint"]
                        as? [String: Any],
                      let id = browse["browseId"]
                          as? String,
                      id == "VLLM"
                        || id == "FEmusic_liked_videos"
                else { return }
                found = true
            }
            if found { return true }
        }
        return false
    }

    /// 指定キーのrenderer辞書を、既知の本体経路を優先
    /// して決定的に探す（辞書の走査順に依存しない）
    private static func findRenderer(
        _ key: String, in node: Any?) -> [String: Any]? {
        if let dict = node as? [String: Any] {
            if let found = dict[key] as? [String: Any] {
                return found
            }
            let preferred = [
                "contents", "content", "tvBrowseRenderer",
                "tvSurfaceContentRenderer",
                "twoColumnRenderer", "rightColumn",
                "continuationContents",
                "onResponseReceivedActions",
                "appendContinuationItemsAction",
                "sectionListRenderer", "tabs",
                "tabRenderer", "leftColumn",
            ]
            for childKey in preferred {
                if let found = findRenderer(
                    key, in: dict[childKey]) {
                    return found
                }
            }
            for childKey in dict.keys.sorted()
            where !preferred.contains(childKey) {
                if let found = findRenderer(
                    key, in: dict[childKey]) {
                    return found
                }
            }
        } else if let array = node as? [Any] {
            for element in array {
                if let found = findRenderer(
                    key, in: element) {
                    return found
                }
            }
        }
        return nil
    }

    /// デバイスコードログイン時の「登録アーティスト」取得。
    /// 実機診断（2026-12-23）: corpus_track_artistsは
    /// TV文脈で400、corpus_artistsはタブ付きシェル
    /// （tabRenderer等）だけ返り項目なし。そこで
    /// ①corpus_artists応答のタブ遷移先（browseId+params）
    /// を辿る ②駄目なら登録チャンネル（FEchannels、
    /// TV文脈で取得可）から公式アーティストバッジ付き
    /// だけを拾う、の順で試す。失敗は無言で空にし、
    /// 結果だけ診断に残す（タイトル・IDは含めない）
    private func tvArtistItems() async -> [MusicItem] {
        guard OAuth.isLoggedIn, !Auth.hasCookieAuth else {
            Settings.musicArtistsDebug =
                "route=TV skipped reason="
                + (Auth.hasCookieAuth
                    ? "cookie-route" : "no-oauth")
                + " oauth=\(OAuth.isLoggedIn)"
                + " cookieAuth=\(Auth.hasCookieAuth)"
            return []
        }
        var lines: [String] = []
        func finish(_ items: [MusicItem]) -> [MusicItem] {
            Settings.musicArtistsDebug =
                lines.joined(separator: "\n")
            return items
        }
        // ① corpus_artists本体とタブ遷移先
        do {
            let json = try await InnerTubeData().tvBrowse(
                browseID: "FEmusic_library_corpus_artists")
            let items = Self.tvArtistItems(in: json)
            lines.append(
                "FEmusic_library_corpus_artists:"
                + " items=\(items.count)")
            if !items.isEmpty { return finish(items) }
            let tabs = Self.tabEndpoints(in: json)
            lines.append("tabs=\(tabs.count)")
            for (index, tab) in tabs.prefix(5).enumerated() {
                do {
                    let tabJSON = try await InnerTubeData()
                        .tvBrowse(browseID: tab.browseID,
                                  params: tab.params)
                    let tabItems = Self.tvArtistItems(in: tabJSON)
                    let renderers = ITParse
                        .rendererCounts(in: tabJSON)
                        .prefix(4)
                        .map { "\($0.key):\($0.value)" }
                        .joined(separator: ",")
                    lines.append(
                        "tab[\(index)] \(tab.browseID)"
                        + (tab.params != nil ? " params=有" : "")
                        + " items=\(tabItems.count)"
                        + " renderers=[\(renderers)]")
                    if !tabItems.isEmpty {
                        return finish(tabItems)
                    }
                } catch {
                    lines.append(
                        "tab[\(index)] \(tab.browseID)"
                        + " error="
                        + "\(Self.diagError(error))")
                }
            }
        } catch {
            lines.append(
                "FEmusic_library_corpus_artists: error="
                + "\(Self.diagError(error))")
        }
        // ② 登録チャンネルから公式アーティストだけ
        do {
            let channels = try await InnerTubeData()
                .subscribedChannels()
            // TV tile形式には公式アーティストバッジが入らず
            // artists=0だった（実機診断2026-12-23:
            // channels=32 artists=0）。自動生成のアーティスト
            // チャンネル（名前末尾「- Topic」）も拾う。
            // 通常チャンネル全件表示はしない（アーティスト
            // でない登録チャンネルまで混ざるため）
            let badgeArtists = channels.filter {
                $0.isVerifiedArtist
            }
            let topicArtists = channels.filter {
                !$0.isVerifiedArtist
                    && $0.title.hasSuffix("- Topic")
            }
            let artists = badgeArtists + topicArtists
            lines.append(
                "FEchannels: channels=\(channels.count)"
                + " artists=\(artists.count)"
                + " badge=\(badgeArtists.count)"
                + " topic=\(topicArtists.count)")
            if !artists.isEmpty {
                return finish(artists.map { channel in
                    MusicItem(id: channel.id,
                              title: channel.title.hasSuffix(
                                  " - Topic")
                                  ? String(channel.title
                                      .dropLast(8))
                                  : channel.title,
                              subtitle: "アーティスト",
                              thumbnailURL: channel.avatarURL,
                              videoID: nil,
                              browseID: channel.id)
                })
            }
        } catch {
            lines.append(
                "FEchannels: error="
                + "\(Self.diagError(error))")
        }
        return finish([])
    }

    /// tabRendererの遷移先（browseId+params）を重複なしで
    /// 拾う。paramsの値は診断に出さない
    private static func tabEndpoints(
        in json: [String: Any])
        -> [(browseID: String, params: String?)] {
        var result: [(String, String?)] = []
        var seen = Set<String>()
        walk(json) { dict in
            guard let tab = dict["tabRenderer"]
                    as? [String: Any] else { return }
            var endpoint: [String: Any]?
            walk(tab) { inner in
                if endpoint == nil,
                   let browse = inner["browseEndpoint"]
                       as? [String: Any],
                   browse["browseId"] is String {
                    endpoint = browse
                }
            }
            guard let endpoint,
                  let browseID = endpoint["browseId"] as? String
            else { return }
            let params = endpoint["params"] as? String
            let key = browseID + "|" + (params ?? "")
            guard seen.insert(key).inserted else { return }
            result.append((browseID, params))
        }
        return result
    }

    /// TV文脈応答からアーティストを拾う。Music形式
    /// （listItem／twoRowItemで遷移先がUC…／MPLAUC…）が
    /// 返ればそれを、TV形式（tileRenderer等）なら
    /// ITParseのチャンネル収集をMusicItemへ変換する
    private static func tvArtistItems(
        in json: [String: Any]) -> [MusicItem] {
        func isArtist(_ item: MusicItem) -> Bool {
            guard item.videoID == nil,
                  let browseID = item.browseID else { return false }
            return browseID.hasPrefix("UC")
                || browseID.hasPrefix("MPLAUC")
        }
        var items: [MusicItem] = []
        if let contents = mainShelfContents(in: json) {
            items = shelfItems(contents).filter(isArtist)
        }
        if items.isEmpty {
            var seen = Set<String>()
            walk(json) { dict in
                let item = listItem(dict) ?? twoRowItem(dict)
                if let item, isArtist(item),
                   !seen.contains(item.id) {
                    seen.insert(item.id)
                    items.append(item)
                }
            }
        }
        if !items.isEmpty {
            // 円形アートワーク判定（subtitleに「アーティスト」）
            // に合わせる。曲数等のsubtitleは残す
            return items.map { item in
                var item = item
                if !item.subtitle.contains("アーティスト") {
                    item.subtitle = item.subtitle.isEmpty
                        ? "アーティスト"
                        : "アーティスト • " + item.subtitle
                }
                return item
            }
        }
        return ITParse.channels(in: json).map { channel in
            MusicItem(id: channel.id, title: channel.title,
                      subtitle: "アーティスト",
                      thumbnailURL: channel.avatarURL,
                      videoID: nil, browseID: channel.id)
        }
    }

    /// プレイリストの曲一覧（WEB_REMIX）。取得失敗時は
    /// nil（曲が1件も取れない空と区別する）。Music形式
    /// だけを拾うため通常動画だけのプレイリストは空に
    /// なる。Cookie認証が付く場合は認証付き、付かない
    /// 場合（デバイスコードのみ・SAPISID無し等）は
    /// ゲスト取得になり、非公開プレイリストが空に見えて
    /// 非表示になる可能性がある。認証付きで失敗しても
    /// ゲスト再試行はしない（performPost直呼びのため）。
    /// 初回ページで曲が取れずcontinuationだけある形では、
    /// 続きを辿ってから空判定する（初回分だけで「曲なし」
    /// と決めて表示すべきプレイリストを隠さないため）。
    /// 続きの取得に失敗した場合や上限まで辿っても続きが
    /// 残る場合は、空と断定せず nil を返す。本体の棚
    /// 自体が見つからない応答（ログイン誘導・形式不一致
    /// 等）も空と断定せず nil を返す
    func tracksOptional(browseID: String)
        async -> (tracks: [MusicItem]?, reason: String) {
        var body: [String: Any] = ["browseId": browseID]
        var seenTokens = Set<String>()
        for _ in 0..<5 {
            guard let json = try? await performPost(
                "browse", body: body,
                authenticated: true) else {
                return (nil, "unknown-fetch")
            }
            let tracks = Self.trackItems(in: json)
            if !tracks.isEmpty {
                return (tracks, "ok")
            }
            guard let token = Self.mainShelfContinuation(in: json)
            else {
                if Self.mainShelfContents(in: json) != nil {
                    return ([], "empty-shelf")
                }
                // 認証付き応答でセクション一覧があり、
                // ログイン誘導（genericPromo）でなければ、
                // 詳細表示でも空になる形として曲なし扱い
                let renderers = ITParse.rendererCounts(in: json)
                let rendererText = renderers.prefix(4)
                    .map { "\($0.key):\($0.value)" }
                    .joined(separator: ",")
                if Self.sectionListContents(in: json) != nil,
                   !renderers.contains(
                       where: { $0.key == "genericPromoRenderer" }) {
                    return ([], "empty-section[\(rendererText)]")
                }
                return (nil, "unknown-no-shelf[\(rendererText)]")
            }
            guard seenTokens.insert(token).inserted else {
                return (nil, "unknown-continuation-loop")
            }
            body = ["continuation": token]
        }
        return (nil, "unknown-continuation-limit")
    }

    /// continuationを辿って曲一覧を統合する。初回応答を
    /// 渡し、続きはfetchで取る。上限20ページ、ID重複は
    /// 除去。トークン繰り返し・新規0件・取得失敗で
    /// 打ち切り、取得済み分を返す。exhaustedは続きが
    /// 残っていない場合だけtrue（空判定に使う）。
    /// continuationを渡した場合はその抽出だけを使い、
    /// nilでも全体走査へ落とさない（TVいいねした曲で
    /// 別棚の続きを辿らないため）
    private func followTrackContinuation(
        firstJSON: [String: Any],
        maxPages: Int = 20,
        extract: ([String: Any]) -> [MusicItem],
        continuation:
            (([String: Any]) -> String?)? = nil,
        fetch: (String) async -> [String: Any]?
    ) async -> (items: [MusicItem], pages: Int,
                exhausted: Bool) {
        var items: [MusicItem] = []
        var seenIDs = Set<String>()
        func merge(_ page: [MusicItem]) -> Int {
            var added = 0
            for item in page
            where seenIDs.insert(item.id).inserted {
                items.append(item)
                added += 1
            }
            return added
        }
        func nextToken(_ json: [String: Any]) -> String? {
            if let continuation {
                return continuation(json)
            }
            return Self.trackContinuation(in: json)
        }
        _ = merge(extract(firstJSON))
        var pages = 1
        var json = firstJSON
        var seenTokens = Set<String>()
        while pages < maxPages {
            guard let token = nextToken(json)
            else { return (items, pages, true) }
            guard seenTokens.insert(token).inserted else {
                return (items, pages, false)
            }
            guard let next = await fetch(token) else {
                return (items, pages, false)
            }
            pages += 1
            json = next
            if merge(extract(next)) == 0 {
                // 新規が無いページで止める（別棚のトークンを
                // 辿った場合や形式不一致での無限取得防止）。
                // 続きが残るかは分からないのでexhausted=false
                return (items, pages, false)
            }
        }
        return (items, pages, nextToken(json) == nil)
    }

    /// 曲一覧のcontinuationトークン。本体の棚がある応答
    /// では棚の中のトークンだけを使い、おすすめ等の後続棚
    /// の続きを辿らない。棚が無い形式（TV文脈・continuation
    /// 応答）では応答全体から拾う
    private static func trackContinuation(
        in json: [String: Any]) -> String? {
        if mainShelfContents(in: json) != nil {
            return mainShelfContinuation(in: json)
        }
        return mainShelfContinuation(in: json)
            ?? ITParse.feedVideos(in: json).continuation
    }

    /// 本体の棚（trackItemsが見る棚）の中にある
    /// continuationトークン。おすすめ等の後続棚の続きを
    /// プレイリスト本体の続きとして辿らない
    private static func mainShelfContinuation(
        in json: [String: Any]) -> String? {
        func token(in node: Any?) -> String? {
            var found: String?
            walk(node) { dict in
                guard found == nil else { return }
                if let item = dict["continuationItemRenderer"]
                    as? [String: Any],
                   let endpoint = item["continuationEndpoint"]
                    as? [String: Any],
                   let command = endpoint["continuationCommand"]
                    as? [String: Any],
                   let value = command["token"] as? String {
                    found = value
                }
            }
            return found
        }
        if let contents = mainShelfContents(in: json) {
            return token(in: contents)
        }
        return token(in: json)
    }

    private static func trackItems(
        in json: [String: Any]) -> [MusicItem] {
        // 応答全体を走査すると、プレイリスト本体の後ろに
        // 付くおすすめ棚等の曲まで一覧に混ざる（知らない曲
        // が表示される）。本体の棚の中だけを見る
        if let contents = mainShelfContents(in: json) {
            return shelfItems(contents).filter {
                $0.videoID != nil
            }
        }
        // 棚が見つからない形式では従来通り全体から拾う
        var items: [MusicItem] = []
        var seen = Set<String>()
        walk(json) { dict in
            if let item = listItem(dict),
               item.videoID != nil, !seen.contains(item.id) {
                seen.insert(item.id)
                items.append(item)
            }
        }
        return items
    }

    /// 本体の棚（プレイリスト／アルバム／いいねした曲等）
    /// の contents。sectionList の中から探し、プレイリスト
    /// 棚を最優先、無ければ最初の曲棚を使う。おすすめ等の
    /// 後続の棚は対象にしない
    private static func mainShelfContents(
        in json: [String: Any]) -> [Any]? {
        guard let sections = sectionListContents(in: json)
        else { return nil }
        for key in ["musicPlaylistShelfRenderer",
                    "musicShelfRenderer"] {
            for section in sections {
                guard let dict = section as? [String: Any],
                      let shelf = dict[key] as? [String: Any],
                      let contents = shelf["contents"] as? [Any]
                else { continue }
                return contents
            }
        }
        return nil
    }

    /// sectionListRenderer の contents（セクション一覧）を
    /// 探す。辞書の走査順は不定のため、既知のキーを優先
    /// して決定的に辿る
    private static func sectionListContents(
        in node: Any?) -> [Any]? {
        if let dict = node as? [String: Any] {
            if let sectionList = dict["sectionListRenderer"]
                as? [String: Any],
               let contents = sectionList["contents"] as? [Any] {
                return contents
            }
            let preferred = ["contents", "secondaryContents",
                             "tabs", "tabRenderer", "content",
                             "continuationContents"]
            for key in preferred {
                if let found = sectionListContents(in: dict[key]) {
                    return found
                }
            }
            for key in dict.keys.sorted()
            where !preferred.contains(key) {
                if let found = sectionListContents(in: dict[key]) {
                    return found
                }
            }
        } else if let array = node as? [Any] {
            for element in array {
                if let found = sectionListContents(in: element) {
                    return found
                }
            }
        }
        return nil
    }

    /// 棚の contents から項目を取り出す。直下の項目だけを
    /// 対象にし、取れなければ棚の中だけを走査する
    /// （棚の外のおすすめ等は拾わない）
    private static func shelfItems(
        _ contents: [Any]) -> [MusicItem] {
        var items: [MusicItem] = []
        var seen = Set<String>()
        for element in contents {
            guard let dict = element as? [String: Any],
                  let item = listItem(dict) ?? twoRowItem(dict),
                  !seen.contains(item.id) else { continue }
            seen.insert(item.id)
            items.append(item)
        }
        if items.isEmpty {
            walk(contents) { dict in
                let item = listItem(dict) ?? twoRowItem(dict)
                if let item, !seen.contains(item.id) {
                    seen.insert(item.id)
                    items.append(item)
                }
            }
        }
        return items
    }

    /// ライブラリの個人向け棚（いいねした曲／アルバム／
    /// 登録アーティスト）。Cookieログイン時のみ取得し、
    /// 取れなかった棚は省く。ゲストではログイン誘導だけが
    /// 返り項目は無い（VM実測2026-12-17）。
    /// 全部の取得に失敗した場合は nil（空と区別し、既存の
    /// 棚を空で上書きしないため）
    func libraryShelves() async -> [MusicShelf]? {
        guard Auth.hasCookieAuth else {
            // デバイスコード（TV OAuth）のみの場合、TV文脈で
            // Music用IDを叩いて「いいねした曲」と
            // 「登録アーティスト」を試す。取れなければ
            // 従来通り空（案内表示も維持）
            async let likedTask = tvLikedItems()
            async let artistsTask = tvArtistItems()
            let (liked, artists) = await (likedTask, artistsTask)
            var shelves: [MusicShelf] = []
            if !liked.isEmpty {
                shelves.append(MusicShelf(
                    title: "いいねした曲",
                    items: Array(liked.prefix(30))))
            }
            if !artists.isEmpty {
                shelves.append(MusicShelf(
                    title: "登録アーティスト",
                    items: Array(artists.prefix(30))))
            }
            return shelves
        }
        let targets: [(String, String)] = [
            ("いいねした曲", "FEmusic_liked_videos"),
            ("アルバム", "FEmusic_liked_albums"),
            ("登録アーティスト",
             "FEmusic_library_corpus_track_artists"),
        ]
        var shelves: [MusicShelf] = []
        var anySuccess = false
        for (title, browseID) in targets {
            // いいねした曲／登録アーティストはCookie経路でも
            // 失敗・空含め毎回記録する（TV経路の古い値や
            // 前回の成功が今回の結果に見えないように）
            let isLiked = browseID == "FEmusic_liked_videos"
            let isArtists = browseID
                == "FEmusic_library_corpus_track_artists"
            let json: [String: Any]
            do {
                json = try await post(
                    "browse", body: ["browseId": browseID])
            } catch {
                let line = "route=WEB_REMIX stage=shelf"
                    + " cookieAuth=true items=0"
                    + " error=\(Self.diagError(error))"
                if isLiked {
                    Settings.musicLikedDebug = line
                } else if isArtists {
                    Settings.musicArtistsDebug = line
                }
                continue
            }
            anySuccess = true
            // 本体の棚だけを見る（おすすめ棚等の混入防止）。
            // 棚が見つからない形式（グリッド等）だけ全体から拾う
            var items: [MusicItem] = []
            var shelfFound = false
            if let contents = Self.mainShelfContents(in: json) {
                shelfFound = true
                items = Self.shelfItems(contents)
            } else {
                var seen = Set<String>()
                Self.walk(json) { dict in
                    let item = Self.listItem(dict)
                        ?? Self.twoRowItem(dict)
                    if let item, !seen.contains(item.id) {
                        seen.insert(item.id)
                        items.append(item)
                    }
                }
            }
            if isLiked || isArtists {
                let line = "route=WEB_REMIX stage=shelf"
                    + " cookieAuth=true"
                    + " items=\(items.count)"
                    + " shelfFound=\(shelfFound)"
                if isLiked {
                    Settings.musicLikedDebug = line
                } else {
                    Settings.musicArtistsDebug = line
                }
            }
            if !items.isEmpty {
                shelves.append(MusicShelf(
                    title: title, items: Array(items.prefix(30))))
            }
        }
        return anySuccess ? shelves : nil
    }

    /// いいね／取り消し。「いいねした曲」棚と同じ
    /// WEB_REMIX＋Cookie経路で送る（通常YouTube側経路は
    /// OAuthがあるとTV文脈が優先され、解除がMusic側の
    /// 一覧に反映されないことがあった）。書き込みなので
    /// post() のゲスト再試行は使わず、認証付きで失敗したら
    /// そのまま失敗にする。拒否でもHTTP 200で返る場合が
    /// あるため、応答内の STATUS_FAILED も失敗として扱う
    /// いいねした曲の棚にある曲ID（先頭30件まで）。
    /// 取り消しがサーバーに反映されたかの確認用。
    /// 取得失敗時は nil（確認できないので成功とみなす）
    func likedVideoIDs() async -> Set<String>? {
        // post()は認証失敗時にゲストで再試行するため、
        // 空の一覧が返って「消えた」と誤判定しかねない。
        // 確認用は認証付きで直接取り、失敗はnilにする
        guard Auth.hasCookieAuth,
              let json = try? await performPost(
                "browse",
                body: ["browseId": "FEmusic_liked_videos"],
                authenticated: true)
        else { return nil }
        var items: [MusicItem] = []
        if let contents = Self.mainShelfContents(in: json) {
            items = Self.shelfItems(contents)
        } else {
            var seen = Set<String>()
            Self.walk(json) { dict in
                let item = Self.listItem(dict)
                    ?? Self.twoRowItem(dict)
                if let item, !seen.contains(item.id) {
                    seen.insert(item.id)
                    items.append(item)
                }
            }
        }
        return Set(items.compactMap { $0.videoID })
    }

    func rate(videoID: String, liked: Bool) async -> Bool {
        guard Auth.hasCookieAuth else { return false }
        let endpoint = liked ? "like/like" : "like/removelike"
        guard let json = try? await performPost(
            endpoint, body: ["target": ["videoId": videoID]],
            authenticated: true) else { return false }
        var failed = false
        Self.walk(json) { dict in
            if (dict["status"] as? String) == "STATUS_FAILED" {
                failed = true
            }
        }
        return !failed
    }

    /// 自分のプレイリストから曲を削除。いいねと同じく
    /// WEB_REMIX＋Cookie経路で送る。setVideoIdが取れて
    /// いればその1件を、取れていなければ動画ID指定で消す。
    /// 拒否でもHTTP 200で返る場合があるため、応答内の
    /// STATUS_FAILEDも失敗として扱う
    func removeFromPlaylist(playlistID: String,
                            videoID: String,
                            setVideoID: String?) async -> Bool {
        guard Auth.hasCookieAuth else { return false }
        let action: [String: Any]
        if let setVideoID, !setVideoID.isEmpty {
            action = ["action": "ACTION_REMOVE_VIDEO",
                      "setVideoId": setVideoID,
                      "removedVideoId": videoID]
        } else {
            action = ["action": "ACTION_REMOVE_VIDEO_BY_VIDEO_ID",
                      "removedVideoId": videoID]
        }
        let body: [String: Any] = [
            "playlistId": playlistID,
            "actions": [action],
        ]
        guard let json = try? await performPost(
            "browse/edit_playlist", body: body,
            authenticated: true) else { return false }
        var failed = false
        Self.walk(json) { dict in
            if (dict["status"] as? String) == "STATUS_FAILED" {
                failed = true
            }
        }
        return !failed
    }

    private func post(_ endpoint: String,
                      body: [String: Any]) async throws -> [String: Any] {
        do {
            return try await performPost(endpoint, body: body,
                                         authenticated: true)
        } catch let error as InnerTubeData.APIError {
            // 無効Cookie等で認証付きが弾かれたらゲストで再試行。
            // 個人向けにはならないがMusic自体は使える
            guard Auth.hasCookieAuth,
                  case .http = error else { throw error }
            return try await performPost(endpoint, body: body,
                                         authenticated: false)
        }
    }

    private func performPost(_ endpoint: String,
                             body: [String: Any],
                             authenticated: Bool)
        async throws -> [String: Any] {
        // 公式WEB_REMIX／ytmusicapiと同じく公開クライアント
        // キーを付ける。読み取りは無くても通るが、書き込み
        // 系だけ弾かれる可能性があるため揃える
        guard let url = URL(
            string: "https://music.youtube.com/youtubei/v1/"
                + "\(endpoint)?alt=json&key="
                + "AIzaSyC9XL3ZjWddXya6X74dJoCTL-WEYFDNX30")
        else { throw InnerTubeData.APIError.badResponse }
        // 応答visitorData保存用に、取得開始時のCookieアカウントを
        // 控える。取得中に切替わっていたら保存側で弾く
        let accountScope = Auth.cookieScope
        var client: [String: Any] = [
            "clientName": "WEB_REMIX",
            "clientVersion": Self.clientVersion,
            "hl": "ja", "gl": "JP",
        ]
        // visitorDataは実際に認証が付くかで文脈を分ける。
        // 認証優先で失敗してゲスト再試行する場合はゲスト用。
        // Cookie保存済みでもSAPISIDが無ければゲスト扱い。
        // アカウント用が無い場合の取得は、実際にアカウント
        // 経路を使うここでのみ行う
        let authApplied = authenticated && Auth.hasCookieAuth
        let visitorData = authApplied
            ? await InnerTube.ensureVisitorData(account: true)
            : Settings.guestVisitorData
        if !visitorData.isEmpty {
            client["visitorData"] = visitorData
        }
        var payload = body
        payload["context"] = ["client": client,
                              "user": ["lockedSafetyMode": false]]
        var request = AppNetwork.request(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.setValue("gzip, deflate, br",
                         forHTTPHeaderField: "Accept-Encoding")
        // UA無し（URLSession既定）だと書き込み系だけ
        // 弾かれる可能性があるため、公式WEB_REMIXと
        // 同じデスクトップブラウザのUAを付ける
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                + "AppleWebKit/605.1.15 (KHTML, like Gecko) "
                + "Version/17.4 Safari/605.1.15",
            forHTTPHeaderField: "User-Agent")
        request.setValue("67", forHTTPHeaderField: "X-Youtube-Client-Name")
        request.setValue(Self.clientVersion,
                         forHTTPHeaderField: "X-Youtube-Client-Version")
        // Originは公式と同じ末尾スラッシュ無しで、
        // SAPISIDHASHのoriginと揃える（書き込み系は
        // Origin不一致で弾かれることがある）
        request.setValue("https://music.youtube.com",
                         forHTTPHeaderField: "Origin")
        request.setValue("https://music.youtube.com/",
                         forHTTPHeaderField: "Referer")
        if authApplied {
            // 個人向け取得。SAPISIDHASHは接続先originで作る
            Auth.applyCookie(to: &request,
                             origin: "https://music.youtube.com")
        }
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: payload)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await AppNetwork.session.data(for: request)
        } catch {
            throw InnerTubeData.APIError.network(error.localizedDescription)
        }
        let json = (try? JSONSerialization.jsonObject(with: data))
            as? [String: Any]
        if let http = response as? HTTPURLResponse, http.statusCode != 200 {
            throw InnerTubeData.APIError.http(http.statusCode, nil)
        }
        guard let json else { throw InnerTubeData.APIError.badResponse }
        // 応答のvisitorDataは取得文脈に一致する側だけへ、
        // 空の場合のみ保存する（InnerTubeData側と同じ方針）
        if let visitor = (json["responseContext"]
            as? [String: Any])?["visitorData"] as? String {
            Settings.storeVisitorDataIfEmpty(
                visitor, account: authApplied,
                expectedAccountScope: authApplied
                    ? accountScope : nil)
        }
        return json
    }

    // MARK: パース

    private static func walk(_ node: Any?,
                             _ visit: ([String: Any]) -> Void) {
        if let dict = node as? [String: Any] {
            visit(dict)
            for value in dict.values { walk(value, visit) }
        } else if let array = node as? [Any] {
            for value in array { walk(value, visit) }
        }
    }

    private static func text(_ node: Any?) -> String? {
        if let s = node as? String { return s.isEmpty ? nil : s }
        guard let dict = node as? [String: Any] else { return nil }
        if let s = dict["simpleText"] as? String, !s.isEmpty { return s }
        if let runs = dict["runs"] as? [Any] {
            let joined = runs.compactMap {
                ($0 as? [String: Any])?["text"] as? String
            }.joined()
            if !joined.isEmpty { return joined }
        }
        return nil
    }

    private static func thumbnailURL(in renderer: [String: Any]) -> URL? {
        var found: URL?
        walk(renderer["thumbnailRenderer"] ?? renderer["thumbnail"]) { dict in
            guard found == nil,
                  let thumbnails = dict["thumbnails"] as? [Any]
            else { return }
            // 最大のものを選ぶ
            var best: (width: Int, url: URL)?
            for entry in thumbnails {
                guard let d = entry as? [String: Any],
                      let urlString = d["url"] as? String,
                      let url = URL(string: urlString) else { continue }
                let width = d["width"] as? Int ?? 0
                if best == nil || width > best!.width {
                    best = (width, url)
                }
            }
            found = best?.url
        }
        return found
    }

    /// navigationEndpointからvideoId／browseIdを取り出す
    private static func endpointIDs(
        in renderer: [String: Any]) -> (videoID: String?, browseID: String?) {
        var videoID: String?
        var browseID: String?
        if let endpoint = renderer["navigationEndpoint"] as? [String: Any] {
            videoID = (endpoint["watchEndpoint"] as? [String: Any])?[
                "videoId"] as? String
            browseID = (endpoint["browseEndpoint"] as? [String: Any])?[
                "browseId"] as? String
        }
        if videoID == nil {
            // オーバーレイの再生ボタン側に入っている場合
            walk(renderer["overlay"]) { dict in
                if videoID == nil,
                   let endpoint = dict["playNavigationEndpoint"]
                       as? [String: Any] {
                    videoID = (endpoint["watchEndpoint"]
                               as? [String: Any])?["videoId"] as? String
                }
            }
        }
        // 通常動画（曲でない長編等）の項目は
        // navigationEndpoint が無く、videoId は
        // playlistItemData 側にだけ入る（VM実測2026-12-17）。
        // ここでは拾わず項目ごと除外する（曲として取れる
        // 項目が1件も無いプレイリストはライブラリで
        // 非表示になる）
        return (videoID, browseID)
    }

    private static func twoRowItem(
        _ dict: [String: Any]) -> MusicItem? {
        guard let renderer = dict["musicTwoRowItemRenderer"]
                as? [String: Any],
              let title = text(renderer["title"]) else { return nil }
        let ids = endpointIDs(in: renderer)
        guard ids.videoID != nil || ids.browseID != nil else { return nil }
        let subtitle = text(renderer["subtitle"]) ?? ""
        return MusicItem(
            id: ids.videoID ?? ids.browseID ?? title,
            title: title,
            subtitle: subtitle,
            thumbnailURL: thumbnailURL(in: renderer),
            videoID: ids.videoID,
            browseID: ids.browseID,
            durationText: durationInSubtitle(subtitle))
    }

    /// subtitle内の「4:44」形式の長さを取り出す
    /// （歌詞候補の長さ照合に使う。取れなければnil）
    private static func durationInSubtitle(
        _ subtitle: String) -> String? {
        for component in subtitle.components(separatedBy: "•") {
            let part = component
                .trimmingCharacters(in: .whitespaces)
            let pieces = part.split(separator: ":")
            if (2...3).contains(pieces.count),
               pieces.allSatisfy({
                   !$0.isEmpty && $0.allSatisfy { $0.isNumber }
               }) {
                return part
            }
        }
        return nil
    }

    /// プレイリスト内の項目ID。playlistItemDataか
    /// メニュー内の削除アクションに入っている場合がある
    private static func setVideoID(
        in renderer: [String: Any]) -> String? {
        if let data = renderer["playlistItemData"]
            as? [String: Any] {
            if let id = data["playlistSetVideoId"] as? String,
               !id.isEmpty {
                return id
            }
            if let id = data["setVideoId"] as? String,
               !id.isEmpty {
                return id
            }
        }
        var found: String?
        walk(renderer["menu"]) { dict in
            if found == nil,
               let id = dict["setVideoId"] as? String,
               !id.isEmpty {
                found = id
            }
        }
        return found
    }

    private static func listItem(
        _ dict: [String: Any]) -> MusicItem? {
        guard let renderer = dict["musicResponsiveListItemRenderer"]
                as? [String: Any] else { return nil }
        // flexColumns: 0=タイトル 1=アーティスト等 2=長さ等
        let columns = (renderer["flexColumns"] as? [Any]) ?? []
        func columnText(_ index: Int) -> String? {
            guard columns.indices.contains(index),
                  let column = (columns[index] as? [String: Any])?[
                    "musicResponsiveListItemFlexColumnRenderer"]
                      as? [String: Any]
            else { return nil }
            return text(column["text"])
        }
        guard let title = columnText(0) else { return nil }
        let ids = endpointIDs(in: renderer)
        guard ids.videoID != nil || ids.browseID != nil else { return nil }
        // 長さはfixedColumns側にあることが多い
        var duration: String?
        if let fixed = renderer["fixedColumns"] as? [Any],
           let first = fixed.first as? [String: Any],
           let column = first[
               "musicResponsiveListItemFixedColumnRenderer"]
               as? [String: Any] {
            duration = text(column["text"])
        }
        let subtitle = columnText(1) ?? ""
        return MusicItem(
            id: ids.videoID ?? ids.browseID ?? title,
            title: title,
            subtitle: subtitle,
            thumbnailURL: thumbnailURL(in: renderer),
            videoID: ids.videoID,
            browseID: ids.browseID,
            durationText: duration
                ?? durationInSubtitle(subtitle),
            playlistSetVideoID: setVideoID(in: renderer))
    }
}


/// アートワーク枠の実測用（"bar"／"full"→グローバル座標の枠）
private struct MusicArtworkFrameKey: PreferenceKey {
    static var defaultValue: [String: CGRect] { [:] }
    static func reduce(value: inout [String: CGRect],
                       nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { _, new in new }
    }
}
