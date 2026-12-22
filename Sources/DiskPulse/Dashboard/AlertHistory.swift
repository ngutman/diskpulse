import Foundation
import DiskPulseCore

/// One trigger and its optional recovery. A retained history can start mid-alert.
struct AlertIncident: Identifiable {
    let latest: AlertEvent
    let trigger: AlertEvent?
    var id: String { latest.id }

    static func histories(_ events: [AlertEvent]) -> [String: [AlertIncident]] {
        Dictionary(grouping: events, by: \.ruleId).mapValues { transitions in
            var history: [AlertIncident] = []
            // Preserve source order for equal timestamps (newest first).
            for event in transitions.sorted(by: { $0.triggeredAt > $1.triggeredAt }) {
                if event.isActive, let recovery = history.last, recovery.trigger == nil {
                    history[history.count - 1] = AlertIncident(latest: recovery.latest, trigger: event)
                } else {
                    history.append(AlertIncident(latest: event, trigger: event.isActive ? event : nil))
                }
            }
            return history
        }
    }

    var duration: String? {
        guard !latest.isActive, let trigger else { return nil }
        let seconds = latest.triggeredAt.timeIntervalSince(trigger.triggeredAt)
        return Duration.seconds(seconds).formatted(.units(allowed: [.days, .hours, .minutes, .seconds],
                                                          width: .abbreviated, maximumUnitCount: 2))
    }
}
