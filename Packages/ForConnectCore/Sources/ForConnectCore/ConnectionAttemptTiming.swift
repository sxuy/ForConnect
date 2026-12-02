import Foundation

public enum ConnectionAttemptTiming {
    public static let ordinarySeconds: TimeInterval = 10
    public static let pairingSeconds: TimeInterval = 30
    public static let maximumBudgetMS = 30000
    public static func remaining(started: TimeInterval?, now: TimeInterval, pairing: Bool) -> Int {
        let duration = pairing ? pairingSeconds : ordinarySeconds
        return max(0, Int((duration - max(0, now - (started ?? now))) * 1000))
    }
}
