import SwiftUI
import DiskPulseCore
import UniformTypeIdentifiers

struct DashboardView: View {
    @Bindable var model: AppViewModel
    @Environment(\.tahoe) private var t
    @Environment(\.openWindow) private var openWindow
    @State private var exportError: String?

    var body: some View {
        VStack(spacing: 0) {
            header
            t.line.frame(height: 0.7)
            if let error = model.source.lastError { scanErrorBar(error) }
            if model.hasSnapshot {
                CapacityBarView(model: model)
            } else {
                ProgressView("Checking storage…").controlSize(.small).frame(height: 110)
            }
            t.line.frame(height: 0.7)
            Group {
                switch model.tab {
                case .changed: WhatChangedView(model: model)
                case .explore: ExploreView(model: model)
                case .trends: TrendsView(model: model)
                case .alerts: AlertsView(model: model)
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            t.line.frame(height: 0.7)
            footer
        }
        .monospacedDigit().foregroundStyle(t.ink).background(t.base)
        .sheet(item: $model.cleanup, onDismiss: model.cleanupDidDismiss) { CleanupView(session: $0) }
        .sheet(isPresented: $model.showingCoverage) { CoverageSheetView(model: model) }
        .sheet(isPresented: $model.showingDiagnostics) { DiagnosticsSheetView(model: model) }
        .alert("Export failed", isPresented: Binding(get: { exportError != nil }, set: { _ in exportError = nil })) {
            Button("OK") { exportError = nil }
        } message: { Text(exportError ?? "") }
    }

    private var header: some View {
        HStack(spacing: 13) {
            HStack(spacing: 8) {
                HealthDot(model: model)
                Text("DiskPulse").font(.system(size: 14, weight: .semibold))
            }
            TimelineView(.everyMinute) { time in
                let active = model.source.alertRules.contains { model.activeEvent(for: $0, now: time.date) != nil }
                Choices(options: DashboardTab.allCases, selection: $model.tab, dot: active ? .alerts : nil) { $0.rawValue }
            }.fixedSize()
            Spacer(minLength: 4)
            Button { model.openCleanup() } label: {
                let count = model.cleanupQueue.count
                let label = count == 0
                    ? "Clean up"
                    : "Clean up (\(count)) · \(ByteFormatting.decimalString(model.cleanupQueueBytes))"
                Label(label, systemImage: "sparkles")
                    .font(.system(size: 12, weight: count > 0 ? .semibold : .medium))
                    .lineLimit(1).fixedSize()
                    .foregroundStyle(count > 0 ? Color.white : t.accent)
                    .padding(.horizontal, 9).padding(.vertical, 6)
                    .panel(
                        count > 0 ? Color(red: 0.2, green: 0.435, blue: 0.827) : t.selected,
                        border: count > 0 ? Color.clear : t.accent.opacity(0.22)
                    )
            }.disabled(!model.addingToCleanup.isEmpty).help("Choose local files to remove…")
            Choices(options: TimeWindow.toolbarWindows, selection: $model.window, pills: true) { $0.rawValue }
            t.line.frame(width: 1, height: 16)
            Button { Task { await model.source.refreshNow() } } label: {
                Image(systemName: "arrow.clockwise").symbolEffect(.pulse, isActive: model.source.isScanning)
            }.disabled(model.source.isScanning).help("Refresh snapshot").keyboardShortcut("r")
            Button {
                switch model.appearance {
                case .system: model.appearance = .dark
                case .dark: model.appearance = .light
                case .light: model.appearance = .system
                }
            } label: {
                Image(systemName: model.appearance.icon)
            }.help("Appearance · \(model.appearance.rawValue) — click to cycle")
                .contextMenu {
                    ForEach(Appearance.allCases, id: \.self) { style in
                        Button(style.rawValue) { model.appearance = style }
                    }
                }
            Button {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            } label: {
                Image(systemName: "gearshape")
            }.help("Settings (⌘,)")
        }
        .buttonStyle(.plain).font(.system(size: 14)).padding(.horizontal, 18)
        .frame(height: 53).background(t.chrome)
    }

    private func scanErrorBar(_ error: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(t.warning)
            VStack(alignment: .leading, spacing: 2) {
                Text(error.isEmpty ? "Storage monitoring failed" : error)
                    .font(.system(size: 12, weight: .medium)).lineLimit(2).help(error)
                if let date = model.source.lastSuccessfulScanAt {
                    Text("Last successful scan \(date.formatted(date: .abbreviated, time: .shortened))")
                        .font(.system(size: 11)).foregroundStyle(t.sub)
                }
            }
            Spacer()
            Button("Retry Scan") { Task { await model.source.refreshNow() } }
                .buttonStyle(GlassButton()).disabled(model.source.isScanning)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .panel(t.warning.opacity(0.09), border: t.warning.opacity(0.28))
        .padding(.horizontal, 18).padding(.top, 10)
    }

    private var footer: some View {
        let source = model.source
        let report = source.coverage
        return HStack(spacing: 9) {
            Image(systemName: "lock.shield")
            Text(source.monitoringMode.rawValue)
            Text("·")
            if source.isScanning { ProgressView().controlSize(.mini) }
            Text(model.status).lineLimit(1).truncationMode(.tail)
            if !source.isScanning {
                Text(String(format: "·  %.1f%% CPU", source.estimatedCPUPercent))
            }
            Spacer()
            Button { model.showingCoverage = true } label: {
                HStack(spacing: 5) {
                    Text(String(format: "Coverage %.1f%%", report.attributedFraction * 100)).foregroundStyle(t.ink)
                    if let overlap = report.overlapLabel {
                        Text(overlap).foregroundStyle(t.warning)
                    } else {
                        Text("(\(ByteFormatting.decimalString(report.unattributedBytes)) unattributed)")
                    }
                    Image(systemName: "chevron.up").font(.system(size: 9))
                }
            }.buttonStyle(.plain).disabled(!model.hasSnapshot).opacity(model.hasSnapshot ? 1 : 0)
            .help((report.overlapLabel == nil ? "" : report.overlapExplanation + "\n") +
                  "\(report.scanDescription) · \(report.datalessPlaceholderCount.formatted()) cloud placeholders")
            Text("·  Local only")
            if model.diagnosticsEnabled {
                Text("·")
                Button { model.showingDiagnostics = true } label: {
                    Label("Diagnostics", systemImage: "waveform.path.ecg")
                        .foregroundStyle(t.accent)
                }.buttonStyle(.plain).help("Open developer diagnostics (⌘⌥D)")
            }
            Menu {
                Toggle("Redact personal paths", isOn: $model.redactExportsByDefault)
                Divider()
                Button("Markdown…") { export(.markdown) }
                Button("JSON…") { export(.json) }
            } label: { Label("Export", systemImage: "square.and.arrow.up") }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().help("Export report")
            .disabled(!model.hasSnapshot)
        }
        .font(.system(size: 11)).foregroundStyle(t.sub).padding(.horizontal, 17)
        .frame(height: 34).background(t.chrome)
    }

    private func export(_ format: ReportFormat) {
        let panel = NSSavePanel()
        panel.title = "Export storage report"
        panel.nameFieldStringValue = format == .json ? "DiskPulse.json" : "DiskPulse.md"
        panel.allowedContentTypes = [format == .json ? .json : UTType(filenameExtension: "md") ?? .plainText]
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            Task {
                do { try await model.source.exportReport(format: format.rawValue, redactPersonalPaths: model.redactExportsByDefault, to: url) }
                catch { exportError = error.localizedDescription }
            }
        }
    }
}

struct HealthDot: View {
    let model: AppViewModel
    @Environment(\.tahoe) private var t

    var body: some View {
        let color = model.source.lastError != nil ? t.warning : model.source.watcherHealth == .live ? t.good : t.muted
        Circle().fill(color).frame(width: 7, height: 7).padding(3)
            .background(color.opacity(0.13), in: Circle()).help(model.source.lastError ?? model.status)
    }
}

struct InspectorSplit<Content: View>: View {
    @ViewBuilder let content: () -> Content
    let inspector: ItemInspectorView?
    @Environment(\.tahoe) private var t

    var body: some View {
        GeometryReader { proxy in
            HStack(spacing: 0) {
                content().padding(14).frame(width: proxy.size.width * 0.57, height: proxy.size.height, alignment: .top)
                t.line.frame(width: 0.7)
                Group {
                    if let inspector { inspector }
                    else { Text("Select an item to inspect").foregroundStyle(t.sub) }
                }.frame(maxWidth: .infinity, maxHeight: .infinity).background(t.surface)
            }
        }
    }
}

struct PaneHeading: View {
    let title: String
    let columns: String
    @Environment(\.tahoe) private var t
    var body: some View {
        HStack {
            Text(title).lineLimit(1)
            Spacer()
            Text(columns).fixedSize()
        }.captionStyle(t.muted).padding(.horizontal, 9).frame(height: 22)
    }
}
