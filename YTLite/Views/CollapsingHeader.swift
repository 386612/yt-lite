import SwiftUI

/// スクロール連動で畳むヘッダーの共通部品。
/// チャンネルページ（プロフィール＋タブ行）と登録タブ
/// （アバター行＋チップ行）で同じ処理を使う。
/// 一覧は画面全体をスクロールし、先頭にヘッダー高さ分の
/// 余白を持つ。ヘッダーはその余白へ重ねて置き、
/// スクロール時は一覧と同速度で上へずれる（同じ一枚に
/// 見える）。プル時はヘッダーが引く量の半分ほど追従し、
/// 一覧との境目が開いてスピナーが出る（2枚に分かれる）。
/// 完全に止めると境目の開きが引く量そのままになり、
/// 硬く大きく感じるため追従で減衰させる
/// 以前はヘッダーの高さ自体を縮めていたため、スクロール
/// 領域の上端も上がって一覧だけ2倍速で動き、一体感が
/// 無かった

/// 畳み状態。offsetは畳みに効く範囲（-高さ〜0）へ
/// 丸めて保持する。生の位置を保持すると畳み切った後・
/// プル中も毎フレーム状態が変わり、画面全体が
/// 再計算され続けるため
final class CollapsingHeaderState: ObservableObject {
    @Published private(set) var height: CGFloat = 0
    @Published private(set) var offset: CGFloat = 0
    /// プル量（0〜80）。ヘッダーの追従量と境目スピナーに使う。
    /// 標準refreshableのスピナーはヘッダーの上に変な位置で
    /// 出るため使わず、プル更新自体を自前判定にする
    @Published private(set) var pullDistance: CGFloat = 0
    @Published private(set) var isRefreshing = false

    /// スクロール量に応じた畳み量。プル時（offsetが正）は
    /// 0で固定され、一覧だけが下がる
    var collapse: CGFloat {
        guard height > 0 else { return 0 }
        return min(max(-offset, 0), height)
    }

    func setRefreshing(_ value: Bool) {
        if isRefreshing != value { isRefreshing = value }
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
    /// プル時は畳み量0のまま、表示側で半分追従させる
    func updateScroll(_ amount: CGFloat) {
        let pull = min(max(-amount, 0), 80)
        // 同値代入でも通知が飛ぶため、変わった時だけ書く
        if pull != pullDistance,
           abs(pull - pullDistance) > 0.5
            || pull == 0 || pull == 80 {
            pullDistance = pull
        }
        guard height > 0 else { return }
        let clamped = min(max(-amount, -height), 0)
        // 両端（完全表示・完全畳み）は誤差なく合わせる
        if clamped != offset,
           abs(clamped - offset) > 0.5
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
            .background(YTColor.background)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { newHeight in
                state.updateHeight(newHeight)
            }
            // 境目スピナー。offsetより前に付ける
            // （後だとレイアウト位置基準でチップ行に重なる）
            .overlay(alignment: .bottom) {
                if state.pullDistance > 14
                    || state.isRefreshing {
                    PullSpinner(
                        progress: state.pullDistance / 64,
                        isRefreshing: state.isRefreshing)
                        .opacity(state.isRefreshing
                            ? 1
                            : min(state.pullDistance / 64, 1))
                    .offset(y: state.isRefreshing
                        ? 28
                        : max(state.pullDistance / 2, 16)
                            + 12)
                    .allowsHitTesting(false)
                }
            }
            // 背景より後にずらす（前に付けると背景だけ
            // 元の位置に残る）。プル時は固定し、
            // 一覧だけが下がる
            .offset(y: -state.collapse)
            // 畳み切ったらタップ判定を残さない
            .allowsHitTesting(state.collapse < state.height)
            // 標準refreshableのように発動位置で
            // 軽く振動させる
            .sensoryFeedback(
                .impact(weight: .light),
                trigger: state.pullDistance >= 64)
    }
}

/// 一覧先頭に置くヘッダー高さ分の余白。高さだけを
/// 購読する小さなビューに切り分け、親（一覧全体）が
/// スクロール量の変化で再評価されないようにする。
/// 親側は状態を @State で保持して購読しないこと
struct CollapsingHeaderSpacer: View {
    @ObservedObject var state: CollapsingHeaderState
    var body: some View {
        // 更新中は標準refreshableのように一覧を
        // 下げたまま保持し、スピナーの場所を残す
        Color.clear.frame(
            height: state.height
                + (state.isRefreshing ? 56 : 0))
            .animation(.easeOut(duration: 0.25),
                       value: state.isRefreshing)
    }
}

extension View {
    /// 一覧のScrollViewに付ける。スクロール量を直接受け取り、
    /// アンカー計測はしない（iOS 18以降）
    func collapsingHeaderScroll(
        _ state: CollapsingHeaderState,
        onRefresh: (() async -> Void)? = nil
    ) -> some View {
        onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top
        } action: { _, amount in
            state.updateScroll(amount)
        }
        // 指を離した時点で引く量が64pt以上なら更新する。
        // 標準refreshableより浅い引きで発動する
        .onScrollPhaseChange { oldPhase, newPhase in
            guard let onRefresh,
                  oldPhase == .interacting,
                  newPhase != .interacting,
                  state.pullDistance >= 64,
                  !state.isRefreshing else { return }
            state.setRefreshing(true)
            Task {
                await onRefresh()
                state.setRefreshing(false)
            }
        }
    }
}



/// iOS標準風スピナー。引く量に合わせて回り、
/// 更新中は一定速度で回り続ける
private struct PullSpinner: View {
    var progress: CGFloat
    var isRefreshing: Bool
    @State private var spinning = false

    var body: some View {
        ZStack {
            ForEach(0..<8, id: \.self) { index in
                Capsule()
                    .fill(YTColor.secondaryText)
                    .frame(width: 2.5, height: 7)
                    .offset(y: -8)
                    .rotationEffect(
                        .degrees(Double(index) * 45))
                    .opacity(0.25
                        + Double(index) * 0.1)
            }
        }
        .frame(width: 24, height: 24)
        .rotationEffect(.degrees(
            spinning ? 360
                : Double(min(progress, 1)) * 270))
        .animation(
            isRefreshing
                ? .linear(duration: 0.8)
                    .repeatForever(
                        autoreverses: false)
                : .default,
            value: spinning)
        .onChange(of: isRefreshing) { _, value in
            spinning = value
        }
        .onAppear { spinning = isRefreshing }
    }
}
