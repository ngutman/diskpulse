import SwiftUI
import DiskPulseCore

struct MenuBarLabel: View {
    let model: AppViewModel

    var body: some View {
        let free = Double(model.source.snapshot.strictFreeBytes) / 1e9
        let growth = Double(model.net) / 1e9
        let suffix = growth > 1 ? String(format: "  ▼%.1f", growth) : ""
        let value = model.hasSnapshot ? String(format: "%.0f GB", free) + suffix : "…"
        Text("\(Image(systemName: "internaldrive")) \(value)")
            .monospacedDigit()
    }
}

struct MenuBarPopoverView: View {
    @Bindable var model: AppViewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.tahoe) private var t

    var body: some View {
        let disk = model.source.snapshot
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(model.hasSnapshot ? ByteFormatting.decimalString(disk.strictFreeBytes) + " free" : "Checking storage…")
                        .font(.system(size: 19, weight: .semibold))
                    Spacer()
                    DeltaBadge(bytes: model.net, windowLabel: model.window.rawValue)
                }
                Text("\(ByteFormatting.decimalString(disk.capacityInUseBytes)) of \(ByteFormatting.decimalString(disk.capacityCeilingBytes)) · +\(ByteFormatting.decimalString(disk.purgeableBytes)) purgeable")
                    .foregroundStyle(t.sub).font(.system(size: 12)).opacity(model.hasSnapshot ? 1 : 0)
                CapacityBarView(model: model, compact: true) { show(.explore) }
            }.padding(15)
            t.line.frame(height: 0.7)
            HStack {
                if model.windowLabel == model.window.rawValue {
                    Text("Top movers").captionStyle(t.muted)
                } else {
                    Text(model.windowLabel).font(.system(size: 11)).foregroundStyle(t.sub)
                }
                Spacer()
                Choices(options: TimeWindow.toolbarWindows,
                        selection: $model.window, pills: true) { $0.rawValue }
            }.padding(.horizontal, 15).frame(height: 38)
            let movers = model.topMovers
            if movers.isEmpty {
                Text("No changes yet").foregroundStyle(t.sub).padding()
            }
            ForEach(movers.prefix(5)) { entry in
                Button {
                    model.selectedMover = entry.id
                    show(.changed)
                } label: {
                    HStack(spacing: 9) {
                        Capsule().fill(t.category(entry.item.purpose)).frame(width: 5, height: 23)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.item.name).font(.system(size: 12.5, weight: .semibold))
                            Text(ByteFormatting.decimalString(entry.item.allocatedBytes) + " · " + entry.item.software)
                                .font(.system(size: 11)).foregroundStyle(t.sub)
                        }.lineLimit(1)
                        Spacer()
                        DeltaBadge(bytes: entry.deltaBytes)
                    }.padding(.horizontal, 15).frame(height: 42).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                HealthDot(model: model)
                Text(model.status).lineLimit(1)
                if !model.source.isScanning { Text("·  \(model.source.monitoringMode.rawValue)") }
                Spacer()
                Text(String(format: "%.1f%% CPU", model.source.estimatedCPUPercent))
            }.font(.system(size: 11)).foregroundStyle(t.sub).padding(.horizontal, 15).frame(height: 31)
            t.line.frame(height: 0.7)
            HStack {
                Button("Explore Snapshot") { model.resetExplore(); show(.explore) }.buttonStyle(GlassButton())
                Spacer()
                Button("What Changed ↗") { show(.changed) }.buttonStyle(GlassButton(primary: true))
            }.padding(.horizontal, 15).frame(height: 53).background(t.chrome)
        }
        .frame(width: 356, height: 430).monospacedDigit().foregroundStyle(t.ink).background(t.base)
    }

    private func show(_ tab: DashboardTab) {
        model.tab = tab
        openWindow(id: "dashboard")
        NSApp.activate(ignoringOtherApps: true)
    }
}
