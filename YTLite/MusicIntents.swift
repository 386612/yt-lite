import AppIntents
import Foundation

/// iOSショートカット（App Intents）連携。Music関連の操作を
/// 純正ショートカットアプリ／Siriへ出す。
///
/// 再生系はアプリを開いて実行する（openAppWhenRun）。
/// 完全に閉じた状態から音だけ鳴らすことはできないため、
/// 実行するとYTLiteが開いてMusic画面で再生が始まる。
/// 再生／一時停止・次曲・前曲はアプリを開かずに実行する
/// （再生中でプロセスが生きている場合のみ効く）。
///
/// LiveContainer等のゲスト実行では、システムがゲストアプリの
/// App Intentsを登録しない可能性があり、その場合は
/// ショートカットアプリに項目自体が出ない（実機未確認）。

/// ショートカットからMusicViewへ渡す操作。
/// キューはMusicViewの@Stateにあるため、ここでは
/// 「何を再生するか」だけを保持し、実行はMusicView側で行う
enum MusicShortcutCommand: Equatable {
    case playPlaylist(id: String, shuffle: Bool)
    case playLikedSongs(shuffle: Bool)
    case nextTrack
    case previousTrack

    /// Music画面を開く必要がある操作か
    var opensMusic: Bool {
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

struct ShufflePlayPlaylistIntent: AppIntent {
    static var title: LocalizedStringResource =
        "プレイリストをシャッフル再生"
    static var description = IntentDescription(
        "選んだプレイリストをMusicでシャッフル再生します。")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "プレイリスト")
    var playlist: MusicPlaylistEntity

    static var parameterSummary: some ParameterSummary {
        Summary("「\(\.$playlist)」をシャッフル再生")
    }

    func perform() async throws -> some IntentResult {
        let id = playlist.id
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(
                .playPlaylist(id: id, shuffle: true))
        }
        return .result()
    }
}

struct PlayPlaylistIntent: AppIntent {
    static var title: LocalizedStringResource = "プレイリストを再生"
    static var description = IntentDescription(
        "選んだプレイリストをMusicで先頭から再生します。")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "プレイリスト")
    var playlist: MusicPlaylistEntity

    static var parameterSummary: some ParameterSummary {
        Summary("「\(\.$playlist)」を再生")
    }

    func perform() async throws -> some IntentResult {
        let id = playlist.id
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(
                .playPlaylist(id: id, shuffle: false))
        }
        return .result()
    }
}

struct ShufflePlayLikedSongsIntent: AppIntent {
    static var title: LocalizedStringResource =
        "いいねした曲をシャッフル再生"
    static var description = IntentDescription(
        "いいねした曲をMusicでシャッフル再生します（Cookieログインが必要です）。")
    static let openAppWhenRun: Bool = true

    func perform() async throws -> some IntentResult {
        await MainActor.run {
            MusicShortcutCenter.shared.enqueue(
                .playLikedSongs(shuffle: true))
        }
        return .result()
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
            intent: ShufflePlayPlaylistIntent(),
            phrases: [
                "\(.applicationName)でプレイリストをシャッフル再生",
                "\(.applicationName)の\(\.$playlist)をシャッフル再生",
            ],
            shortTitle: "プレイリストをシャッフル再生",
            systemImageName: "shuffle")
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
                "\(.applicationName)でいいねした曲をシャッフル再生",
            ],
            shortTitle: "いいねした曲をシャッフル再生",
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
