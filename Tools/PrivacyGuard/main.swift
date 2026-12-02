import AppKit
import ForConnectCore

private final class GuardWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}
private final class Protector: NSObject, NSApplicationDelegate {
    var config: PrivacyGuardConfiguration?
    var windows: [NSWindow] = []
    var tap: CFMachPort?
    var source: CFRunLoopSource?
    var connection: NSXPCConnection?
    var lastHost = ProcessInfo.processInfo.systemUptime
    var lastDaemon = ProcessInfo.processInfo.systemUptime
    var timer: Timer?
    var stopping = false
    var ready = false
    var unlockSent = false
    var daemonInFlight = false
    var topology = ""
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.prohibited)
        DispatchQueue.global(qos: .userInitiated).async {
            guard let line = readLine(), let data = line.data(using: .utf8),
                  let config = try? JSONDecoder().decode(PrivacyGuardConfiguration.self, from: data) else { DispatchQueue.main.async { NSApp.terminate(nil) }; return }
            DispatchQueue.main.async { self.start(config) }
            while let line = readLine() {
                guard line.utf8.count < 4096, let data = line.data(using: .utf8), let command = try? JSONDecoder().decode(PrivacyGuardCommand.self, from: data) else { break }
                DispatchQueue.main.async { self.command(command) }
            }
            DispatchQueue.main.async { self.relock("主机进程已退出。") }
        }
    }
    func report(_ event: PrivacyGuardReport.Event, reason: String? = nil) {
        let value = PrivacyGuardReport(event: event, windows: windows.map { UInt32($0.windowNumber) }, reason: reason)
        if let data = try? JSONEncoder().encode(value) { FileHandle.standardOutput.write(data + Data([10])) }
    }
    func start(_ config: PrivacyGuardConfiguration) {
        guard config.binding.userID == getuid(), config.binding.loginSessionID == LockedUseSystem.auditSession,
              config.hostPID == getppid(), LockedUseSystem.lockState == .locked, LockedUseSystem.canLock else {
            report(.failed, reason: "保护进程所在用户会话无效。"); NSApp.terminate(nil); return
        }
        self.config = config; topology = LockedUseSystem.displayProfile
        let mask = [CGEventType.keyDown, .keyUp, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                    .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
            .reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        tap = CGEvent.tapCreate(tap: .cghidEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return nil }
            let owner = Unmanaged<Protector>.fromOpaque(context).takeUnretainedValue()
            if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                owner.relock("本地输入监控已中断。"); return nil
            }
            guard let config = owner.config else { return nil }
            let pid = event.getIntegerValueField(.eventSourceUnixProcessID)
            let marked = event.getIntegerValueField(.eventSourceUserData) == config.eventMarker
            if !owner.stopping, marked, pid == Int64(config.hostPID) || (pid == Int64(getpid()) && owner.unlockSent) {
                return Unmanaged.passUnretained(event)
            }
            if !owner.stopping {
                owner.report(.localInput)
                owner.sendDaemon(.localInput)
                owner.relock("检测到本地操作，请在 Mac 上正常解锁。")
            }
            return nil
        }, userInfo: Unmanaged.passUnretained(self).toOpaque())
        guard let tap else { report(.failed, reason: "保护进程需要辅助功能/输入监控权限。"); NSApp.terminate(nil); return }
        source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes); CGEvent.tapEnable(tap: tap, enable: true)
        for screen in NSScreen.screens {
            let window = GuardWindow(contentRect: screen.frame, styleMask: .borderless, backing: .buffered, defer: false)
            window.backgroundColor = .black; window.isOpaque = true; window.hasShadow = false
            window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()) + 1)
            window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            window.canBecomeVisibleWithoutLogin = true; window.isReleasedWhenClosed = false
            window.ignoresMouseEvents = false; window.orderFrontRegardless(); windows.append(window)
        }
        guard !windows.isEmpty else { relock("没有可保护的显示器。"); return }
        let connection = NSXPCConnection(machServiceName: LockedUseService.guardService, options: .privileged)
        do { connection.setCodeSigningRequirement(try HelperSigning.requirement(identifier: LockedUseService.daemonIdentifier)) }
        catch { relock(error.localizedDescription); return }
        connection.remoteObjectInterface = NSXPCInterface(with: UnlockServiceProtocol.self)
        connection.invalidationHandler = { DispatchQueue.main.async { self.relock("系统保护服务已退出。") } }
        connection.interruptionHandler = connection.invalidationHandler
        connection.resume(); self.connection = connection
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.tick() }
        sendDaemon(.heartbeat)
    }
    func command(_ command: PrivacyGuardCommand) {
        lastHost = ProcessInfo.processInfo.systemUptime
        switch command.action {
        case .heartbeat: break
        case .stop: relock(nil)
        case .unlock:
            guard ready, !stopping, !unlockSent, let config else { return }
            unlockSent = true; LockedUseSystem.requestUnlock(marker: config.eventMarker)
        }
    }
    func sendDaemon(_ operation: LockedUseServiceRequest.Operation) {
        guard let config, let connection else { return }
        let request = LockedUseServiceRequest(operation: operation, binding: config.binding, windowIDs: windows.map { UInt32($0.windowNumber) })
        guard let data = try? JSONEncoder().encode(request) else { return }
        daemonInFlight = true
        let proxy = connection.remoteObjectProxyWithErrorHandler { _ in DispatchQueue.main.async { self.daemonInFlight = false; self.relock("系统保护服务不可用。") } } as? UnlockServiceProtocol
        proxy?.request(data) { _, error in DispatchQueue.main.async {
            self.daemonInFlight = false
            guard error == nil else { self.relock(error); return }
            self.lastDaemon = ProcessInfo.processInfo.systemUptime
            if !self.ready, !self.stopping { self.ready = true; self.report(.ready) }
        } }
    }
    func tick() {
        let now = ProcessInfo.processInfo.systemUptime
        if !stopping {
            if now - lastHost >= 5 || now - lastDaemon >= 5 || topology != LockedUseSystem.displayProfile || tap.map({ !CGEvent.tapIsEnabled(tap: $0) }) != false {
                relock("保护租约或显示配置已变化。")
            } else { if !daemonInFlight { sendDaemon(.heartbeat) }; report(.alive) }
        }
        if stopping {
            if LockedUseSystem.lockState == .locked { finish() }
            else { try? LockedUseSystem.lock() }
        }
    }
    func relock(_ reason: String?) {
        if !stopping { stopping = true; report(.failed, reason: reason) }
        try? LockedUseSystem.lock()
        if timer == nil { timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.tick() } }
        if LockedUseSystem.lockState == .locked { finish() }
    }
    func finish() {
        report(.locked); timer?.invalidate(); timer = nil
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        windows.forEach { $0.close() }; windows = []
        connection?.invalidationHandler = nil; connection?.invalidate(); connection = nil
        NSApp.terminate(nil)
    }
}
private let application = NSApplication.shared
private let protector = Protector()
application.delegate = protector; application.run()
