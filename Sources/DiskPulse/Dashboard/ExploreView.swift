import AppKit
import SwiftUI
import DiskPulseCore

struct ExploreView: View {
    @Bindable var model: AppViewModel
    @Environment(\.tahoe) private var t

    @FocusState private var resultsFocused: Bool
    @State private var expanded: Set<String> = ["/", "~", "~/Library"]
    @State private var queueFeedback: String?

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
                                let itemNameCounts = Dictionary(
                                    grouping: groups.compactMap(\.item),
                                    by: \.name
                                ).mapValues(\.count)
                                let collidingPaths = groups.compactMap(\.item)
                                    .filter { (itemNameCounts[$0.name] ?? 0) > 1 }
                                    .map(\.path)
                                let parentHints = StorageRow.parentHints(for: collidingPaths)
                                ScrollView {
                                    LazyVStack(spacing: 2) {
                                        ForEach(groups) { group in
                                            let pick = group.item.flatMap { CleanupCategory.candidate($0) }
                                            let caution = group.item.flatMap { pick == nil ? nil : CleanupCategory.caution($0) }
                                            let isQueued = pick.map { model.cleanupQueue[$0.path] != nil } ?? false
                                            let control: RowCleanupControl? = group.item.map { item in
                                                RowCleanupControl(
                                                    eligible: pick != nil,
                                                    queued: isQueued,
                                                    busy: pick.map { model.addingToCleanup.contains($0.path) } ?? false,
                                                    caution: caution,
                                                    lockReason: pick == nil ? CleanupCategory.protectionReason(item) : nil,
                                                    toggle: {
                                                        Task {
                                                            if let error = await model.toggleCleanup(item) {
                                                                queueFeedback = error
                                                            }
                                                        }
                                                    }
                                                )
                                            }
                                            StorageRow(
                                                title: group.title,
                                                parentHint: group.item.flatMap { parentHints[$0.path] },
                                                subtitle: group.item.map { item in
                                                    isQueued ? "✓ Queued · " + item.software : item.software
                                                } ?? "\(group.itemCount) \(group.itemCount == 1 ? "item" : "items")",
                                                category: group.dominantPurpose,
                                                bytes: group.allocatedBytes,
                                                delta: group.deltaBytes,
                                                selected: group.id == current?.id,
                                                queued: isQueued,
                                                total: total,
                                                largest: groups.first?.allocatedBytes,
                                                drillable: group.item == nil,
                                                cleanup: control
                                            )
                                            .exploreGestures(model, group: group)
                                            .contextMenu {
                                                if let item = group.item {
                                                    if pick != nil {
                                                        Button(isQueued ? "Remove from cleanup" : (caution != nil ? "Add to cleanup anyway" : "Add to cleanup")) {
                                                            Task {
                                                                if let error = await model.toggleCleanup(item) {
                                                                    queueFeedback = error
                                                                }
                                                            }
                                                        }
                                                        Divider()
                                                    }
                                                    let expandedPath = (item.path as NSString).expandingTildeInPath
                                                    if expandedPath.hasPrefix("/") {
                                                        Button("Reveal in Finder") {
                                                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: expandedPath)])
                                                        }
                                                        Button("Copy Path") {
                                                            NSPasteboard.general.clearContents()
                                                            _ = NSPasteboard.general.setString(expandedPath, forType: .string)
                                                            queueFeedback = "Copied path"
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                }
                            case .map: SpatialMapView(model: model, groups: groups, selected: current?.id)
                            case .tree:
                                HierarchyTreeView(rows: rows, selected: selected, expanded: expanded, activate: activate)
                            }
                        }
                        if !model.cleanupQueue.isEmpty {
                            CleanupStagingTray(model: model)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if let queueFeedback {
                            Text(queueFeedback).font(.system(size: 12, weight: .medium))
                                .padding(10).panel(t.elevated, border: t.line).shadow(radius: 5)
                                .padding(.bottom, model.cleanupQueue.isEmpty ? 12 : 66)
                                .allowsHitTesting(false)
                        }
                    }
                    .task(id: queueFeedback) {
                        guard queueFeedback != nil else { return }
                        try? await Task.sleep(for: .seconds(2.5))
                        if !Task.isCancelled { queueFeedback = nil }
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
        case .space:
            guard press.phase == .down,
                  let group = groups.first(where: { $0.id == selected }),
                  let item = group.item,
                  CleanupCategory.candidate(item) != nil else { return .ignored }
            Task {
                if let error = await model.toggleCleanup(item) {
                    queueFeedback = error
                }
            }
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
            .accessibilityElement(children: .contain)
            .accessibilityAction(named: "Select") { model.selectedGroup = group.id }
            .accessibilityAction(named: group.item == nil ? "Drill into" : "Inspect") {
                model.selectedGroup = group.id
                if group.item == nil { model.drill(group) }
            }
    }
}
