import SwiftUI
import DiskPulseCore

struct AlertsView: View {
    let model: AppViewModel
    @Environment(\.tahoe) private var t
    @State private var adding = false
    @State private var historyRule: AlertRule?

    var body: some View {
        let rules = model.source.alertRules
        let histories = AlertIncident.histories(model.source.alertEvents)
        ScrollView {
            TimelineView(.everyMinute) { time in
                let active = Set(rules.filter { model.activeEvent(for: $0, now: time.date) != nil }.map(\.id))
                VStack(alignment: .leading, spacing: 9) {
                    HStack(spacing: 10) {
                        Text("Rules & watchlists").font(.system(size: 16, weight: .semibold))
                        Text("\(active.count) active").font(.system(size: 12)).foregroundStyle(t.sub)
                        Spacer()
                        Button { adding = true } label: { Label("Add Watchlist", systemImage: "plus") }
                            .buttonStyle(GlassButton())
                    }.padding(.bottom, 6)
                    ForEach(rules) { rule in
                        ruleCard(rule, history: histories[rule.id] ?? [], active: active.contains(rule.id), now: time.date)
                    }
                }.padding(.horizontal, 19).padding(.vertical, 15)
            }
        }
        .sheet(isPresented: $adding) { WatchlistForm(model: model) }
        .sheet(item: $historyRule) { rule in AlertHistoryView(model: model, rule: rule) }
    }

    private func ruleCard(_ rule: AlertRule, history: [AlertIncident], active: Bool, now: Date) -> some View {
        let snoozed = (rule.snoozedUntil ?? .distantPast) > now
        let recovered = rule.isEnabled && !snoozed && history.first?.latest.isActive == false
        let tint = active ? t.growth : recovered ? t.good : t.muted
        return HStack(spacing: 14) {
            Image(systemName: snoozed ? "bell.slash" : icon(rule))
                .font(.system(size: 17, weight: .medium)).foregroundStyle(tint)
                .frame(width: 35, height: 35).panel(tint.opacity(0.12), radius: 10)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text(rule.title).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                    Group {
                        if !rule.isEnabled {
                            Text("Off")
                        } else if snoozed, let until = rule.snoozedUntil {
                            Text("Snoozed until \(until.formatted(date: .omitted, time: .shortened))")
                        } else if active {
                            Label("Active", systemImage: "circle.fill").imageScale(.small)
                        } else if recovered {
                            Label("Recovered", systemImage: "checkmark")
                        }
                    }.font(.system(size: 11.5, weight: .medium)).foregroundStyle(tint).fixedSize()
                }
                if let incident = history.first {
                    AlertSummary(rule: rule, incident: incident)
                        .font(.system(size: 12.5)).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Text(incident.latest.triggeredAt.formatted(.relative(presentation: .numeric)))
                        Text("·")
                        Button { historyRule = rule } label: {
                            HStack(spacing: 4) {
                                Text(history.count == 1 ? "View 1 alert" : "View \(history.count) alerts")
                                Image(systemName: "chevron.right").font(.system(size: 9))
                            }.foregroundStyle(t.accent)
                        }.buttonStyle(.plain)
                        Text("·  \(rule.cooldownMinutes)m cooldown")
                    }.font(.system(size: 11.5)).foregroundStyle(t.sub)
                } else {
                    Text(description(rule)).lineLimit(1).truncationMode(.middle)
                    Text("No alerts recorded · \(rule.cooldownMinutes)m cooldown").foregroundStyle(t.sub)
                }
            }.font(.system(size: 12)).help(description(rule))
            Spacer(minLength: 0)
            if active {
                Button("Snooze 1h") { Task { await model.source.snoozeAlert(ruleId: rule.id, minutes: 60) } }
                    .buttonStyle(GlassButton())
            }
            HStack(spacing: 7) {
                Text(rule.kind == .lowFreeSpace ? "Below" : "Above").foregroundStyle(t.sub)
                Text(ByteFormatting.decimalString(rule.thresholdBytes)).fontWeight(.semibold)
                HStack(spacing: 0) {
                    ForEach([-1, 1], id: \.self) { direction in
                        Button {
                            var updated = rule
                            updated.thresholdBytes += Int64(direction) * 1_000_000_000
                            Task { await model.source.updateAlertRule(updated) }
                        } label: {
                            Image(systemName: direction < 0 ? "minus" : "plus").frame(width: 23, height: 23).contentShape(Rectangle())
                        }.buttonStyle(.plain).disabled(direction < 0 ? rule.thresholdBytes <= 1_000_000_000 : rule.thresholdBytes > Int64.max - 1_000_000_000)
                            .help(direction < 0 ? "Decrease by 1 GB" : "Increase by 1 GB")
                    }
                }.panel(t.track, radius: 6)
            }.font(.system(size: 12)).fixedSize()
            Button {
                var updated = rule
                updated.isEnabled.toggle()
                Task { await model.source.updateAlertRule(updated) }
            } label: {
                Capsule().fill(rule.isEnabled ? t.accent : t.track).frame(width: 34, height: 20)
                    .overlay(alignment: rule.isEnabled ? .trailing : .leading) {
                        Circle().fill(.white).frame(width: 16, height: 16).padding(2)
                    }
            }.buttonStyle(.plain).accessibilityLabel(rule.title).accessibilityValue(rule.isEnabled ? "On" : "Off")
        }
        .padding(.horizontal, 15).padding(.vertical, 12).frame(minHeight: 93)
        .panel(active ? t.growth.opacity(0.075) : t.surface, border: active ? t.growth.opacity(0.3) : t.line)
    }

    private func icon(_ rule: AlertRule) -> String {
        switch rule.kind {
        case .lowFreeSpace: "chart.pie"
        case .burnRateSpike: "arrow.up.right"
        case .pathBudget: rule.targetMatch?.hasSuffix(".raw") == true ? "externaldrive" : "folder"
        case .softwareBudget: "app"
        }
    }

    private func description(_ rule: AlertRule) -> String {
        switch rule.kind {
        case .lowFreeSpace: "\(ByteFormatting.decimalString(model.source.snapshot.strictFreeBytes)) currently free"
        case .burnRateSpike: "Used space in \(rule.window?.rawValue ?? "1h")"
        case .pathBudget, .softwareBudget: rule.targetMatch ?? rule.kind.rawValue
        }
    }
}

struct WatchlistPath {
    let path: String

    init?(_ input: String) {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let home = value == "~" || value.hasPrefix("~/")
        guard home || value.hasPrefix("/") else { return nil }
        let parts = value.dropFirst(home ? 1 : 0).split(separator: "/").filter { $0 != "." }
        guard !parts.contains("..") else { return nil }
        path = (home ? "~/" : "/") + parts.joined(separator: "/")
    }

    var name: String {
        switch path {
        case "/": "Root"
        case "~/": "Home"
        default: (path as NSString).lastPathComponent
        }
    }

    var hint: String {
        switch path {
        case "/": "Matches all scanned paths, including your home folder."
        case "~/": "Matches your home folder and everything inside it."
        default: "Matches \(path) and everything inside it."
        }
    }
}

private struct WatchlistForm: View {
    let model: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @State private var kind = AlertRuleKind.pathBudget
    @State private var target = ""
    @State private var threshold = 10
    @State private var cooldown = 60

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Add Watchlist").font(.title2.bold())
            Picker("Watch", selection: $kind) {
                Text("Path").tag(AlertRuleKind.pathBudget)
                Text("Software").tag(AlertRuleKind.softwareBudget)
            }.pickerStyle(.segmented)
            TextField(kind == .pathBudget ? "~/Library/…" : "Software name", text: $target)
            if kind == .pathBudget {
                Text(watchPath?.hint ?? "Use an absolute path or ~/ without parent (..) components.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Stepper("Above \(threshold) GB", value: $threshold, in: 1...100000)
            Stepper("Cooldown \(cooldown) minutes", value: $cooldown, in: 15...1440, step: 15)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Watchlist") {
                    let name = watchPath?.name ?? clean
                    let rule = AlertRule(id: UUID().uuidString, title: name + " Watchlist", kind: kind,
                        thresholdBytes: Int64(threshold) * 1_000_000_000, targetMatch: watchPath?.path ?? clean, cooldownMinutes: cooldown)
                    Task { await model.source.addAlertRule(rule); dismiss() }
                }.disabled(kind == .pathBudget ? watchPath == nil : clean.isEmpty)
                    .keyboardShortcut(.defaultAction)
            }
        }.monospacedDigit().padding(22).frame(width: 390)
    }

    private var watchPath: WatchlistPath? { kind == .pathBudget ? WatchlistPath(target) : nil }
    private var clean: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }
}
