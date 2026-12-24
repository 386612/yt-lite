import SwiftUI

/// スクロール連動で畳むヘッダーの共通部品。
/// チャンネルページ（プロフィール＋タブ行）と登録タブ
/// （アバター行＋チップ行）で同じ処理を使う。
/// 境目はヘッダーと一覧の間で、一覧だけスクロール＋
/// プル更新の対象にする。スクロール時はヘッダー全体が
/// 上へずれながら高さが縮み、畳み切って消える。プル時は
/// 畳み量0でヘッダーは止まり、一覧だけ下がって
/// ヘッダーと一覧の間にスピナーが出る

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

/// 一覧先頭アンカーのスクロール内位置。プル時は正、
/// スクロールで上へ行くと負になる
private struct CollapsingHeaderOffsetKey: PreferenceKey {
    struct Entry: Equatable {
        var name: String
        var offset: CGFloat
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

    var coordinateSpaceName: String { "collapsingHeader.\(name)" }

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

    func updateOffset(_ raw: CGFloat) {
        // アンカー位置はヘッダーが畳んだ分だけ下へずれて
        // 見える（スクロール領域の上端が上がるため）。
        // その分を引かないと畳み量がスクロール量の半分に
        // なり、一覧と繋がって見えない
        let effective = raw - collapse
        // 畳みに効く範囲へ丸め、実質変わらない時は
        // 状態を更新しない。畳み切った後のスクロールと
        // プル中はここで止まり、画面全体の再計算が
        // 毎フレーム走らなくなる
        let clamped = height > 0
            ? min(max(effective, -height), 0)
            : effective
        // 両端（完全表示・完全畳み）は誤差なく合わせる
        if abs(clamped - offset) > 0.5
            || clamped == 0
            || clamped == -height {
            offset = clamped
        }
    }
}

/// 畳むヘッダー本体。内側は自然な高さのまま固定し、
/// 外側の高さだけを縮めてクリップするので、
/// 中身が圧縮されない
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
            .frame(height: state.height > 0
                   ? state.height - state.collapse
                   : nil,
                   alignment: .top)
            .clipped()
            .opacity(state.height > 0
                     ? Double(1 - state.collapse / state.height)
                     : 1)
            // 畳み切ったらタップ判定を残さない
            .allowsHitTesting(state.collapse < state.height)
            .onPreferenceChange(CollapsingHeaderHeightKey.self) {
                guard let value = $0, value.name == state.name
                else { return }
                state.updateHeight(value.height)
            }
    }
}

/// 一覧の先頭に置くスクロール量計測用アンカー
struct CollapsingHeaderAnchor: View {
    let state: CollapsingHeaderState

    var body: some View {
        Color.clear.frame(height: 1)
            .background {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: CollapsingHeaderOffsetKey.self,
                        value: .init(
                            name: state.name,
                            offset: geo.frame(
                                in: .named(state.coordinateSpaceName)
                            ).minY))
                }
            }
    }
}

extension View {
    /// 一覧のScrollViewに付ける。座標空間と
    /// アンカー位置の受け取りをまとめる
    func collapsingHeaderScroll(
        _ state: CollapsingHeaderState
    ) -> some View {
        coordinateSpace(name: state.coordinateSpaceName)
            .onPreferenceChange(CollapsingHeaderOffsetKey.self) {
                guard let value = $0, value.name == state.name
                else { return }
                state.updateOffset(value.offset)
            }
    }
}
