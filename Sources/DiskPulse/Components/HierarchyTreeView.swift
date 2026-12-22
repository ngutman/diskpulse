import SwiftUI
import DiskPulseCore

struct HierarchyTreeView: View {
    let rows: [HierarchyRow]
    let selected: String?
    let expanded: Set<String>
    let activate: (HierarchyRow) -> Void
    @Environment(\.tahoe) private var t

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 1) {
                ForEach(rows) { row in
                    let folder = row.item == nil
                    let active = selected == row.id
                    Button { activate(row) } label: {
                        HStack(spacing: 8) {
                            if folder {
                                Image(systemName: expanded.contains(row.path) ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(t.muted).frame(width: 10)
                                Image(systemName: "folder.fill").foregroundStyle(t.accent.opacity(0.8))
                            } else if let item = row.item {
                                Circle().fill(t.category(item.purpose)).frame(width: 7, height: 7)
                            }
                            Text(row.item?.name ?? row.path)
                                .font(.system(size: 12, weight: folder ? .semibold : .regular, design: folder ? .monospaced : .default))
                                .lineLimit(1).truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(ByteFormatting.decimalString(row.bytes)).font(.system(size: 12, weight: .medium))
                            DeltaBadge(bytes: row.delta).frame(width: 85, alignment: .trailing)
                        }
                        .padding(.leading, CGFloat(min(row.depth, 10)) * 15 + 8).padding(.trailing, 7).frame(height: 34)
                        .panel(active ? t.selected : .clear, border: active ? t.accent.opacity(0.35) : .clear)
                        .contentShape(Rectangle())
                    }.buttonStyle(.plain).help(row.path)
                }
            }
        }
    }
}

struct HierarchyRow: Identifiable {
    let path: String
    let depth: Int
    let bytes: Int64
    let delta: Int64
    let item: ClassifiedItem?
    var id: String { item.map { ExploreFilter(dimension: .items, value: $0.id).id } ?? "folder:\(path)" }

    static func visible(roots: [HierarchyTreeNode], expanded: Set<String>) -> [HierarchyRow] {
        var rows = [HierarchyRow(path: "/", depth: 0, bytes: roots.reduce(0) { $0 + $1.allocatedBytes },
                                 delta: roots.reduce(0) { $0 + $1.deltaBytes }, item: nil)]
        guard expanded.contains("/") else { return rows }
        func append(_ node: HierarchyTreeNode, depth: Int) {
            // Compress single-child chains, but retain a directory's own
            // allocation as a selectable row alongside its descendants.
            if node.item == nil, node.children.count == 1 {
                append(node.children[0], depth: depth)
                return
            }
            let folder = !node.children.isEmpty
            if folder {
                rows.append(.init(path: node.path, depth: depth, bytes: node.allocatedBytes,
                                  delta: node.deltaBytes, item: nil))
                guard expanded.contains(node.path) else { return }
                for child in node.children { append(child, depth: depth + 1) }
            }
            if let item = node.item {
                rows.append(.init(path: item.path, depth: folder ? depth + 1 : depth, bytes: item.allocatedBytes,
                                  delta: node.deltaBytes - node.children.reduce(0) { $0 + $1.deltaBytes }, item: item))
            }
        }
        for node in roots { append(node, depth: 1) }
        return rows
    }
}
