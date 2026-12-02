import Foundation

/// A transient loss of the rendezvous server does not revoke an already
/// authenticated media connection. Only the same device may reattach to it.
public struct DesktopSessionLease {
    public let sessionID: UUID
    public let deviceID: String
    public private(set) var lastActivity: TimeInterval
    public var timeout: TimeInterval = 45
    public init(sessionID: UUID, deviceID: String, now: TimeInterval) {
        self.sessionID = sessionID; self.deviceID = deviceID; lastActivity = now
    }
    public mutating func activity(now: TimeInterval) { lastActivity = max(lastActivity, now) }
    public func expired(now: TimeInterval) -> Bool { now - lastActivity > timeout }
    public func mayResume(sessionID: UUID, deviceID: String, now: TimeInterval) -> Bool {
        self.sessionID == sessionID && self.deviceID == deviceID && !expired(now: now)
    }
}

public struct DesktopMediaWatchdog {
    public enum Action: Equatable { case none, restartICE, rebuildSession }
    private var started: TimeInterval
    private var progressed: TimeInterval?
    private var frameCount = 0
    private var repairStarted: TimeInterval?
    private var rebuildRequested = false
    private var heartbeat: TimeInterval?
    private var hostHealth: DesktopHealthSnapshot?
    private var hostObserved: TimeInterval?
    private var hostProgress: TimeInterval?
    private var lastAction: String?
    private var lastActionTime: TimeInterval?
    public init(now: TimeInterval) { started = now }
    public var repairStatus: String {
        progressed == nil ? "正在建立 UDP 直连，等待首帧" : "画面暂时停顿，正在恢复"
    }
    public mutating func observe(frames: Int, now: TimeInterval) {
        guard frames > 0, frames != frameCount else { return }
        frameCount = frames; progressed = now; repairStarted = nil; rebuildRequested = false
    }
    public mutating func observeHeartbeat(now: TimeInterval) { heartbeat = now }
    public mutating func observeHost(_ health: DesktopHealthSnapshot, now: TimeInterval) {
        if let old = hostHealth, health.sentFrames > old.sentFrames { hostProgress = now }
        hostHealth = health; hostObserved = now
    }
    /// Local monotonic ages only. Missing observations stay absent; no endpoint
    /// identifiers or content are included. Reading this does not alter recovery.
    public func diagnostics(now: TimeInterval) -> [String: String] {
        var result: [String: String] = ["watchdogFrames": String(frameCount)]
        for (key, stamp) in [("watchdogFrameAgeMS", progressed),
                             ("watchdogHeartbeatAgeMS", heartbeat),
                             ("watchdogHostHealthAgeMS", hostObserved),
                             ("watchdogHostProgressAgeMS", hostProgress),
                             ("watchdogActionAgeMS", lastActionTime)] {
            if let stamp, now.isFinite, stamp.isFinite {
                result[key] = String(max(0, now - stamp) * 1000)
            }
        }
        result["watchdogLastAction"] = lastAction
        if let health = hostHealth {
            result["watchdogHostIdle"] = health.captureIdle ? "1" : "0"
            result["watchdogHostSentFrames"] = String(health.sentFrames)
            result["watchdogHostCaptureFrames"] = String(health.captureFrames)
            result["watchdogHostFailure"] = health.failure?.rawValue
        }
        return result
    }
    public mutating func poll(now: TimeInterval, signalingReady: Bool) -> Action {
        guard signalingReady, !rebuildRequested else { return .none }
        // A responsive, explicitly idle host is not a frozen desktop. Stale
        // reports do not grant an indefinite exemption to the watchdog.
        if progressed != nil, let health = hostHealth, health.captureIdle, health.failure == nil,
           now - (heartbeat ?? -.infinity) < 3, now - (hostObserved ?? -.infinity) < 3,
           now - (hostProgress ?? -.infinity) >= 8 {
            repairStarted = nil; return .none
        }
        let stalled = now - (progressed ?? started)
        let threshold: TimeInterval = progressed == nil ? 18 : 8
        guard stalled >= threshold else { return .none }
        if let repairStarted {
            if now - repairStarted >= 12 {
                rebuildRequested = true; lastAction = "rebuildSession"; lastActionTime = now
                return .rebuildSession
            }
            return .none
        }
        repairStarted = now
        lastAction = "restartICE"; lastActionTime = now
        return .restartICE
    }
}

/// Repeated failures try alternate paths; an explicit diagnostic mode is never
/// silently overridden. Successful stable media resets the escalation.
public struct DesktopRecoveryPlan {
    public private(set) var failures = 0
    private var healthySince: TimeInterval?
    private var lastSuccessfulPath: DesktopTransportMode?
    public init() {}
    public mutating func healthy(now: TimeInterval, path: DesktopTransportMode? = nil) {
        if healthySince == nil { healthySince = now }
        if let healthySince, now - healthySince >= 30 { failures = 0; if let path { lastSuccessfulPath = path } }
    }
    public mutating func failed(requested: DesktopTransportMode, available: [RelayICE], current: DesktopTransportMode? = nil) -> (mode: DesktopTransportMode, delay: TimeInterval) {
        healthySince = nil; failures += 1
        let delay = min(15, pow(2, Double(min(5, failures - 1))) * 0.5)
        return (requested.initialAttempt, delay)
    }
}

public extension DesktopMediaSnapshot {
    var transportMode: DesktopTransportMode? {
        guard localCandidateType != nil, remoteCandidateType != nil else { return nil }
        if localCandidateType == "relay" || remoteCandidateType == "relay" { return nil }
        return .direct
    }
}
