import Foundation

/// 日本語表記の整形ヘルパー（公式アプリの表示に寄せる）
enum Format {

    /// 1234567 -> "123万" / 123456789 -> "1.2億" / 999 -> "999"
    /// 英語設定では公式英語表記（1.2M / 345K）に切り替える
    static func compactCount(_ value: Int64) -> String {
        let v = Double(value)
        // 単位は小さい順。丸めた結果が次の単位へ届く場合は
        // 繰り上げる（999,999を「1000K」、99,999,999を
        // 「10000万」と出さないため）。最後の単位は繰り上げ先が
        // 無いのでそのまま出す
        let units: [(divisor: Double, suffix: String,
                     promoteAt: Double?)] =
            Settings.isEnglish
            ? [(1_000, "K", 1_000), (1_000_000, "M", 1_000),
               (1_000_000_000, "B", nil)]
            : [(10_000, "万", 10_000), (100_000_000, "億", nil)]
        for (index, unit) in units.enumerated()
        where v >= unit.divisor {
            let isLastApplicable = index == units.count - 1
                || v < units[index + 1].divisor
            guard isLastApplicable else { continue }
            let scaled = v / unit.divisor
            if let promoteAt = unit.promoteAt,
               Double(trimZero(scaled)) ?? 0 >= promoteAt {
                let next = units[index + 1]
                return trimZero(v / next.divisor) + next.suffix
            }
            return trimZero(scaled) + unit.suffix
        }
        // 公式は千の位もそのまま数字で出すことが多い
        return "\(value)"
    }

    private static func trimZero(_ v: Double) -> String {
        if v >= 100 { return String(format: "%.0f", v) }
        let s = String(format: "%.1f", v)
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }

    /// 公式ホーム方式の視聴回数表記（「▷ 374万」）。
    /// 「回視聴」は付けない
    static func viewCountText(_ value: Int64?) -> String? {
        guard let value else { return nil }
        return "▷ " + compactCount(value)
    }

    /// サーバー表記「1,467,560 回視聴」を公式ホームの
    /// 短縮表記「▷ 146万」に統一する。
    /// ライブ視聴中表記はそのまま。
    static func normalizeViewCountText(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        if Settings.isEnglish {
            // サーバー表記は日本語（hl=ja）のため数値だけ抜いて
            // 英語表記に組み直す。「146万回視聴」「1.2億回視聴」対応
            if let value = parseJapaneseCount(text) {
                return viewCountText(value)
            }
            return text
        }
        if text.contains("視聴中") {
            return text.replacingOccurrences(of: " ", with: "")
        }
        if let value = parseJapaneseCount(text),
           text.contains("視聴") || text.contains("回")
            || text.contains("万") || text.contains("億")
            || text.allSatisfy({ $0.isNumber || $0 == "," }) {
            return viewCountText(value)
        }
        return text
    }

    /// 「146万」「1.2億」「1,467,560」等から数値を復元する
    private static func parseJapaneseCount(_ text: String) -> Int64? {
        let cleaned = text.replacingOccurrences(of: ",", with: "")
        var number = ""
        var multiplier: Double = 1
        for ch in cleaned {
            if ch.isNumber || ch == "." {
                number.append(ch)
            } else if ch == "万" {
                multiplier = 10_000
                break
            } else if ch == "億" {
                multiplier = 100_000_000
                break
            } else if !number.isEmpty {
                break
            }
        }
        guard let value = Double(number), value.isFinite,
              value * multiplier < 9e18 else { return nil }
        return Int64(value * multiplier)
    }

    /// 表示文字列（「1.2万」「3.4K」「1,234」等）から
    /// 数値を復元する。いいね順の並べ替え用
    static func countValue(_ text: String?) -> Int64 {
        guard let text, !text.isEmpty else { return 0 }
        if let value = parseJapaneseCount(text),
           text.contains("万") || text.contains("億") {
            return value
        }
        let cleaned = text.replacingOccurrences(of: ",", with: "")
        var number = ""
        var multiplier: Double = 1
        for ch in cleaned {
            if ch.isNumber || ch == "." {
                number.append(ch)
            } else if ch == "K" || ch == "k" {
                multiplier = 1_000
                break
            } else if ch == "M" || ch == "m" {
                multiplier = 1_000_000
                break
            } else if ch == "B" || ch == "b" {
                multiplier = 1_000_000_000
                break
            } else if !number.isEmpty {
                break
            }
        }
        guard let value = Double(number), value.isFinite,
              value * multiplier < 9e18 else { return 0 }
        return Int64(value * multiplier)
    }

    /// 「チャンネル登録者数 1,234,567人」「12,345」等も万/億表記に寄せる
    static func normalizeCountText(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        if Settings.isEnglish {
            let isSubscribers = text.contains("チャンネル登録者数")
            if let value = parseJapaneseCount(text) {
                let count = compactCount(value)
                return isSubscribers ? count + " subscribers" : count
            }
            return text
        }
        if text.contains("万") || text.contains("億") { return text }
        // 数字列（カンマ含む）を短縮表記に置換
        var result = ""
        var digits = ""
        func flush() {
            if let value = Int64(digits), value >= 10_000 {
                result += compactCount(value)
            } else {
                result += digits
            }
            digits = ""
        }
        for ch in text {
            if ch.isNumber || ch == "," {
                if ch != "," { digits.append(ch) }
            } else {
                flush()
                result.append(ch)
            }
        }
        flush()
        return result
    }

    /// 表示用（テキスト優先、無ければ数値から）
    /// 「3 年前」のような空白入り相対表記を本家表記「3年前」に寄せる
    private static let publishedRegex = try? NSRegularExpression(
        pattern: #"([0-9])\s+(秒|分|時間|日|週間|か月|ヶ月|年)前"#)

    /// 配信・プレミア公開の開始予定表記。
    /// 例:「今日 19:00 開始予定」「12月27日 19:00 開始予定」
    static func scheduledStartText(_ date: Date) -> String {
        let calendar = Calendar.current
        let time = date.formatted(date: .omitted, time: .shortened)
        let day: String
        if calendar.isDateInToday(date) {
            day = L("今日")
        } else if calendar.isDateInTomorrow(date) {
            day = L("明日")
        } else {
            day = date.formatted(.dateTime.month().day())
        }
        return "\(day) \(time) " + L("開始予定")
    }

    static func normalizePublishedText(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        if Settings.isEnglish {
            // 「3年前」「2時間前」等を英語表記に変換する。
            // 変換できない表記（配信日時等）はそのまま返す
            let units: [(String, String)] = [
                ("秒", "second"), ("分", "minute"), ("時間", "hour"),
                ("日", "day"), ("週間", "week"), ("か月", "month"),
                ("ヶ月", "month"), ("年", "year"),
            ]
            let trimmed = text.replacingOccurrences(of: " ", with: "")
            for (ja, en) in units where trimmed.hasSuffix(ja + "前") {
                let number = trimmed.dropLast(ja.count + 1)
                if let value = Int(number) {
                    return "\(value) \(en)\(value == 1 ? "" : "s") ago"
                }
            }
            return text
        }
        guard let regex = publishedRegex else { return text }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1$2前")
    }

    /// 「3時間前」「2 days ago」等の相対表記から投稿日時の
    /// 推定値を返す。表記の粒度ぶんの誤差がある（「3時間前」は
    /// 実際には3〜4時間前）。取れない表記はnil
    static func estimatedPublishedDate(text: String?,
                                       now: Date = Date()) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        let units: [(String, TimeInterval)] = [
            ("週間", 7 * 86400), ("か月", 30 * 86400),
            ("ヶ月", 30 * 86400), ("時間", 3600),
            ("秒", 1), ("分", 60), ("日", 86400), ("年", 365 * 86400),
            ("second", 1), ("minute", 60), ("hour", 3600),
            ("day", 86400), ("week", 7 * 86400),
            ("month", 30 * 86400), ("year", 365 * 86400),
        ]
        // 数字の直後に単位＋相対接尾辞（前／ago）が来る箇所を
        // 探す（「配信開始: 3時間前」等も拾う）。接尾辞を
        // 必須にしないと「2024年1月1日」の「2024年」を
        // 「2024年前」と誤読する
        var number = ""
        var index = text.startIndex
        while index < text.endIndex {
            let ch = text[index]
            if ch.isNumber {
                number.append(ch)
            } else if !number.isEmpty {
                let rest = text[index...].drop(while: { $0 == " " })
                for (unit, seconds) in units where rest.hasPrefix(unit) {
                    var suffix = rest.dropFirst(unit.count)
                        .drop(while: { $0 == " " })
                    // 英語の複数形（"3 days ago"）
                    if suffix.hasPrefix("s") {
                        suffix = suffix.dropFirst()
                            .drop(while: { $0 == " " })
                    }
                    guard suffix.hasPrefix("前")
                        || suffix.lowercased().hasPrefix("ago")
                    else { continue }
                    guard let value = Double(number) else { return nil }
                    return now.addingTimeInterval(-value * seconds)
                }
                number = ""
            }
            index = text.index(after: index)
        }
        return nil
    }

    static func viewCountDisplay(text: String?, value: Int64?) -> String? {
        if let text, !text.contains("視聴"), !text.contains("回"),
           !text.contains("万"), !text.contains("億"),
           let value {
            return viewCountText(value)
        }
        return normalizeViewCountText(text) ?? viewCountText(value)
    }

    /// "3日前" "2時間前" "5分前" "1年前" など
    static func relativeTime(_ date: Date?) -> String? {
        guard let date else { return nil }
        let seconds = Int(Date().timeIntervalSince(date))
        if Settings.isEnglish {
            if seconds < 60 { return "Just now" }
            let minutes = seconds / 60
            if minutes < 60 {
                return "\(minutes) minute\(minutes == 1 ? "" : "s") ago"
            }
            let hours = minutes / 60
            if hours < 24 {
                return "\(hours) hour\(hours == 1 ? "" : "s") ago"
            }
            let days = hours / 24
            if days < 7 {
                return "\(days) day\(days == 1 ? "" : "s") ago"
            }
            if days < 30 {
                let weeks = days / 7
                return "\(weeks) week\(weeks == 1 ? "" : "s") ago"
            }
            if days < 365 {
                let months = days / 30
                return "\(months) month\(months == 1 ? "" : "s") ago"
            }
            let years = days / 365
            return "\(years) year\(years == 1 ? "" : "s") ago"
        }
        if seconds < 60 { return "たった今" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes) 分前" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) 時間前" }
        let days = hours / 24
        if days < 7 { return "\(days) 日前" }
        if days < 30 { return "\(days / 7) 週間前" }
        if days < 365 { return "\(days / 30) か月前" }
        return "\(days / 365) 年前"
    }

    /// 秒 -> "12:34" / "1:02:03"
    static func duration(_ seconds: Int?) -> String? {
        guard let seconds, seconds > 0 else { return nil }
        let h = seconds / 3600
        let m = (seconds % 3600) / 60
        let s = seconds % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    private static let byteFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        return formatter
    }()

    /// 123456789 -> "123 MB"（ダウンロード容量・空き容量表示用）
    static func fileSize(_ bytes: Int64) -> String {
        // ByteCountFormatterにlocale指定は無い（システムlocaleに従う）
        return byteFormatter.string(fromByteCount: bytes)
    }

    /// 再生位置表示用（Double 秒）
    static func timeLabel(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0,
              seconds < 31_536_000 else { return "0:00" }
        return duration(Int(seconds)) ?? "0:00"
    }

}
