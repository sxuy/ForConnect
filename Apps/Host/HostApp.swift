import SwiftUI
import ForConnectCore
import CoreImage.CIFilterBuiltins

@MainActor final class PermissionGuide {
    static let shared = PermissionGuide()
    private var panel: NSPanel?

    func show(screen: Bool, model: HostModel) {
        let panel = self.panel ?? NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 340),
                                         styleMask: [.titled, .closable, .utilityWindow], backing: .buffered, defer: false)
        self.panel = panel
        panel.title = "授权当前 ForConnect"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        let content = NSHostingView(rootView: PermissionGuideView(screen: screen, model: model))
        panel.contentView = content
        panel.setContentSize(content.fittingSize)
        if let visible = NSScreen.main?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: visible.maxX - panel.frame.width - 24, y: visible.maxY - panel.frame.height - 40))
        }
        panel.orderFrontRegardless()
        openSettings(screen: screen)
    }

    func openSettings(screen: Bool) {
        let pane = screen ? "Privacy_ScreenCapture" : "Privacy_Accessibility"
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?" + pane)!)
    }
}

private struct PermissionGuideView: View {
    let screen: Bool
    @ObservedObject var model: HostModel
    private var appURL: URL { Bundle.main.bundleURL.resolvingSymlinksInPath() }
    private var granted: Bool { screen ? model.screenPermission : model.inputPermission }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(screen ? "允许屏幕与系统音频录制" : "允许辅助功能").font(.headline)
            Text("将下面的 App 拖入系统设置的应用列表，然后打开它的开关。已有条目时直接开启即可。")
                .font(.callout)
            HStack(spacing: 12) {
                Image(nsImage: NSWorkspace.shared.icon(forFile: appURL.path))
                    .resizable().frame(width: 48, height: 48)
                VStack(alignment: .leading) {
                    Text(appURL.lastPathComponent).fontWeight(.medium)
                    Text("拖动此处添加当前 App").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "hand.draw")
            }
            .padding(10).background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
            .onDrag { NSItemProvider(object: appURL as NSURL) }
            .accessibilityLabel("拖动当前 ForConnect 应用到系统设置")
            Text(appURL.path).font(.caption.monospaced()).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("在 Finder 中显示") { NSWorkspace.shared.activateFileViewerSelecting([appURL]) }
                Button("打开系统设置") { PermissionGuide.shared.openSettings(screen: screen) }
            }
            Text("也可在系统设置点击 ＋，选择以上路径中的 App。")
                .font(.caption).foregroundStyle(.secondary)
            HStack {
                Label(granted ? "已授权" : "等待授权", systemImage: granted ? "checkmark.circle.fill" : "circle")
                Spacer()
                Button("检查授权状态") { model.refreshPermissions() }
            }
            if screen { Text("如果系统提示重新打开应用，请完成授权后按系统提示操作。")
                .font(.caption).foregroundStyle(.secondary) }
        }.padding(20).frame(width: 420)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.refreshPermissions() }
    }
}

enum HostPane: Hashable {
    case overview
    case pairing
    case devices
    case messages
    case projectChat
}

@MainActor final class HostNavigation: ObservableObject {
    @Published var pane: HostPane? = .overview
}

private enum HostWindowID {
    static let main = "host-main"
}

@main struct ForConnectHostApp: App {
    @StateObject private var model: HostModel
    @StateObject private var navigation = HostNavigation()
    init() {
        // Exit successfully so KeepAlive/SuccessfulExit does not restart a duplicate.
        guard (try? HostInstanceLease.acquire()) == true else { exit(EXIT_SUCCESS) }
        RTCSession.configureDesktopPlayback()
        _model = StateObject(wrappedValue: HostModel())
    }
    var body: some Scene {
        Window("ForConnect Host", id: HostWindowID.main) {
            HostMainWindow(model: model, navigation: navigation)
        }
        .windowToolbarStyle(.unified(showsTitle: true))
        .defaultLaunchBehavior(model.gatewayURL == nil ? .presented : .suppressed)
        .restorationBehavior(.disabled)
        .windowManagerRole(.principal)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 820, height: 580)
        .commands {
            HostCommands(model: model, navigation: navigation)
            SidebarCommands()
        }
        Settings { HostSettingsView(model: model) }
        MenuBarExtra {
            HostMenu(model: model, navigation: navigation)
        } label: {
            Label("ForConnect Host", systemImage: HostStateSummary(model).menuBarSymbol)
        }
    }
}

private struct HostStateSummary {
    let title: String
    let tint: Color
    let menuBarSymbol: String

    @MainActor init(_ model: HostModel) {
        if let device = model.activeDevice {
            title = "\(device) 正在控制这台 Mac"
            tint = .blue
            menuBarSymbol = "desktopcomputer.and.arrow.down"
        } else if model.running {
            title = "远程访问已开启"
            tint = .green
            menuBarSymbol = "desktopcomputer"
        } else if model.desiredRunning {
            title = "正在连接服务"
            tint = .orange
            menuBarSymbol = "desktopcomputer.trianglebadge.exclamationmark"
        } else {
            title = "远程访问已关闭"
            tint = .secondary
            menuBarSymbol = "desktopcomputer.trianglebadge.exclamationmark"
        }
    }
}

@MainActor private func remoteAccessBinding(_ model: HostModel) -> Binding<Bool> {
    Binding(
        get: { model.desiredRunning },
        set: { enabled in
            if enabled { Task { await model.start() } } else { model.stop() }
        }
    )
}

private var localHostName: String { Host.current().localizedName ?? "这台 Mac" }

@MainActor private func activateHostApp() {
    NSApp.setActivationPolicy(.regular)
    NSApp.activate(ignoringOtherApps: true)
}

private struct HostCommands: Commands {
    @ObservedObject var model: HostModel
    @ObservedObject var navigation: HostNavigation
    @Environment(\.openWindow) private var openWindow
    var body: some Commands {
        CommandGroup(replacing: .newItem) {}
        CommandMenu("主机") {
            Toggle("远程访问", isOn: remoteAccessBinding(model))
            Divider()
            Button("显示配对码") {
                navigation.pane = .pairing
                openWindow(id: HostWindowID.main)
            }
            .keyboardShortcut("p", modifiers: [.command, .shift])
            .disabled(!model.running)
            if model.activeDevice != nil {
                Button("结束远程控制") { model.disconnectClient() }
            }
            Divider()
            Button("恢复本机显示器") { model.restoreDisplays() }
        }
    }
}

private struct HostMenu: View {
    @ObservedObject var model: HostModel
    @ObservedObject var navigation: HostNavigation
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    var body: some View {
        let summary = HostStateSummary(model)
        Text(localHostName)
        Text(summary.title)
        if model.activeDevice != nil {
            Button("结束远程控制") { model.disconnectClient() }
        }
        Divider()
        Toggle("远程访问", isOn: remoteAccessBinding(model))
        Button("显示配对码…") { show(.pairing) }
            .disabled(!model.running)
        Button("打开 ForConnect Host…") { show(.overview) }
        if model.gatewayURL == nil {
            Button("添加服务地址…") { show(.overview) }
        }
        Divider()
        Button("恢复本机显示器") { model.restoreDisplays() }
            .keyboardShortcut(.escape, modifiers: [.command, .option, .control])
        Button("设置…") {
            NSApp.activate(ignoringOtherApps: true)
            openSettings()
        }
        .keyboardShortcut(",")
        Divider()
        Button("停止并退出") { model.stop(); NSApp.terminate(nil) }
            .keyboardShortcut("q")
    }
    private func show(_ pane: HostPane) {
        navigation.pane = pane
        openWindow(id: HostWindowID.main)
        activateHostApp()
    }
}

private struct HostMainWindow: View {
    @ObservedObject var model: HostModel
    @ObservedObject var navigation: HostNavigation
    var body: some View {
        NavigationSplitView {
            List(selection: $navigation.pane) {
                Section {
                    Label("概览", systemImage: "desktopcomputer").tag(HostPane.overview)
                    Label("配对新设备", systemImage: "qrcode").tag(HostPane.pairing)
                    Label("已授权设备", systemImage: "laptopcomputer.and.iphone")
                        .badge(model.pairedDevices.count)
                        .tag(HostPane.devices)
                }
                Section("服务") {
                    Label("项目聊天", systemImage: "text.bubble").tag(HostPane.projectChat)
                    Label("项目与语音", systemImage: "folder.badge.gearshape").tag(HostPane.messages)
                }
            }
            .listStyle(.sidebar)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 0) {
                    Divider()
                    SettingsLink {
                        Label("设置", systemImage: "gearshape")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 260)
        } detail: {
            switch navigation.pane ?? .overview {
            case .overview: HostOverviewView(model: model, navigation: navigation)
            case .pairing: HostPairingPane(model: model)
            case .devices: HostDevicesView(model: model, navigation: navigation)
            case .projectChat:
                ProjectChatView(chat: model.localChat, hostName: "这台 Mac") { navigation.pane = .devices }
            case .messages:
                StudioMessagesView(model: model.messages, phones: model.pairedDevices.filter { $0.hardwareModel?.hasPrefix("iPhone") == true })
                    .navigationTitle("项目与语音")
            }
        }
        .frame(minWidth: 720, minHeight: 480)
        .onAppear {
            activateHostApp()
            model.refreshPermissions()
        }
        .onDisappear { NSApp.setActivationPolicy(.accessory) }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshPermissions()
        }
    }
}

private struct HostOverviewView: View {
    @ObservedObject var model: HostModel
    @ObservedObject var navigation: HostNavigation
    var body: some View {
        let summary = HostStateSummary(model)
        Form {
            if model.gatewayURL == nil {
                Section("首次连接") { HostGatewaySetup(model: model) }
            }
            Section {
                HStack(spacing: 14) {
                    Image(systemName: DeviceIcon.symbol(for: DeviceIcon.localModel))
                        .font(.system(size: 36, weight: .light))
                        .foregroundStyle(.tint)
                        .frame(width: 56, height: 56)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(localHostName).font(.title3.weight(.semibold))
                        HStack(spacing: 6) {
                            Circle().fill(summary.tint).frame(width: 8, height: 8)
                            Text(summary.title)
                        }
                        .font(.callout)
                        Text(model.status).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer()
                    Toggle("远程访问", isOn: remoteAccessBinding(model))
                        .toggleStyle(.switch)
                        .disabled(model.gatewayURL == nil)
                        .labelsHidden()
                        .help(model.desiredRunning ? "关闭后，已授权设备将无法连接这台 Mac" : "开启后，已授权设备可以连接这台 Mac")
                }
                .padding(.vertical, 6)
                if model.gatewayURL != nil, let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.callout)
                }
            }

            if let device = model.activeDevice {
                Section("当前会话") {
                    LabeledContent {
                        Button("结束控制", role: .destructive) { model.disconnectClient() }
                    } label: {
                        Label {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(device)
                                Text("正在控制这台 Mac").font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: DeviceIcon.symbol(for: model.pairedDevices.first { $0.name == device }?.hardwareModel))
                        }
                    }
                    LabeledContent("画面", value: mediaSummary)
                    LabeledContent("码率", value: String(format: "%.1f Mbps", model.statistics.bitrateMbps))
                    LabeledContent("连接", value: model.statistics.connection)
                }
            }

            Section("设备") {
                LabeledContent("配对新设备") {
                    Button("显示配对码…") { navigation.pane = .pairing }
                        .disabled(!model.running)
                }
                LabeledContent("已授权设备") {
                    HStack(spacing: 10) {
                        Text("\(model.pairedDevices.count) 台").foregroundStyle(.secondary)
                        Button("管理…") { navigation.pane = .devices }
                    }
                }
            }

            HostPermissionSettings(model: model)
        }
        .formStyle(.grouped)
        .navigationTitle("概览")
    }
    private var mediaSummary: String {
        guard let width = model.statistics.media?.width, let height = model.statistics.media?.height, width > 0 else { return "等待画面" }
        return "\(width)×\(height) · \(Int(model.statistics.framesPerSecond.rounded())) fps"
    }
}

struct HostPairingPane: View {
    @ObservedObject var model: HostModel
    @State private var copied = false
    private var pairingDigits: String? { ShortPairing.code(from: model.pairingCode) }
    var body: some View {
        Group {
            if model.gatewayURL == nil && !model.running {
                HostGatewaySetup(model: model)
                    .padding()
                    .frame(maxWidth: 420)
            } else if !model.running {
                ContentUnavailableView {
                    Label(model.desiredRunning ? "正在连接服务" : "远程访问已关闭", systemImage: "desktopcomputer.trianglebadge.exclamationmark")
                } description: {
                    Text(model.desiredRunning ? model.status : "开启远程访问后，iPhone 或 iPad 才能配对这台 Mac。")
                } actions: {
                    if !model.desiredRunning {
                        Button("开启远程访问") { Task { await model.start() } }
                            .buttonStyle(.borderedProminent)
                    }
                }
            } else if let code = pairingDigits, let qr = pairingQR(code) {
                pairingCard(qr: qr, display: groupedPairingCode(code), copyValue: code, size: 184)
            } else if let qr = legacyPairingQR(model.pairingCode) {
                pairingCard(qr: qr, display: nil, copyValue: model.pairingCode, size: 220)
            } else {
                ProgressView("正在生成配对码…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("配对新设备")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { model.createPairingCode() } label: {
                    Label("更换配对码", systemImage: "arrow.clockwise")
                }
                .help("生成新的配对码，旧配对码立即失效")
                .disabled(!model.running)
            }
        }
        .onAppear { if model.running && model.pairingCode.isEmpty { model.createPairingCode() } }
        .onChange(of: model.running) { _, running in
            if running && model.pairingCode.isEmpty { model.createPairingCode() }
        }
        .onChange(of: model.pairingCode) { _, _ in copied = false }
    }

    private func pairingCard(qr: NSImage, display: String?, copyValue: String, size: CGFloat) -> some View {
        ScrollView {
            VStack(spacing: 22) {
                VStack(spacing: 6) {
                    Text("用 ForConnect 扫描二维码").font(.title2.weight(.semibold))
                    Text(display == nil
                         ? "当前连接服务使用完整配对链接。在iPhone 或 iPad 上打开 ForConnect 并扫描二维码。"
                         : "在 iPhone 或 iPad 上打开 ForConnect，扫描二维码或输入下方配对码。")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: 400)
                }
                Image(nsImage: qr).interpolation(.none).resizable()
                    .frame(width: size, height: size)
                    .padding(14)
                    .background(.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                    .shadow(color: .black.opacity(0.12), radius: 10, y: 3)
                    .accessibilityLabel("配对二维码")
                if let display {
                    Text(display)
                        .font(.system(size: 36, weight: .semibold, design: .rounded).monospacedDigit())
                        .kerning(2)
                        .textSelection(.enabled)
                        .accessibilityLabel("配对码 \(display)")
                }
                Button { copy(copyValue) } label: {
                    Label(copied ? "已拷贝" : (display == nil ? "拷贝配对链接" : "拷贝配对码"),
                          systemImage: copied ? "checkmark" : "doc.on.doc")
                        .frame(minWidth: 120)
                }
                .controlSize(.large)
                Label("配对码使用一次或 10 分钟后自动更换", systemImage: "clock")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.orange)
                }
            }
            .multilineTextAlignment(.center)
            .padding(32)
            .frame(maxWidth: .infinity)
        }
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        copied = true
    }
}

private struct HostDevicesView: View {
    @ObservedObject var model: HostModel
    @ObservedObject var navigation: HostNavigation
    @State private var pendingRevoke: DeviceIdentity?
    var body: some View {
        Group {
            if model.pairedDevices.isEmpty {
                ContentUnavailableView {
                    Label("还没有已授权设备", systemImage: "laptopcomputer.and.iphone")
                } description: {
                    Text("用 iPhone 或 iPad 扫描配对码后，设备会显示在这里。")
                } actions: {
                    Button("配对新设备") { navigation.pane = .pairing }
                        .disabled(!model.running)
                }
            } else {
                Form {
                    Section {
                        ForEach(model.pairedDevices) { device in
                            deviceRow(device)
                        }
                    } footer: {
                        Text("这些设备可以连接并控制这台 Mac。撤销授权后，需要重新配对才能再次连接。")
                    }
                }
                .formStyle(.grouped)
            }
        }
        .navigationTitle("已授权设备")
        .confirmationDialog(
            "撤销“\(pendingRevoke?.name ?? "")”的授权？",
            isPresented: Binding(get: { pendingRevoke != nil }, set: { if !$0 { pendingRevoke = nil } }),
            presenting: pendingRevoke
        ) { device in
            Button("撤销授权", role: .destructive) { model.revoke(device) }
            Button("取消", role: .cancel) {}
        } message: { device in
            Text(model.activeDevice == device.name
                 ? "这台设备正在控制这台 Mac，撤销后会立即断开。"
                 : "撤销后，这台设备需要重新配对才能连接。")
        }
    }

    private func deviceRow(_ device: DeviceIdentity) -> some View {
        let active = model.activeDevice == device.name
        return HStack(spacing: 12) {
            Image(systemName: DeviceIcon.symbol(for: device.hardwareModel))
                .font(.title2)
                .foregroundStyle(.secondary)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name)
                if let hardware = device.hardwareModel {
                    Text(hardware).font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if active {
                Text("正在控制")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(.green.opacity(0.15), in: Capsule())
            }
            Button("撤销…") { pendingRevoke = device }
        }
        .padding(.vertical, 2)
        .contextMenu {
            if active { Button("结束远程控制") { model.disconnectClient() } }
            Button("撤销授权…", role: .destructive) { pendingRevoke = device }
        }
    }
}

private struct SettingsIcon: View {
    let symbol: String
    let color: Color
    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 22, height: 22)
            .background(color.gradient, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct HostPermissionSettings: View {
    @ObservedObject var model: HostModel
    var body: some View {
        Section {
            permissionRow(symbol: "rectangle.dashed.badge.record", color: .red, title: "屏幕与系统录音",
                          detail: "向已授权设备传送这台 Mac 的画面与声音。",
                          ready: model.screenPermission, action: model.requestScreenPermission)
            permissionRow(symbol: "accessibility", color: .blue, title: "辅助功能",
                          detail: "接收已授权设备发来的键盘与鼠标操作。",
                          ready: model.inputPermission, action: model.requestInputPermission)
        } header: {
            Text("权限")
        } footer: {
            HStack {
                Text("在“系统设置”>“隐私与安全性”中管理。")
                Spacer()
                Button("重新检查") { model.refreshPermissions() }
                    .buttonStyle(.link)
            }
        }
    }
    private func permissionRow(symbol: String, color: Color, title: String, detail: String, ready: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 10) {
            SettingsIcon(symbol: symbol, color: color)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if ready {
                Label("已允许", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Button("允许…", action: action)
            }
        }
    }
}

private func groupedPairingCode(_ code: String) -> String {
    guard code.count == 8 else { return code }
    return String(code.prefix(4)) + " " + String(code.suffix(4))
}
private func pairingQR(_ code: String) -> NSImage? {
    guard let message = ShortPairing.qrMessage(for: code), message == code else { return nil }
    return pairingQRImage(message, scale: 8)
}
private func legacyPairingQR(_ value: String) -> NSImage? {
    guard !value.isEmpty, ShortPairing.code(from: value) == nil else { return nil }
    return pairingQRImage(value, scale: 4)
}
func pairingQRImage(_ message: String, scale: CGFloat) -> NSImage? {
    let filter = CIFilter.qrCodeGenerator(); filter.message = Data(message.utf8); filter.correctionLevel = "M"
    guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: scale, y: scale)), let cg = CIContext().createCGImage(output, from: output.extent) else { return nil }
    return NSImage(cgImage: cg, size: CGSize(width: cg.width, height: cg.height))
}

struct HostSettingsView: View {
    @ObservedObject var model: HostModel
    var body: some View {
        TabView {
            HostGeneralSettings(model: model)
                .tabItem { Label("通用", systemImage: "gearshape") }
            HostConnectionSettings(model: model)
                .tabItem { Label("连接", systemImage: "network") }
            Form { HostPermissionSettings(model: model) }
                .formStyle(.grouped)
                .tabItem { Label("权限", systemImage: "hand.raised") }
        }
        .frame(width: 520, height: 380)
    }
}

private struct HostGeneralSettings: View {
    @ObservedObject var model: HostModel
    var body: some View {
        Form {
            Section {
                Toggle("远程访问", isOn: remoteAccessBinding(model))
            } footer: {
                Text(model.desiredRunning ? "已授权设备可以连接并控制这台 Mac。" : "关闭时，任何设备都无法连接这台 Mac。")
            }
            Section {
                Toggle("登录时打开", isOn: Binding(get: { model.launchOnLogin }, set: model.setLoginItem))
            } footer: {
                Text("登录后在后台运行，随时接受已授权设备的连接。")
            }
            Section("显示器") {
                LabeledContent("恢复本机显示器") {
                    HStack(spacing: 10) {
                        Text("⌃⌥⌘ Esc").foregroundStyle(.secondary)
                        Button("立即恢复") { model.restoreDisplays() }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }
}

private struct HostGatewaySetup: View {
    @ObservedObject var model: HostModel
    @State private var address = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("添加服务地址", systemImage: "network").font(.headline)
            Text("向管理员索取 ForConnect 网关的 HTTPS 地址，或填写你自己部署的网关地址。Mac 和移动端需要使用同一个网关。")
                .font(.callout)
            TextField("https://connect.example.com", text: $address)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("服务地址")
                .onSubmit { connect() }
            Button("保存并开启远程访问") { connect() }
                .buttonStyle(.borderedProminent)
                .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            if let error = model.error {
                Text(error).foregroundStyle(.orange)
            }
            Text("连接成功后，打开「配对新设备」，用 iPhone 或 iPad 扫码。")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { address = model.serviceAddress }
    }

    private func connect() {
        model.serviceAddress = address.trimmingCharacters(in: .whitespacesAndNewlines)
        Task { await model.start() }
    }
}

private struct HostConnectionSettings: View {
    @ObservedObject var model: HostModel
    var body: some View {
        Form {
            Section {
                TextField("服务地址", text: $model.serviceAddress, prompt: Text("https://connect.example.com"))
                    .disabled(model.desiredRunning)
                if !model.desiredRunning {
                    Button("保存并开启远程访问") { Task { await model.start() } }
                        .disabled(model.gatewayURL == nil)
                }
            } header: {
                Text("连接服务")
            } footer: {
                Text(model.desiredRunning ? "在「通用」中关闭远程访问后即可更改地址。" : "填写管理员提供或自行部署的 HTTPS 网关地址。请让移动端使用同一个网关。")
            }
            Section {
                LabeledContent("设备 ID") {
                    Text(model.registrationDeviceID.isEmpty ? "尚未注册" : model.registrationDeviceID)
                        .font(.callout.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } header: {
                Text("本机身份")
            } footer: {
                Text("仅持有效配对码并完成配对的设备可以远程访问。")
            }
        }
        .formStyle(.grouped)
    }
}
