import SwiftUI
import DiskPulseCore
import DiskPulseBlood
import Darwin

@main
struct DiskPulseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    static func isQuitShortcut(_ characters: String?, modifiers: NSEvent.ModifierFlags) -> Bool {
        characters?.lowercased() == "q" &&
            modifiers.intersection([.command, .option, .control, .shift]) == .command
    }

    init() {
        let arguments = CommandLine.arguments
        if arguments.contains("--engine-info") {
            let useSwift = arguments.contains("--engine=swift")
            let info = useSwift ? "engine=swift\n" : "engine=blood version=\(BloodRuntime.coreVersion)\n"
            FileHandle.standardOutput.write(Data(info.utf8))
            Darwin.exit(0)
        }
        if let index = arguments.firstIndex(of: "--bench-cabi") {
            guard arguments.indices.contains(index + 1) else { Darwin.exit(64) }
            let root = arguments[index + 1]
            NSApplication.shared.setActivationPolicy(.prohibited)
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    try await LiveFlowVerifier.benchCABI(rootPath: root)
                    Darwin.exit(0)
                } catch {
                    FileHandle.standardError.write(Data("C-ABI bench failed: \(error)\n".utf8))
                    Darwin.exit(1)
                }
            }
            sem.wait()
        }
        if let index = arguments.firstIndex(of: "--verify-live-flows") {
            guard arguments.indices.contains(index + 1) else { Darwin.exit(64) }
            let root = arguments[index + 1]
            let useSwift = arguments.contains("--engine=swift")
            NSApplication.shared.setActivationPolicy(.prohibited)
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                do {
                    try await LiveFlowVerifier.run(rootPath: root, useSwift: useSwift)
                    Darwin.exit(0)
                } catch {
                    FileHandle.standardError.write(Data("E2E flow verification failed: \(error)\n".utf8))
                    Darwin.exit(1)
                }
            }
            sem.wait()
        }
        if let index = arguments.firstIndex(of: "--render-screenshots") {
            guard arguments.indices.contains(index + 1) else { Darwin.exit(64) }
            NSApplication.shared.setActivationPolicy(.prohibited)
            do {
                try Screenshots.render(to: URL(fileURLWithPath: arguments[index + 1], isDirectory: true))
                Darwin.exit(0)
            } catch {
                FileHandle.standardError.write(Data("Screenshot rendering failed: \(error)\n".utf8))
                Darwin.exit(1)
            }
        }
    }

    var body: some Scene {
        let model = delegate.model
        Window("DiskPulse", id: "dashboard") {
            DashboardView(model: model)
                .frame(minWidth: 880, minHeight: 620)
                .preferredColorScheme(model.appearance.scheme)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 940, height: 720)
        .commands {
            SettingsCommands(model: model)
        }

        Window("DiskPulse Settings", id: "settings") {
            SettingsView(model: model)
                .preferredColorScheme(model.appearance.scheme)
        }
        .windowResizability(.contentSize)
        .defaultSize(width: 540, height: 470)

        MenuBarExtra {
            MenuBarPopoverView(model: model).preferredColorScheme(model.appearance.scheme)
        } label: {
            MenuBarLabel(model: model)
        }.menuBarExtraStyle(.window)
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
    lazy var model: AppViewModel = {
        if CommandLine.arguments.contains("--demo") { return AppViewModel(source: DemoDataSource()) }
        if CommandLine.arguments.contains("--engine=swift") { return AppViewModel(source: LiveDataSource()) }
        let coordinator = DiskPulseCoordinator(
            scanner: BloodFileScanner(),
            ruleEngine: BloodRuleEngine()
        )
        return AppViewModel(source: LiveDataSource(coordinator: coordinator))
    }()

    private var quitMonitor: Any?

    // Dock sends a Quit Apple event. AppKit otherwise rejects it before consulting
    // applicationShouldTerminate while a document-modal sheet is open.
    @objc private func handleQuit(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        model.requestQuit()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleQuit(_:reply:)),
            forEventClass: AEEventClass(kCoreEventClass), andEventID: AEEventID(kAEQuitApplication))
        quitMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.model.cleanup != nil,
                  DiskPulseApp.isQuitShortcut(event.charactersIgnoringModifiers, modifiers: event.modifierFlags) else { return event }
            self.model.requestQuit()
            return nil
        }
        model.applyDockPolicy()
        if !model.openDashboardOnLaunch && !CommandLine.arguments.contains("--demo") {
            DispatchQueue.main.async {
                for window in NSApp.windows where window.title == "DiskPulse" {
                    window.orderOut(nil)
                }
            }
        }
        (model.source as? LiveDataSource)?.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let live = model.source as? LiveDataSource else { return .terminateNow }
        // Stop accepting cleanup work before yielding to queued button actions.
        model.beginTermination()
        Task {
            await model.cleanup?.waitForCompletion()
            await live.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

private struct SettingsCommands: Commands {
    let model: AppViewModel
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .appTermination) {
            Button("Quit DiskPulse") { model.requestQuit() }.keyboardShortcut("q")
        }
        CommandGroup(replacing: .appSettings) {
            Button("Settings…") {
                openWindow(id: "settings")
                NSApp.activate(ignoringOtherApps: true)
            }.keyboardShortcut(",", modifiers: .command)
        }
        CommandMenu("Diagnostics") {
            Button(model.diagnosticsEnabled ? "Disable Developer Diagnostics" : "Enable Developer Diagnostics") {
                model.toggleDiagnostics()
            }.keyboardShortcut("d", modifiers: [.command, .option])
            Button("Show Diagnostics…") {
                model.diagnosticsEnabled = true
                model.showingDiagnostics = true
                openWindow(id: "dashboard")
                NSApp.activate(ignoringOtherApps: true)
            }.keyboardShortcut("d", modifiers: [.command, .shift])
        }
    }
}

@MainActor private enum Screenshots {
    static func render(to directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppViewModel(source: DemoDataSource())
        func save(_ name: String, _ tab: DashboardTab, _ mode: ExploreVisualMode = .list,
                  scheme: ColorScheme = .dark) throws {
            model.tab = tab
            model.mode = mode
            model.appearance = scheme == .light ? .light : .dark
            try write(DashboardView(model: model), size: CGSize(width: 940, height: tab == .explore ? 720 : 680),
                      scheme: scheme, url: directory.appendingPathComponent(name + ".png"))
        }
        try save("01-what-changed-dark", .changed)
        try save("02-what-changed-light", .changed, scheme: .light)
        try save("03-explore-list-dark", .explore)
        try save("04-explore-map-dark", .explore, .map)
        try save("05-explore-tree-dark", .explore, .tree)
        try save("06-trends-dark", .trends)
        try save("07-alerts-dark", .alerts)
        let cleanup = CleanupSession(store: CleanupDemo())
        if let first = cleanup.inventory.files.first { cleanup.toggle(first.id) }
        for scheme in [ColorScheme.dark, .light] {
            let name = scheme == .dark ? "09-cleanup-dark.png" : "10-cleanup-light.png"
            try write(CleanupView(session: cleanup), size: CGSize(width: 768, height: 542),
                      scheme: scheme, url: directory.appendingPathComponent(name))
        }
        try write(CleanupView(session: .demoConfirmation()), size: CGSize(width: 768, height: 542),
                  scheme: .dark, url: directory.appendingPathComponent("11-cleanup-confirmation.png"))
        try write(MenuBarPopoverView(model: model), size: CGSize(width: 356, height: 430), scheme: .dark,
                  url: directory.appendingPathComponent("08-menubar-popover-dark.png"))
        model.dimension = .items
        model.query = "Downloads"
        try save("12-explore-cleanup", .explore)
    }

    private static func write(_ view: some View, size: CGSize, scheme: ColorScheme, url: URL) throws {
        let content = view.frame(width: size.width, height: size.height)
            .environment(\.colorScheme, scheme).environment(\.displayScale, 2)
        // AppKit-backed controls and scroll views need a hosting view for offscreen drawing.
        let bounds = CGRect(origin: .zero, size: size)
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: bounds, styleMask: .borderless, backing: .buffered, defer: false)
        window.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
        window.contentView = host
        host.frame = bounds
        host.layoutSubtreeIfNeeded()
        host.displayIfNeeded()
        guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width) * 2,
            pixelsHigh: Int(size.height) * 2, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else {
            throw CocoaError(.fileWriteUnknown)
        }
        bitmap.size = size
        host.cacheDisplay(in: bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url, options: .atomic)
    }
}
