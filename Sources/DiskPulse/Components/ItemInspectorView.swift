import SwiftUI
import DiskPulseCore

struct ItemInspectorView: View {
    let model: AppViewModel
    var item: ClassifiedItem?
    var delta: Int64 = 0
    var previousBytes: Int64? = nil
    var isEstimated = false
    var isAbsentFromLatestScan = false
    var group: StorageGroup?
    @Environment(\.tahoe) private var t
    @State private var feedback: String?
    private let provider = DefaultItemActionProvider()

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 15) {
                    if let item { itemDetails(item) }
                    else if let group { groupDetails(group) }
                }
                .frame(maxWidth: .infinity, minHeight: max(0, proxy.size.height - 36), alignment: .topLeading)
                .padding(18)
            }
        }
        .overlay(alignment: .bottom) {
            if let feedback {
                Text(feedback).font(.system(size: 12, weight: .medium))
                    .padding(10).panel(t.elevated, border: t.line).shadow(radius: 5).padding(.bottom, 55)
                    .allowsHitTesting(false)
            }
        }
        .task(id: feedback) {
            guard feedback != nil else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { feedback = nil }
        }
        .id(item?.id ?? group?.id)
    }

    private func share(_ bytes: Int64) -> String {
        ByteFormatting.percentString(part: bytes, total: model.source.snapshot.capacityInUseBytes) + " of used"
    }

    @ViewBuilder private func itemDetails(_ item: ClassifiedItem) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(item.name).font(.system(size: 17, weight: .semibold))
            Text(item.path.replacingOccurrences(of: "/", with: "/\u{200B}"))
                .font(.system(size: 11, design: .monospaced)).lineSpacing(3)
                .foregroundStyle(t.sub).fixedSize(horizontal: false, vertical: true)
        }
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { badges(item) }.fixedSize()
            VStack(alignment: .leading, spacing: 6) { badges(item) }
        }
        let logical = item.isSparseSignificant ? "\n\(ByteFormatting.decimalString(item.logicalBytes)) logical cap" : ""
        let allocatedTitle = isAbsentFromLatestScan ? "—" : ByteFormatting.decimalString(item.allocatedBytes)
        let allocatedDetail: String = if isAbsentFromLatestScan {
            previousBytes.map { "Last recorded: \(ByteFormatting.decimalString($0))" } ?? "Not in latest scan"
        } else {
            share(item.allocatedBytes) + logical
        }
        let deltaValue = (isEstimated && delta > 0 ? "≥ " : "") + ByteFormatting.signedDeltaString(delta)
        let deltaDetail: String = if isEstimated, let prev = previousBytes {
            "Lower-bound growth (was below the baseline top-500 cutoff of \(ByteFormatting.decimalString(prev)))."
        } else {
            item.apfsCaveat
        }
        let deltaColor = isAbsentFromLatestScan ? t.sub : t.delta(delta)
        HStack(spacing: 8) {
            MetricCard(title: "Allocated on SSD", value: allocatedTitle, detail: allocatedDetail)
            MetricCard(title: "Change (\(model.window.rawValue))", value: deltaValue,
                       detail: deltaDetail, color: deltaColor)
        }.fixedSize(horizontal: false, vertical: true)

        VStack(alignment: .leading, spacing: 7) {
            Label("Safety guidance", systemImage: "shield").font(.system(size: 12, weight: .semibold))
            Text(item.safetyNote).font(.system(size: 12)).foregroundStyle(t.sub).lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).panel(t.base, border: t.line)
        Spacer(minLength: 0)
        actions(item)
    }

    @ViewBuilder private func badges(_ item: ClassifiedItem) -> some View {
        Text(item.attribution.badgeText).badge(item.attribution.confidence == .observedOpen ? t.accent : t.sub)
        Text(item.cleanup.rawValue).badge(t.sub)
    }

    @ViewBuilder private func groupDetails(_ group: StorageGroup) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(group.title).font(.system(size: 17, weight: .semibold))
            Text("Grouped by \(group.dimension.rawValue) · \(group.itemCount) \(group.itemCount == 1 ? "item" : "items") in snapshot")
                .foregroundStyle(t.sub).font(.system(size: 12))
        }
        HStack {
            Text(share(group.allocatedBytes)).badge(t.sub)
            DeltaBadge(bytes: group.deltaBytes, windowLabel: model.windowLabel)
        }
        let capacity = model.source.snapshot.capacityCeilingBytes
        HStack(spacing: 8) {
            MetricCard(title: "Group total", value: ByteFormatting.decimalString(group.allocatedBytes),
                       detail: ByteFormatting.percentString(part: group.allocatedBytes, total: capacity) + " of capacity")
            if let first = group.topItems.first {
                MetricCard(title: "Largest member", value: ByteFormatting.decimalString(first.allocatedBytes), detail: first.name)
            }
        }.fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 11) {
            Text("Largest items").captionStyle(t.muted)
            ForEach(group.topItems) { item in
                Button {
                    model.drill(group)
                    model.selectedGroup = ExploreFilter(dimension: .items, value: item.id).id
                } label: {
                    HStack {
                        Circle().fill(t.category(item.purpose)).frame(width: 6, height: 6)
                        Text(item.name).lineLimit(1)
                        Spacer()
                        Text(ByteFormatting.decimalString(item.allocatedBytes)).foregroundStyle(t.sub)
                        Image(systemName: "chevron.right").font(.system(size: 9)).foregroundStyle(t.muted)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
        }.font(.system(size: 12)).padding(13).panel(t.base, border: t.line)
        Spacer(minLength: 0)
        HStack {
            Button("Drill into \(group.title)  ›") { model.drill(group) }.buttonStyle(GlassButton(primary: true))
            if group.dimension != .software {
                Button("By software") { model.drill(group, by: .software) }.buttonStyle(GlassButton())
            }
        }
    }

    private func actions(_ item: ClassifiedItem) -> some View {
        let actions = provider.actions(for: item, mode: model.source.monitoringMode)
        let path = (item.path as NSString).expandingTildeInPath
        let pick = isAbsentFromLatestScan ? nil : CleanupCategory.candidate(item)
        let caution = pick == nil ? nil : CleanupCategory.caution(item)
        return VStack(alignment: .leading, spacing: 8) {
            if let caution {
                VStack(alignment: .leading, spacing: 6) {
                    Label(caution.title, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(t.warning)
                    Text(caution.message)
                        .font(.system(size: 11.5)).foregroundStyle(t.sub).lineSpacing(2.5)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .panel(t.warning.opacity(0.09), border: t.warning.opacity(0.38))
            }
            if let pick {
                let queued = model.cleanupQueue[pick.path] != nil
                HStack(spacing: 7) {
                    Button {
                        Task { feedback = await model.toggleCleanup(item) }
                    } label: {
                        Label(queued ? "Remove from cleanup" : (caution != nil ? "Add to cleanup anyway" : "Add to cleanup"),
                              systemImage: queued ? "checkmark.circle.fill" : (caution != nil ? "exclamationmark.triangle" : "plus.circle"))
                    }
                    .buttonStyle(GlassButton(primary: !queued && caution == nil))
                    .disabled(model.addingToCleanup.contains(pick.path))
                    if queued {
                        Button("Open cleanup…") { model.openCleanup(pick.category) }.buttonStyle(GlassButton(primary: true))
                    }
                }
            } else if !isAbsentFromLatestScan,
                      let location = CleanupCategory.discoverableLocation(item.path),
                      location.path == "~/" + location.category.root,
                      item.isDirectory == true || item.isRemainder {
                Button("Browse \(location.category.rawValue.lowercased())…") { model.openCleanup(location.category) }
                    .buttonStyle(GlassButton())
            } else if !isAbsentFromLatestScan, let reason = CleanupCategory.protectionReason(item) {
                Label(reason, systemImage: "info.circle").font(.caption).foregroundStyle(t.sub)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 6) {
                ForEach(actions.filter { $0.isPrimary || $0.kind == .revealInFinder }) { action in
                    actionButton(action, emphasize: pick == nil || caution != nil)
                }
                if path.hasPrefix("/") {
                    Button("Copy Path") { copy(path) }.buttonStyle(GlassButton())
                }
                if item.purpose == .unattributed {
                    Button("View coverage") { model.showingCoverage = true }.buttonStyle(GlassButton(primary: true))
                }
            }
            ForEach(actions.filter { $0.kind == .copyDiagnosticCommand }) { action in actionButton(action) }
            if let pick, pick.category == .selected, caution == nil {
                Label("Added under Added by you. Checked for open handles and mounted images before Trash or delete.",
                      systemImage: "shield")
                    .font(.caption).foregroundStyle(t.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func actionButton(_ action: ItemAction, emphasize: Bool = true) -> some View {
        Button(action.title) {
            guard let payload = action.payload else { return }
            switch action.kind {
            case .revealInFinder:
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: payload)])
            case .copyDiagnosticCommand, .copyPath: copy(payload)
            case .openOwningApp: openApp(payload)
            case .openStorageSettings:
                if let url = URL(string: payload) { NSWorkspace.shared.open(url) }
            case .stageForCleanup, .openInTerminal: break
            }
        }.buttonStyle(GlassButton(primary: emphasize && action.isPrimary)).disabled(!action.isEnabled).help(action.detail ?? action.title)
    }

    private func copy(_ value: String) {
        NSPasteboard.general.clearContents()
        feedback = NSPasteboard.general.setString(value, forType: .string) ? "Copied!" : "Unable to copy"
    }

    private func openApp(_ name: String) {
        let bundles = ["Docker": "com.docker.docker", "Photos": "com.apple.Photos",
                       "Parallels Desktop": "com.parallels.desktop.console", "Xcode": "com.apple.dt.Xcode",
                       "Dropbox": "com.getdropbox.dropbox", "Steam": "com.valvesoftware.steam",
                       "Activity Monitor": "com.apple.ActivityMonitor"]
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundles[name] ?? name) else {
            feedback = "\(name) isn’t installed"
            return
        }
        Task {
            do { _ = try await NSWorkspace.shared.openApplication(at: url, configuration: .init()) }
            catch { feedback = error.localizedDescription }
        }
    }
}
