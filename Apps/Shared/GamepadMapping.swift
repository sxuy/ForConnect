import SwiftUI
import Combine
import GameController
import ForConnectCore

struct GamepadProfile: Codable {
    var enabled = false
    var bindings = defaults
    var deadzone = 0.2
    var sensitivity = 0.6
    static let controls = ["A", "B", "X", "Y", "LB", "RB", "LT", "RT", "菜单", "左摇杆按下", "右摇杆按下", "方向上", "方向下", "方向左", "方向右", "左摇杆上", "左摇杆下", "左摇杆左", "左摇杆右", "右摇杆上", "右摇杆下", "右摇杆左", "右摇杆右"]
    static let defaults = Dictionary(uniqueKeysWithValues: zip(controls, ["k44", "k41", "k21", "k8", "k20", "k9", "m1", "m0", "k41", "k225", "k6", "k82", "k81", "k80", "k79", "k26", "k22", "k4", "k7", "up", "down", "left", "right"]))
    static let actions: [(String, String)] = {
        let pointerActions: [(String, String)] = [("none", "不映射"), ("m0", "鼠标左键"), ("m1", "鼠标右键"), ("m2", "鼠标中键"), ("up", "鼠标向上"), ("down", "鼠标向下"), ("left", "鼠标向左"), ("right", "鼠标向右")]
        let letterActions: [(String, String)] = (0..<26).map { ("k\(4 + $0)", String(UnicodeScalar(65 + $0)!)) }
        let specialKeyActions: [(String, String)] = [("k44", "空格"), ("k40", "Return"), ("k41", "Escape"), ("k43", "Tab"), ("k42", "退格"), ("k225", "Shift"), ("k224", "Control"), ("k226", "Option"), ("k227", "Command"), ("k82", "↑"), ("k81", "↓"), ("k80", "←"), ("k79", "→")]
        let digitActions: [(String, String)] = (0..<10).map { ("k\($0 == 0 ? 39 : 29 + $0)", String($0)) }
        let functionActions: [(String, String)] = (1...12).map { ("k\(57 + $0)", "F\($0)") }
        var result = pointerActions
        result.append(contentsOf: letterActions)
        result.append(contentsOf: specialKeyActions)
        result.append(contentsOf: digitActions)
        result.append(contentsOf: functionActions)
        return result
    }()
}

@MainActor final class GamepadMapper: ObservableObject {
    @Published var profile: GamepadProfile {
        didSet { if let data = try? JSONEncoder().encode(profile) { storage.set(data, forKey: "gamepad.mapping.v1") } }
    }
    @Published var controllers: [GCController] = []
    @Published var selected = ""
    private var held = Set<String>()
    private var source = ""
    private let storage: UserDefaults
    init(storage: UserDefaults = .standard) {
        self.storage = storage
        profile = storage.data(forKey: "gamepad.mapping.v1").flatMap { try? JSONDecoder().decode(GamepadProfile.self, from: $0) } ?? GamepadProfile()
    }
    func id(_ controller: GCController) -> String { String(describing: ObjectIdentifier(controller)) }
    func refresh() {
        let found = GCController.controllers().filter { $0.extendedGamepad != nil }
        if found.map(id) != controllers.map(id) { controllers = found }
        if selected.isEmpty, let first = found.first { selected = id(first) }
    }
    private func modifiers(_ actions: Set<String>) -> KeyModifiers {
        var result: KeyModifiers = []
        if actions.contains("k225") { result.insert(.shift) }
        if actions.contains("k224") { result.insert(.control) }
        if actions.contains("k226") { result.insert(.option) }
        if actions.contains("k227") { result.insert(.command) }
        return result
    }
    private func event(_ action: String, down: Bool, point: NormalizedPoint, send: (InputEvent) -> Void) {
        if action.hasPrefix("k"), let hid = UInt16(action.dropFirst()) {
            send(.key(hid: hid, down: down, modifiers: modifiers(held), isRepeat: false))
        } else if action.hasPrefix("m"), let index = Int(action.dropFirst()) {
            send(.button(index: index, down: down, point: point, clicks: 1))
        }
    }
    func release(point: NormalizedPoint, send: (InputEvent) -> Void) {
        let previous = held; held.removeAll()
        for action in previous { event(action, down: false, point: point, send: send) }
    }
    func tick(active: Bool, point: NormalizedPoint, send: (InputEvent) -> Void) {
        refresh()
        if source != selected { release(point: point, send: send); source = selected }
        guard active, profile.enabled, let pad = controllers.first(where: { id($0) == selected })?.extendedGamepad else { release(point: point, send: send); return }
        let buttons: [GCControllerButtonInput?] = [pad.buttonA, pad.buttonB, pad.buttonX, pad.buttonY, pad.leftShoulder, pad.rightShoulder, pad.leftTrigger, pad.rightTrigger, pad.buttonMenu, pad.leftThumbstickButton, pad.rightThumbstickButton, pad.dpad.up, pad.dpad.down, pad.dpad.left, pad.dpad.right, pad.leftThumbstick.up, pad.leftThumbstick.down, pad.leftThumbstick.left, pad.leftThumbstick.right, pad.rightThumbstick.up, pad.rightThumbstick.down, pad.rightThumbstick.left, pad.rightThumbstick.right]
        apply(values: buttons.map { Double($0?.value ?? 0) }, point: point, send: send)
    }
    func apply(values: [Double], point: NormalizedPoint, send: (InputEvent) -> Void) {
        var desired = Set<String>(); var dx = 0.0; var dy = 0.0
        for (name, value) in zip(GamepadProfile.controls, values) {
            guard value > profile.deadzone, let action = profile.bindings[name] else { continue }
            let amount = (value - profile.deadzone) / max(0.01, 1 - profile.deadzone) * profile.sensitivity / 60
            switch action {
            case "up": dy -= amount
            case "down": dy += amount
            case "left": dx -= amount
            case "right": dx += amount
            case "none": break
            default: desired.insert(action)
            }
        }
        let old = held; held = desired
        for action in old.subtracting(desired) { event(action, down: false, point: point, send: send) }
        for action in desired.subtracting(old).sorted() { event(action, down: true, point: point, send: send) }
        if dx != 0 || dy != 0 { send(.move(.init(x: min(1, max(0, point.x + dx)), y: min(1, max(0, point.y + dy))))) }
    }
}

struct GamepadMappingPage: View {
    @ObservedObject var mapper: GamepadMapper
    var body: some View {
        Form {
            Section("手柄") {
                Toggle("启用手柄映射", isOn: $mapper.profile.enabled)
                Picker("已连接手柄", selection: $mapper.selected) {
                    Text("请选择").tag("")
                    ForEach(Array(mapper.controllers.enumerated()), id: \.offset) { index, controller in
                        Text("\(controller.vendorName ?? "手柄") · \(index + 1)").tag(mapper.id(controller))
                    }
                }
                if mapper.controllers.isEmpty { Text("请先通过系统蓝牙或 USB 连接手柄。").foregroundStyle(.secondary) }
                Text("配置自动保存在此设备，所有手柄共用此映射。配置期间暂停手柄输入。").font(.caption)
            }
            Section("摇杆") {
                Slider(value: $mapper.profile.deadzone, in: 0.05...0.5) { Text("死区") }
                Text("死区：\(Int(mapper.profile.deadzone * 100))%")
                Slider(value: $mapper.profile.sensitivity, in: 0.1...2) { Text("鼠标速度") }
                Text("鼠标速度：\(mapper.profile.sensitivity, specifier: "%.1f")")
            }
            Section("键鼠映射") {
                ForEach(GamepadProfile.controls, id: \.self) { control in
                    Picker(control, selection: Binding(get: { mapper.profile.bindings[control] ?? "none" }, set: { mapper.profile.bindings[control] = $0 })) {
                        ForEach(GamepadProfile.actions, id: \.0) { action in Text(action.1).tag(action.0) }
                    }
                }
                Button("恢复默认映射") { mapper.profile.bindings = GamepadProfile.defaults }
            }
            Section { Text("右摇杆默认控制桌面鼠标。需要锁定鼠标或原生模拟扳机的游戏可能不适用。") }
        }
        .navigationTitle("手柄映射")
    }
}

struct GamepadSessionModifier: ViewModifier {
    @StateObject private var mapper = GamepadMapper()
    @State private var showing = false
    @Environment(\.scenePhase) private var phase
    var active: Bool
    var point: () -> NormalizedPoint
    var send: (InputEvent) -> Void
    private let timer = Timer.publish(every: 1.0 / 60, on: .main, in: .common).autoconnect()
    func body(content: Content) -> some View {
        content.toolbar { ToolbarItem(placement: .automatic) { Button { showing = true } label: { Label("手柄映射", systemImage: "gamecontroller") } } }
            .sheet(isPresented: $showing) {
                NavigationStack {
                    GamepadMappingPage(mapper: mapper)
                        .toolbar { ToolbarItem(placement: .confirmationAction) { Button("完成") { showing = false } } }
                }
                #if os(macOS)
                .frame(width: 520, height: 650)
                #endif
            }
            .onReceive(timer) { _ in mapper.tick(active: active && phase == .active && !showing, point: point(), send: send) }
            .onChange(of: phase) { _, _ in mapper.release(point: point(), send: send) }
            .onChange(of: active) { _, _ in mapper.release(point: point(), send: send) }
            .onChange(of: showing) { _, _ in mapper.release(point: point(), send: send) }
            .onDisappear { mapper.release(point: point(), send: send) }
    }
}
