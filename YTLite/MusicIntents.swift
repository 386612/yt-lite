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
/// （キャッシュ済み曲だけの自動プレイリスト「オフライン」も含む）
struct MusicPlaylistEntity: AppEntity {
    /// 自動プレイリスト「オフライン」のID
    /// （サーバー上のプレイリストではないためbrowseIDは持たない。
    /// MusicViewのライブラリ表示と共通）
    static let offlineID = "ytlite-cached-playlist"

    var id: String
    var title: String
    var countText: String?

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "プレイリスト"
    }
    static var defaultQuery = MusicPlaylistQuery()

    var displayRepresentation: DisplayRepresentation {
        let icon = id == Self.offlineID
            ? "arrow.down.circle.fill" : "music.note.list"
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
        var entities = await allPlaylists()
            .filter { identifiers.contains($0.id) }
        // 保存済みショートカットが「オフライン」を指している
        // 場合は、キャッシュが空でも解決できるようにする
        // （実行時は曲が無ければMusicView側で案内を出す）
        if identifiers.contains(MusicPlaylistEntity.offlineID),
           !entities.contains(where: {
               $0.id == MusicPlaylistEntity.offlineID
           }) {
            entities.append(MusicPlaylistEntity(
                id: MusicPlaylistEntity.offlineID,
                title: "オフライン", countText: nil))
        }
        return entities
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
    /// ログインしていないと空になる）。キャッシュ済み曲が
    /// 1曲でもあれば、先頭に自動プレイリスト「オフライン」
    /// を出す（ログイン不要。ライブラリの初期位置と同じ先頭）
    private func allPlaylists() async -> [MusicPlaylistEntity] {
        let cachedCount = await MainActor.run {
            MusicCacheStore.shared.items.count
        }
        var entities: [MusicPlaylistEntity] = []
        if cachedCount > 0 {
            entities.append(MusicPlaylistEntity(
                id: MusicPlaylistEntity.offlineID,
                title: "オフライン",
                countText: "\(cachedCount)曲"))
        }
        let playlists = (await InnerTubeData().myPlaylists()) ?? []
        entities += playlists.map {
            MusicPlaylistEntity(id: $0.id, title: $0.title,
                                countText: $0.videoCountText)
        }
        return entities
    }
}

// MARK: - 再生系

struct PlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "プレイリストを再生"
    static var description = IntentDescription(
        "選んだプレイリストをMusicで再生します。シャッフルと、アプリを開くかどうかを選べます。オフライン時はキャッシュ済みの曲だけを再生します（「オフライン」を選ぶとキャッシュ済みの曲すべてが対象です）。")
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
        "いいねした曲をMusicで再生します。シャッフルと、アプリを開くかどうかを選べます（Cookieログインが必要です）。オフライン時はキャッシュ済みの曲だけを再生します。")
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
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(.nextTrack)
        }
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
                "\(.applicationName)のプレイリストを再生",
                "\(.applicationName)で\(\.$playlist)を再生",
                "\(.applicationName)の\(\.$playlist)を再生",
                "\(.applicationName)で\(\.$playlist)をかけて",
            ],
            shortTitle: "プレイリストを再生",
            systemImageName: "music.note.list")
        AppShortcut(
            intent: ShufflePlayLikedSongsIntent(),
            phrases: [
                "\(.applicationName)でいいねした曲を再生",
                "\(.applicationName)でいいねした曲をシャッフル再生",
                "\(.applicationName)でいいねを再生",
                "\(.applicationName)でいいねした曲をかけて",
            ],
            shortTitle: "いいねした曲を再生",
            systemImageName: "heart.fill")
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
