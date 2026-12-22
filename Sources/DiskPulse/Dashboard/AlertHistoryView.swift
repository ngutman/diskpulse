import SwiftUI
import DiskPulseCore

struct AlertSummary: View {
    let rule: AlertRule
    let incident: AlertIncident
    @Environment(\.tahoe) private var t

    var body: some View {
        summary.foregroundStyle(t.sub)
    }

    private func value(_ bytes: Int64) -> Text {
        Text(ByteFormatting.decimalString(bytes)).fontWeight(.semibold).foregroundColor(t.ink)
    }

    private var summary: Text {
        let event = incident.latest
        let amount = value(event.observedBytes)
        if !event.isActive {
            guard let start = incident.trigger else { return Text(event.detail) }
            let initial = value(start.observedBytes)
            // Editing a threshold can clear an alert without any change in usage.
            if start.thresholdBytes == nil || start.thresholdBytes != event.thresholdBytes {
                return Text("At trigger: \(initial) · At recovery: \(amount)")
            }
            switch rule.kind {
            case .lowFreeSpace: return Text("Free space rose from \(initial) to \(amount).")
            case .burnRateSpike: return Text("Net change went from \(initial) to \(amount) in the \((rule.window ?? .h1).displayLabel) window.")
            case .pathBudget, .softwareBudget: return Text("Usage dropped from \(initial) to \(amount).")
            }
        }

        // Never compare an old observation to a subsequently edited rule.
        guard let threshold = event.thresholdBytes, threshold >= 0, event.observedBytes >= 0 else { return Text(event.detail) }
        let difference = ByteFormatting.decimalString(abs(event.observedBytes - threshold))
        switch rule.kind {
        case .lowFreeSpace:
            return Text("Free space fell to \(amount), \(difference) below the minimum.")
        case .burnRateSpike:
            return Text("Storage grew by \(amount) in \((rule.window ?? .h1).displayLabel), \(difference) over the limit.")
        case .pathBudget, .softwareBudget:
            return Text("Usage reached \(amount), \(difference) over the limit.")
        }
    }
}

struct AlertHistoryView: View {
    let model: AppViewModel
    let rule: AlertRule
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tahoe) private var t

    var body: some View {
        let events = model.source.alertEvents.filter { $0.ruleId == rule.id }
        let history = AlertIncident.histories(events)[rule.id] ?? []
        let activeID = model.activeEvent(for: rule)?.id
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(rule.title).font(.headline).lineLimit(2)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            if let target = rule.targetMatch {
                Text(target).font(.caption).foregroundStyle(t.sub).textSelection(.enabled)
            }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    ForEach(history) { incident in
                        Divider()
                        entry(incident, active: incident.id == activeID)
                    }
                }
            }
            .frame(height: min(390, CGFloat(history.count) * 82))
        }
        .foregroundStyle(t.ink).padding(20).frame(width: 480).background(t.chrome)
        .monospacedDigit()
    }

    private func entry(_ incident: AlertIncident, active: Bool) -> some View {
        let event = incident.latest
        let start = incident.trigger ?? event
        return VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(start.triggeredAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(t.sub)
                Spacer()
                Text(active ? "Active" : event.isActive ? "Triggered" : "Recovered")
                    .foregroundStyle(active ? t.growth : event.isActive ? t.sub : t.good)
            }.font(.caption)
            if !event.isActive, let trigger = incident.trigger {
                if let threshold = trigger.thresholdBytes {
                    Text("Triggered at \(ByteFormatting.decimalString(trigger.observedBytes)) · Limit \(ByteFormatting.decimalString(threshold))")
                } else {
                    Text(trigger.detail)
                }
            } else {
                AlertSummary(rule: rule, incident: incident)
            }
            if let duration = incident.duration {
                let recovered = ByteFormatting.decimalString(event.observedBytes)
                let timestamp = event.triggeredAt.formatted(date: .abbreviated, time: .shortened)
                Text("Recovered at \(recovered) after \(duration) · \(timestamp)")
                    .font(.caption).foregroundStyle(t.sub)
            }
        }
    }
}
