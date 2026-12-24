import SwiftUI
import DiskPulseCore

struct CleanupView: View {
    @Bindable var session: CleanupSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tahoe) private var t
    @State private var acknowledged = false
    private let size = ByteFormatting.decimalString
    private var trash: Bool { !session.pendingTrash.isEmpty }
    private var title: String {
        switch session.step {
        case .loading, .choose: "Space cleanup"
        case .checking: "Checking selected files"
        case .review: "Review cleanup"
        case .confirming: "Permanently delete \(count(session.ready))?"
        case .working: "Cleanup in progress"
        case .trash: "Files in Trash"
        case .finished: "Cleanup results"
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive").foregroundStyle(t.accent)
                Text(title).font(.system(size: 18, weight: .semibold))
                Spacer()
                if session.simulated { Text("Simulation · No files affected").badge(t.accent) }
                if session.canDismiss && session.step != .confirming {
                    Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
                        .buttonStyle(.plain).foregroundStyle(t.sub).accessibilityLabel("Close cleanup")
                }
            }.padding(18).background(t.chrome)
            Divider()
            Group {
                switch session.step {
                case .loading: ProgressView("Looking for local files…")
                case .choose: picker
                case .working, .checking:
                    VStack(spacing: 14) {
                        ProgressView(value: Double(session.progress), total: Double(max(1, session.total)))
                        if session.stopping {
                            Text("Stopping…")
                        } else if session.step == .checking {
                            Text("Checked \(session.progress) of \(session.total)")
                        } else if session.progress == session.total && session.operation?.permanent == true {
                            Text("Measuring free space…")
                        } else {
                            Text("Processed \(session.progress) of \(session.total)")
                        }
                    }.frame(width: 290)
                default: ScrollView { details.padding(20) }
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
            if session.step == .confirming {
                Toggle("I understand this can’t be undone", isOn: $acknowledged)
                    .toggleStyle(.checkbox)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.vertical, 12)
            }
            Divider()
            HStack(spacing: 10) { controls }
                .padding(.horizontal, 18).frame(height: 66).background(t.chrome)
        }
        .frame(width: 768, height: 542).monospacedDigit().foregroundStyle(t.ink).background(t.base)
        .interactiveDismissDisabled(!session.canDismiss || session.step == .confirming)
        .task { await session.load() }
        .onChange(of: session.step) { acknowledged = false }
    }

    private func count(_ files: [CleanupFile]) -> String {
        let noun = files.contains(where: \.isDirectory) ? "item" : "file"
        return "\(files.count) \(noun)\(files.count == 1 ? "" : "s")"
    }

    private var picker: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Categories").captionStyle(t.muted).padding(.bottom, 6)
                ForEach(session.visibleCategories, id: \.self) { category in
                    let files = session.groups[category] ?? []
                    let checked = session.counts[category] ?? 0
                    Button { session.category = category } label: {
                        HStack(spacing: 10) {
                            Image(systemName: category.symbol).font(.title3).foregroundStyle(.white)
                                .frame(width: 32, height: 32).background(category.color.gradient, in: RoundedRectangle(cornerRadius: 8))
                            VStack(alignment: .leading, spacing: 4) {
                                Text(category.rawValue).font(.system(size: 12, weight: .semibold))
                                Text(checked > 0 ? "\(checked) of \(files.count) selected" : count(files))
                                    .font(.caption).foregroundStyle(checked > 0 ? t.accent : t.sub)
                            }
                            Spacer(minLength: 2)
                            Text(size(CleanupFile.total(files))).font(.system(size: 12, weight: .medium))
                        }.padding(10).contentShape(Rectangle())
                            .panel(category == session.category ? t.selected : .clear,
                                   border: category == session.category ? t.accent.opacity(0.45) : .clear)
                    }.buttonStyle(.plain)
                }
                Spacer()
                guidance("Protected items", "Items outside ~/ or in protected locations show a caution warning before removal. Open files and mounted images are still checked.")
            }.padding(15).frame(width: 310)
            Divider()
            VStack(alignment: .leading, spacing: 12) {
                Text(session.category.rawValue).font(.headline)
                Text(session.category.isDiscoverable ? "~/" + session.category.root : "Selected from What Changed & Explore")
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(t.sub)
                let files = session.groups[session.category] ?? []
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(session.inventory.notices, id: \.self) { notice in
                            Label(notice, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(t.warning)
                        }
                        if files.isEmpty {
                            Text("No eligible files found here.").foregroundStyle(t.sub).padding(.vertical, 18)
                        }
                        ForEach(files) { file in
                            Toggle(isOn: Binding(get: { session.selection.contains(file.id) },
                                                 set: { _ in session.toggle(file.id) })) {
                                HStack {
                                    VStack(alignment: .leading, spacing: 4) {
                                        if let project = file.project {
                                            Text(project).font(.caption).foregroundStyle(t.accent).lineLimit(1)
                                        }
                                        HStack(spacing: 6) {
                                            Text(file.name).fontWeight(.medium).lineLimit(2).truncationMode(.middle)
                                            if let caution = file.caution {
                                                ForEach(caution.tags.prefix(2), id: \.self) { tag in
                                                    Text(tag).badge(t.warning).fixedSize()
                                                }
                                            } else if file.category == .selected {
                                                Text("Review carefully").badge(t.warning).fixedSize()
                                            }
                                        }
                                        if file.category == .selected {
                                            Text(file.path).font(.system(size: 10.5, design: .monospaced))
                                                .foregroundStyle(t.sub).lineLimit(2).truncationMode(.middle)
                                        }
                                        if let caution = file.caution {
                                            Text(caution.message)
                                                .font(.caption).foregroundStyle(t.warning)
                                                .fixedSize(horizontal: false, vertical: true)
                                        }
                                        Text("Modified \(file.modified.formatted(date: .abbreviated, time: .omitted))")
                                            .font(.caption).foregroundStyle(t.sub)
                                    }
                                    Spacer()
                                    Text(size(file.bytes)).fontWeight(.medium)
                                }.padding(.vertical, 5).help(file.path)
                            }.toggleStyle(.checkbox)
                            Divider()
                        }
                    }
                }
                guidance("Before you clean up", session.category.advice)
            }.padding(18).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).background(t.surface)
        }
    }

    private func guidance(_ heading: String, _ message: String, warning: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(heading, systemImage: warning ? "exclamationmark.triangle" : "shield")
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(warning ? Color.red : t.ink)
            Text(message).font(.system(size: 12)).foregroundStyle(t.sub).fixedSize(horizontal: false, vertical: true)
        }.padding(12).frame(maxWidth: .infinity, alignment: .leading).panel(t.base, border: t.line)
    }

    private func entry(_ file: CleanupFile, _ description: String) -> some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                if let caution = file.caution {
                    HStack(spacing: 5) {
                        ForEach(caution.tags.prefix(3), id: \.self) { tag in
                            Text(tag).badge(t.warning)
                        }
                    }
                }
                Text(file.path).font(.system(size: 12, design: .monospaced)).fixedSize(horizontal: false, vertical: true)
                if let caution = file.caution, session.issues[file.id] == nil {
                    Text(caution.message).font(.caption).foregroundStyle(t.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let path = session.trashPaths[file.id], path != "~/.Trash/" + file.name {
                    Text("Trash location · " + path).font(.caption).foregroundStyle(t.sub)
                }
                Text(description).font(.caption).foregroundStyle(session.issues[file.id] == nil ? t.sub : t.warning)
            }
            Spacer()
            Text(size(file.bytes)).fixedSize()
        }.padding(.vertical, 4)
    }

    private var details: some View {
        LazyVStack(alignment: .leading, spacing: 12) {
            switch session.step {
            case .review:
                if session.ready.isEmpty { Text("No files passed the check.").font(.headline) }
                else {
                    let cautionedCount = session.ready.filter { $0.caution != nil }.count
                    if cautionedCount > 0 {
                        guidance(
                            "\(cautionedCount) selected \(cautionedCount == 1 ? "item is" : "items are") protected or outside ~/",
                            "Deleting app-managed, system, folder, or Git internal items can break apps or repositories. Items outside ~/ or owned by root may be blocked by macOS permissions.",
                            warning: true
                        )
                    }
                    guidance("Delete permanently", "Skip Trash and remove these files now. This can’t be undone. You’ll confirm the exact files next.")
                    if let issue = session.trashIssue {
                        guidance("Move to Trash unavailable", issue, warning: true)
                        Button("Check again") { Task { await session.review() } }
                    } else {
                        guidance("Move to Trash", "You can put files back in this session. A duplicate name gets a unique suffix in Trash.")
                    }
                }
            case .confirming:
                guidance("This can’t be undone", trash ?
                    "Only these files from this cleanup will be permanently deleted from Trash. Original paths are shown below." :
                    "These files will be deleted immediately, bypassing Trash. Check every path before continuing.", warning: true)
            case .trash:
                guidance("No space freed by moving to Trash", "Use Put back now to restore these files to the paths below. After closing, you’ll need to move them out of Trash manually in Finder.")
                if session.ready.count < session.pendingTrash.count {
                    Button("Recheck all remaining files") { Task { await session.recheckTrash() } }
                }
            case .finished:
                if !session.pendingTrash.isEmpty {
                    guidance("Check remaining files in Trash", "Review \(count(session.pendingTrash)) again to restore or delete them. Original paths are shown below. After closing, restore files manually from Trash in Finder.")
                }
                if session.operation?.permanent == true {
                    if let change = session.change, let before = session.before, let after = session.after {
                        Text(change == 0 ? "No change in free space" : "\(size(abs(change))) \(change > 0 ? "more" : "less") free")
                            .font(.title2.bold()).foregroundStyle(t.delta(-change))
                        Text("\(size(before.free)) at \(before.timestamp.formatted(date: .omitted, time: .standard))  →  \(size(after.free)) at \(after.timestamp.formatted(date: .omitted, time: .standard))")
                    } else {
                        HStack {
                            Text("Free-space comparison unavailable")
                            if session.before != nil {
                                Button("Check again") { Task { await session.retryReading() } }.disabled(session.measuring)
                            }
                        }
                    }
                    Text("Net change across the APFS container. Snapshots, shared blocks and other writes can affect the result.")
                        .font(.caption).foregroundStyle(t.sub)
                }
            default: EmptyView()
            }
            if session.step != .confirming {
                ForEach(session.selected.filter { session.issues[$0.id] != nil }) { file in
                    entry(file, session.issues[file.id] ?? "")
                }
            }
            if session.step == .finished {
                ForEach(session.pendingTrash.filter { session.issues[$0.id] == nil }) { entry($0, "Moved to Trash · Review again") }
                if session.operation != .trash {
                    ForEach(session.succeeded) { entry($0, session.operation == .restore ? "Restored" : "Permanently deleted") }
                }
            } else {
                ForEach(session.ready) { entry($0, trash ? "In Trash" : "Ready to remove") }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var controls: some View {
        let files = session.step == .choose ? session.summaryFiles : session.step == .finished ?
            session.succeeded.filter { session.issues[$0.id] == nil } : session.ready
        if !session.busy {
            VStack(alignment: .leading, spacing: 3) {
                Text("\(count(files)) · \(size(CleanupFile.total(files)))").fontWeight(.semibold)
                Text(session.step == .finished ? "\(session.issues.count) skipped or failed" : session.step == .confirming ? "On disk" : "On-disk size · Space recovered may vary")
                    .foregroundStyle(t.sub).font(.caption)
            }
        }
        Spacer()
        switch session.step {
        case .loading: Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
        case .checking, .working: Button("Stop") { session.stop() }.disabled(session.stopping)
        case .choose:
            if !files.isEmpty { Button("Clear selection") { session.clear() }.buttonStyle(.plain) }
            Button("Review cleanup…") { Task { await session.review() } }
                .buttonStyle(GlassButton(primary: true)).disabled(files.isEmpty)
        case .review, .trash:
            if trash {
                Button("Put back") { Task { await session.execute(.restore) } }.buttonStyle(GlassButton())
                Button("Leave in Trash") { dismiss() }.buttonStyle(GlassButton())
            } else {
                Button("Back") { session.back() }.buttonStyle(GlassButton())
                Button("Move to Trash") { Task { await session.execute(.trash) } }
                    .buttonStyle(GlassButton(primary: session.trashIssue == nil))
                    .disabled(files.isEmpty || session.trashIssue != nil)
            }
            Button("Delete permanently…") { session.confirmDeletion() }
                .buttonStyle(GlassButton()).disabled(files.isEmpty)
        case .confirming:
            Button("Cancel") { session.back() }.keyboardShortcut(.cancelAction)
            Button("Delete \(count(files)) permanently", role: .destructive) {
                Task { await session.execute(trash ? .deleteFromTrash : .delete) }
            }.buttonStyle(.borderedProminent).tint(.red).disabled(!acknowledged)
        case .finished:
            if !session.pendingTrash.isEmpty {
                Button("Review remaining…") { Task { await session.recheckTrash() } }
                    .buttonStyle(GlassButton()).disabled(session.measuring)
            }
            Button("Done") { dismiss() }.buttonStyle(GlassButton(primary: true))
        }
    }
}

private extension CleanupCategory {
    var symbol: String {
        switch self {
        case .selected: "star.fill"
        case .installers: "externaldrive.badge.checkmark"
        case .packages: "shippingbox"
        case .logs: "hammer"
        }
    }
    var color: Color {
        switch self {
        case .selected: .blue
        case .installers: .teal
        case .packages: .indigo
        case .logs: .blue
        }
    }
    var advice: String {
        switch self {
        case .selected: "Items you picked directly. Verify no app or virtual machine needs these files before moving to Trash or deleting."
        case .installers: "Keep any installers you need offline. Confirm you have another copy before deleting one."
        case .packages: "Homebrew may need to download a bottle again. Existing cache links may stop working."
        case .logs: "Xcode may still list deleted reports in its history. Project sources, archives and signing assets stay in place."
        }
    }
}
