import SwiftUI
import DiskPulseCore

struct AlertsView: View {
    let model: AppViewModel
    @Environment(\.tahoe) private var t
    @State private var adding = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Rules & watchlists").font(.system(size: 15, weight: .semibold))
                    Spacer()
                    Button { adding = true } label: { Label("Add Watchlist", systemImage: "plus") }
                        .buttonStyle(GlassButton())
                }
                TimelineView(.everyMinute) { time in
                    VStack(spacing: 8) {
                        ForEach(model.source.alertRules) { rule in
                            ruleCard(rule, now: time.date)
                        }
                    }
                }
                Text("Recent alerts").captionStyle(t.muted).padding(.top, 8)
                if model.source.alertEvents.isEmpty { Text("No alerts recorded").foregroundStyle(t.sub) }
                ForEach(model.source.alertEvents.sorted { $0.triggeredAt > $1.triggeredAt }) { event in
                    HStack(spacing: 12) {
                        Text(event.triggeredAt.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(t.muted)
                        Text(event.title).fontWeight(.medium)
                        Text(event.detail).foregroundStyle(t.sub)
                    }.font(.system(size: 12))
                }
            }.padding(.horizontal, 19).padding(.vertical, 15)
        }
        .sheet(isPresented: $adding) { WatchlistForm(model: model) }
    }

    private func ruleCard(_ rule: AlertRule, now: Date) -> some View {
        let active = model.activeEvent(for: rule, now: now)
        let snoozed = (rule.snoozedUntil ?? .distantPast) > now
        return HStack(spacing: 14) {
            Image(systemName: active != nil ? "bell.badge.fill" : snoozed ? "bell.slash" : "bell")
                .foregroundStyle(active != nil ? t.growth : t.muted).frame(width: 21)
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 7) {
                    Text(rule.title).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                    if active != nil { Text("Active").foregroundStyle(t.growth).font(.system(size: 11, weight: .medium)) }
                }
                HStack(spacing: 6) {
                    if snoozed, let until = rule.snoozedUntil {
                        Text("Snoozed until \(until.formatted(date: .omitted, time: .shortened))")
                    } else {
                        Text(description(rule)).lineLimit(1).truncationMode(.middle)
                    }
                    Text("·  \(rule.cooldownMinutes)m cooldown").fixedSize()
                }.font(.system(size: 11.5)).foregroundStyle(t.sub)
            }
            Spacer(minLength: 0)
            if active != nil {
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
                        }.buttonStyle(.plain).disabled(direction < 0 && rule.thresholdBytes <= 1_000_000_000)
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
        .padding(.horizontal, 14).frame(height: 62)
        .panel(active == nil ? t.surface : t.growth.opacity(0.09), border: active == nil ? t.line : t.growth.opacity(0.38))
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
