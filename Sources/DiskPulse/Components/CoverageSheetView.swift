import SwiftUI
import DiskPulseCore

extension CoverageReport {
    var overlapLabel: String? {
        guard unattributedBytes < 0 else { return nil }
        return "APFS shared-block overlap (-\(ByteFormatting.decimalString(abs(unattributedBytes))))"
    }

    var overlapExplanation: String {
        "APFS clones and hard links can share blocks. Adding file allocations can exceed physical container usage."
    }

    var scanDescription: String {
        "Metadata-only scan · no file contents read"
    }
}

struct CoverageSheetView: View {
    @Bindable var model: AppViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tahoe) private var t

    private var report: CoverageReport { model.source.coverage }

    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Text("Scan coverage").font(.title2.bold())
                Spacer()
                Text(String(format: "%.1f%% attributed", report.attributedFraction * 100)).badge(t.accent)
            }
            HStack {
                Label("Full Disk Access", systemImage: "lock.shield")
                Text(report.hasFullDiskAccess ? "Granted" : "Limited").badge(report.hasFullDiskAccess ? t.good : t.sub)
                Spacer()
                Button("Open System Settings") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
                        NSWorkspace.shared.open(url)
                    }
                }.buttonStyle(GlassButton())
            }
            Text("Permission-limited paths (\(report.permissionLimitedPaths.count))").captionStyle(t.muted)
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if report.permissionLimitedPaths.isEmpty { Text("No restricted paths reported") }
                    ForEach(report.permissionLimitedPaths, id: \.self) { entry in
                        Text(entry.path).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(height: 105).padding(12).panel(t.surface, border: t.line)
            VStack(spacing: 10) {
                if let overlap = report.overlapLabel {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(overlap).fontWeight(.medium)
                        Text(report.overlapExplanation).font(.caption).foregroundStyle(t.sub)
                            .fixedSize(horizontal: false, vertical: true)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    LabeledContent("Data volume difference", value: ByteFormatting.decimalString(report.unattributedBytes))
                }
                LabeledContent("APFS snapshots", value: report.localSnapshotCount.formatted())
                VStack(alignment: .leading, spacing: 3) {
                    LabeledContent("Cloud placeholders", value: report.datalessPlaceholderCount.formatted())
                    Text(report.scanDescription).font(.caption).foregroundStyle(t.sub)
                }
                LabeledContent("Hard-link deduplication", value: ByteFormatting.decimalString(report.hardLinkSavedBytes) + " saved")
                if let date = report.lastReconciledAt {
                    LabeledContent("Last reconciled", value: date.formatted(date: .abbreviated, time: .shortened))
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Toggle("Developer diagnostics", isOn: $model.diagnosticsEnabled)
                        .toggleStyle(.switch).controlSize(.small)
                    Spacer()
                    if model.diagnosticsEnabled {
                        Button("Open Diagnostics…") {
                            dismiss()
                            model.showingDiagnostics = true
                        }.buttonStyle(GlassButton())
                    }
                }
                Text("Off by default · inspects live memory, CPU, scan timings, FSEvents & SQLite I/O (⌘⌥D)")
                    .font(.caption).foregroundStyle(t.sub)
            }
            HStack { Spacer(); Button("Done") { dismiss() }.keyboardShortcut(.defaultAction) }
        }.padding(22).frame(width: 480).monospacedDigit().foregroundStyle(t.ink).background(t.base)
    }
}
