import Foundation

/// Transitions, including recoveries, are persisted as events. Replaying the latest
/// transition keeps the hysteresis band intact across app restarts.
public final class AlertEngine: Sendable {
    public init() {}

    public static var defaultRules: [AlertRule] {
        [
            AlertRule(id: "free", title: "Low free space", kind: .lowFreeSpace, thresholdBytes: 100_000_000_000),
            AlertRule(id: "growth", title: "Rapid storage burn", kind: .burnRateSpike, thresholdBytes: 5_000_000_000, window: .h1),
            AlertRule(id: "docker", title: "Docker.raw watchlist", kind: .pathBudget, thresholdBytes: 80_000_000_000, targetMatch: "Docker.raw"),
            AlertRule(id: "derived-data", title: "Xcode DerivedData watchlist", kind: .pathBudget, thresholdBytes: 25_000_000_000, targetMatch: "~/Library/Developer/Xcode/DerivedData")
        ]
    }

    public func evaluate(rules: [AlertRule], container: APFSContainerSnapshot, items: [ClassifiedItem],
                         deltasByWindow: [TimeWindow: [DeltaEntry]], recentEvents: [AlertEvent], now: Date,
                         trendPointsByWindow: [TimeWindow: [TrendPoint]] = [:]) -> [AlertEvent] {
        let history = Dictionary(grouping: recentEvents.filter { $0.triggeredAt <= now }, by: \.ruleId)
        return rules.compactMap { rule in
            guard rule.isEnabled, (rule.snoozedUntil ?? .distantPast) <= now,
                  let bytes = observed(rule, container, items, trendPointsByWindow) else { return nil }
            let previous = history[rule.id] ?? []
            let active = previous.max { $0.triggeredAt < $1.triggeredAt }?.isActive ?? false
            let floor = rule.kind == .lowFreeSpace
            let threshold = rule.thresholdBytes
            if active {
                // Require a full 5% recovery, rounding fractional bytes away from the threshold.
                let margin = threshold / 20 + (threshold % 20 == 0 ? 0 : 1)
                guard floor ? bytes - threshold >= margin : bytes <= threshold - margin else { return nil }
            } else {
                guard floor ? bytes < threshold : bytes > threshold else { return nil }
                let cooldown = TimeInterval(max(0, rule.cooldownMinutes)) * 60
                guard !previous.contains(where: { $0.isActive && now.timeIntervalSince($0.triggeredAt) < cooldown }) else { return nil }
            }
            let value = ByteFormatting.decimalString(bytes)
            let limit = ByteFormatting.decimalString(threshold)
            let window = rule.kind == .burnRateSpike ? " in \((rule.window ?? .h1).displayLabel)" : ""
            let detail = "\(active ? "Recovered" : "Triggered") at \(value)\(window) (threshold \(limit))."
            return AlertEvent(ruleId: rule.id, triggeredAt: now, title: rule.title, detail: detail,
                              observedBytes: bytes, isActive: !active, thresholdBytes: threshold)
        }
    }

    private func observed(_ rule: AlertRule, _ container: APFSContainerSnapshot, _ items: [ClassifiedItem],
                          _ samples: [TimeWindow: [TrendPoint]]) -> Int64? {
        switch rule.kind {
        case .lowFreeSpace: return container.strictFreeBytes
        case .burnRateSpike:
            let window = rule.window ?? .h1
            let cutoff = container.timestamp.addingTimeInterval(-window.durationSeconds)
            guard let first = samples[window]?.lazy.filter({
                $0.timestamp >= cutoff && $0.timestamp < container.timestamp
            }).min(by: { $0.timestamp < $1.timestamp }) else { return nil }
            return container.capacityInUseBytes - first.usedBytes
        case .pathBudget, .softwareBudget:
            guard let match = rule.targetMatch?.trimmingCharacters(in: .whitespacesAndNewlines), !match.isEmpty else { return nil }
            let target = RuleEngine.normalizedPath(match).lowercased()
            return items.reduce(0) { total, item in
                let matches: Bool
                if rule.kind == .softwareBudget {
                    matches = item.software.caseInsensitiveCompare(match) == .orderedSame
                } else {
                    let path = RuleEngine.normalizedPath(item.path).lowercased()
                    if target == "/" {
                        matches = path.hasPrefix("/") || path.under("~")
                    } else if target == "~" {
                        matches = path.under("~")
                    } else if !target.contains("/") {
                        matches = path == target || path.hasSuffix("/" + target)
                    } else {
                        matches = path.under(target)
                    }
                }
                return total + (matches ? item.allocatedBytes : 0)
            }
        }
    }
}
