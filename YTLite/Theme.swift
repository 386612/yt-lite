import SwiftUI
import UIKit

/// 公式アプリの配色（ライト/ダーク両対応、システム追従）
enum YTColor {
    private static func dynamic(light: UIColor, dark: UIColor) -> Color {
        Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? dark : light
        })
    }
    /// 背景 ダーク #0f0f0f / ライト #ffffff
    static let background = dynamic(light: .white,
                                    dark: UIColor(red: 0.059, green: 0.059, blue: 0.059, alpha: 1))
    /// チップ・ピル・検索欄などの面
    static let surface = dynamic(light: UIColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1),
                                 dark: UIColor(red: 0.153, green: 0.153, blue: 0.153, alpha: 1))
    /// 説明欄などの面
    static let surfaceDim = dynamic(light: UIColor(red: 0.96, green: 0.96, blue: 0.96, alpha: 1),
                                    dark: UIColor(red: 0.122, green: 0.122, blue: 0.122, alpha: 1))
    static let primaryText = dynamic(light: UIColor(red: 0.06, green: 0.06, blue: 0.06, alpha: 1),
                                     dark: .white)
    /// 補助テキスト
    static let secondaryText = dynamic(light: UIColor(red: 0.38, green: 0.38, blue: 0.38, alpha: 1),
                                       dark: UIColor(red: 0.667, green: 0.667, blue: 0.667, alpha: 1))
    static let divider = dynamic(light: UIColor(white: 0.88, alpha: 1),
                                 dark: UIColor(white: 0.2, alpha: 1))
    static let placeholder = dynamic(light: UIColor(white: 0.9, alpha: 1),
                                     dark: UIColor(white: 0.18, alpha: 1))
    static let red = Color(red: 1.0, green: 0.0, blue: 0.2)
    /// 公式のリンク・トグルON色（#3ea6ff）。RootViewのtintが
    /// primaryText（ダークで白）のため、トグルONが真っ白になっていた
    static let blue = Color(red: 0.243, green: 0.651, blue: 1.0)
}

/// 円形アバター（読み込み中はグレー円）
struct AvatarView: View {
    let url: URL?
    var size: CGFloat = 36
    var initial: String? = nil

    var body: some View {
        ZStack {
            Circle().fill(Color(white: 0.25))
            if let initial, !initial.isEmpty {
                Text(String(initial.prefix(1)))
                    .font(.system(size: size * 0.42, weight: .bold))
                    .foregroundColor(.white)
            }
            CachedImage(url: url)
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}

/// チャンネル登録ボタン（公式の白ピル / 登録済みはグレー＋ベル）
struct SubscribeButton: View {
    var isSubscribed: Bool
    var isBusy: Bool = false
    var fullWidth: Bool = false
    var action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if isSubscribed {
                    Image(systemName: "bell")
                        .font(.footnote)
                }
                Text(isSubscribed ? "登録済み" : "チャンネル登録")
                    .font(.footnote.bold())
                if isSubscribed {
                    Image(systemName: "chevron.down")
                        .font(.caption2)
                }
            }
            .foregroundColor(isSubscribed ? YTColor.primaryText : YTColor.background)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, 14)
            .padding(.vertical, fullWidth ? 10 : 8)
            .background(isSubscribed ? YTColor.surface : YTColor.primaryText)
            .cornerRadius(20)
            .opacity(isBusy ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }
}
