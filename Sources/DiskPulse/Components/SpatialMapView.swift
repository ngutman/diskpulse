import SwiftUI
import DiskPulseCore

struct SpatialMapView: View {
    let model: AppViewModel
    let groups: [StorageGroup]
    let selected: String?
    @Environment(\.tahoe) private var t
    @State private var showingSmaller = false

    var body: some View {
        GeometryReader { proxy in
            let map = mosaic(in: proxy.size)
            VStack(alignment: .leading, spacing: 0) {
                tiles(map.tiles)
                    .frame(width: proxy.size.width, height: map.height, alignment: .topLeading)
                if !map.smaller.isEmpty {
                    footnote(map.smaller)
                }
            }
        }
    }

    private func tiles(_ tiles: [Tile]) -> some View {
        ZStack(alignment: .topLeading) {
            if tiles.isEmpty { Text("No large items to display").foregroundStyle(t.sub) }
            ForEach(tiles) { tile in
                let rect = tile.rect
                let group = tile.group
                let color = t.category(group.dominantPurpose)
                let active = selected == group.id
                VStack(alignment: .leading, spacing: 4) {
                    if rect.height > 52 {
                        Text(group.title).font(.system(size: 12, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    }
                    if rect.width > 45 && rect.height > 24 {
                        Text(ByteFormatting.decimalString(group.allocatedBytes))
                            .font(.system(size: rect.width > 115 ? 17 : 13, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.65)
                    }
                    if rect.height > 90 && rect.width > 95 {
                        Text(group.deltaBytes == 0 ? "\(group.itemCount) \(group.itemCount == 1 ? "item" : "items")" :
                                ByteFormatting.signedDeltaString(group.deltaBytes))
                            .font(.system(size: 11, weight: .medium)).foregroundStyle(t.delta(group.deltaBytes))
                    }
                }
                .padding(rect.width > 100 ? 11 : 6)
                .frame(width: max(0, rect.width - min(5, rect.width * 0.2)),
                       height: max(0, rect.height - min(5, rect.height * 0.2)), alignment: .topLeading)
                .background(LinearGradient(colors: [color.opacity(0.27), color.opacity(0.13)],
                                           startPoint: .topLeading, endPoint: .bottomTrailing))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(active ? t.accent : color.opacity(0.42), lineWidth: active ? 1.8 : 0.7))
                .help(group.title + " · " + ByteFormatting.decimalString(group.allocatedBytes))
                .exploreGestures(model, group: group)
                .position(x: rect.midX, y: rect.midY)
            }
        }
    }

    private func footnote(_ rows: [StorageGroup]) -> some View {
        let size = ByteFormatting.decimalString(rows.reduce(0) { $0 + $1.allocatedBytes })
        let label = rows.count == 1 ? "+ 1 smaller item (\(size) · \(rows[0].title))" :
            "+ \(rows.count) smaller items (\(size))"
        return Button {
            if rows.count == 1 { model.selectedGroup = rows[0].id }
            else { showingSmaller = true }
        } label: {
            HStack(spacing: 5) {
                Text(label).lineLimit(1)
                Image(systemName: rows.count == 1 ? "chevron.right" : "chevron.up").font(.system(size: 9))
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(rows.contains { $0.id == selected } ? t.accent : t.sub)
            .padding(.horizontal, 5).frame(height: Self.footnoteHeight).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $showingSmaller) {
            ScrollView {
                LazyVStack {
                    ForEach(rows) { row in
                        Button {
                            model.selectedGroup = row.id
                            showingSmaller = false
                        } label: {
                            HStack {
                                Text(row.title).lineLimit(1)
                                Spacer()
                                Text(ByteFormatting.decimalString(row.allocatedBytes)).fixedSize()
                            }.padding(6).contentShape(Rectangle())
                        }.buttonStyle(.plain).help(row.title)
                    }
                }.padding(8)
            }.frame(width: 320, height: min(300, CGFloat(rows.count) * 36 + 16))
        }
    }

    private static let footnoteHeight: CGFloat = 26

    private func mosaic(in size: CGSize) -> (tiles: [Tile], smaller: [StorageGroup], height: CGFloat) {
        let rows = groups.filter { $0.allocatedBytes > 0 }
        let total = rows.reduce(0.0) { $0 + Double($1.allocatedBytes) }
        var visible = rows.filter { Double($0.allocatedBytes) >= total * 0.015 }
        // Reflow after each removal so the remaining tiles fill the available space.
        while true {
            let height = max(0, size.height - (visible.count < rows.count ? Self.footnoteHeight : 0))
            let tiles = layout(visible[...], in: CGRect(x: 0, y: 0, width: size.width, height: height))
            let readable = tiles.filter { min($0.rect.width, $0.rect.height) - 5 >= 26 }
            if readable.count == tiles.count {
                let ids = Set(visible.map(\.id))
                return (tiles, rows.filter { !ids.contains($0.id) }, height)
            }
            visible = readable.map(\.group)
        }
    }

    private struct Tile: Identifiable {
        let group: StorageGroup
        let rect: CGRect
        var id: String { group.id }
    }

    // Split along the longer axis, keeping both halves close to equal weight.
    private func layout(_ rows: ArraySlice<StorageGroup>, in rect: CGRect) -> [Tile] {
        guard let first = rows.first else { return [] }
        if rows.count == 1 { return [Tile(group: first, rect: rect)] }
        let total = rows.reduce(0.0) { $0 + Double($1.allocatedBytes) }
        var weight = Double(first.allocatedBytes)
        var count = 1
        for next in rows.dropFirst().dropLast() {
            let candidate = weight + Double(next.allocatedBytes)
            if abs(candidate - total / 2) > abs(weight - total / 2) { break }
            count += 1
            weight = candidate
        }
        let horizontal = rect.width >= rect.height
        let (a, b) = rect.divided(atDistance: (horizontal ? rect.width : rect.height) * weight / total,
                                  from: horizontal ? .minXEdge : .minYEdge)
        return layout(rows.prefix(count), in: a) + layout(rows.dropFirst(count), in: b)
    }
}
