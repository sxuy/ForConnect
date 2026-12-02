import Foundation

public struct TrackpadPoint: Equatable {
    public var x: Double
    public var y: Double
    public init(x: Double, y: Double) { self.x = x; self.y = y }
    public static let zero = Self(x: 0, y: 0)
    public var length: Double { hypot(x, y) }
    static func - (a: Self, b: Self) -> Self { .init(x: a.x - b.x, y: a.y - b.y) }
}

/// Acceleration changes gain, never delays the pointer position. Slow movements
/// remain precise; a fast sweep can cross a desktop on a small phone trackpad.
public struct TrackpadMotion {
    private var speed = 0.0
    public init() {}
    public mutating func reset() { speed = 0 }
    public mutating func move(from point: NormalizedPoint, delta: TrackpadPoint, elapsed: Double, aspect: Double, sensitivity: Double) -> NormalizedPoint {
        guard point.isValid, delta.x.isFinite, delta.y.isFinite, elapsed.isFinite, aspect.isFinite, sensitivity.isFinite else { return point }
        let dt = min(0.1, max(1.0 / 240, elapsed))
        let instantaneous = min(2400, delta.length / dt)
        speed += (instantaneous - speed) * (1 - exp(-dt / 0.035))
        let acceleration = min(1, max(0, (speed - 70) / 700))
        let gain = (0.85 + 3.65 * acceleration * acceleration * (3 - 2 * acceleration)) * min(2.5, max(0.4, sensitivity))
        let height = 900.0, width = height * min(3, max(0.5, aspect))
        return .init(x: min(1, max(0, point.x + delta.x * gain / width)), y: min(1, max(0, point.y + delta.y * gain / height)))
    }
}

/// Remote cursor samples acknowledge the input they reflect. An older sample
/// must never undo a locally rendered movement on a high-latency connection.
public struct PointerPrediction {
    public private(set) var point = NormalizedPoint(x: 0.5, y: 0.5)
    public private(set) var sequence: UInt64 = 0
    private var localTime = -Double.infinity
    public init() {}
    public mutating func reset(point: NormalizedPoint = .init(x: 0.5, y: 0.5)) {
        self.point = point; sequence = 0; localTime = -.infinity
    }
    public mutating func local(_ point: NormalizedPoint, sequence: UInt64, time: Double) {
        guard point.isValid, time.isFinite else { return }
        self.point = point; self.sequence = sequence; localTime = time
    }
    public mutating func remote(_ point: NormalizedPoint, acknowledged: UInt64?, time: Double, roundTripMS: Double) -> NormalizedPoint {
        guard point.isValid else { return self.point }
        if let acknowledged, acknowledged < sequence { return self.point }
        let quiet = acknowledged == nil ? min(1, max(0.2, roundTripMS / 500 + 0.1)) : 0.08
        if time - localTime >= quiet { self.point = point }
        return self.point
    }
}

public enum TrackpadAction: Equatable {
    case move(TrackpadPoint, elapsed: Double)
    case button(index: Int, down: Bool, clicks: Int)
    case scroll(TrackpadPoint, phase: Int)
    case momentum(TrackpadPoint)
    case feedback
}

/// Touch-only gesture recognition avoids the delayed single-click introduced by
/// waiting for a double-tap recognizer to fail. First tap clicks immediately;
/// the second tap uses clickCount=2 and can become a held drag.
public struct TrackpadGesture {
    private enum Mode { case pointer, drag, scroll, ignored }
    private var contacts: [Int: TrackpadPoint] = [:]
    private var origins: [Int: TrackpadPoint] = [:]
    private var mode: Mode = .pointer
    private var startTime = 0.0
    private var lastTime = 0.0
    private var maximumTouches = 0
    private var travelled = 0.0
    private var scrollStarted = false
    private var scrollVelocity = TrackpadPoint.zero
    private var dragClicks = 1
    private var pendingSecondaryTap = false
    private var lastTapTime = -Double.infinity
    private var lastTapPoint = TrackpadPoint.zero
    public var tapToClick = true
    public var longPressToDrag = true
    public var naturalScrolling = true
    public var active: Bool { !contacts.isEmpty }
    public var holdDeadline: Double? { mode == .pointer && contacts.count == 1 && travelled < 7 && longPressToDrag ? startTime + 0.4 : nil }
    public init() {}
    private func centroid(_ points: [Int: TrackpadPoint]) -> TrackpadPoint {
        guard !points.isEmpty else { return .zero }
        return .init(x: points.values.reduce(0) { $0 + $1.x } / Double(points.count), y: points.values.reduce(0) { $0 + $1.y } / Double(points.count))
    }
    public mutating func begin(_ points: [Int: TrackpadPoint], time: Double) -> [TrackpadAction] {
        var actions: [TrackpadAction] = []
        if contacts.isEmpty {
            mode = .pointer; maximumTouches = 0; travelled = 0; pendingSecondaryTap = false; startTime = time; lastTime = time
            scrollStarted = false; scrollVelocity = .zero
        }
        contacts.merge(points) { _, new in new }; origins.merge(points) { _, new in new }
        maximumTouches = max(maximumTouches, contacts.count)
        if contacts.count == 1, maximumTouches == 1, let point = contacts.values.first,
           tapToClick, time - lastTapTime < 0.3, (point - lastTapPoint).length < 30 {
            mode = .drag; dragClicks = 2; lastTapTime = -.infinity
            actions.append(.button(index: 0, down: true, clicks: 2)); actions.append(.feedback)
        } else if contacts.count == 2 {
            if mode == .drag { actions.append(.button(index: 0, down: false, clicks: dragClicks)) }
            mode = .scroll; origins = contacts; travelled = 0; scrollVelocity = .zero
            lastTapTime = -.infinity
        } else if contacts.count > 2 {
            if mode == .drag { actions.append(.button(index: 0, down: false, clicks: dragClicks)) }
            if scrollStarted { actions.append(.scroll(.zero, phase: 4)) }
            mode = .ignored; scrollStarted = false; lastTapTime = -.infinity
        }
        lastTime = time
        return actions
    }
    public mutating func update(_ points: [Int: TrackpadPoint], time: Double) -> [TrackpadAction] {
        guard !contacts.isEmpty else { return [] }
        let previous = centroid(contacts)
        for (id, point) in points where contacts[id] != nil { contacts[id] = point }
        let next = centroid(contacts), delta = next - previous
        let dt = min(0.1, max(1.0 / 240, time - lastTime)); lastTime = time
        let spread = contacts.map { id, point in (point - (origins[id] ?? point)).length }.max() ?? 0
        travelled = max(travelled + delta.length, spread)
        switch mode {
        case .pointer, .drag:
            return delta.length > 0 ? [.move(delta, elapsed: dt)] : []
        case .scroll:
            guard travelled >= 3 || scrollStarted, delta.length > 0 else { return [] }
            let sign = naturalScrolling ? 1.0 : -1.0
            let raw = scrollStarted ? delta : next - centroid(origins)
            let amount = TrackpadPoint(x: raw.x * sign, y: raw.y * sign)
            let phase = scrollStarted ? 2 : 1; scrollStarted = true
            let blend = 1 - exp(-dt / 0.04)
            scrollVelocity.x += (amount.x / dt - scrollVelocity.x) * blend
            scrollVelocity.y += (amount.y / dt - scrollVelocity.y) * blend
            return [.scroll(amount, phase: phase)]
        case .ignored: return []
        }
    }
    public mutating func advance(time: Double) -> [TrackpadAction] {
        guard let deadline = holdDeadline, time >= deadline else { return [] }
        mode = .drag; dragClicks = 1; lastTapTime = -.infinity
        return [.button(index: 0, down: true, clicks: 1), .feedback]
    }
    public mutating func end(_ ids: Set<Int>, time: Double) -> [TrackpadAction] {
        guard !contacts.isEmpty, !ids.isDisjoint(with: contacts.keys) else { return [] }
        var actions: [TrackpadAction] = []
        let location = centroid(origins)
        if mode == .scroll && !scrollStarted && travelled < 7 { pendingSecondaryTap = true }
        if mode == .drag { actions.append(.button(index: 0, down: false, clicks: dragClicks)) }
        if mode == .scroll, scrollStarted {
            actions.append(.scroll(.zero, phase: 3))
            if time - lastTime < 0.08, scrollVelocity.length > 80 { actions.append(.momentum(scrollVelocity)) }
        }
        for id in ids { contacts.removeValue(forKey: id) }
        if contacts.isEmpty {
            if travelled < 7, time - startTime < 0.35, tapToClick, mode == .pointer || (pendingSecondaryTap && !scrollStarted) {
                let button = maximumTouches == 2 ? 1 : 0
                actions += [.button(index: button, down: true, clicks: 1), .button(index: button, down: false, clicks: 1), .feedback]
                if button == 0 { lastTapTime = time; lastTapPoint = location }
            }
            origins = [:]; scrollStarted = false; maximumTouches = 0
        } else {
            // Lifting one finger during a scroll never starts a pointer jump or a click.
            mode = .ignored; scrollStarted = false
        }
        return actions
    }
    public mutating func cancel() -> [TrackpadAction] {
        var actions: [TrackpadAction] = []
        if active, mode == .drag { actions.append(.button(index: 0, down: false, clicks: dragClicks)) }
        if active, scrollStarted { actions.append(.scroll(.zero, phase: 4)) }
        contacts = [:]; origins = [:]; maximumTouches = 0; scrollStarted = false; mode = .pointer; lastTapTime = -.infinity
        return actions
    }
}

public struct TrackpadMomentum {
    private var velocity = TrackpadPoint.zero
    private var time = 0.0
    public var active: Bool { velocity.length >= 8 }
    public init() {}
    public mutating func start(velocity: TrackpadPoint, time: Double) {
        self.velocity = .init(x: min(2400, max(-2400, velocity.x)), y: min(2400, max(-2400, velocity.y))); self.time = time
    }
    public mutating func stop() { velocity = .zero }
    public mutating func step(time: Double) -> TrackpadPoint? {
        guard active, time > self.time else { return nil }
        let dt = min(0.05, time - self.time); self.time = time
        let decay = exp(-7.5 * dt)
        let delta = TrackpadPoint(x: velocity.x * (1 - decay) / 7.5, y: velocity.y * (1 - decay) / 7.5)
        velocity.x *= decay; velocity.y *= decay
        return delta
    }
}
