import SwiftUI
import DiskPulseCore

struct ExploreView: View {
    @Bindable var model: AppViewModel
    @Environment(\.tahoe) private var t

    @FocusState private var resultsFocused: Bool
    @State private var expanded: Set<String> = ["/", "~", "~/Library"]

    var body: some View {
        let tree = model.mode == .tree
        let groups = model.exploreGroups
        let rows = tree ? HierarchyRow.visible(roots: model.hierarchyRoots, expanded: expanded) : []
        let selection = tree ? treeSelection(rows) : model.selectedGroup
        let current = groups.first { $0.id == selection } ?? (tree ? nil : groups.first)
        let selected = tree ? selection : current?.id
        let total = groups.reduce(0) { $0 + $1.allocatedBytes }
        VStack(spacing: 0) {
            controls
            t.line.frame(height: 0.7)
            InspectorSplit(content: {
                ScrollViewReader { proxy in
                    VStack(alignment: .leading, spacing: 7) {
                        if !model.filters.isEmpty { breadcrumbs }
                        PaneHeading(title: "\(tree ? "Disk hierarchy" : "Snapshot by " + model.dimension.rawValue) · \(ByteFormatting.decimalString(total))",
                                    columns: tree ? "Size · Δ" : model.mode == .list ? "Size · Share" : "Spatial map")
                        if groups.isEmpty {
                            ContentUnavailableView("No matches", systemImage: "magnifyingglass",
                                                   description: Text("Try a different search or clear filters."))
                        } else {
                            switch model.mode {
                            case .list:
                                ScrollView {
                                    LazyVStack(spacing: 2) {
                                        ForEach(groups) { group in
                                            StorageRow(title: group.title, subtitle: group.item.map { item in
                                                if let pick = CleanupCategory.candidate(item), model.cleanupQueue[pick.path] != nil {
                                                    return "✓ Queued · " + item.software
                                                }
                                                return item.software
                                            } ??
                                                "\(group.itemCount) \(group.itemCount == 1 ? "item" : "items")",
                                                category: group.dominantPurpose, bytes: group.allocatedBytes,
                                                delta: group.deltaBytes, selected: group.id == current?.id,
                                                total: total, largest: groups.first?.allocatedBytes, drillable: group.item == nil)
                                                .exploreGestures(model, group: group)
                                        }
                                    }
                                }
                            case .map: SpatialMapView(model: model, groups: groups, selected: current?.id)
                            case .tree:
                                HierarchyTreeView(rows: rows, selected: selected, expanded: expanded, activate: activate)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .focusable().focusEffectDisabled().focused($resultsFocused)
                    .onAppear { resultsFocused = true }
                    .simultaneousGesture(TapGesture().onEnded { resultsFocused = true })
                    .onChange(of: model.selectedGroup) {
                        if let id = model.selectedGroup, model.mode != .map { proxy.scrollTo(id) }
                    }
                    .onKeyPress(phases: [.down, .repeat]) { press in
                        handle(press, groups: groups, rows: rows, selected: selected)
                    }
                }
            }, inspector: current.map { ItemInspectorView(model: model, item: $0.item, delta: $0.deltaBytes, group: $0) })
        }
    }

    private func treeSelection(_ rows: [HierarchyRow]) -> String? {
        if let id = model.selectedGroup, rows.contains(where: { $0.id == id }) { return id }
        if let mover = model.topMovers.first, let row = rows.first(where: { $0.item?.id == mover.id }) {
            return row.id
        }
        return rows.first?.id
    }

    private func activate(_ row: HierarchyRow) {
        model.selectedGroup = row.id
        if row.item == nil, !expanded.insert(row.path).inserted { expanded.remove(row.path) }
    }

    private func handle(_ press: KeyPress, groups: [StorageGroup], rows: [HierarchyRow],
                        selected: String?) -> KeyPress.Result {
        guard press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
        switch press.key {
        // macOS sends DEL (0x7f) for the physical backspace key.
        case .escape, .delete, .deleteForward, "\u{7f}":
            guard !model.filters.isEmpty else { return .ignored }
            model.popFilter()
        case .return:
            if let row = rows.first(where: { $0.id == selected }), row.item == nil {
                activate(row)
            } else if let group = groups.first(where: { $0.id == selected }), group.dimension != .items {
                model.drill(group)
            } else { return .ignored }
        case .upArrow, .downArrow:
            let step = press.key == .upArrow ? -1 : 1
            func move<T: Identifiable>(_ entries: [T]) where T.ID == String {
                guard let index = entries.firstIndex(where: { $0.id == selected }),
                      entries.indices.contains(index + step) else { return }
                model.selectedGroup = entries[index + step].id
            }
            if model.mode == .tree { move(rows) } else { move(groups) }
        default: return .ignored
        }
        return .handled
    }

    private var controls: some View {
        HStack(spacing: 10) {
            Choices(options: ExploreDimension.allCases, selection: $model.dimension, pills: true) { $0 == .cleanup ? "Advice" : $0.rawValue }
                .onChange(of: model.dimension) {
                    if model.mode == .tree { model.mode = .list }
                }
            Spacer(minLength: 0)
            HStack(spacing: 5) {
                Image(systemName: "magnifyingglass").foregroundStyle(t.muted)
                TextField("Filter…", text: $model.query).textFieldStyle(.plain)
                    .onSubmit { resultsFocused = true }
                if !model.query.isEmpty {
                    Button { model.query = "" } label: { Image(systemName: "xmark.circle.fill") }.buttonStyle(.plain)
                }
            }
            .font(.system(size: 12)).padding(.horizontal, 8).frame(width: 142, height: 27).panel(t.base, border: t.line, radius: 7)
            Choices(options: ExploreVisualMode.allCases, selection: $model.mode) { $0.rawValue }
        }.padding(.horizontal, 14).padding(.vertical, 8).background(t.surface)
    }

    private var breadcrumbs: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                Button("All storage") { model.resetExplore() }.foregroundStyle(t.accent)
                ForEach(model.filters) { filter in
                    Image(systemName: "chevron.right").foregroundStyle(t.muted)
                    Button {
                        model.filters.removeAll { $0 == filter }
                        if model.filters.isEmpty { model.dimension = filter.dimension }
                    } label: { Text(filter.value + "  ×").badge(t.sub) }
                }
            }.font(.system(size: 11.5, weight: .medium)).buttonStyle(.plain).padding(.horizontal, 8)
        }.fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    @MainActor func exploreGestures(_ model: AppViewModel, group: StorageGroup) -> some View {
        self.contentShape(Rectangle())
            .onTapGesture(count: 2) { model.selectedGroup = group.id; model.drill(group) }
            // Select on the first click while the double-click gesture waits for a second.
            .simultaneousGesture(TapGesture().onEnded { model.selectedGroup = group.id })
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { model.selectedGroup = group.id }
            .accessibilityAction(named: "Drill into") { model.drill(group) }
    }
}
