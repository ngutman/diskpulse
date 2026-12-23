import SwiftUI
import DiskPulseCore

struct CapacityBarView: View {
    let model: AppViewModel
    var compact = false
    var onOpen: (() -> Void)?
    @Environment(\.tahoe) private var t
    @State private var hovering: String?

    var body: some View {
        let snapshot = model.source.snapshot
        let groups = model.capacityGroups.filter { $0.allocatedBytes > 0 }
        VStack(alignment: .leading, spacing: 9) {
            if !compact {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(ByteFormatting.decimalString(snapshot.capacityInUseBytes))
                        .font(.system(size: 26, weight: .semibold)).tracking(-0.8).foregroundStyle(t.ink)
                    Text("of \(ByteFormatting.decimalString(snapshot.capacityCeilingBytes)) · \(ByteFormatting.decimalString(snapshot.strictFreeBytes)) free")
                        .font(.system(size: 13))
                    DeltaBadge(bytes: model.net, windowLabel: model.windowLabel)
                        .help("Net change from the opening baseline to the latest reading")
                    Spacer(minLength: 4)
                    HStack(spacing: 4) {
                        Text("Purgeable")
                        Text("+" + ByteFormatting.decimalString(snapshot.purgeableBytes)).bold().foregroundStyle(t.ink)
                    }
                    HStack(spacing: 4) {
                        Text("Snapshots")
                        Text("\(snapshot.localSnapshots.count)").bold().foregroundStyle(t.ink)
                    }
                }.lineLimit(1).minimumScaleFactor(0.85)
            }
            GeometryReader { proxy in
                let total = max(1, snapshot.capacityCeilingBytes, groups.reduce(0) { $0 + $1.allocatedBytes })
                HStack(spacing: 0) {
                    ForEach(groups) { group in
                        let width = max(0, proxy.size.width * Double(group.allocatedBytes) / Double(total))
                        Button { activate(group) } label: {
                            t.category(group.dominantPurpose)
                                .overlay { if group.deltaBytes > 0 { Hatching() } }
                                .clipShape(RoundedRectangle(cornerRadius: 3))
                                .padding(.trailing, min(1.5, width * 0.2))
                                .frame(width: width)
                                .opacity(dim(group) ? 0.4 : 1)
                        }
                        .help("\(group.title) · \(ByteFormatting.decimalString(group.allocatedBytes))")
                        .accessibilityLabel(group.title)
                        .onHover { hovering = $0 ? group.id : nil }
                    }
                }
            }
            .frame(height: compact ? 8 : 13).padding(1.5).panel(t.track, radius: 5)
            if !compact {
                HStack(spacing: 14) {
                    ForEach(groups.prefix(6)) { group in
                        Button { activate(group) } label: {
                            HStack(spacing: 5) {
                                RoundedRectangle(cornerRadius: 2).fill(t.category(group.dominantPurpose)).frame(width: 8, height: 8)
                                Text(group.title).foregroundStyle(hovering == group.id ? t.ink : t.sub)
                                Text(String(format: "%.0fG", Double(group.allocatedBytes) / 1e9)).foregroundStyle(t.muted)
                            }
                        }.onHover { hovering = $0 ? group.id : nil }
                    }
                }.font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.8)
            }
        }
        .buttonStyle(.plain).monospacedDigit().font(.system(size: 12)).foregroundStyle(t.sub)
        .padding(.horizontal, compact ? 0 : 19).padding(.vertical, compact ? 0 : 14)
    }

    private func dim(_ group: StorageGroup) -> Bool {
        if let hovering { return hovering != group.id }
        guard model.tab == .explore, let filter = model.filters.first(where: { $0.dimension == .purpose }) else { return false }
        return filter.value != group.key
    }

    private func activate(_ group: StorageGroup) {
        model.explore(group.dominantPurpose)
        onOpen?()
    }
}

private struct Hatching: View {
    var body: some View {
        Canvas { context, size in
            var path = Path()
            for x in stride(from: -size.height, to: size.width, by: 6) {
                path.move(to: CGPoint(x: x, y: size.height))
                path.addLine(to: CGPoint(x: x + size.height * 0.7, y: 0))
            }
            context.stroke(path, with: .color(.white.opacity(0.31)), lineWidth: 2)
        }.allowsHitTesting(false)
    }
}
