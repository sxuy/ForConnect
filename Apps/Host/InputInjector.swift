import AppKit
import ForConnectCore

final class InputInjector {
    private let stateLock = NSRecursiveLock()
    private let delivery = DispatchQueue(label: "org.forconnect.app.input", qos: .userInteractive)
    private var pending: [InputPacket] = []
    private var draining = false
    private var closed = false
    private var delivered = 0
    var deliveredCount: Int { stateLock.lock(); defer { stateLock.unlock() }; return delivered }
    let sessionID: UUID
    var displayID: CGDirectDisplayID
    private var ledger: InputLedger
    private let requiresFreshInput: Bool
    private let now: () -> TimeInterval
    private let onCopy: ((Int) -> Void)?
    private let eventSink: (CGEvent) -> Void
    private var modifiers: CGEventFlags = []
    private var surfaceID: UUID?
    private var simulator: SimulatorWindow?
    private var digitizer: FCSimulatorDigitizer?
    var simulatorInputInterrupted: Bool {
        stateLock.lock(); defer { stateLock.unlock() }
        return digitizer?.isInterrupted == true
    }
    private var simulatorPress: (NormalizedPoint, NormalizedPoint?)?
    private var downButtons = Set<Int>()
    private var scrollRemainder = CGPoint.zero
    var pointerSequence: UInt64 { stateLock.lock(); defer { stateLock.unlock() }; return ledger.pointerSequence }
    static let eventMarker: Int64 = 0x46434f4e4e
    private let marker: Int64
    init(sessionID: UUID, displayID: CGDirectDisplayID, requiresFreshInput: Bool = false,
         eventMarker: Int64 = InputInjector.eventMarker,
         now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         onCopy: ((Int) -> Void)? = nil,
         eventSink: @escaping (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }) {
        self.onCopy = onCopy
        self.marker = eventMarker
        self.requiresFreshInput = requiresFreshInput; self.now = now; self.eventSink = eventSink
        self.sessionID = sessionID; self.displayID = displayID; ledger = InputLedger(sessionID: sessionID)
    }
    /// A download request explicitly copies the selection; its caller watches
    /// the pasteboard, so do not also run the ordinary clipboard callback.
    func copySelection() {
        delivery.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock(); defer { self.stateLock.unlock() }
            guard !self.closed, self.simulator == nil else { return }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 8, keyDown: down)
                event?.flags = .maskCommand; self.post(event)
            }
        }
    }
    func updateDisplay(_ id: CGDirectDisplayID) {
        stateLock.lock(); defer { stateLock.unlock() }
        releaseAll(); pending.removeAll(); displayID = id
    }
    func updateSurface(id: UUID, simulator: SimulatorWindow?, digitizer: FCSimulatorDigitizer? = nil) {
        stateLock.lock(); defer { stateLock.unlock() }
        releaseAll()
        self.surfaceID = id; self.simulator = simulator; self.digitizer = digitizer
    }
    private func handleSimulator(_ event: InputEvent, window: SimulatorWindow) {
        if event == .simulatorHome {
            releaseSimulatorTouch()
            if window.stillPresented { digitizer?.pressHome() }
            return
        }
        guard case let .simulatorTouch(phase, windowFirst, windowSecond) = event else { return }
        if phase == .began {
            releaseSimulatorTouch()
            guard window.stillPresented else { return }
        }
        else if simulatorPress == nil { return }
        guard let first = window.screenPoint(fromWindow: windowFirst, clamp: phase != .began) else { return }
        let second = windowSecond.flatMap { window.screenPoint(fromWindow: $0, clamp: phase != .began) }
        guard windowSecond == nil || second != nil else { return }
        digitizer?.sendPhase(phase.rawValue, point: window.digitizerPoint(first),
                             otherPoint: second.map(window.digitizerPoint) ?? .zero, hasOther: second != nil)
        simulatorPress = phase == .ended ? nil : (first, second)
    }
    private func releaseSimulatorTouch() {
        if let (first, second) = simulatorPress, let simulator {
            digitizer?.sendPhase(SimulatorTouchPhase.ended.rawValue, point: simulator.digitizerPoint(first),
                                 otherPoint: second.map(simulator.digitizerPoint) ?? .zero, hasOther: second != nil)
        }
        simulatorPress = nil
    }
    func receive(_ packet: InputPacket) throws {
        stateLock.lock(); defer { stateLock.unlock() }
        guard !closed else { return }
        guard packet.sessionID == sessionID else { throw ConnectionFault.staleSession }
        guard packet.surfaceID == surfaceID else { return }
        guard InputFreshness.accepts(packet, required: requiresFreshInput, now: now()) else {
            releaseAll(); return
        }
        // Release before ledger.accept clears the pressed sets.
        if case .releaseAll = packet.event {
            guard packet.sessionID == sessionID else { throw ConnectionFault.staleSession }
            let held = ledger
            guard try ledger.accept(packet) else { return }
            releaseKeys(held.pressedKeys, buttons: held.pressedButtons); return
        }
        guard try ledger.accept(packet) else { return }
        delivered += 1
        if let simulator { handleSimulator(packet.event, window: simulator); return }
        switch packet.event {
        case .move(let point):
            let button = downButtons.first ?? 0
            let type: CGEventType = downButtons.isEmpty ? .mouseMoved : button == 0 ? .leftMouseDragged : button == 1 ? .rightMouseDragged : .otherMouseDragged
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location(point), mouseButton: mouseButton(button))
            event?.flags = modifiers; post(event)
        case .button(let index, let down, let point, let clicks):
            if down { downButtons.insert(index) } else { downButtons.remove(index) }
            let type: CGEventType = index == 0 ? (down ? .leftMouseDown : .leftMouseUp) : index == 1 ? (down ? .rightMouseDown : .rightMouseUp) : (down ? .otherMouseDown : .otherMouseUp)
            let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: location(point), mouseButton: mouseButton(index))
            event?.setIntegerValueField(.mouseEventClickState, value: Int64(clicks)); event?.flags = modifiers; post(event)
        case .scroll(let dx, let dy, let phase, let momentum, let point):
            // Retain subpixel trackpad deltas instead of rounding each to zero.
            scrollRemainder.x += dx; scrollRemainder.y += dy
            let x = scrollRemainder.x.rounded(.towardZero), y = scrollRemainder.y.rounded(.towardZero)
            scrollRemainder.x -= x; scrollRemainder.y -= y
            let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(y), wheel2: Int32(x), wheel3: 0)
            event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase == 1 ? 1 : phase == 3 ? 4 : phase == 4 ? 8 : phase == 0 ? 0 : 2)
            event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(momentum ?? 0))
            if let point {
                let destination = location(point)
                let hover = CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: destination, mouseButton: .left)
                hover?.flags = modifiers; post(hover)
                event?.location = destination
            }
            event?.flags = modifiers; post(event)
            if phase == 3 || phase == 4 || momentum == 3 { scrollRemainder = .zero }
        case .key(let hid, let down, let flags, let repeatKey):
            modifiers = cgFlags(flags)
            guard let code = Self.keyCodes[hid] else { return }
            let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: down)
            if down, !repeatKey, hid == 6 || hid == 27, flags.subtracting(.capsLock) == .command, event != nil {
                onCopy?(NSPasteboard.general.changeCount)
            }
            if Self.isModifier(hid) { event?.type = .flagsChanged }
            event?.flags = modifiers; event?.setIntegerValueField(.keyboardEventAutorepeat, value: repeatKey ? 1 : 0); post(event)
        case .text(let text):
            let units = Array(text.utf16)
            guard !units.isEmpty else { return }
            for down in [true, false] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: down)
                units.withUnsafeBufferPointer { event?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: $0.baseAddress!) }
                event?.flags = []; post(event)
            }
        case .simulatorTouch, .simulatorHome, .releaseAll: break
        }
    }
    func enqueue(_ packet: InputPacket) {
        stateLock.lock(); defer { stateLock.unlock() }
        guard !closed else { return }
        // Only adjacent moves can replace one another. A button/key is a fence.
        if let previous = pending.last, let merged = previous.coalescing(packet) { pending[pending.count - 1] = merged }
        else if pending.count < 128 { pending.append(packet) }
        else { pending.removeAll(); releaseAll(); return }
        guard !draining else { return }; draining = true
        delivery.async { [weak self] in
            guard let self else { return }
            while true {
                self.stateLock.lock()
                guard !self.pending.isEmpty, !self.closed else { self.draining = false; self.stateLock.unlock(); return }
                let packet = self.pending.removeFirst()
                // Keep the lock through injection so stop/release cannot race it.
                do { try self.receive(packet) } catch { self.releaseAll() }
                self.stateLock.unlock()
            }
        }
    }
    func close() { stateLock.lock(); defer { stateLock.unlock() }; closed = true; releaseAll() }
    func releaseAll() {
        stateLock.lock(); defer { stateLock.unlock() }
        pending.removeAll()
        let held = ledger.release(); releaseKeys(held.keys, buttons: held.buttons)
    }
    private func releaseKeys(_ keys: Set<UInt16>, buttons: Set<Int>) {
        if simulator != nil { releaseSimulatorTouch(); return }
        for key in keys {
            if let code = Self.keyCodes[key] {
                let event = CGEvent(keyboardEventSource: nil, virtualKey: code, keyDown: false)
                if Self.isModifier(key) { event?.type = .flagsChanged }
                event?.flags = []; post(event)
            }
        }
        // Shortcut packets can carry Command/Option without a separate modifier
        // keyDown. Release that state even when the ordinary key is already up.
        if !modifiers.isEmpty {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: 55, keyDown: false)
            event?.type = .flagsChanged; event?.flags = []; post(event)
        }
        let position = CGEvent(source: nil)?.location ?? .zero
        for button in buttons {
            let event = CGEvent(mouseEventSource: nil, mouseType: button == 0 ? .leftMouseUp : button == 1 ? .rightMouseUp : .otherMouseUp, mouseCursorPosition: position, mouseButton: mouseButton(button))
            event?.flags = []; post(event)
        }
        modifiers = []; downButtons = []; scrollRemainder = .zero
    }
    private func location(_ point: NormalizedPoint) -> CGPoint {
        let bounds = CGDisplayBounds(displayID)
        return CGPoint(x: bounds.minX + point.x * max(0, bounds.width - 1), y: bounds.minY + point.y * max(0, bounds.height - 1))
    }
    private func mouseButton(_ index: Int) -> CGMouseButton { index == 0 ? .left : index == 1 ? .right : .center }
    private static func isModifier(_ hid: UInt16) -> Bool { (224...231).contains(hid) || hid == 57 }
    private func post(_ event: CGEvent?) {
        guard let event else { return }
        event.setIntegerValueField(.eventSourceUserData, value: marker); eventSink(event)
    }
    private func cgFlags(_ value: KeyModifiers) -> CGEventFlags {
        var flags: CGEventFlags = []
        if value.contains(.shift) { flags.insert(.maskShift) }; if value.contains(.control) { flags.insert(.maskControl) }
        if value.contains(.option) { flags.insert(.maskAlternate) }; if value.contains(.command) { flags.insert(.maskCommand) }
        if value.contains(.capsLock) { flags.insert(.maskAlphaShift) }; return flags
    }
    // USB HID usages to macOS virtual key codes (physical ANSI layout).
    private static let keyCodes: [UInt16: CGKeyCode] = [
        4:0,5:11,6:8,7:2,8:14,9:3,10:5,11:4,12:34,13:38,14:40,15:37,16:46,17:45,18:31,19:35,20:12,21:15,22:1,23:17,24:32,25:9,26:13,27:7,28:16,29:6,
        30:18,31:19,32:20,33:21,34:23,35:22,36:26,37:28,38:25,39:29,
        40:36,41:53,42:51,43:48,44:49,45:27,46:24,47:33,48:30,49:42,50:42,51:41,52:39,53:50,54:43,55:47,56:44,57:57,
        58:122,59:120,60:99,61:118,62:96,63:97,64:98,65:100,66:101,67:109,68:103,69:111,
        73:114,74:115,75:116,76:117,77:119,78:121,79:124,80:123,81:125,82:126,
        84:75,85:67,86:78,87:69,88:76,89:83,90:84,91:85,92:86,93:87,94:88,95:89,96:91,97:92,98:82,99:65,
        224:59,225:56,226:58,227:55,228:62,229:60,230:61,231:54
    ]
    static func hidUsage(for virtualKey: CGKeyCode) -> UInt16? {
        keyCodes.first { $0.value == virtualKey }?.key
    }
}
