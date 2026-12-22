import AppKit
import DiskPulseCore
import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsSheetView: View {
    @Bindable var model: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tahoe) private var t

    @State private var snapshot: DiagnosticsSnapshot?
    @State private var selectedCategory: DiagnosticCategory? = nil
    @State private var verboseLogging = false
    @State private var redactPaths = true
    @State private var copiedNotice = false
    @State private var exportError: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if let snapshot {
                kpiStrip(snapshot)
                countersStrip(snapshot)
                filterBar(snapshot)
                eventList(snapshot)
            } else {
                ProgressView("Sampling diagnostics…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            footer
        }
        .padding(20)
        .frame(width: 720, height: 560)
        .monospacedDigit()
        .foregroundStyle(t.ink)
        .background(t.base)
        .task {
            await refresh()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled else { break }
                await refresh()
            }
        }
        .alert("Export failed", isPresented: Binding(get: { exportError != nil }, set: { _ in exportError = nil })) {
            Button("OK") { exportError = nil }
        } message: { Text(exportError ?? "") }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "waveform.path.ecg").foregroundStyle(t.accent).font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text("Developer Diagnostics").font(.title3.bold())
                Text("Off by default · 100% local in-memory flight recorder · zero extra disk writes")
                    .font(.caption).foregroundStyle(t.sub)
            }
            Spacer()
            if let snapshot {
                Text("Uptime \(DiagnosticsRecorder.formatUptime(snapshot.uptimeSeconds))")
                    .badge(t.sub)
            }
            Button { Task { await refresh() } } label: {
                Image(systemName: "arrow.clockwise")
            }.buttonStyle(GlassButton()).help("Refresh telemetry now")
        }
    }

    private func kpiStrip(_ s: DiagnosticsSnapshot) -> some View {
        let c = s.counters
        return HStack(spacing: 10) {
            kpiCard(
                title: "Memory",
                value: ByteFormatting.decimalString(s.memoryFootprintBytes),
                detail: "RSS \(ByteFormatting.decimalString(s.residentSizeBytes))"
            )
            kpiCard(
                title: "CPU",
                value: String(format: "%.1f%%", s.cpuPercent),
                detail: s.isScanning ? "Scanning…" : s.watcherHealth.rawValue
            )
            kpiCard(
                title: "Scans",
                value: "\(c.fullScansCompleted) / \(c.incrementalScansCompleted)",
                detail: c.lastFullScanDurationSec.map { String(format: "Full %.1fs · %@ files", $0, c.lastFullScanFiles.formatted()) }
                    ?? "Pending initial scan"
            )
            kpiCard(
                title: "FSEvents",
                value: "\(c.fsEventBatchesReceived) batches",
                detail: "\(c.fsEventsRawTotal.formatted()) raw · \(c.fsEventsCoalescedTargets) targets"
            )
            kpiCard(
                title: "SQLite I/O",
                value: ByteFormatting.decimalString(c.sqliteBytesWritten),
                detail: "\(c.sqliteWrites) writes · DB \(ByteFormatting.decimalString(s.databaseFileBytes + s.databaseWALBytes))"
            )
        }
    }

    private func kpiCard(title: String, value: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).captionStyle(t.muted)
            Text(value).font(.system(size: 14, weight: .semibold)).lineLimit(1)
            Text(detail).font(.system(size: 10)).foregroundStyle(t.sub).lineLimit(1).truncationMode(.tail)
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .panel(t.surface, border: t.line)
    }

    private func countersStrip(_ s: DiagnosticsSnapshot) -> some View {
        let c = s.counters
        return HStack(spacing: 12) {
            Text("Nodes: \(s.trackedNodesCount.formatted())")
            Text("·")
            Text("Tracked files: \(s.trackedLargeFilesCount)")
            Text("·")
            Text("Polls: \(c.volumeQuickPolls) quick / \(c.volumeFullSubprocessPolls) subprocess")
            Text("·")
            Text("Probes: \(c.fileProbeCalls) stat / \(c.processAttributionCalls) libproc")
            Spacer()
            Toggle("os.log debug", isOn: Binding(
                get: { verboseLogging },
                set: { newValue in
                    verboseLogging = newValue
                    Task {
                        await model.source.setDiagnosticsLogging(newValue)
                        await refresh()
                    }
                }
            ))
            .toggleStyle(.switch).controlSize(.mini)
            .help("Emit debug entries to Console.app (subsystem com.diskpulse.app)")
        }
        .font(.system(size: 11)).foregroundStyle(t.sub)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .panel(t.chrome, border: t.line)
    }

    private func filterBar(_ s: DiagnosticsSnapshot) -> some View {
        HStack(spacing: 6) {
            categoryPill("All (\(s.recentEvents.count))", active: selectedCategory == nil) {
                selectedCategory = nil
            }
            ForEach(DiagnosticCategory.allCases, id: \.self) { category in
                let count = s.recentEvents.filter { $0.category == category }.count
                if count > 0 || selectedCategory == category {
                    categoryPill("\(category.rawValue) (\(count))", active: selectedCategory == category) {
                        selectedCategory = category
                    }
                }
            }
            Spacer()
            if let lastTarget = s.counters.lastIncrementalTarget {
                let display = redactPaths ? DiagnosticsRecorder.redactPath(lastTarget) : lastTarget
                Text("Last incr: \(display)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(t.muted)
                    .lineLimit(1).truncationMode(.middle)
                    .frame(maxWidth: 210, alignment: .trailing)
            }
        }
    }

    private func categoryPill(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? t.ink : t.sub)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(active ? t.selected : t.surface, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(active ? t.accent.opacity(0.45) : t.line, lineWidth: 0.7))
        }.buttonStyle(.plain)
    }

    private func eventList(_ s: DiagnosticsSnapshot) -> some View {
        let filtered = selectedCategory == nil
            ? s.recentEvents
            : s.recentEvents.filter { $0.category == selectedCategory }
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 5) {
                if filtered.isEmpty {
                    Text("No recorded diagnostic events yet.")
                        .font(.system(size: 12)).foregroundStyle(t.muted)
                        .frame(maxWidth: .infinity, alignment: .center).padding(.vertical, 28)
                } else {
                    ForEach(filtered) { event in
                        eventRow(event)
                    }
                }
            }.padding(10)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .panel(t.surface, border: t.line)
    }

    private func eventRow(_ event: DiagnosticEvent) -> some View {
        let summary = redactPaths ? DiagnosticsRecorder.redactPath(event.summary) : event.summary
        let detail = event.detail.map { redactPaths ? DiagnosticsRecorder.redactPath($0) : $0 }
        return HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(event.timestamp.formatted(date: .omitted, time: .standard))
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(t.muted)
                .frame(width: 60, alignment: .leading)
            Text(event.category.rawValue)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(color(for: event.category))
                .frame(width: 56, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(summary).font(.system(size: 11, weight: .medium)).lineLimit(1)
                if let detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(t.sub)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
            Spacer(minLength: 8)
            if let ms = event.durationMs {
                Text(ms >= 1000 ? String(format: "%.2fs", ms / 1000) : String(format: "%.1fms", ms))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(ms >= 2000 ? t.warning : t.sub)
            }
        }
        .padding(.vertical, 3)
        .overlay(alignment: .bottom) { t.line.frame(height: 0.5).opacity(0.6) }
    }

    private func color(for category: DiagnosticCategory) -> Color {
        switch category {
        case .error: return t.warning
        case .scan: return t.accent
        case .fsEvent: return t.good
        case .persistence: return t.sub
        case .volume: return t.sub
        case .attribution: return t.accent
        case .alert: return t.warning
        }
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Toggle("Redact personal paths", isOn: $redactPaths)
                .toggleStyle(.checkbox).controlSize(.small)
                .font(.system(size: 11))
            Spacer()
            Button("Reset") {
                Task {
                    await model.source.resetDiagnostics()
                    await refresh()
                }
            }.buttonStyle(GlassButton())
            Button(copiedNotice ? "Copied" : "Copy Summary") {
                guard let snapshot else { return }
                let text = DiagnosticsRecorder.formatSummary(snapshot, redactPersonalPaths: redactPaths)
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copiedNotice = true
                Task {
                    try? await Task.sleep(for: .seconds(1.5))
                    copiedNotice = false
                }
            }.buttonStyle(GlassButton()).disabled(snapshot == nil)
            Button("Export JSON…") { exportJSON() }
                .buttonStyle(GlassButton()).disabled(snapshot == nil)
            Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
        }
    }

    private func refresh() async {
        if let latest = await model.source.fetchDiagnostics() {
            snapshot = latest
            verboseLogging = latest.verboseLoggingEnabled
        }
    }

    private func exportJSON() {
        let panel = NSSavePanel()
        panel.title = "Export diagnostic bundle"
        panel.nameFieldStringValue = "DiskPulse-diagnostics.json"
        panel.allowedContentTypes = [.json]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { try await model.source.exportDiagnostics(redactPersonalPaths: redactPaths, to: url) }
                catch { exportError = error.localizedDescription }
            }
        }
    }
}
