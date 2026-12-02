import ActivityKit
import Foundation
import UIKit

@MainActor final class DesktopActivityController {
    private var activity: Activity<DesktopActivityAttributes>?
    private var updates: Task<Void, Never>?
    func start(hostFingerprint: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        if activity?.attributes.hostFingerprint == hostFingerprint { update(paused: false); return }
        end()
        do {
            activity = try Activity.request(attributes: DesktopActivityAttributes(token: UUID(), hostFingerprint: hostFingerprint),
                content: ActivityContent(state: .init(paused: false), staleDate: Date().addingTimeInterval(30)), pushType: nil)
        } catch { /* A denied Live Activity must not interrupt desktop access. */ }
    }
    func update(paused: Bool) {
        guard let activity else { return }
        let previous = updates
        // A bounded task lets the final paused state reach ActivityKit during
        // the background transition; it is not used to keep media running.
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Update desktop activity", expirationHandler: nil)
        updates = Task {
            defer { if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) } }
            await previous?.value
            guard !Task.isCancelled else { return }
            await activity.update(ActivityContent(state: .init(paused: paused), staleDate: paused ? nil : Date().addingTimeInterval(30)))
        }
    }
    func end() {
        updates?.cancel(); updates = nil
        let old = Activity<DesktopActivityAttributes>.activities
        activity = nil
        guard !old.isEmpty else { return }
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "End desktop activity", expirationHandler: nil)
        Task {
            defer { if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) } }
            for value in old { await value.end(nil, dismissalPolicy: .immediate) }
        }
    }
    func host(for url: URL) -> String? {
        guard let token = DesktopBackgroundPolicy.resumeToken(from: url) else { return nil }
        guard let match = Activity<DesktopActivityAttributes>.activities.first(where: {
            $0.attributes.token == token && ($0.activityState == .active || $0.activityState == .stale)
        }) else { return nil }
        activity = match
        return match.attributes.hostFingerprint
    }
}
