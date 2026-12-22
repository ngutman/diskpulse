import AppKit
import DiskPulseCore
import ServiceManagement
import SwiftUI

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General"
    case menuBar = "Menu Bar"
    case monitoring = "Monitoring"
    case privacy = "Privacy"

    var id: String { rawValue }
    var icon: String {
        switch self {
        case .general: "gearshape"
        case .menuBar: "menubar.rectangle"
        case .monitoring: "gauge.with.dots.needle.33percent"
        case .privacy: "lock.shield"
        }
    }
}

struct SettingsView: View {
    @Bindable var model: AppViewModel
    @Environment(\.tahoe) private var t
    @Environment(\.openWindow) private var openWindow
    @State private var tab: SettingsTab
    @State private var launchAtLogin = false
    @State private var loginError: String?
    @State private var newExcludedPath = ""
    @State private var excludedPathError: String?
    @State private var dbSizeText = "—"
    @State private var baselineResetNotice = false
    @State private var baselineResetTask: Task<Void, Never>?

    init(model: AppViewModel, initialTab: SettingsTab = .general) {
        self.model = model
        self._tab = State(initialValue: initialTab)
    }

    var body: some View {
        VStack(spacing: 0) {
            tabBar
            t.line.frame(height: 0.7)
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch tab {
                    case .general: generalTab
                    case .menuBar: menuBarTab
                    case .monitoring: monitoringTab
                    case .privacy: privacyTab
                    }
                }
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(width: 540, height: 470)
        .monospacedDigit()
        .foregroundStyle(t.ink)
        .background(t.base)
        .task {
            refreshLoginItemStatus()
            await refreshDatabaseSize()
        }
    }

    private var tabBar: some View {
        HStack(spacing: 6) {
            ForEach(SettingsTab.allCases) { item in
                let active = tab == item
                Button { tab = item } label: {
                    VStack(spacing: 4) {
                        Image(systemName: item.icon).font(.system(size: 16))
                        Text(item.rawValue).font(.system(size: 11, weight: active ? .semibold : .regular))
                    }
                    .foregroundStyle(active ? t.accent : t.sub)
                    .frame(width: 86, height: 48)
                    .background(active ? t.selected : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(active ? t.accent.opacity(0.35) : .clear, lineWidth: 0.7))
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity)
        .background(t.chrome)
    }

    // MARK: - General

    private var generalTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsSection("App Presence") {
                settingToggle(
                    "Show in Dock",
                    subtitle: "Off by default so DiskPulse lives quietly in the menu bar.",
                    isOn: $model.showInDock
                )
                t.line.frame(height: 0.6)
                settingToggle(
                    "Launch at Login",
                    subtitle: Bundle.main.bundleURL.pathExtension == "app"
                        ? "Start DiskPulse automatically when you sign in to macOS."
                        : "Available when running the bundled DiskPulse.app.",
                    isOn: Binding(
                        get: { launchAtLogin },
                        set: { setLaunchAtLogin($0) }
                    )
                )
                .disabled(Bundle.main.bundleURL.pathExtension != "app")
                if let loginError {
                    Text(loginError).font(.caption).foregroundStyle(t.warning)
                }
                t.line.frame(height: 0.6)
                settingToggle(
                    "Open Dashboard on Launch",
                    subtitle: "Turn off to launch silently in the menu bar.",
                    isOn: $model.openDashboardOnLaunch
                )
            }

            settingsSection("Interface") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Appearance").font(.system(size: 12.5, weight: .medium))
                        Text("Matches macOS automatically or locks Dark / Light mode.").font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Picker("", selection: $model.appearance) {
                        ForEach(Appearance.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 195)
                }
                t.line.frame(height: 0.6)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Default Time Window").font(.system(size: 12.5, weight: .medium))
                        Text("Window selected on startup for What Changed & Menu Bar.").font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Picker("", selection: $model.defaultWindow) {
                        ForEach(TimeWindow.toolbarWindows, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 195)
                }
            }
        }
    }

    // MARK: - Menu Bar

    private var menuBarTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsSection("Live Preview") {
                HStack(spacing: 16) {
                    menuBarPreviewPill(label: "Calm", state: .calm, freeText: "175G", growthText: nil)
                    menuBarPreviewPill(label: "Surging", state: .surging, freeText: "175G", growthText: "+14.4")
                    menuBarPreviewPill(label: "Low Space", state: .lowSpace, freeText: "62G", growthText: nil)
                }.frame(maxWidth: .infinity)
            }

            settingsSection("Display") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Readout Style").font(.system(size: 12.5, weight: .medium))
                        Text("Minimalist Sector Pie alone or paired with live free space.").font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Picker("", selection: $model.menuBarReadout) {
                        ForEach(MenuBarReadout.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().frame(width: 155)
                }
                t.line.frame(height: 0.6)
                settingToggle(
                    "Include Purgeable Space (Match Finder)",
                    subtitle: "Off shows POSIX strict free space (CLI-accurate); on matches Finder & iStat Menus.",
                    isOn: $model.menuBarIncludePurgeable
                )
                t.line.frame(height: 0.6)
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Surge Highlight Threshold").font(.system(size: 12.5, weight: .medium))
                        Text("Highlight the Sector Pie in amber once growth exceeds this amount.").font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Picker("", selection: $model.menuBarSurgeThresholdGB) {
                        Text("1 GB").tag(1.0)
                        Text("2 GB").tag(2.0)
                        Text("5 GB").tag(5.0)
                    }.labelsHidden().pickerStyle(.segmented).frame(width: 175)
                }
            }
        }
    }

    private func menuBarPreviewPill(label: String, state: SectorPieIcon.State, freeText: String, growthText: String?) -> some View {
        let icon = SectorPieIcon.image(
            usedFraction: state == .lowSpace ? 0.93 : 0.82,
            growthFraction: state == .surging ? 0.14 : 0,
            state: state
        )
        return VStack(spacing: 5) {
            HStack(spacing: 4) {
                Image(nsImage: icon)
                switch model.menuBarReadout {
                case .iconOnly: EmptyView()
                case .compact:
                    Text(growthText.map { "\(freeText) \($0)" } ?? freeText).font(.system(size: 11.5, weight: .medium))
                case .stacked:
                    let sub = state == .surging ? "+14.4G" : (state == .lowSpace ? "LOW" : "FREE")
                    Image(nsImage: SectorPieIcon.stackedTextImage(top: freeText, bottom: sub, state: state))
                }
            }
            .padding(.horizontal, 10).frame(height: 26)
            .panel(t.chrome, border: t.line, radius: 6)
            Text(label).font(.caption2).foregroundStyle(t.muted)
        }
    }

    // MARK: - Monitoring

    private var monitoringTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsSection("Performance & Pacing") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Incremental Scan Pacing").font(.system(size: 12.5, weight: .medium))
                        Text("Coalesces live FSEvents batches to keep steady-state CPU near 0%.").font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Picker("", selection: $model.scanPacing) {
                        ForEach(ScanPacing.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }.labelsHidden().frame(width: 165)
                }
                t.line.frame(height: 0.6)
                settingToggle(
                    "Inspect Git Worktree Metadata (Opt-In)",
                    subtitle: "Reads .git/HEAD pointers to label branch names. Off stays strictly metadata-only.",
                    isOn: $model.enableGitInspection
                )
            }

            settingsSection("Excluded Folders") {
                HStack(spacing: 8) {
                    TextField("~/path/to/ignore or /Volumes/…", text: $newExcludedPath)
                        .textFieldStyle(.plain)
                        .font(.system(size: 11.5, design: .monospaced))
                        .padding(.horizontal, 8).frame(height: 28)
                        .panel(t.base, border: t.line, radius: 6)
                        .onChange(of: newExcludedPath) { _, _ in excludedPathError = nil }
                        .onSubmit { commitExcludedPath() }
                    Button("Add") { commitExcludedPath() }.buttonStyle(GlassButton())
                    Button("Choose…") { chooseExcludedFolder() }.buttonStyle(GlassButton())
                }
                if let excludedPathError {
                    Text(excludedPathError).font(.caption).foregroundStyle(t.warning)
                }
                if model.excludedPaths.isEmpty {
                    Text("No custom exclusions. Standard system pseudo-filesystems are already excluded.")
                        .font(.caption).foregroundStyle(t.muted)
                } else {
                    VStack(spacing: 4) {
                        ForEach(model.excludedPaths, id: \.self) { path in
                            HStack {
                                Text(path).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                                Spacer()
                                Button { model.removeExcludedPath(path) } label: {
                                    Image(systemName: "xmark.circle.fill").foregroundStyle(t.muted)
                                }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }

            settingsSection("Local History & Baseline") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("What Changed Baseline").font(.system(size: 12.5, weight: .medium))
                        Text("Local SQLite + WAL size: \(dbSizeText) · Resetting keeps 30-day volume trends.")
                            .font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Button(baselineResetNotice ? "Reset ✓" : "Reset Baseline") {
                        baselineResetTask?.cancel()
                        baselineResetTask = Task {
                            await model.source.resetBaseline()
                            await refreshDatabaseSize()
                            baselineResetNotice = true
                            try? await Task.sleep(for: .seconds(1.5))
                            guard !Task.isCancelled else { return }
                            baselineResetNotice = false
                        }
                    }.buttonStyle(GlassButton())
                }
            }
        }
    }

    // MARK: - Privacy & Diagnostics

    private var privacyTab: some View {
        VStack(alignment: .leading, spacing: 14) {
            settingsSection("Permissions & Privacy") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text("Full Disk Access").font(.system(size: 12.5, weight: .medium))
                            Text(model.source.coverage.hasFullDiskAccess ? "Granted" : "Limited")
                                .badge(model.source.coverage.hasFullDiskAccess ? t.good : t.sub)
                        }
                        Text("Optional · unlocks Mail, Messages, and Photos Library internals.").font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Button("Open System Settings") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                            NSWorkspace.shared.open(url)
                        }
                    }.buttonStyle(GlassButton())
                }
                t.line.frame(height: 0.6)
                settingToggle(
                    "Redact Personal Paths on Export",
                    subtitle: "Replaces home usernames and item names in Markdown & JSON exports by default.",
                    isOn: $model.redactExportsByDefault
                )
            }

            settingsSection("Developer Observability") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Developer Diagnostics (⌘⌥D)").font(.system(size: 12.5, weight: .medium))
                        Text("Off by default · in-memory flight recorder for CPU, memory, scans & SQLite I/O.")
                            .font(.caption).foregroundStyle(t.sub)
                    }
                    Spacer()
                    Toggle("", isOn: $model.diagnosticsEnabled).labelsHidden().toggleStyle(.switch).controlSize(.small)
                }
                if model.diagnosticsEnabled {
                    t.line.frame(height: 0.6)
                    HStack {
                        Text("Inspect live telemetry or export redacted JSON diagnostics.")
                            .font(.caption).foregroundStyle(t.sub)
                        Spacer()
                        Button("Open Diagnostics…") {
                            openWindow(id: "dashboard")
                            NSApp.activate(ignoringOtherApps: true)
                            model.showingDiagnostics = true
                        }.buttonStyle(GlassButton())
                    }
                }
            }
        }
    }

    // MARK: - Helpers

    private func settingsSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title).captionStyle(t.muted)
            VStack(alignment: .leading, spacing: 10) {
                content()
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .panel(t.surface, border: t.line)
        }
    }

    private func settingToggle(_ title: String, subtitle: String, isOn: Binding<Bool>) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 12.5, weight: .medium))
                Text(subtitle).font(.caption).foregroundStyle(t.sub).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle("", isOn: isOn).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }

    private func commitExcludedPath() {
        let trimmed = newExcludedPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if model.addExcludedPath(trimmed) {
            newExcludedPath = ""
            excludedPathError = nil
        } else {
            excludedPathError = "Enter a subfolder starting with / or ~/ (root and home cannot be excluded)."
        }
    }

    private func chooseExcludedFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.title = "Choose folder to exclude from scanning"
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            if model.addExcludedPath(url.path) {
                excludedPathError = nil
            } else {
                excludedPathError = "Root and home folders cannot be excluded; pick a subfolder instead."
            }
        }
    }

    private func refreshLoginItemStatus() {
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            launchAtLogin = false
            return
        }
        launchAtLogin = (SMAppService.mainApp.status == .enabled)
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard Bundle.main.bundleURL.pathExtension == "app" else { return }
        loginError = nil
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            launchAtLogin = (SMAppService.mainApp.status == .enabled)
        } catch {
            loginError = error.localizedDescription
            refreshLoginItemStatus()
        }
    }

    private func refreshDatabaseSize() async {
        if let snap = await model.source.fetchDiagnostics() {
            let total = snap.databaseFileBytes + snap.databaseWALBytes
            dbSizeText = total > 0 ? ByteFormatting.decimalString(total) : "In-memory"
        }
    }
}
