import SwiftUI
import DiskPulseCore

struct WhatChangedView: View {
    @Bindable var model: AppViewModel
    @Environment(\.tahoe) private var t
    @State private var showAccounting = false
    @State private var showMissing = false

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
                    ScrollView {
                        LazyVStack(spacing: 3) {
                            if movers.isEmpty {
                                Text(emptyMessage)
                                    .font(.system(size: 12)).foregroundStyle(t.sub)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 10).padding(.vertical, 8)
                            } else {
                                ForEach(movers) { entry in
                                    moverRow(entry, selected: selected)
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
                }
            }
        }, inspector: selected.map {
            ItemInspectorView(model: model, item: $0.item, delta: $0.deltaBytes,
                              previousBytes: $0.previousBytes, isEstimated: $0.isEstimated,
                              isAbsentFromLatestScan: $0.isAbsentFromLatestScan)
        })
    }

    private var emptyMessage: String {
        switch model.moverFilter {
        case .all: "No individual file or folder changes recorded in this window."
        case .grew: "No growing items recorded in this window."
        case .shrank: "No shrinking items recorded in this window."
        case .missing: "No items absent from the latest scan."
        }
    }

    private func moverRow(_ entry: DeltaEntry, selected: DeltaEntry?) -> some View {
        Button { model.selectedMover = entry.id } label: {
            StorageRow(title: entry.item.name,
                subtitle: entry.isAbsentFromLatestScan
                    ? "Not in latest scan"
                    : entry.item.software + " · " + entry.item.cleanup.rawValue,
                category: entry.item.purpose, bytes: entry.item.allocatedBytes,
                delta: entry.deltaBytes, selected: selected?.id == entry.id,
                isEstimated: entry.isEstimated, isAbsent: entry.isAbsentFromLatestScan)
        }.buttonStyle(.plain)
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
    var isEstimated = false
    var isAbsent = false
    @Environment(\.tahoe) private var t
    @State private var hover = false

    var body: some View {
        HStack(spacing: 11) {
            Capsule().fill(isAbsent ? t.muted : t.category(category)).frame(width: 6, height: 27)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                HStack(spacing: 6) {
                    if let largest { Meter(bytes: bytes, total: largest, color: t.category(category)).frame(width: 57) }
                    Text(subtitle).foregroundStyle(t.sub)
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
        }
        .padding(.horizontal, 11).frame(height: total == nil ? 60 : 51)
        .panel(selected ? t.selected : hover ? t.surface : .clear, border: selected ? t.accent.opacity(0.35) : .clear)
        .contentShape(Rectangle()).onHover { hover = $0 }
    }
}
