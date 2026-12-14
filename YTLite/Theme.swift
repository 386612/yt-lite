import SwiftUI

/// 公式アプリのダークテーマ配色に寄せた定数
enum YTColor {
    /// 背景 #0f0f0f
    static let background = Color(red: 0.059, green: 0.059, blue: 0.059)
    /// チップ・ピル・検索欄などの面 #272727
    static let surface = Color(red: 0.153, green: 0.153, blue: 0.153)
    /// 説明欄などの一段暗い面 #1f1f1f
    static let surfaceDim = Color(red: 0.122, green: 0.122, blue: 0.122)
    /// 補助テキスト #aaaaaa
    static let secondaryText = Color(red: 0.667, green: 0.667, blue: 0.667)
    /// 区切り線
    static let divider = Color(white: 0.2)
    /// プレースホルダ
    static let placeholder = Color(white: 0.18)
    static let red = Color(red: 1.0, green: 0.0, blue: 0.2)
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
            .foregroundColor(isSubscribed ? .white : .black)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .padding(.horizontal, 14)
            .padding(.vertical, fullWidth ? 10 : 8)
            .background(isSubscribed ? YTColor.surface : Color.white)
            .cornerRadius(20)
            .opacity(isBusy ? 0.5 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
    }
}
