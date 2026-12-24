import SwiftUI

/// スクロール連動で畳むヘッダーの共通部品。
/// チャンネルページ（プロフィール＋タブ行）と登録タブ
/// （アバター行＋チップ行）で同じ処理を使う。
/// 一覧は画面全体をスクロールし、先頭にヘッダー高さ分の
/// 余白を持つ。ヘッダーはその余白へ重ねて置き、
/// スクロール時は一覧と同速度で上へずれる（同じ一枚に
/// 見える）。プル時は畳み量0でヘッダーは止まり、
/// 一覧だけ下がって境目にスピナーが出る（2枚に分かれる）。
/// 以前はヘッダーの高さ自体を縮めていたため、スクロール
/// 領域の上端も上がって一覧だけ2倍速で動き、一体感が
/// 無かった

/// ヘッダーの自然な高さ。画面名で区別する
/// （登録タブの上にチャンネルページが重なるため）
private struct CollapsingHeaderHeightKey: PreferenceKey {
    struct Entry: Equatable {
        var name: String
        var height: CGFloat
    }
    typealias Value = Entry?
    static var defaultValue: Value = nil
    static func reduce(value: inout Value, nextValue: () -> Value) {
        if let next = nextValue() {
            value = next
        }
    }
}

/// 畳み状態。offsetは畳みに効く範囲（-高さ〜0）へ
/// 丸めて保持する。生の位置を保持すると畳み切った後・
/// プル中も毎フレーム状態が変わり、画面全体が
/// 再計算され続けるため
final class CollapsingHeaderState: ObservableObject {
    let name: String
    @Published private(set) var height: CGFloat = 0
    @Published private(set) var offset: CGFloat = 0

    init(name: String) {
        self.name = name
    }

    /// スクロール量に応じた畳み量。プル時（offsetが正）は
    /// 0で固定され、一覧だけが下がる
    var collapse: CGFloat {
        guard height > 0 else { return 0 }
        return min(max(-offset, 0), height)
    }

    func updateHeight(_ newHeight: CGFloat) {
        guard newHeight > 0, newHeight != height else { return }
        // 畳み切っていた場合は新しい高さでも畳み切った
        // ままにする（高さが増えた時に一部だけ再表示
        // されないように）。高さが分かる前にスクロール
        // していた分もここで丸める
        let wasCollapsed = height > 0 && offset <= -height
        height = newHeight
        offset = wasCollapsed
            ? -newHeight
            : min(max(offset, -newHeight), 0)
    }

    /// スクロール量（最上部で0、プルで負）を受け取る。
    /// プル時は畳み量0のままヘッダーが止まる
    func updateScroll(_ amount: CGFloat) {
        guard height > 0 else { return }
        let clamped = min(max(-amount, -height), 0)
        // 両端（完全表示・完全畳み）は誤差なく合わせる
        if abs(clamped - offset) > 0.5
            || clamped == 0
            || clamped == -height {
            offset = clamped
        }
    }
}

/// 畳むヘッダー本体。一覧の先頭余白へ重ねて置き、
/// スクロール量だけ上へずらす（高さは変えない）。
/// 一覧が下を通るため背景は不透明にする
struct CollapsingHeader<Content: View>: View {
    @ObservedObject var state: CollapsingHeaderState
    @ViewBuilder var content: () -> Content

    var body: some View {
        content()
            .fixedSize(horizontal: false, vertical: true)
            .offset(y: -state.collapse)
            .background {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: CollapsingHeaderHeightKey.self,
                        value: .init(name: state.name,
                                     height: geo.size.height))
                }
            }
            .background(YTColor.background)
            // 畳み切ったらタップ判定を残さない
            .allowsHitTesting(state.collapse < state.height)
            .onPreferenceChange(CollapsingHeaderHeightKey.self) {
                guard let value = $0, value.name == state.name
                else { return }
                state.updateHeight(value.height)
            }
    }
}

extension View {
    /// 一覧のScrollViewに付ける。スクロール量を直接受け取り、
    /// アンカー計測はしない（iOS 18以降）
    func collapsingHeaderScroll(
        _ state: CollapsingHeaderState
    ) -> some View {
        onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, amount in
            state.updateScroll(amount)
        }
    }
}
