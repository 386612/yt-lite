import AppIntents
import Foundation

/// iOSショートカット（App Intents）連携。Music関連の操作を
/// 純正ショートカットアプリ／Siriへ出す。
///
/// プレイリスト／いいねした曲の再生は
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

/// ショートカットからMusicViewへ渡す操作。
/// キューはMusicViewの@Stateにあるため、ここでは
/// 「何を再生するか」だけを保持し、実行はMusicView側で行う
enum MusicShortcutCommand: Equatable {
    case playPlaylist(id: String, shuffle: Bool, opensMusic: Bool)
    case playLikedSongs(shuffle: Bool, opensMusic: Bool)
    case nextTrack
    case previousTrack

    /// Music画面へ切り替える操作か
    var opensMusic: Bool {
        switch self {
        case .playPlaylist(_, _, let opensMusic): return opensMusic
        case .playLikedSongs(_, let opensMusic): return opensMusic
        case .nextTrack, .previousTrack: return false
        }
    }

    /// Musicの実行系（キューを持つMusicView）を階層に
    /// 入れる必要がある操作か。アプリを開かない再生でも、
    /// 実行系が無いとコマンドが消費されず再生が始まらない
    var needsMusicExecution: Bool {
        switch self {
        case .playPlaylist, .playLikedSongs: return true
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

    @Published private(set) var pending: MusicShortcutCommand?
    /// pendingが差し替わるたびに増える信号
    /// （同じコマンドの連続実行でも画面側が反応できるように）
    @Published private(set) var counter = 0

    /// 再生／一時停止を画面を介さず直接行うための参照。
    /// RootViewが表示時に登録する
    weak var session: PlaybackSession?

    private init() {}

    func enqueue(_ command: MusicShortcutCommand) {
        pending = command
        counter += 1
    }

    /// 未消費のコマンドを取り出す（取り出したら消える）
    func consume() -> MusicShortcutCommand? {
        defer { pending = nil }
        return pending
    }

    /// 再生中の曲がある時だけ再生／一時停止を切り替える。
    /// 曲が無ければfalse（呼び出し側で案内を出す）
    func togglePlayback() -> Bool {
        guard let session, session.isMusicTrack,
              session.currentVideo != nil else { return false }
        session.player.togglePlayPause()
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

// MARK: - プレイリスト項目

/// ショートカットのパラメータで選ぶ自分のプレイリスト
struct MusicPlaylistEntity: AppEntity {
    var id: String
    var title: String
    var countText: String?

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "プレイリスト"
    }
    static var defaultQuery = MusicPlaylistQuery()

    var displayRepresentation: DisplayRepresentation {
        if let countText, !countText.isEmpty {
            return DisplayRepresentation(
                title: "\(title)",
                subtitle: "\(countText)",
                image: .init(systemName: "music.note.list"))
        }
        return DisplayRepresentation(
            title: "\(title)",
            image: .init(systemName: "music.note.list"))
    }
}

struct MusicPlaylistQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws
        -> [MusicPlaylistEntity] {
        await allPlaylists().filter { identifiers.contains($0.id) }
    }

    func entities(matching string: String) async throws
        -> [MusicPlaylistEntity] {
        await allPlaylists().filter {
            $0.title.localizedCaseInsensitiveContains(string)
        }
    }

    func suggestedEntities() async throws -> [MusicPlaylistEntity] {
        await allPlaylists()
    }

    /// 自分のプレイリスト一覧（ライブラリと同じ取得経路。
    /// ログインしていないと空になる）
    private func allPlaylists() async -> [MusicPlaylistEntity] {
        let playlists = (await InnerTubeData().myPlaylists()) ?? []
        return playlists.map {
            MusicPlaylistEntity(id: $0.id, title: $0.title,
                                countText: $0.videoCountText)
        }
    }
}

// MARK: - 再生系

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "プレイリストを再生"
    static var description = IntentDescription(
        "選んだプレイリストをMusicで再生します。シャッフルと、アプリを開くかどうかを選べます。")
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
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(
                .playPlaylist(id: id, shuffle: shuffleValue,
                              opensMusic: openAppValue))
        }
        if openAppValue {
            await bringAppToForeground()
        } else {
            await MusicShortcutCenter.shared
                .waitForMusicPlaybackStart()
        }
        return .result()
    }

    /// 「アプリを開く」オンの時だけ前面へ出す。
    /// iOS 26未満では前面化の手段が無いため何もしない
    /// （再生自体は裏で始まり、次にアプリを開いた時に
    /// RootViewがMusic画面へ切り替える）。前面化が
    /// 拒否されても再生は続けるため、失敗は握り潰す
    private func bringAppToForeground() async {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *),
           systemContext.currentMode.canContinueInForeground {
            try? await continueInForeground(alwaysConfirm: false)
        }
        #endif
    }
}

/// 型名は旧「シャッフル再生」時代のまま
/// （変えると既存ショートカットのアクションが消えるため）
struct ShufflePlayLikedSongsIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource =
        "いいねした曲を再生"
    static var description = IntentDescription(
        "いいねした曲をMusicで再生します。シャッフルと、アプリを開くかどうかを選べます（Cookieログインが必要です）。")
    /// プレイリスト再生と同じく裏で実行し、前面化は
    /// 「アプリを開く」オンの時だけperform内で行う
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background, .foreground(.dynamic)]
    }
    #endif

    @Parameter(title: "シャッフル", default: true)
    var shuffle: Bool

    @Parameter(title: "アプリを開く", default: true)
    var openApp: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("いいねした曲を再生") {
            \.$shuffle
            \.$openApp
        }
    }

    func perform() async throws -> some IntentResult {
        let shuffleValue = shuffle
        let openAppValue = openApp
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(
                .playLikedSongs(shuffle: shuffleValue,
                                opensMusic: openAppValue))
        }
        if openAppValue {
            await bringAppToForeground()
        } else {
            await MusicShortcutCenter.shared
                .waitForMusicPlaybackStart()
        }
        return .result()
    }

    /// 「アプリを開く」オンの時だけ前面へ出す
    /// （PlayPlaylistIntentと同じ。iOS 26未満では
    /// 前面化できず、次に開いた時にMusic画面へ切り替わる）
    private func bringAppToForeground() async {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *),
           systemContext.currentMode.canContinueInForeground {
            try? await continueInForeground(alwaysConfirm: false)
        }
        #endif
    }
}

// MARK: - 再生中操作（アプリを開かない）

struct ToggleMusicPlaybackIntent: AppIntent {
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

struct NextMusicTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "Musicの次の曲"
    static var description = IntentDescription(
        "再生中のキューで次の曲へ進みます。")

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(.nextTrack)
        }
        return .result()
    }
}

struct PreviousMusicTrackIntent: AppIntent {
    static var title: LocalizedStringResource = "Musicの前の曲"
    static var description = IntentDescription(
        "再生中のキューで前の曲へ戻ります。")

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(.previousTrack)
        }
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
                "\(.applicationName)の\(\.$playlist)を再生",
            ],
            shortTitle: "プレイリストを再生",
            systemImageName: "music.note.list")
        AppShortcut(
            intent: ShufflePlayLikedSongsIntent(),
            phrases: [
                "\(.applicationName)でいいねした曲を再生",
                "\(.applicationName)でいいねした曲をシャッフル再生",
            ],
            shortTitle: "いいねした曲を再生",
            systemImageName: "heart.fill")
        AppShortcut(
            intent: ToggleMusicPlaybackIntent(),
            phrases: [
                "\(.applicationName)のMusicを再生／一時停止",
            ],
            shortTitle: "Musicの再生／一時停止",
            systemImageName: "playpause.fill")
        AppShortcut(
            intent: NextMusicTrackIntent(),
            phrases: [
                "\(.applicationName)のMusicで次の曲",
            ],
            shortTitle: "Musicの次の曲",
            systemImageName: "forward.fill")
        AppShortcut(
            intent: PreviousMusicTrackIntent(),
            phrases: [
                "\(.applicationName)のMusicで前の曲",
            ],
            shortTitle: "Musicの前の曲",
            systemImageName: "backward.fill")
    }
}
