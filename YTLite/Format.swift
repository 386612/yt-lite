import Foundation

/// 日本語表記の整形ヘルパー（公式アプリの表示に寄せる）
enum Format {

    /// 1234567 -> "123万" / 123456789 -> "1.2億" / 999 -> "999"
    static func compactCount(_ value: Int64) -> String {
        let v = Double(value)
        if value >= 100_000_000 {
            return trimZero(v / 100_000_000) + "億"
        }
        if value >= 10_000 {
            return trimZero(v / 10_000) + "万"
        }
        if value >= 1_000 {
            // 公式は千の位もそのまま数字で出すことが多い
            return "\(value)"
        }
        return "\(value)"
    }

    private static func trimZero(_ v: Double) -> String {
        if v >= 100 { return String(format: "%.0f", v) }
        let s = String(format: "%.1f", v)
        return s.hasSuffix(".0") ? String(s.dropLast(2)) : s
    }

    static func viewCountText(_ value: Int64?) -> String? {
        guard let value else { return nil }
        return compactCount(value) + "回視聴"
    }

    /// サーバー表記「1,467,560 回視聴」を公式の短縮表記「146万回視聴」に統一する。
    /// 既に万/億表記・ライブ視聴中表記はそのまま（空白だけ除去）。
    static func normalizeViewCountText(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        if text.contains("万") || text.contains("億") || text.contains("視聴中") {
            return text.replacingOccurrences(of: " ", with: "")
        }
        let digits = text.filter { $0.isNumber }
        guard let value = Int64(digits), text.contains("視聴") else { return text }
        return compactCount(value) + "回視聴"
    }

    /// 「チャンネル登録者数 1,234,567人」「12,345」等も万/億表記に寄せる
    static func normalizeCountText(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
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

    static func normalizePublishedText(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        guard let regex = publishedRegex else { return text }
        return regex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..., in: text),
            withTemplate: "$1$2前")
    }

    static func viewCountDisplay(text: String?, value: Int64?) -> String? {
        normalizeViewCountText(text) ?? viewCountText(value)
    }

    static func subscriberText(_ value: Int64?) -> String? {
        guard let value else { return nil }
        return "チャンネル登録者数 " + compactCount(value) + "人"
    }

    /// "3日前" "2時間前" "5分前" "1年前" など
    static func relativeTime(_ date: Date?) -> String? {
        guard let date else { return nil }
        let seconds = Int(Date().timeIntervalSince(date))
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
        byteFormatter.string(fromByteCount: bytes)
    }

    /// 再生位置表示用（Double 秒）
    static func timeLabel(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        return duration(Int(seconds)) ?? "0:00"
    }

    /// ISO8601 duration "PT1H2M3S" -> 秒
    static func parseISO8601Duration(_ text: String) -> Int? {
        // P#DT#H#M#S 形式（日を跨ぐものは稀だが一応対応）
        var rest = text
        guard rest.hasPrefix("P") else { return nil }
        rest.removeFirst()
        var total = 0
        var number = ""
        var inTime = false
        for ch in rest {
            if ch.isNumber {
                number.append(ch)
                continue
            }
            let n = Int(number) ?? 0
            number = ""
            switch ch {
            case "T": inTime = true
            case "D": total += n * 86400
            case "W": total += n * 604800
            case "H": total += n * 3600
            case "M": total += inTime ? n * 60 : n * 2592000
            case "S": total += n
            default: break
            }
        }
        return total
    }

    // Formatter生成は重いので使い回す
    private static let isoFraction: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private static let isoPlain: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    static func parseDate(_ text: String?) -> Date? {
        guard let text else { return nil }
        if let d = isoFraction.date(from: text) { return d }
        return isoPlain.date(from: text)
    }
}
