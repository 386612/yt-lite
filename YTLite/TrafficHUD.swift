import SwiftUI
import Darwin

/// 通信量HUD（設定→その他→診断、デフォルトOFF）。
///
/// 計測はネットワークインターフェース（en*＝Wi-Fi／
/// pdp_ip*＝モバイル回線）の送受信カウンタ差分。
/// AVPlayerが直接取得するHLS等、URLSessionを通らない
/// 通信も含めて拾える代わりに、端末全体の通信量なので
/// 他アプリのバックグラウンド通信も混ざる（アプリ単体の
/// 正確な通信量ではない）。
@MainActor
final class TrafficMonitor: ObservableObject {
    /// 受信速度（bytes/秒、平滑化済み）
    @Published private(set) var downRate: Double = 0
    /// 送信速度（bytes/秒、平滑化済み）
    @Published private(set) var upRate: Double = 0
    /// HUD表示開始からの合計（受信＋送信、bytes）
    @Published private(set) var totalBytes: Int64 = 0

    private var timer: Timer?
    /// インターフェース名ごとの前回カウンタ
    /// （32bitカウンタの巻き戻りを差分で吸収するため）
    private var previous: [String: (rx: UInt32, tx: UInt32)] = [:]
    private var previousDate: Date?

    func start() {
        guard timer == nil else { return }
        previous = Self.counters()
        previousDate = Date()
        let timer = Timer(timeInterval: 0.5, repeats: true) {
            [weak self] _ in
            Task { @MainActor in self?.sample() }
        }
        // スクロール中も更新が止まらないようcommonへ
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        previous = [:]
        previousDate = nil
        downRate = 0
        upRate = 0
    }

    private func sample() {
        let now = Date()
        let current = Self.counters()
        defer {
            previous = current
            previousDate = now
        }
        guard let previousDate else { return }
        let elapsed = now.timeIntervalSince(previousDate)
        guard elapsed > 0.1 else { return }
        var downDelta: UInt64 = 0
        var upDelta: UInt64 = 0
        for (name, counter) in current {
            guard let before = previous[name] else { continue }
            // 32bitカウンタは約4GBで巻き戻るため符号なし
            // 差分で吸収する。インターフェース再接続等で
            // カウンタが初期化された場合は差分が巨大になる
            // ので、0.5秒で有り得ない量は捨てる
            let rx = counter.rx &- before.rx
            let tx = counter.tx &- before.tx
            if rx < 1_000_000_000 { downDelta += UInt64(rx) }
            if tx < 1_000_000_000 { upDelta += UInt64(tx) }
        }
        totalBytes += Int64(downDelta + upDelta)
        // 表示が跳ねないよう指数平滑化する
        let alpha = 0.5
        downRate = downRate * (1 - alpha)
            + Double(downDelta) / elapsed * alpha
        upRate = upRate * (1 - alpha)
            + Double(upDelta) / elapsed * alpha
    }

    /// en*／pdp_ip* の送受信カウンタ（AF_LINK行のみ）
    private static func counters()
        -> [String: (rx: UInt32, tx: UInt32)] {
        var result: [String: (rx: UInt32, tx: UInt32)] = [:]
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0,
              let first = addresses else { return result }
        defer { freeifaddrs(addresses) }
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = pointer {
            defer { pointer = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard name.hasPrefix("en")
                    || name.hasPrefix("pdp_ip"),
                  let address = entry.pointee.ifa_addr,
                  address.pointee.sa_family == UInt8(AF_LINK),
                  let data = entry.pointee.ifa_data
            else { continue }
            let stats = data.assumingMemoryBound(
                to: if_data.self).pointee
            result[name] = (rx: stats.ifi_ibytes,
                            tx: stats.ifi_obytes)
        }
        return result
    }
}

/// 指で移動できる通信量HUD。位置は保存され、次回表示時も
/// 同じ場所に出る。Rootの最前面（動画ページ・ミニ
/// プレーヤーより上）に重ねる
struct TrafficHUDView: View {
    @StateObject private var monitor = TrafficMonitor()
    /// 左上からの位置（保存あり）
    @AppStorage("ytlite.trafficHUD.x") private var storedX = 12.0
    @AppStorage("ytlite.trafficHUD.y") private var storedY = 80.0
    @State private var dragTranslation: CGSize = .zero
    @State private var hudSize: CGSize = .zero

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "↓ \(Self.rateText(monitor.downRate))")
            Text(verbatim: "↑ \(Self.rateText(monitor.upRate))")
            Text(verbatim: Lf("合計 %@",
                              Format.fileSize(monitor.totalBytes)))
        }
        .font(.system(size: 12, weight: .medium,
                      design: .monospaced))
        .foregroundColor(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color.black.opacity(0.65),
                    in: RoundedRectangle(cornerRadius: 8))
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { hudSize = geo.size }
                    .onChange(of: geo.size) { _, size in
                        hudSize = size
                    }
            }
        }
        .offset(x: position.x, y: position.y)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    dragTranslation = value.translation
                }
                .onEnded { value in
                    let end = clamped(
                        x: storedX + value.translation.width,
                        y: storedY + value.translation.height)
                    storedX = end.x
                    storedY = end.y
                    dragTranslation = .zero
                })
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
    }

    /// 現在位置（ドラッグ中は指に追従、画面内へ収める）
    private var position: (x: CGFloat, y: CGFloat) {
        clamped(x: storedX + dragTranslation.width,
                y: storedY + dragTranslation.height)
    }

    private func clamped(x: Double, y: Double)
        -> (x: CGFloat, y: CGFloat) {
        let screen = UIScreen.main.bounds
        let maxX = max(0, screen.width - hudSize.width)
        let maxY = max(0, screen.height - hudSize.height)
        return (x: min(max(0, CGFloat(x)), maxX),
                y: min(max(0, CGFloat(y)), maxY))
    }

    private static func rateText(_ bytesPerSecond: Double)
        -> String {
        if bytesPerSecond >= 1_000_000 {
            return String(format: "%.1f MB/s",
                          bytesPerSecond / 1_000_000)
        }
        if bytesPerSecond >= 1_000 {
            return String(format: "%.0f KB/s",
                          bytesPerSecond / 1_000)
        }
        return String(format: "%.0f B/s", bytesPerSecond)
    }
}
