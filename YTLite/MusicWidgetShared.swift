import AppIntents
import Foundation
import WidgetKit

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
    case previous
    case playPause
    case next
    case progress
}

struct MusicWidgetConfig: Codable, Equatable {
    var showArtwork = true
    var showTitle = true
    var showArtist = true
    var showPrevious = true
    var showPlayPause = true
    var showNext = true
    var showProgress = true
    /// 旧形式の操作ボタン一括表示。個別キーが無い
    /// 保存済み設定を読む時だけ、3ボタン共通の
    /// 初期値として使う
    var showControls = true
    var blurredBackground = true
    /// 背景アートワークへ重ねる黒幕の不透明度（0〜0.8）
    var backgroundDimOpacity = 0.45
    /// 部品の配置。キーは「サイズ.部品」
    /// （small／medium／large）、値は5列×9行の
    /// 区切り枠の番号（行×5＋列、0〜44）。
    /// 無い分はサイズごとの既定配置を使う
    var placements: [String: Int] = [:]
    /// 配置枠の世代。1は旧3列×5行、2は現行5列×9行。
    /// 旧保存分は読み取り時に位置を保って換算する
    var placementGridVersion = 2
    var offsets: [String: [Double]] = [:]
    /// ウィジェットでプレイリスト一覧画面を出すか。
    /// 再生中画面の一覧ボタンで立て、再生開始で下ろす。
    /// 曲が無い時はこのフラグによらず一覧を出す
    var showsPlaylistList = false
    /// サイズ別の表示ON/OFF。キーは「サイズ.部品」。
    /// 無い分は上の共通フラグを使う（旧設定の引き継ぎ）
    var visibility: [String: Bool] = [:]
    /// サイズ別のぼかし背景と黒幕。無い分は共通値
    var blurredBackgroundBySize: [String: Bool] = [:]
    var backgroundDimOpacityBySize: [String: Double] = [:]

    func isVisible(part: MusicWidgetPart,
                   sizeKey: String) -> Bool {
        if let value = visibility[
            "\(sizeKey).\(part.rawValue)"] {
            return value
        }
        switch part {
        case .artwork: return showArtwork
        case .title: return showTitle
        case .artist: return showArtist
        case .previous: return showPrevious
        case .playPause: return showPlayPause
        case .next: return showNext
        case .progress: return showProgress
        }
    }

    mutating func setVisible(_ value: Bool,
                             part: MusicWidgetPart,
                             sizeKey: String) {
        visibility["\(sizeKey).\(part.rawValue)"] = value
    }

    func blurredBackground(sizeKey: String) -> Bool {
        blurredBackgroundBySize[sizeKey]
            ?? blurredBackground
    }

    mutating func setBlurredBackground(
        _ value: Bool, sizeKey: String) {
        blurredBackgroundBySize[sizeKey] = value
    }

    func backgroundDimOpacity(sizeKey: String) -> Double {
        backgroundDimOpacityBySize[sizeKey]
            ?? backgroundDimOpacity
    }

    mutating func setBackgroundDimOpacity(
        _ value: Double, sizeKey: String) {
        backgroundDimOpacityBySize[sizeKey] = value
    }

    func offset(part: MusicWidgetPart, sizeKey: String) -> (x: Double, y: Double) {
        if let v = offsets["\(sizeKey).\(part.rawValue)"] {
            return (v.count > 0 ? v[0] : 0,
                    v.count > 1 ? v[1] : 0)
        }
        return baseOffset(part: part, sizeKey: sizeKey)
    }

    /// 保存済みのずれが無い時に効く既定のずれ。
    /// 既定配置の部品だけに効かせる。配置を保存済みの
    /// 部品にまで足すと、利用者の配置が勝手にずれる
    func baseOffset(part: MusicWidgetPart,
                    sizeKey: String) -> (x: Double, y: Double) {
        if placements["\(sizeKey).\(part.rawValue)"] != nil {
            return (0, 0)
        }
        switch part {
        case .previous, .playPause, .next:
            if placements["\(sizeKey).controls"] != nil {
                return (0, 0)
            }
        case .artwork, .title, .artist, .progress:
            break
        }
        return Self.defaultOffset(part: part, sizeKey: sizeKey)
    }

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
        showPrevious = try container.decodeIfPresent(
            Bool.self, forKey: .showPrevious) ?? showControls
        showPlayPause = try container.decodeIfPresent(
            Bool.self, forKey: .showPlayPause) ?? showControls
        showNext = try container.decodeIfPresent(
            Bool.self, forKey: .showNext) ?? showControls
        showProgress = try container.decodeIfPresent(
            Bool.self, forKey: .showProgress) ?? true
        blurredBackground = try container.decodeIfPresent(
            Bool.self, forKey: .blurredBackground) ?? true
        backgroundDimOpacity = min(max(
            try container.decodeIfPresent(
                Double.self,
                forKey: .backgroundDimOpacity) ?? 0.45,
            0), 0.8)
        placements = try container.decodeIfPresent(
            [String: Int].self, forKey: .placements) ?? [:]
        offsets = try container.decodeIfPresent(
            [String: [Double]].self, forKey: .offsets) ?? [:]
        placementGridVersion = try container.decodeIfPresent(
            Int.self, forKey: .placementGridVersion) ?? 1
        showsPlaylistList = try container.decodeIfPresent(
            Bool.self, forKey: .showsPlaylistList) ?? false
        visibility = try container.decodeIfPresent(
            [String: Bool].self, forKey: .visibility) ?? [:]
        blurredBackgroundBySize =
            try container.decodeIfPresent(
                [String: Bool].self,
                forKey: .blurredBackgroundBySize) ?? [:]
        backgroundDimOpacityBySize =
            try container.decodeIfPresent(
                [String: Double].self,
                forKey: .backgroundDimOpacityBySize) ?? [:]
    }

    static let gridColumns = 5
    static let gridRows = 9
    private static let legacyGridColumns = 3
    private static let legacyGridRows = 5

    /// 旧3列×5行の枠を、中心位置が最も近くなる
    /// 現行5列×9行の枠へ換算する（列・行とも2倍）
    private static func migratedCell(_ legacy: Int) -> Int {
        let clamped = min(
            max(legacy, 0),
            legacyGridColumns * legacyGridRows - 1)
        let column = clamped % legacyGridColumns
        let row = clamped / legacyGridColumns
        return (row * 2) * gridColumns + column * 2
    }

    /// サイズごとの既定配置。小は上からアートワーク・
    /// 曲名・アーティスト・進捗・操作、中は左に
    /// アートワーク、右列に曲名・アーティスト・操作・
    /// 進捗、大は中央アートワークの下に曲名・
    /// アーティスト・進捗・操作を積む
    static func defaultPlacement(
        part: MusicWidgetPart, sizeKey: String) -> Int {
        switch (sizeKey, part) {
        case ("small", .artwork): return 0
        case ("small", .title): return 20
        case ("small", .artist): return 30
        case ("small", .previous): return 40
        case ("small", .playPause): return 42
        case ("small", .next): return 44
        case ("small", .progress): return 37
        case ("large", .artwork): return 2
        case ("large", .title): return 25
        case ("large", .artist): return 30
        case ("large", .previous): return 41
        case ("large", .playPause): return 42
        case ("large", .next): return 43
        case ("large", .progress): return 37
        // medium（既定）
        case (_, .artwork): return 20
        case (_, .title): return 14
        case (_, .artist): return 24
        case (_, .previous): return 32
        case (_, .playPause): return 33
        case (_, .next): return 34
        case (_, .progress): return 37
        }
    }

    /// 既定配置の枠中心から、部品同士が重ならない
    /// 位置までのずれ（pt）。枠だけでは小・中の
    /// 縦方向が14pt刻みになり、進捗と操作ボタンが
    /// 必ず重なるため、既定値として持つ
    static func defaultOffset(
        part: MusicWidgetPart, sizeKey: String
    ) -> (x: Double, y: Double) {
        switch (sizeKey, part) {
        case ("small", .title): return (0, -3)
        case ("small", .artist): return (0, -7)
        case ("small", .progress): return (0, -9)
        case ("small", .artwork),
             ("small", .previous),
             ("small", .playPause),
             ("small", .next): return (0, 0)
        case ("large", .artwork): return (0, 6)
        case ("large", .title): return (0, 2)
        case ("large", .artist): return (0, 0)
        case ("large", .previous): return (1, -6)
        case ("large", .playPause): return (0, -6)
        case ("large", .next): return (-1, -6)
        case ("large", .progress): return (0, -6)
        // medium（既定）
        case (_, .title): return (-4, -9)
        case (_, .artist): return (-4, -8)
        case (_, .previous): return (-3, -12)
        case (_, .playPause): return (3, -12)
        case (_, .next): return (9, -12)
        case (_, .progress): return (64, 2)
        case (_, .artwork): return (0, 0)
        }
    }

    func placement(part: MusicWidgetPart,
                   sizeKey: String) -> Int {
        if let value = placements[
            "\(sizeKey).\(part.rawValue)"] {
            if placementGridVersion < 2 {
                return Self.migratedCell(value)
            }
            return min(max(value, 0),
                       Self.gridColumns * Self.gridRows - 1)
        }
        // 旧形式で操作ボタンを一括配置していた場合は、
        // その行へ前へ・再生・次へを並べて引き継ぐ
        if let legacy = placements["\(sizeKey).controls"] {
            // 一括配置は旧形式のみ。現行枠の行へ換算し、
            // 前へ・再生・次へを左・中・右へ並べる
            let row = Self.migratedCell(legacy)
                / Self.gridColumns
            switch part {
            case .previous:
                return row * Self.gridColumns
            case .playPause:
                return row * Self.gridColumns + 2
            case .next:
                return row * Self.gridColumns + 4
            case .artwork, .title, .artist, .progress:
                break
            }
        }
        return Self.defaultPlacement(part: part,
                                     sizeKey: sizeKey)
    }

    /// 部品を指定の枠へ移す。移動先に別の部品が居たら
    /// その部品と枠を入れ替える（重なりを作らない）
    mutating func move(part: MusicWidgetPart,
                       sizeKey: String, to cell: Int) {
        // 旧枠の保存分を現行枠へ書き換えてから移す。
        // しないと移動先だけ現行・他は旧枠として
        // 読まれ、位置がずれる
        if placementGridVersion < 2 {
            var migrated: [String: Int] = [:]
            for (key, value) in placements {
                if key.hasSuffix(".controls") {
                    // 一括配置は個別ボタンへ展開する
                    // （残すと読み取り時に二重換算になる）
                    let prefix = String(
                        key.dropLast(".controls".count))
                    let row = Self.migratedCell(value)
                        / Self.gridColumns
                    let buttons: [(MusicWidgetPart, Int)] = [
                        (.previous, 0),
                        (.playPause, 2),
                        (.next, 4),
                    ]
                    for (button, column) in buttons {
                        let buttonKey =
                            "\(prefix).\(button.rawValue)"
                        if placements[buttonKey] == nil {
                            migrated[buttonKey] =
                                row * Self.gridColumns + column
                        }
                    }
                } else {
                    migrated[key] = Self.migratedCell(value)
                }
            }
            placements = migrated
            placementGridVersion = 2
        }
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

/// ウィジェットの一覧・長押し編集へ出すプレイリスト。
/// 本体がライブラリ取得時にApp Groupへ公開する
/// （ウィジェット拡張からは本体の保存一覧を読めないため）
struct MusicWidgetPlaylist: Codable, Equatable, Identifiable {
    /// 「いいねした曲」のID（MusicのbrowseIDそのもの。
    /// 本体側MusicCacheStore.likedBrowseIDと同値）
    static let likedID = "FEmusic_liked_videos"
    /// 自動プレイリスト「オフライン」のID
    /// （本体側MusicPlaylistEntity.offlineIDと同値）
    static let offlineID = "ytlite-cached-playlist"

    var id: String
    var title: String
    /// サーバー側の曲数テキスト（「128曲」等）。不明ならnil
    var countText: String?
    /// このプレイリストに属するキャッシュ済み曲数。
    /// オフライン項目ではキャッシュ済み全曲数
    var cachedCount: Int
    /// 共有コンテナ内のアートワークファイル名。
    /// 本体がキャッシュ済み曲のアートワーク（無ければ
    /// プレイリストのサムネイル）をコピーして置く。
    /// 無い場合はアイコン表示
    var artworkFileName: String? = nil

    var iconName: String {
        if id == Self.likedID { return "heart.fill" }
        if id == Self.offlineID {
            return "arrow.down.circle.fill"
        }
        return "music.note.list"
    }

    /// 公開一覧が無い環境でも出せる固定2件
    static func fixed(id: String) -> MusicWidgetPlaylist? {
        switch id {
        case likedID:
            return MusicWidgetPlaylist(
                id: id, title: "いいねした曲",
                countText: nil, cachedCount: 0)
        case offlineID:
            return MusicWidgetPlaylist(
                id: id, title: "オフライン",
                countText: nil, cachedCount: 0)
        default:
            return nil
        }
    }
}

enum MusicWidgetStore {
    /// entitlementsに宣言するApp Group ID
    static let declaredGroupID = "group.com.386612.ytlite"
    private static let stateKey = "ytlite.musicWidgetState"
    private static let playlistsKey =
        "ytlite.musicWidgetPlaylists"
    private static let offlineModeKey =
        "ytlite.musicWidgetOfflineMode"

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

    /// 実際に付与されているApp Group ID。
    /// 実行ファイルのentitlements→プロファイル→
    /// ALTAppGroups→宣言IDの順に読む。一度だけ解決する
    static let groupID: String = {
        if let id = pickGroupID(from: executableGroupIDs) {
            return id
        }
        if let id = pickGroupID(from: profileGroupIDs) {
            return id
        }
        if let id = altGroupID {
            return id
        }
        return declaredGroupID
    }()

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

    // MARK: プレイリスト一覧・オフラインモードの公開

    static func loadPlaylists() -> [MusicWidgetPlaylist] {
        guard let data = defaults?.data(forKey: playlistsKey),
              let list = try? JSONDecoder().decode(
                [MusicWidgetPlaylist].self, from: data)
        else { return [] }
        return list
    }

    /// 公開一覧を保存する。変わった時だけtrueを返す
    /// （呼び出し側がウィジェット更新の要否に使う）
    @discardableResult
    static func savePlaylists(
        _ playlists: [MusicWidgetPlaylist]) -> Bool {
        guard let defaults,
              let data = try? JSONEncoder().encode(playlists),
              defaults.data(forKey: playlistsKey) != data
        else { return false }
        defaults.set(data, forKey: playlistsKey)
        return true
    }

    /// 長押し編集で選ばれたIDを表示用に解決する。
    /// 削除済み（公開一覧に無い）分は外し、未選択・
    /// 全滅時は「いいねした曲」「オフライン」を出す。
    // MARK: プレイリストアートワーク（共有コンテナ）

    private static var playlistArtworkDirectory: URL? {
        containerURL?.appendingPathComponent(
            "PlaylistArtwork", isDirectory: true)
    }

    private static func isSafeArtworkFileName(
        _ fileName: String) -> Bool {
        !fileName.isEmpty && !fileName.contains("/")
            && !fileName.contains("..")
    }

    /// 保存済みアートワークのURL。無ければnil
    /// （ウィジェット側はアイコン表示へ落ちる）
    static func playlistArtworkURL(
        fileName: String) -> URL? {
        guard isSafeArtworkFileName(fileName),
              let directory = playlistArtworkDirectory
        else { return nil }
        let url = directory.appendingPathComponent(fileName)
        return FileManager.default.fileExists(
            atPath: url.path) ? url : nil
    }

    /// アートワークを共有コンテナへ置く。
    /// 内容が変わった時だけtrueを返す
    @discardableResult
    static func savePlaylistArtwork(
        _ data: Data, fileName: String) -> Bool {
        guard isSafeArtworkFileName(fileName),
              let directory = playlistArtworkDirectory
        else { return false }
        let url = directory.appendingPathComponent(fileName)
        if let existing = try? Data(contentsOf: url),
           existing == data {
            return false
        }
        do {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// 公開一覧に無いプレイリストのアートワークを消す
    static func prunePlaylistArtwork(
        keeping fileNames: Set<String>) {
        guard let directory = playlistArtworkDirectory,
              let names = try? FileManager.default
                .contentsOfDirectory(atPath: directory.path)
        else { return }
        for name in names where !fileNames.contains(name) {
            try? FileManager.default.removeItem(
                at: directory.appendingPathComponent(name))
        }
    }

    /// 長押し編集で選ばれたIDを表示用に解決する。
    /// 削除済み（公開一覧に無い）分は外し、未選択・
    /// 全滅時は「いいねした曲」「オフライン」を出す。
    /// 件数はサイズ別上限（小2・中3・大6）へ絞る
    static func resolvedPlaylists(
        selectedIDs: [String],
        limit: Int = 2) -> [MusicWidgetPlaylist] {
        let published = loadPlaylists()
        func lookup(_ id: String) -> MusicWidgetPlaylist? {
            published.first { $0.id == id }
                ?? MusicWidgetPlaylist.fixed(id: id)
        }
        var seen = Set<String>()
        let selected = selectedIDs.compactMap(lookup)
            .filter { seen.insert($0.id).inserted }
        if !selected.isEmpty {
            return Array(selected.prefix(max(1, limit)))
        }
        return [MusicWidgetPlaylist.likedID,
                MusicWidgetPlaylist.offlineID]
            .compactMap(lookup)
    }

    /// オフラインモード設定（本体側Settings）の公開値。
    /// 圏外判定はウィジェット側でNWPathMonitorでも見る
    static func loadOfflineMode() -> Bool {
        defaults?.bool(forKey: offlineModeKey) ?? false
    }

    @discardableResult
    static func saveOfflineMode(_ enabled: Bool) -> Bool {
        guard let defaults,
              defaults.bool(forKey: offlineModeKey) != enabled
        else { return false }
        defaults.set(enabled, forKey: offlineModeKey)
        return true
    }

    /// ウィジェットの一覧表示フラグを切り替える
    static func setShowsPlaylistList(_ show: Bool, slot: Int) {
        var config = loadConfig(slot: slot)
        guard config.showsPlaylistList != show else { return }
        config.showsPlaylistList = show
        saveConfig(config, slot: slot)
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

}

// MARK: - 操作（ウィジェットのボタン）

enum MusicWidgetAction {
    case togglePlayPause
    case nextTrack
    case previousTrack
    /// プレイリスト再生開始（曲が無くても実行する。
    /// IDはいいね／オフライン／通常プレイリスト共通）
    case playPlaylist(id: String, shuffle: Bool)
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

/// ウィジェットの一覧からプレイリストを再生する。
/// AudioPlaybackIntentとして本体プロセスで実行され、
/// 本体側ハンドラがMusicShortcutCommandへ橋渡しする
struct MusicWidgetPlayPlaylistIntent: AudioPlaybackIntent {
    static var title: LocalizedStringResource =
        "プレイリストを再生"
    static var isDiscoverable = false
    static let openAppWhenRun: Bool = false

    #if compiler(>=6.2)
    @available(iOS 26.0, *)
    static var supportedModes: IntentModes {
        [.background]
    }
    #endif

    @Parameter(title: "プレイリストID")
    var playlistID: String
    @Parameter(title: "シャッフル")
    var shuffle: Bool
    @Parameter(title: "スロット")
    var slot: Int

    init() {
        playlistID = ""
        shuffle = false
        slot = 1
    }

    init(playlistID: String, shuffle: Bool, slot: Int) {
        self.playlistID = playlistID
        self.shuffle = shuffle
        self.slot = slot
    }

    func perform() async throws -> some IntentResult {
        let startedAt = Date()
        await MusicWidgetActionHandler.perform(
            .playPlaylist(id: playlistID, shuffle: shuffle))
        // 再生開始前に戻るとプロセスが止められ得るため、
        // 状態スナップショットへ新しい曲が載るまで待つ
        // （最大約10秒。曲取得失敗時はそのまま戻り、
        // 一覧画面に留まる）
        for _ in 0..<50 {
            if let state = MusicWidgetStore.load(),
               state.hasTrack,
               state.updatedAt >= startedAt
                   .addingTimeInterval(-1) {
                MusicWidgetStore.setShowsPlaylistList(
                    false, slot: slot)
                WidgetCenter.shared.reloadAllTimelines()
                break
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        return .result()
    }
}

/// ウィジェットの一覧／再生中画面を切り替える。
/// 再生自体には触らない（拡張プロセスで完結する）
struct MusicWidgetShowListIntent: AppIntent {
    static var title: LocalizedStringResource =
        "プレイリスト一覧の表示切替"
    static var isDiscoverable = false

    @Parameter(title: "スロット")
    var slot: Int
    @Parameter(title: "一覧を表示")
    var show: Bool

    init() {
        slot = 1
        show = true
    }

    init(slot: Int, show: Bool) {
        self.slot = slot
        self.show = show
    }

    func perform() async throws -> some IntentResult {
        MusicWidgetStore.setShowsPlaylistList(show, slot: slot)
        WidgetCenter.shared.reloadAllTimelines()
        return .result()
    }
}

// MARK: - 長押し編集（表示するプレイリストの選択）

/// 編集画面で選ぶプレイリスト。候補は本体がApp Groupへ
/// 公開した一覧＋固定2件（いいねした曲／オフライン）
struct MusicWidgetPlaylistEntity: AppEntity {
    var id: String
    var title: String
    var countText: String?

    static var typeDisplayRepresentation:
        TypeDisplayRepresentation {
        "プレイリスト"
    }
    static var defaultQuery = MusicWidgetPlaylistQuery()

    init(playlist: MusicWidgetPlaylist) {
        id = playlist.id
        title = playlist.title
        countText = playlist.countText
    }

    var displayRepresentation: DisplayRepresentation {
        let icon = MusicWidgetPlaylist.fixed(id: id) != nil
            ? (id == MusicWidgetPlaylist.likedID
                ? "heart.fill" : "arrow.down.circle.fill")
            : "music.note.list"
        // 動的なプレイリスト名はstringLiteralで渡す
        // （本体側MusicPlaylistEntityと同じ理由）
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

struct MusicWidgetPlaylistQuery: EntityQuery {
    /// 候補一覧。公開一覧がまだ無ければ固定2件だけ出す
    private func candidates() -> [MusicWidgetPlaylist] {
        let published = MusicWidgetStore.loadPlaylists()
        if !published.isEmpty { return published }
        return [MusicWidgetPlaylist.likedID,
                MusicWidgetPlaylist.offlineID]
            .compactMap { MusicWidgetPlaylist.fixed(id: $0) }
    }

    func entities(for identifiers: [String]) async throws
        -> [MusicWidgetPlaylistEntity] {
        let all = candidates()
        // 削除済みプレイリストは解決しない
        // （表示側でも外れる）。要求順を保つ
        return identifiers.compactMap { id in
            all.first { $0.id == id }
                .map { MusicWidgetPlaylistEntity(playlist: $0) }
        }
    }

    func suggestedEntities() async throws
        -> [MusicWidgetPlaylistEntity] {
        candidates().map {
            MusicWidgetPlaylistEntity(playlist: $0)
        }
    }
}

/// 長押し→「ウィジェットを編集」で表示する
/// プレイリストを選ぶ。未選択時は固定2件を出すため、
/// 既定値は空配列にする
struct MusicWidgetConfigurationIntent:
    WidgetConfigurationIntent {
    static var title: LocalizedStringResource =
        "プレイリストを選択"
    static var description = IntentDescription(
        "ウィジェットの一覧に表示するプレイリストを選びます（小は2件、中は3件、大は6件まで表示）。")
    static var isDiscoverable = false

    // WidgetConfigurationIntentのパラメータは
    // Optionalでなければならない（未選択はnil）
    @Parameter(title: "プレイリスト")
    var playlists: [MusicWidgetPlaylistEntity]?

    init() {
        playlists = nil
    }

    func perform() async throws -> some IntentResult {
        .result()
    }
}
