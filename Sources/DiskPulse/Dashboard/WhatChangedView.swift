import AppKit
import SwiftUI
import DiskPulseCore

struct WhatChangedView: View {
    @Bindable var model: AppViewModel
    @Environment(\.tahoe) private var t
    @State private var showAccounting = false
    @State private var showMissing = false
    @State private var queueFeedback: String?
    @FocusState private var listFocused: Bool

    var body: some View {
        let movers = model.filteredMovers
        let missing = model.missingMovers
        let adjustments = model.accountingAdjustments
        let showMissingSection = model.moverFilter == .all && !missing.isEmpty
        let all = movers
            + (showMissingSection && showMissing ? missing : [])
            + (showAccounting ? adjustments : [])
        let selected = all.first { $0.id == model.selectedMover }
            ?? movers.first
            ?? (showMissingSection && showMissing ? missing.first : nil)
            ?? (showAccounting ? adjustments.first : nil)
        let significantShift = adjustments.contains {
            $0.item.flags.contains(.permissionLimited) || $0.deltaBytes.magnitude >= 100_000_000
        }
        let hasAnyData = !model.topMovers.isEmpty || significantShift
        let nameCounts = Dictionary(grouping: movers, by: \.item.name).mapValues(\.count)
        let collidingPaths = movers.filter { (nameCounts[$0.item.name] ?? 0) > 1 }.map(\.item.path)
        let parentHints = StorageRow.parentHints(for: collidingPaths)
        let matchingEligibleByName = Dictionary(
            grouping: movers.filter { !$0.isAbsentFromLatestScan && CleanupCategory.candidate($0.item) != nil },
            by: \.item.name
        )
        InspectorSplit(content: {
            VStack(spacing: 9) {
                PaneHeading(title: "Top movers · Last \(model.windowLabel)", columns: "On disk     ·     Δ")
                if hasAnyData {
                    HStack(spacing: 8) {
                        Choices(options: MoverFilter.allCases, selection: $model.moverFilter, pills: true) { filter in
                            if filter == .missing && !missing.isEmpty {
                                return "\(filter.rawValue) (\(missing.count))"
                            }
                            return filter.rawValue
                        }
                        Spacer()
                        Menu {
                            Picker("Sort by", selection: $model.moverSort) {
                                ForEach(MoverSort.allCases, id: \.self) { sort in
                                    Text(sort.rawValue).tag(sort)
                                }
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.up.arrow.down").font(.system(size: 10))
                                Text(model.moverSort.rawValue).font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(t.sub)
                            .padding(.horizontal, 8).frame(height: 25)
                            .panel(t.surface, border: t.line, radius: 6)
                        }
                        .menuStyle(.borderlessButton)
                        .fixedSize()
                    }
                }
                if !hasAnyData {
                    ContentUnavailableView("No changes yet", systemImage: "waveform.path",
                        description: Text("Changes will appear as new samples arrive."))
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVStack(spacing: 3) {
                                if movers.isEmpty {
                                    Text(emptyMessage)
                                        .font(.system(size: 12)).foregroundStyle(t.sub)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10).padding(.vertical, 8)
                                } else {
                                    ForEach(movers) { entry in
                                        let sameName = matchingEligibleByName[entry.item.name] ?? []
                                        moverRow(entry, selected: selected,
                                                 parentHint: parentHints[entry.item.path],
                                                 sameNameEligible: sameName)
                                            .id(entry.id)
                                    }
                                }
                                if showMissingSection {
                                    missingSection(missing, selected: selected)
                                        .padding(.top, 8)
                                }
                                if significantShift {
                                    accountingCard(adjustments, selected: selected)
                                        .padding(.top, 8)
                                }
                            }
                        }
                        .focusable().focusEffectDisabled().focused($listFocused)
                        .onAppear { listFocused = true }
                        .onChange(of: model.selectedMover) {
                            if let id = model.selectedMover { proxy.scrollTo(id) }
                        }
                        .onKeyPress(phases: [.down, .repeat]) { press in
                            handleKey(press, entries: all, selected: selected)
                        }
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
        }, inspector: selected.map {
            ItemInspectorView(model: model, item: $0.item, delta: $0.deltaBytes,
                              previousBytes: $0.previousBytes, isEstimated: $0.isEstimated,
                              isAbsentFromLatestScan: $0.isAbsentFromLatestScan)
        })
    }

    private func handleKey(_ press: KeyPress, entries: [DeltaEntry], selected: DeltaEntry?) -> KeyPress.Result {
        guard press.modifiers.intersection([.command, .control, .option]).isEmpty else { return .ignored }
        switch press.key {
        case .upArrow, .downArrow:
            guard let id = selected?.id, let index = entries.firstIndex(where: { $0.id == id }) else { return .ignored }
            let next = index + (press.key == .upArrow ? -1 : 1)
            guard entries.indices.contains(next) else { return .ignored }
            model.selectedMover = entries[next].id
            return .handled
        case .space:
            guard press.phase == .down,
                  let selected, !selected.isAbsentFromLatestScan,
                  CleanupCategory.candidate(selected.item) != nil else { return .ignored }
            Task {
                if let error = await model.toggleCleanup(selected.item) {
                    queueFeedback = error
                }
            }
            return .handled
        default:
            return .ignored
        }
    }

    private var emptyMessage: String {
        switch model.moverFilter {
        case .all: "No individual file or folder changes recorded in this window."
        case .grew: "No growing items recorded in this window."
        case .shrank: "No shrinking items recorded in this window."
        case .missing: "No items absent from the latest scan."
        }
    }

    private func moverRow(_ entry: DeltaEntry, selected: DeltaEntry?,
                          parentHint: String? = nil, sameNameEligible: [DeltaEntry] = []) -> some View {
        let pick = entry.isAbsentFromLatestScan ? nil : CleanupCategory.candidate(entry.item)
        let caution = pick == nil ? nil : CleanupCategory.caution(entry.item)
        let isQueued = pick.map { model.cleanupQueue[$0.path] != nil } ?? false
        let isPending = pick.map { model.addingToCleanup.contains($0.path) } ?? false
        let lockReason = entry.isAbsentFromLatestScan ? nil : (pick == nil ? CleanupCategory.protectionReason(entry.item) : nil)
        let cleanupControl: RowCleanupControl? = entry.isAbsentFromLatestScan ? nil : RowCleanupControl(
            eligible: pick != nil,
            queued: isQueued,
            busy: isPending,
            caution: caution,
            lockReason: lockReason,
            toggle: {
                Task {
                    if let error = await model.toggleCleanup(entry.item) {
                        queueFeedback = error
                    }
                }
            }
        )
        let subtitle: String
        if entry.isAbsentFromLatestScan {
            subtitle = "Not in latest scan"
        } else if isQueued {
            subtitle = "✓ Queued · " + entry.item.software + " · " + entry.item.cleanup.rawValue
        } else {
            subtitle = entry.item.software + " · " + entry.item.cleanup.rawValue
        }
        let expandedPath = (entry.item.path as NSString).expandingTildeInPath
        let unqueuedMatches = sameNameEligible.filter { match in
            guard let candidate = CleanupCategory.candidate(match.item) else { return false }
            return model.cleanupQueue[candidate.path] == nil
        }
        return StorageRow(
            title: entry.item.name,
            parentHint: parentHint,
            subtitle: subtitle,
            category: entry.item.purpose,
            bytes: entry.item.allocatedBytes,
            delta: entry.deltaBytes,
            selected: selected?.id == entry.id,
            queued: isQueued,
            isEstimated: entry.isEstimated,
            isAbsent: entry.isAbsentFromLatestScan,
            cleanup: cleanupControl
        )
        .onTapGesture {
            model.selectedMover = entry.id
            listFocused = true
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Select") {
            model.selectedMover = entry.id
        }
        .contextMenu {
            if pick != nil {
                Button(isQueued ? "Remove from cleanup" : (caution != nil ? "Add to cleanup anyway" : "Add to cleanup")) {
                    Task {
                        if let error = await model.toggleCleanup(entry.item) {
                            queueFeedback = error
                        }
                    }
                }
                if sameNameEligible.count > 1 && !unqueuedMatches.isEmpty {
                    let countLabel = unqueuedMatches.count == sameNameEligible.count
                        ? "all \(unqueuedMatches.count)"
                        : "\(unqueuedMatches.count) remaining"
                    Button("Add \(countLabel) “\(entry.item.name)” files to cleanup") {
                        Task {
                            if let error = await model.addAllToCleanup(unqueuedMatches.map(\.item)) {
                                queueFeedback = error
                            }
                        }
                    }
                }
                Divider()
            }
            if expandedPath.hasPrefix("/") {
                if !entry.isAbsentFromLatestScan {
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: expandedPath)])
                    }
                }
                Button("Copy Path") {
                    NSPasteboard.general.clearContents()
                    _ = NSPasteboard.general.setString(expandedPath, forType: .string)
                    queueFeedback = "Copied path"
                }
            }
        }
    }

    private func missingSection(_ missing: [DeltaEntry], selected: DeltaEntry?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button { showMissing.toggle() } label: {
                HStack(spacing: 6) {
                    Image(systemName: showMissing ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(t.muted)
                    Text("Not in latest scan (\(missing.count))")
                        .font(.system(size: 12, weight: .semibold)).foregroundStyle(t.sub)
                    Spacer()
                    Text(showMissing ? "Hide" : "Show")
                        .font(.system(size: 11)).foregroundStyle(t.accent)
                }
                .contentShape(Rectangle())
            }.buttonStyle(.plain)
            if showMissing {
                ForEach(missing) { entry in
                    moverRow(entry, selected: selected)
                }
            }
        }
        .padding(10)
        .panel(t.surface, border: t.line)
    }

    private func accountingCard(_ adjustments: [DeltaEntry], selected: DeltaEntry?) -> some View {
        let permissionItems = adjustments.filter { $0.item.flags.contains(.permissionLimited) }
        let headline = permissionItems.isEmpty
            ? "Coverage & APFS accounting shift"
            : "Folder permissions changed (\(permissionItems.count) unreadable since baseline)"
        let detail = permissionItems.isEmpty
            ? "Reconciliation or outside-top-500 accounting changed without matching individual file edits."
            : "Protected folders moved into Unattributed rather than being deleted. Grant access in Coverage or reset the baseline."
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: permissionItems.isEmpty ? "info.circle" : "lock.shield")
                    .foregroundStyle(permissionItems.isEmpty ? t.sub : t.warning)
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 3) {
                    Text(headline).font(.system(size: 12, weight: .semibold))
                    Text(detail).font(.system(size: 11)).foregroundStyle(t.sub)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 4)
            }
            HStack(spacing: 8) {
                Button("View Coverage") { model.showingCoverage = true }.buttonStyle(GlassButton())
                Button("Reset Baseline") { Task { await model.source.resetBaseline() } }.buttonStyle(GlassButton())
                Spacer()
                Button(showAccounting ? "Hide details" : "Show \(adjustments.count) accounting rows") {
                    showAccounting.toggle()
                }.buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(t.accent)
            }
            if showAccounting {
                ForEach(adjustments) { entry in
                    Button { model.selectedMover = entry.id } label: {
                        StorageRow(title: entry.item.name, subtitle: entry.item.software,
                            category: entry.item.purpose, bytes: entry.item.allocatedBytes,
                            delta: entry.deltaBytes, selected: selected?.id == entry.id)
                    }.buttonStyle(.plain)
                }
            }
        }
        .padding(10)
        .panel(t.surface, border: permissionItems.isEmpty ? t.line : t.warning.opacity(0.32))
    }
}

struct RowCleanupControl {
    let eligible: Bool
    let queued: Bool
    let busy: Bool
    var caution: CleanupCaution? = nil
    let lockReason: String?
    let toggle: () -> Void
}

struct CleanupStagingTray: View {
    let model: AppViewModel
    @Environment(\.tahoe) private var t

    var body: some View {
        let count = model.cleanupQueue.count
        let total = ByteFormatting.decimalString(model.cleanupQueueBytes)
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(count) \(count == 1 ? "file" : "files") queued · \(total)")
                    .font(.system(size: 12, weight: .semibold)).foregroundStyle(t.ink)
                Text("Verified before Trash or permanent delete")
                    .font(.system(size: 10.5)).foregroundStyle(t.sub)
            }
            Spacer(minLength: 6)
            Button("Clear") { model.clearCleanupQueue() }
                .buttonStyle(.plain).font(.system(size: 11.5, weight: .medium)).foregroundStyle(t.sub)
                .disabled(!model.addingToCleanup.isEmpty)
            Button("Review cleanup →") { model.openCleanup() }
                .buttonStyle(GlassButton(primary: true))
                .disabled(!model.addingToCleanup.isEmpty)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .panel(t.chrome, border: t.accent.opacity(0.38), radius: 10)
    }
}

struct StorageRow: View {
    let title: String
    var parentHint: String? = nil
    let subtitle: String
    let category: PurposeCategory
    let bytes: Int64
    let delta: Int64
    let selected: Bool
    var queued = false
    var total: Int64?
    var largest: Int64?
    var drillable = false
    var isEstimated = false
    var isAbsent = false
    var cleanup: RowCleanupControl? = nil
    @Environment(\.tahoe) private var t
    @State private var hover = false

    static func parentHint(for path: String, depth: Int = 1) -> String? {
        let dir = (path as NSString).deletingLastPathComponent
        let parts = dir.split(separator: "/").map(String.init)
        guard !parts.isEmpty else { return nil }
        if parts.count == 1 && parts[0] == "~" { return "~" }
        let take = min(max(1, depth), parts.count)
        let suffix = parts.suffix(take).joined(separator: "/")
        return parts.count > take ? "…/\(suffix)" : suffix
    }

    /// Computes minimal distinct parent hints across colliding paths (walking up extra segments if needed).
    static func parentHints(for paths: [String]) -> [String: String] {
        let unique = Array(Set(paths))
        guard !unique.isEmpty else { return [:] }
        var result = [String: String]()
        var depths = Dictionary(uniqueKeysWithValues: unique.map { ($0, 1) })
        for _ in 0..<4 {
            var buckets = [String: [String]]()
            for path in unique {
                if let hint = parentHint(for: path, depth: depths[path] ?? 1) {
                    result[path] = hint
                    buckets[hint, default: []].append(path)
                }
            }
            let collisions = buckets.values.filter { $0.count > 1 }.flatMap { $0 }
            if collisions.isEmpty { break }
            var advanced = false
            for path in collisions {
                let dir = (path as NSString).deletingLastPathComponent
                let maxDepth = max(1, dir.split(separator: "/").count)
                let cur = depths[path] ?? 1
                if cur < maxDepth {
                    depths[path] = cur + 1
                    advanced = true
                }
            }
            if !advanced { break }
        }
        return result
    }

    var body: some View {
        HStack(spacing: 10) {
            Capsule().fill(isAbsent ? t.muted : t.category(category)).frame(width: 6, height: 27)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title).font(.system(size: 13, weight: .semibold)).layoutPriority(1)
                    if let parentHint {
                        Text(parentHint)
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(t.muted)
                            .truncationMode(.middle)
                    }
                }
                HStack(spacing: 6) {
                    if let largest { Meter(bytes: bytes, total: largest, color: t.category(category)).frame(width: 57) }
                    Text(subtitle).foregroundStyle(queued ? t.accent : t.sub)
                    if total != nil && delta != 0 { Text(ByteFormatting.signedDeltaString(delta)).foregroundStyle(t.delta(delta)) }
                }.font(.system(size: 11.5))
            }.lineLimit(1)
            Spacer(minLength: 0)
            Text(isAbsent ? "—" : ByteFormatting.decimalString(bytes))
                .font(.system(size: 12.5, weight: .medium)).foregroundStyle(isAbsent ? t.sub : t.ink).fixedSize()
            if let total {
                Text(ByteFormatting.percentString(part: bytes, total: total)).foregroundStyle(t.sub)
                    .font(.system(size: 12)).frame(width: 52, alignment: .trailing)
                if drillable { Image(systemName: "chevron.right").font(.system(size: 10)).foregroundStyle(t.muted) }
            } else {
                DeltaBadge(bytes: delta, isEstimated: isEstimated, isNeutral: isAbsent).frame(width: 96, alignment: .trailing)
            }
            if let cleanup {
                cleanupButton(cleanup)
            }
        }
        .padding(.horizontal, 11).frame(height: total == nil ? 60 : 51)
        .panel(
            selected ? t.selected : queued ? t.accent.opacity(0.08) : hover ? t.surface : .clear,
            border: selected ? t.accent.opacity(0.42) : queued ? t.accent.opacity(0.24) : .clear
        )
        .contentShape(Rectangle()).onHover { hover = $0 }
    }

    @ViewBuilder
    private func cleanupButton(_ control: RowCleanupControl) -> some View {
        if control.eligible {
            let isCautioned = control.caution != nil
            let icon = control.queued ? "checkmark" : (isCautioned ? "exclamationmark" : "plus")
            let tint = isCautioned ? t.warning : t.accent
            let fillColor: Color = if control.queued {
                isCautioned ? t.warning : Color(red: 0.2, green: 0.435, blue: 0.827)
            } else if isCautioned {
                t.warning.opacity(hover || selected ? 0.22 : 0.12)
            } else {
                hover ? t.selected : t.base
            }
            let strokeColor: Color = if control.queued {
                .clear
            } else if isCautioned {
                t.warning.opacity(hover || selected ? 0.65 : 0.42)
            } else {
                hover || selected ? t.accent.opacity(0.45) : t.line
            }
            let helpText: String = if control.queued {
                "Remove from cleanup"
            } else if let caution = control.caution {
                "\(caution.title) — \(caution.message) Click to add anyway."
            } else {
                "Add to cleanup"
            }
            Button(action: control.toggle) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(control.queued ? Color.white : (isCautioned ? t.warning : (hover || selected ? tint : t.sub)))
                    .frame(width: 24, height: 24)
                    .background(fillColor, in: Circle())
                    .overlay(Circle().strokeBorder(strokeColor, lineWidth: 0.8))
            }
            .buttonStyle(.plain)
            .disabled(control.busy)
            .opacity(control.busy ? 0.45 : (control.queued || hover || selected ? 1 : 0.78))
            .help(helpText)
            .accessibilityLabel(control.queued
                ? "Remove \(title) from cleanup"
                : (control.caution.map { "Add \(title) to cleanup (\($0.title))" } ?? "Add \(title) to cleanup"))
        } else {
            Image(systemName: "minus")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(t.muted)
                .frame(width: 24, height: 24)
                .opacity(hover || selected ? 0.65 : 0.35)
                .help(control.lockReason ?? "Unavailable for cleanup")
                .accessibilityLabel(control.lockReason ?? "Unavailable for cleanup")
        }
    }
}
