import AppIntents
import Foundation

/// Musicウィジェットと本体アプリで共有する定義。
/// このファイルは本体・ウィジェット拡張の両ターゲットで
/// コンパイルする（project.yml参照）ため、本体側の型
/// （PlaybackSession等）には依存しない。
///
/// 再生状態の受け渡しはApp GroupのUserDefaults＋共有
/// コンテナのアートワークファイル。App Groupが署名時に
/// 剥がされた環境（無料証明書のESign等）では共有できず、
/// ウィジェットはプレースホルダ表示になる。操作ボタンは
/// AudioPlaybackIntentのため本体プロセスで実行され、
/// App Groupが無くても効く可能性がある。
///
/// AltStore／SideStoreは再署名時にApp GroupへチームIDを
/// 付けたIDを実際に付与し、Info.plistのALTAppGroupsへ
/// 書き込む。そのため実行時はALTAppGroupsを優先して読む
/// （宣言したIDそのままだと共有コンテナが一致しない）。

/// ウィジェットへ出す再生状態のスナップショット
struct MusicWidgetState: Codable, Equatable {
    var hasTrack = false
    var title = ""
    var artist = ""
    var isPlaying = false
    /// 曲長（秒）。0なら不明
    var duration: Double = 0
    /// updatedAt時点の再生位置（秒）
    var elapsed: Double = 0
    var updatedAt = Date.distantPast
    /// 共有コンテナ内のアートワークファイル名
    var artworkFileName: String?

    /// 現在の推定再生位置。再生中はupdatedAtからの
    /// 経過分を足す（ウィジェットは毎秒更新できないため）
    func estimatedElapsed(at date: Date) -> Double {
        guard hasTrack else { return 0 }
        var value = elapsed
        if isPlaying {
            value += max(0, date.timeIntervalSince(updatedAt))
        }
        if duration > 0 {
            value = min(value, duration)
        }
        return max(0, value)
    }
}

enum MusicWidgetStore {
    /// entitlementsに宣言するApp Group ID
    static let declaredGroupID = "group.com.386612.ytlite"
    private static let stateKey = "ytlite.musicWidgetState"

    /// ALTAppGroups（文字列または文字列配列）に入っている
    /// App Group ID。AltStore／SideStore再署名時のみ入る
    private static var altGroupID: String? {
        guard let value = Bundle.main.object(
            forInfoDictionaryKey: "ALTAppGroups") else {
            return nil
        }
        if let single = value as? String, !single.isEmpty {
            return single
        }
        if let list = value as? [String],
           let first = list.first(where: { !$0.isEmpty }) {
            return first
        }
        if let list = value as? [Any] {
            for item in list {
                if let text = item as? String,
                   !text.isEmpty {
                    return text
                }
            }
        }
        return nil
    }

    /// 実際に付与されているApp Group ID。
    /// AltStore／SideStore再署名時はALTAppGroups分を優先する
    static var groupID: String {
        altGroupID ?? declaredGroupID
    }

    private static var defaults: UserDefaults? {
        UserDefaults(suiteName: groupID)
    }

    /// アートワーク置き場の共有コンテナ。
    /// App Groupが付与されていない環境ではnil
    static var containerURL: URL? {
        FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: groupID)
    }

    static func load() -> MusicWidgetState? {
        guard let data = defaults?.data(forKey: stateKey)
        else { return nil }
        return try? JSONDecoder().decode(
            MusicWidgetState.self, from: data)
    }

    /// 保存して読み戻しまで確認する。App Groupが剥がれた
    /// 環境では無言で失敗していたため、成否を返して
    /// 本体側の診断（設定→診断→Musicウィジェット）へ出す。
    /// 読み戻し一致は本体側に書けたことの確認で、
    /// ウィジェットと共有できているかはcontainerの有無で見る
    @discardableResult
    static func save(_ state: MusicWidgetState) -> Bool {
        guard let defaults,
              let data = try? JSONEncoder().encode(state)
        else { return false }
        defaults.set(data, forKey: stateKey)
        guard let loaded = load(),
              loaded.hasTrack == state.hasTrack,
              loaded.isPlaying == state.isPlaying,
              abs(loaded.updatedAt
                  .timeIntervalSince(state.updatedAt)) < 1
        else { return false }
        return true
    }

    /// 診断用の要約（曲名・IDは含めない）。
    /// groupIDと共有コンテナの有無で、署名時に
    /// App Groupが剥がれているかを切り分ける
    static func diagnosticSummary() -> String {
        var parts = [
            "group=\(groupID)",
            "ALTAppGroups=\(altGroupID == nil ? "無" : "有")",
            "defaults=\(defaults == nil ? "無" : "有")",
            "container=\(containerURL == nil ? "無" : "有")",
        ]
        if let state = load() {
            let age = Int(Date()
                .timeIntervalSince(state.updatedAt))
            parts.append(
                "保存状態=有 hasTrack=\(state.hasTrack)"
                + " isPlaying=\(state.isPlaying)"
                + " \(max(0, age))秒前")
        } else {
            parts.append("保存状態=無")
        }
        return parts.joined(separator: " ")
    }
}

// MARK: - 操作（ウィジェットのボタン）

enum MusicWidgetAction {
    case togglePlayPause
    case nextTrack
    case previousTrack
}

/// 操作の実行先。本体側（PlaybackSession）が登録する。
/// ウィジェット拡張プロセスでは登録されず、Intent自体が
/// AudioPlaybackIntentとして本体プロセスで実行されるため
/// こちらが呼ばれる
@MainActor
enum MusicWidgetActionHandler {
    static var handler: ((MusicWidgetAction) -> Void)?

    /// コールド起動直後はセッション登録が間に合わない
    /// 場合があるため、短時間だけ登録を待つ
    static func perform(_ action: MusicWidgetAction) async {
        for _ in 0..<15 {
            if let handler {
                handler(action)
                return
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
    }
}

struct MusicWidgetToggleIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource =
        "Musicの再生／一時停止"
    static var isDiscoverable = false
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background]
    }
    #endif

    func perform() async throws -> some IntentResult {
        await MusicWidgetActionHandler.perform(.togglePlayPause)
        return .result()
    }
}

struct MusicWidgetNextIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Musicの次の曲"
    static var isDiscoverable = false
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background]
    }
    #endif

    func perform() async throws -> some IntentResult {
        await MusicWidgetActionHandler.perform(.nextTrack)
        return .result()
    }
}

struct MusicWidgetPreviousIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource = "Musicの前の曲"
    static var isDiscoverable = false
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background]
    }
    #endif

    func perform() async throws -> some IntentResult {
        await MusicWidgetActionHandler.perform(.previousTrack)
        return .result()
    }
}
