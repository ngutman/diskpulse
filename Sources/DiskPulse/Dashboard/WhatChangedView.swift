import SwiftUI
import DiskPulseCore

struct WhatChangedView: View {
    let model: AppViewModel

    var body: some View {
        let movers = model.topMovers
        let selected = movers.first { $0.id == model.selectedMover } ?? movers.first
        InspectorSplit(content: {
            VStack(spacing: 9) {
                PaneHeading(title: "Top movers · Last \(model.windowLabel)", columns: "On disk     ·     Δ")
                if movers.isEmpty {
                    ContentUnavailableView("No changes yet", systemImage: "waveform.path",
                        description: Text("Changes will appear as new samples arrive."))
                } else {
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            ForEach(movers) { entry in
                                Button { model.selectedMover = entry.id } label: {
                                    StorageRow(title: entry.item.name, subtitle: entry.item.software + " · " + entry.item.cleanup.rawValue,
                                        category: entry.item.purpose, bytes: entry.item.allocatedBytes,
                                        delta: entry.deltaBytes, selected: selected?.id == entry.id)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
        }, inspector: selected.map { ItemInspectorView(model: model, item: $0.item, delta: $0.deltaBytes) })
    }
}

struct StorageRow: View {
    let title: String
    let subtitle: String
    let category: PurposeCategory
    let bytes: Int64
    let delta: Int64
    let selected: Bool
    var total: Int64?
    var largest: Int64?
    var drillable = false
    @Environment(\.tahoe) private var t
    @State private var hover = false

    var body: some View {
        HStack(spacing: 11) {
            Capsule().fill(t.category(category)).frame(width: 6, height: 27)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                HStack(spacing: 6) {
                    if let largest { Meter(bytes: bytes, total: largest, color: t.category(category)).frame(width: 57) }
                    Text(subtitle).foregroundStyle(t.sub)
                    if total != nil && delta != 0 { Text(ByteFormatting.signedDeltaString(delta)).foregroundStyle(t.delta(delta)) }
                }.font(.system(size: 11.5))
            }.lineLimit(1)
            Spacer(minLength: 0)
            Text(ByteFormatting.decimalString(bytes)).font(.system(size: 12.5, weight: .medium)).fixedSize()
            if let total {
                Text(ByteFormatting.percentString(part: bytes, total: total)).foregroundStyle(t.sub)
                    .font(.system(size: 12)).frame(width: 52, alignment: .trailing)
                if drillable { Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(t.muted) }
            } else {
                DeltaBadge(bytes: delta).frame(width: 86, alignment: .trailing)
            }
        }
        .padding(.horizontal, 11).frame(height: total == nil ? 60 : 51)
        .panel(selected ? t.selected : hover ? t.surface : .clear, border: selected ? t.accent.opacity(0.35) : .clear)
        .contentShape(Rectangle()).onHover { hover = $0 }
    }
}
