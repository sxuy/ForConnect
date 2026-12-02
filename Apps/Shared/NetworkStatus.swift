import SwiftUI
import Network
import ForConnectCore

@MainActor final class NetworkStatusModel: ObservableObject {
    @Published private(set) var quality = NetworkQualitySnapshot()
    @Published private(set) var interface = "网络"
    @Published private(set) var traffic = SessionTraffic()
    @Published private(set) var media = SessionStatistics()
    @Published private(set) var reducedData = false
    @Published private(set) var hot = false
    var onEnvironmentChange: (() -> Void)?
    private var thermalObserver: NSObjectProtocol?
    private var cooling: Task<Void, Never>?
    init() {
        hot = ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical
        thermalObserver = NotificationCenter.default.addObserver(forName: ProcessInfo.thermalStateDidChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.thermalChanged() }
        }
    }
    private func thermalChanged() {
        cooling?.cancel(); cooling = nil
        let severe = ProcessInfo.processInfo.thermalState == .serious || ProcessInfo.processInfo.thermalState == .critical
        if severe { if !hot { hot = true; onEnvironmentChange?() }; return }
        guard hot else { return }
        cooling = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, ProcessInfo.processInfo.thermalState != .serious, ProcessInfo.processInfo.thermalState != .critical else { return }; self.hot = false; self.onEnvironmentChange?()
        }
    }
    private var evaluator = NetworkQualityEvaluator()
    private var accumulator = SessionTrafficAccumulator()
    private var monitor: NWPathMonitor?
    private var task: Task<Void, Never>?
    private var reachable = true
    private var service: URL?
    private var active = false
    private var foreground = true
    private var logicalID: UUID?
    private var probeGeneration = UUID()
    private var lastCounters: [TrafficCounter] = []

    func configure(service: URL?, active: Bool, foreground: Bool = true) {
        let changed = self.service != service || self.foreground != foreground || self.active != active
        self.service = service; self.active = active; self.foreground = foreground
        if monitor == nil {
            let monitor = NWPathMonitor(); self.monitor = monitor
            monitor.pathUpdateHandler = { [weak self] path in
                let kind = path.usesInterfaceType(.wiredEthernet) ? "以太网" : path.usesInterfaceType(.wifi) ? "Wi-Fi" : path.usesInterfaceType(.cellular) ? "蜂窝" : "网络"
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if self.interface != kind || self.reachable != (path.status == .satisfied) {
                        self.evaluator = NetworkQualityEvaluator(); self.quality = NetworkQualitySnapshot()
                    }
                    let reduced = path.isConstrained || path.usesInterfaceType(.cellular)
                    let changedPolicy = self.reducedData != reduced
                    self.reducedData = reduced
                    self.interface = kind; self.reachable = path.status == .satisfied
                    if changedPolicy { self.onEnvironmentChange?() }
                    if !self.reachable { self.quality = self.evaluator.observe(roundTripMS: nil, reachable: false) }
                }
            }
            monitor.start(queue: DispatchQueue(label: "org.forconnect.app.network-status"))
        }
        if changed || task == nil { startProbing() }
    }
    func begin(_ id: UUID, service: URL?) {
        if logicalID != id { accumulator = SessionTrafficAccumulator(); traffic = SessionTraffic(); lastCounters = []; logicalID = id }
        configure(service: service, active: true)
    }
    func pauseRates() { accumulator.stop(); traffic = accumulator.value }
    func finish() {
        accumulator.stop(); traffic = accumulator.value; logicalID = nil
        configure(service: service, active: false, foreground: foreground)
    }
    func observe(_ statistics: SessionStatistics, signaling: TrafficCounter?) {
        media = statistics
        guard logicalID != nil else { return }
        if let counters = statistics.transportCounters { lastCounters = counters }
        var counters = lastCounters
        if let signaling { counters.append(signaling) }
        accumulator.observe(counters, at: ProcessInfo.processInfo.systemUptime)
        traffic = accumulator.value
    }
    private func startProbing() {
        task?.cancel(); task = nil; probeGeneration = UUID()
        guard foreground, let service else { return }
        let generation = probeGeneration
        task = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = await self?.probe(service: service, generation: generation) else { return }
                // Do not retain the model through the sleep. Closing a client
                // window must release its timer, URL task and NWPathMonitor.
                do { try await Task.sleep(for: .seconds(interval)) } catch { return }
            }
        }
    }
    private func probe(service: URL, generation: UUID) async -> Double? {
        guard probeGeneration == generation else { return nil }
        var request = URLRequest(url: service.appendingPathComponent("healthz"))
        request.timeoutInterval = 3; request.cachePolicy = .reloadIgnoringLocalCacheData
        let start = ProcessInfo.processInfo.systemUptime
        var elapsed: Double?
        if reachable {
            do {
                let (_, response) = try await URLSession.shared.data(for: request)
                if let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) { elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000 }
            } catch {}
        }
        guard !Task.isCancelled, probeGeneration == generation else { return nil }
        quality = evaluator.observe(roundTripMS: elapsed, reachable: reachable)
        return active ? 5 : 15
    }
    deinit { task?.cancel(); monitor?.cancel(); cooling?.cancel(); if let thermalObserver { NotificationCenter.default.removeObserver(thermalObserver) } }
}

struct NetworkStatusBar: View {
    @ObservedObject var model: NetworkStatusModel
    @State private var details = false
    #if os(macOS)
    @State private var hoverDismissal: Task<Void, Never>?
    #endif
    var body: some View {
        Button { details.toggle() } label: {
            HStack(spacing: 6) {
                bars
                Text(model.quality.title).lineLimit(1)
            }.font(.caption).padding(.vertical, 4).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("连接信息，\(model.interface)，\(model.quality.title)")
        .accessibilityHint("显示连接模式、实时速度和本次会话流量")
        #if os(macOS)
        .onHover(perform: hoverChanged)
        .onDisappear { hoverDismissal?.cancel(); details = false }
        #endif
        .popover(isPresented: $details) {
            connectionDetails
                #if os(macOS)
                .onHover(perform: hoverChanged)
                #else
                .presentationCompactAdaptation(.popover)
                #endif
        }
    }
    private var connectionDetails: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text("连接信息").font(.headline)
                Text("本机网络：\(model.interface) · \(model.quality.title)")
                Text("至连接服务：\(number(model.quality.roundTripMS)) ms · 抖动 \(number(model.quality.jitterMS)) ms")
                Text("探测失败率 \(number(model.quality.failureRate.map { $0 * 100 }))%")
                Divider()
                Text("连接模式：\(model.media.connection)")
                Text("会话 RTT \(number(model.media.roundTripMS)) ms · 抖动 \(number(model.media.media?.jitterMS)) ms")
                Text("丢包累计 \(model.media.media?.packetsLost ?? 0) · 编解码 \(number(model.media.media?.codecTimeMS)) ms")
                if let delivery = model.media.media?.frameDelivery {
                    Text("解码交付间隔 p95 \(number(delivery.intervalP95MS)) ms · 最大 \(number(delivery.maximumGapMS)) ms")
                    Text("最近 600 帧的交付回调统计，不代表屏幕实际呈现时间；静态桌面间隔会增加。").font(.caption).foregroundStyle(.secondary)
                }
                Divider()
                Text("实时速度").font(.subheadline.bold())
                rates
                Text("本次会话累计 \(bytes(Double(model.traffic.total)))").font(.subheadline.bold())
                Text("上传 \(bytes(Double(model.traffic.sent))) · 下载 \(bytes(Double(model.traffic.received)))")
                Text("网络格数衡量本机到连接服务的质量，并非无线信号强度。流量为本次会话的应用传输统计，不含全部网络开销；自动重连继续累计。").font(.caption).foregroundStyle(.secondary)
            }.font(.callout.monospacedDigit()).padding()
        }.frame(width: 320, height: 440)
    }
    #if os(macOS)
    private func hoverChanged(_ inside: Bool) {
        hoverDismissal?.cancel()
        if inside { details = true }
        else {
            // Allow the pointer to cross from the toolbar into the popover.
            hoverDismissal = Task { @MainActor in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                details = false
            }
        }
    }
    #endif
    private var rates: some View { Text("↑\(bytes(model.traffic.uploadBytesPerSecond))/s ↓\(bytes(model.traffic.downloadBytesPerSecond))/s") }
    private var bars: some View {
        HStack(alignment: .bottom, spacing: 2) {
            ForEach(1...4, id: \.self) { index in
                RoundedRectangle(cornerRadius: 1).fill(index <= (model.quality.bars ?? 0) ? Color.accentColor : Color.secondary.opacity(0.25)).frame(width: 3, height: CGFloat(index * 3 + 2))
            }
        }.overlay { if model.quality.bars == nil { Text("?").font(.system(size: 10, weight: .bold)) } }
    }
    private func bytes(_ value: Double) -> String {
        if value >= 1_000_000_000 { return String(format: "%.2f GB", value / 1_000_000_000) }
        if value >= 1_000_000 { return String(format: "%.1f MB", value / 1_000_000) }
        return String(format: "%.0f KB", value / 1_000)
    }
    private func number(_ value: Double?) -> String { value.map { String(format: "%.0f", $0) } ?? "—" }
}
