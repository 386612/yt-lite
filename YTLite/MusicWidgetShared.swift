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
/// 付けたIDを実際に付与する。一般アプリではInfo.plistの
/// ALTAppGroupsへ書き込まれないため、実行時に自バンドルの
/// entitlements（実行ファイルのコード署名、無ければ
/// embedded.mobileprovision）から実際のIDを読む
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

/// 配置を変えられるウィジェットの部品
enum MusicWidgetPart: String, CaseIterable {
    case artwork
    case title
    case artist
    case controls
}

struct MusicWidgetConfig: Codable, Equatable {
    var showArtwork = true
    var showTitle = true
    var showArtist = true
    var showControls = true
    var blurredBackground = true
    /// 部品の配置。キーは「サイズ.部品」
    /// （small／medium／large）、値は3列×5行の
    /// 区切り枠の番号（行×3＋列、0〜14）。
    /// 無い分はサイズごとの既定配置を使う
    var placements: [String: Int] = [:]

    init() {}

    // 保存済みの旧形式（placements無し）も読めるよう、
    // 欠けたキーは既定値で補う
    init(from decoder: Decoder) throws {
        let container = try decoder.container(
            keyedBy: CodingKeys.self)
        showArtwork = try container.decodeIfPresent(
            Bool.self, forKey: .showArtwork) ?? true
        showTitle = try container.decodeIfPresent(
            Bool.self, forKey: .showTitle) ?? true
        showArtist = try container.decodeIfPresent(
            Bool.self, forKey: .showArtist) ?? true
        showControls = try container.decodeIfPresent(
            Bool.self, forKey: .showControls) ?? true
        blurredBackground = try container.decodeIfPresent(
            Bool.self, forKey: .blurredBackground) ?? true
        placements = try container.decodeIfPresent(
            [String: Int].self, forKey: .placements) ?? [:]
    }

    static let gridColumns = 3
    static let gridRows = 5

    /// サイズごとの既定配置（従来の見た目に寄せた枠）
    static func defaultPlacement(
        part: MusicWidgetPart, sizeKey: String) -> Int {
        switch (sizeKey, part) {
        case ("small", .artwork): return 0
        case ("small", .title): return 6
        case ("small", .artist): return 9
        case ("small", .controls): return 14
        case ("large", .artwork): return 4
        case ("large", .title): return 9
        case ("large", .artist): return 12
        case ("large", .controls): return 13
        // medium（既定）
        case (_, .artwork): return 6
        case (_, .title): return 5
        case (_, .artist): return 8
        case (_, .controls): return 14
        }
    }

    func placement(part: MusicWidgetPart,
                   sizeKey: String) -> Int {
        let value = placements["\(sizeKey).\(part.rawValue)"]
            ?? Self.defaultPlacement(part: part,
                                     sizeKey: sizeKey)
        return min(max(value, 0),
                   Self.gridColumns * Self.gridRows - 1)
    }

    /// 部品を指定の枠へ移す。移動先に別の部品が居たら
    /// その部品と枠を入れ替える（重なりを作らない）
    mutating func move(part: MusicWidgetPart,
                       sizeKey: String, to cell: Int) {
        let target = min(max(cell, 0),
                         Self.gridColumns * Self.gridRows - 1)
        let source = placement(part: part, sizeKey: sizeKey)
        guard source != target else { return }
        for other in MusicWidgetPart.allCases
        where other != part {
            if placement(part: other, sizeKey: sizeKey)
                == target {
                placements["\(sizeKey).\(other.rawValue)"]
                    = source
            }
        }
        placements["\(sizeKey).\(part.rawValue)"] = target
    }
}

enum MusicWidgetStore {
    /// entitlementsに宣言するApp Group ID
    static let declaredGroupID = "group.com.386612.ytlite"
    private static let stateKey = "ytlite.musicWidgetState"

    /// ALTAppGroups（文字列または文字列配列）に入っている
    /// App Group ID候補。書く署名ツールでのみ入る
    private static var altGroupIDs: [String] {
        guard let value = Bundle.main.object(
            forInfoDictionaryKey: "ALTAppGroups") else {
            return []
        }
        if let single = value as? String, !single.isEmpty {
            return [single]
        }
        if let list = value as? [String] {
            return list.filter { !$0.isEmpty }
        }
        if let list = value as? [Any] {
            return list.compactMap { $0 as? String }
                .filter { !$0.isEmpty }
        }
        return []
    }

    private static var altGroupID: String? {
        pickGroupID(from: altGroupIDs)
    }

    /// 候補から宣言IDに対応するものを選ぶ。再署名時は
    /// 宣言ID＋チームIDの形になるため前方一致も見る。
    /// 対応が付かず候補が1件だけならそれを使う
    /// （本体・拡張とも同じ候補を持つため一致する）
    private static func pickGroupID(
        from candidates: [String]) -> String? {
        if candidates.contains(declaredGroupID) {
            return declaredGroupID
        }
        if let suffixed = candidates.first(where: {
            $0.hasPrefix(declaredGroupID + ".")
        }) {
            return suffixed
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    /// entitlements辞書からApp Group ID候補を取り出す
    private static func groupIDs(
        fromEntitlements entitlements: [String: Any]
    ) -> [String] {
        let key = "com.apple.security.application-groups"
        if let list = entitlements[key] as? [String] {
            return list.filter { !$0.isEmpty }
        }
        if let list = entitlements[key] as? [Any] {
            return list.compactMap { $0 as? String }
                .filter { !$0.isEmpty }
        }
        if let single = entitlements[key] as? String,
           !single.isEmpty {
            return [single]
        }
        return []
    }

    private static func groupIDs(
        fromPlistData data: Data,
        nestedKey: String? = nil
    ) -> [String] {
        guard let plist = try? PropertyListSerialization
            .propertyList(from: data, format: nil),
              var dict = plist as? [String: Any]
        else { return [] }
        if let nestedKey {
            guard let nested = dict[nestedKey]
                as? [String: Any] else { return [] }
            dict = nested
        }
        return groupIDs(fromEntitlements: dict)
    }

    /// embedded.mobileprovisionのEntitlementsから読む候補。
    /// プロファイルはCMS署名付きplistなので、XML部分だけ
    /// 切り出して読む（署名検証はOSの仕事で、ここでは
    /// 付与IDの読み取りだけが目的）
    private static var profileGroupIDs: [String] {
        guard let url = Bundle.main.url(
            forResource: "embedded",
            withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(
                  of: Data("<?xml".utf8)),
              let end = data.range(
                  of: Data("</plist>".utf8),
                  in: start.lowerBound..<data.endIndex)
        else { return [] }
        let xml = data[start.lowerBound..<end.upperBound]
        return groupIDs(
            fromPlistData: Data(xml), nestedKey: "Entitlements")
    }

    // MARK: 実行ファイルのentitlements読み取り

    private static func readUInt32(
        _ data: Data, at offset: Int, bigEndian: Bool
    ) -> UInt32? {
        guard offset >= 0, offset + 4 <= data.count
        else { return nil }
        var value: UInt32 = 0
        for index in 0..<4 {
            let byte = UInt32(data[offset + index])
            if bigEndian {
                value = (value << 8) | byte
            } else {
                value |= byte << UInt32(index * 8)
            }
        }
        return value
    }

    private static func readUInt64(
        _ data: Data, at offset: Int, bigEndian: Bool
    ) -> UInt64? {
        guard offset >= 0, offset + 8 <= data.count
        else { return nil }
        var value: UInt64 = 0
        for index in 0..<8 {
            let byte = UInt64(data[offset + index])
            if bigEndian {
                value = (value << 8) | byte
            } else {
                value |= byte << UInt64(index * 8)
            }
        }
        return value
    }

    /// コード署名SuperBlob内のentitlements（XML）から
    /// App Group ID候補を取り出す。DER形式しか無い場合は
    /// 空を返し、プロファイル側へフォールバックする
    private static func groupIDs(
        fromCodeSignature data: Data,
        offset: Int, size: Int
    ) -> [String] {
        // SuperBlob: magic / length / count（すべてBE）
        guard size >= 12,
              readUInt32(data, at: offset, bigEndian: true)
                == 0xfade_0cc0,
              let length = readUInt32(
                  data, at: offset + 4, bigEndian: true),
              let count = readUInt32(
                  data, at: offset + 8, bigEndian: true),
              count <= 64,
              Int(length) <= size,
              12 + Int(count) * 8 <= Int(length)
        else { return [] }
        for index in 0..<Int(count) {
            let entry = offset + 12 + index * 8
            // entitlementsスロットはtype 5
            guard readUInt32(data, at: entry, bigEndian: true)
                    == 5,
                  let blobOffset = readUInt32(
                      data, at: entry + 4, bigEndian: true)
            else { continue }
            let blob = offset + Int(blobOffset)
            guard Int(blobOffset) + 8 <= Int(length),
                  readUInt32(data, at: blob, bigEndian: true)
                    == 0xfade_7171,
                  let blobLength = readUInt32(
                      data, at: blob + 4, bigEndian: true),
                  blobLength >= 8,
                  Int(blobOffset) + Int(blobLength)
                    <= Int(length)
            else { return [] }
            let xml = data[(blob + 8)
                ..< (blob + Int(blobLength))]
            return groupIDs(fromPlistData: Data(xml))
        }
        return []
    }

    /// Mach-O 1スライス分のentitlements候補
    private static func groupIDs(
        fromMachOSlice data: Data,
        offset: Int, size: Int
    ) -> [String] {
        guard size >= 28,
              let magic = readUInt32(
                  data, at: offset, bigEndian: false)
        else { return [] }
        let bigEndian: Bool
        let headerSize: Int
        switch magic {
        case 0xfeed_facf: // MH_MAGIC_64
            bigEndian = false
            headerSize = 32
        case 0xcffa_edfe: // MH_CIGAM_64
            bigEndian = true
            headerSize = 32
        case 0xfeed_face: // MH_MAGIC
            bigEndian = false
            headerSize = 28
        case 0xcefa_edfe: // MH_CIGAM
            bigEndian = true
            headerSize = 28
        default:
            return []
        }
        guard size >= headerSize,
              let commandCount = readUInt32(
                  data, at: offset + 16,
                  bigEndian: bigEndian),
              let commandsSize = readUInt32(
                  data, at: offset + 20,
                  bigEndian: bigEndian),
              commandCount <= 512,
              headerSize + Int(commandsSize) <= size
        else { return [] }
        var command = offset + headerSize
        let commandsEnd = command + Int(commandsSize)
        for _ in 0..<Int(commandCount) {
            guard command + 8 <= commandsEnd,
                  let type = readUInt32(
                      data, at: command,
                      bigEndian: bigEndian),
                  let commandSize = readUInt32(
                      data, at: command + 4,
                      bigEndian: bigEndian),
                  commandSize >= 8,
                  command + Int(commandSize) <= commandsEnd
            else { return [] }
            // LC_CODE_SIGNATURE
            if type == 0x1d, commandSize >= 16,
               let dataOffset = readUInt32(
                   data, at: command + 8,
                   bigEndian: bigEndian),
               let dataSize = readUInt32(
                   data, at: command + 12,
                   bigEndian: bigEndian),
               Int(dataOffset) + Int(dataSize) <= size {
                return groupIDs(
                    fromCodeSignature: data,
                    offset: offset + Int(dataOffset),
                    size: Int(dataSize))
            }
            command += Int(commandSize)
        }
        return []
    }

    /// 自バンドルの実行ファイルに埋め込まれた
    /// entitlementsから読むApp Group ID候補
    private static var executableGroupIDs: [String] {
        guard let url = Bundle.main.executableURL,
              let data = try? Data(contentsOf: url),
              let magic = readUInt32(
                  data, at: 0, bigEndian: true)
        else { return [] }
        // FAT_MAGIC / FAT_MAGIC_64
        if magic == 0xcafe_babe || magic == 0xcafe_babf {
            let is64 = magic == 0xcafe_babf
            guard let count = readUInt32(
                data, at: 4, bigEndian: true),
                count <= 16
            else { return [] }
            var candidates: [String] = []
            let entrySize = is64 ? 32 : 20
            for index in 0..<Int(count) {
                let entry = 8 + index * entrySize
                let sliceOffset: Int
                let sliceSize: Int
                if is64 {
                    guard let rawOffset = readUInt64(
                        data, at: entry + 8, bigEndian: true),
                          let rawSize = readUInt64(
                              data, at: entry + 16,
                              bigEndian: true),
                          rawOffset <= UInt64(data.count),
                          rawSize <= UInt64(data.count)
                    else { continue }
                    sliceOffset = Int(rawOffset)
                    sliceSize = Int(rawSize)
                } else {
                    guard let rawOffset = readUInt32(
                        data, at: entry + 8, bigEndian: true),
                          let rawSize = readUInt32(
                              data, at: entry + 12,
                              bigEndian: true)
                    else { continue }
                    sliceOffset = Int(rawOffset)
                    sliceSize = Int(rawSize)
                }
                guard sliceOffset + sliceSize <= data.count
                else { continue }
                let found = groupIDs(
                    fromMachOSlice: data,
                    offset: sliceOffset, size: sliceSize)
                if pickGroupID(from: found) != nil {
                    return found
                }
                candidates.append(contentsOf: found)
            }
            return candidates
        }
        return groupIDs(
            fromMachOSlice: data, offset: 0, size: data.count)
    }

    /// 実際に付与されているApp Group IDと、その解決元。
    /// 実行ファイルのentitlements→プロファイル→
    /// ALTAppGroups→宣言IDの順に読む。一度だけ解決する
    private static let resolvedGroup:
        (id: String, source: String) = {
        if let id = pickGroupID(from: executableGroupIDs) {
            return (id, "entitlements")
        }
        if let id = pickGroupID(from: profileGroupIDs) {
            return (id, "profile")
        }
        if let id = altGroupID {
            return (id, "ALT")
        }
        return (declaredGroupID, "declared")
    }()

    static var groupID: String {
        resolvedGroup.id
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

    static func loadConfig(slot: Int) -> MusicWidgetConfig {
        guard let data = defaults?.data(
            forKey: "ytlite.musicWidgetConfig\(slot)"),
              let config = try? JSONDecoder().decode(
                MusicWidgetConfig.self, from: data)
        else { return MusicWidgetConfig() }
        return config
    }

    static func saveConfig(_ config: MusicWidgetConfig,
                           slot: Int) {
        guard let data = try? JSONEncoder().encode(config)
        else { return }
        defaults?.set(
            data, forKey: "ytlite.musicWidgetConfig\(slot)")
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
            "解決元=\(resolvedGroup.source)",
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
