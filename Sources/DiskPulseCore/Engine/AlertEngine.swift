import DiskPulseBloodC
import Foundation

/// Alert evaluation engine backed by BloodCore (`BloodCore/src/alerts.blood`).
/// Transitions, including recoveries, are persisted as events so the 5% hysteresis band
/// stays intact across app restarts.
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

    private struct BloodAlertRuleDTO: Encodable {
        let id: String
        let title: String
        let kind: String
        let threshold_bytes: Int64
        let window_seconds: Int64
        let window_label: String
        let target_match: String
        let is_enabled: Bool
        let cooldown_minutes: Int64
        let snoozed_until_epoch: Int64
    }

    private struct BloodAlertEvalItemDTO: Encodable {
        let path: String
        let software: String
        let allocated_bytes: Int64
    }

    private struct BloodAlertTrendSampleDTO: Encodable {
        let timestamp_epoch: Int64
        let used_bytes: Int64
    }

    private struct BloodAlertEventDTO: Codable {
        let rule_id: String
        let triggered_at_epoch: Int64
        let title: String
        let detail: String
        let observed_bytes: Int64
        let is_active: Bool
        let threshold_bytes: Int64
    }

    private struct BloodEvaluateAlertsReq: Encodable {
        let rules: [BloodAlertRuleDTO]
        let container_ts: Int64
        let container_used: Int64
        let container_free: Int64
        let items: [BloodAlertEvalItemDTO]
        let recent_events: [BloodAlertEventDTO]
        let trend_samples: [BloodAlertTrendSampleDTO]
        let now_epoch: Int64
        let home: String
    }

    public func evaluate(rules: [AlertRule], container: APFSContainerSnapshot, items: [ClassifiedItem],
                         deltasByWindow: [TimeWindow: [DeltaEntry]], recentEvents: [AlertEvent], now: Date,
                         trendPointsByWindow: [TimeWindow: [TrendPoint]] = [:]) -> [AlertEvent] {
        guard !rules.isEmpty else { return [] }
        func toUs(_ date: Date) -> Int64 {
            if date >= .distantFuture { return 4_000_000_000_000_000_000 }
            if date <= .distantPast { return 0 }
            return Int64((date.timeIntervalSince1970 * 1_000_000.0).rounded())
        }
        let nowUs = toUs(now)
        let containerUs = toUs(container.timestamp)

        let evalItems = items.map {
            BloodAlertEvalItemDTO(path: $0.path, software: $0.software, allocated_bytes: $0.allocatedBytes)
        }
        let recentDTOs = recentEvents.map {
            BloodAlertEventDTO(
                rule_id: $0.ruleId,
                triggered_at_epoch: toUs($0.triggeredAt),
                title: $0.title,
                detail: $0.detail,
                observed_bytes: $0.observedBytes,
                is_active: $0.isActive,
                threshold_bytes: $0.thresholdBytes ?? 0
            )
        }

        let rulesById = Dictionary(rules.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // Group rules by the trend-sample window they need so the common case
        // (all non-burn-rate rules + 1h burn-rate rules) executes in a single FFI round-trip.
        var grouped: [TimeWindow: [AlertRule]] = [:]
        var windowOrder: [TimeWindow] = []
        for rule in rules {
            let win = rule.kind == .burnRateSpike ? (rule.window ?? .h1) : .h1
            if grouped[win] == nil { windowOrder.append(win) }
            grouped[win, default: []].append(rule)
        }

        var emitted: [AlertEvent] = []
        for win in windowOrder {
            guard let batch = grouped[win] else { continue }
            let needsTrends = batch.contains { $0.kind == .burnRateSpike }
            let samples = (needsTrends ? (trendPointsByWindow[win] ?? []) : []).map {
                BloodAlertTrendSampleDTO(timestamp_epoch: toUs($0.timestamp), used_bytes: $0.usedBytes)
            }
            let ruleDTOs = batch.map { rule -> BloodAlertRuleDTO in
                let ruleWin = rule.window ?? .h1
                return BloodAlertRuleDTO(
                    id: rule.id,
                    title: rule.title,
                    kind: rule.kind.bloodKey,
                    threshold_bytes: rule.thresholdBytes,
                    window_seconds: Int64(ruleWin.durationSeconds) * 1_000_000,
                    window_label: ruleWin.displayLabel,
                    target_match: rule.targetMatch ?? "",
                    is_enabled: rule.isEnabled,
                    cooldown_minutes: Int64(max(0, rule.cooldownMinutes)) * 1_000_000,
                    snoozed_until_epoch: rule.snoozedUntil.map(toUs) ?? 0
                )
            }
            let req = BloodEvaluateAlertsReq(
                rules: ruleDTOs,
                container_ts: containerUs,
                container_used: container.capacityInUseBytes,
                container_free: container.strictFreeBytes,
                items: evalItems,
                recent_events: recentDTOs,
                trend_samples: samples,
                now_epoch: nowUs,
                home: NSHomeDirectory()
            )
            guard let results: [BloodAlertEventDTO] = try? BloodRuntime.invokeJSON(req, call: { ptr, len, outLen in
                dp_blood_evaluate_alerts_json(ptr, len, outLen)
            }) else { continue }
            for ev in results {
                let rule = rulesById[ev.rule_id]
                let value = ByteFormatting.decimalString(ev.observed_bytes)
                let limit = ByteFormatting.decimalString(ev.threshold_bytes)
                let winSuffix = rule?.kind == .burnRateSpike ? " in \((rule?.window ?? .h1).displayLabel)" : ""
                let detail = "\(ev.is_active ? "Triggered" : "Recovered") at \(value)\(winSuffix) (threshold \(limit))."
                emitted.append(AlertEvent(
                    ruleId: ev.rule_id,
                    triggeredAt: now,
                    title: ev.title,
                    detail: detail,
                    observedBytes: ev.observed_bytes,
                    isActive: ev.is_active,
                    thresholdBytes: ev.threshold_bytes
                ))
            }
        }
        return emitted
    }
}

private extension AlertRuleKind {
    var bloodKey: String {
        switch self {
        case .lowFreeSpace: "lowFreeSpace"
        case .burnRateSpike: "burnRateSpike"
        case .pathBudget: "pathBudget"
        case .softwareBudget: "softwareBudget"
        }
    }
}
