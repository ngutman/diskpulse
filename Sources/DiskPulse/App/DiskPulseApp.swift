import SwiftUI
import DiskPulseCore
import Darwin

@main
struct DiskPulseApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    init() {
        let arguments = CommandLine.arguments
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
            CommandMenu("Diagnostics") {
                Button(model.diagnosticsEnabled ? "Disable Developer Diagnostics" : "Enable Developer Diagnostics") {
                    model.toggleDiagnostics()
                }.keyboardShortcut("d", modifiers: [.command, .option])
                Button("Show Diagnostics…") {
                    model.diagnosticsEnabled = true
                    model.showingDiagnostics = true
                }.keyboardShortcut("d", modifiers: [.command, .shift])
            }
        }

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
        return AppViewModel(source: LiveDataSource())
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        (model.source as? LiveDataSource)?.start()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let live = model.source as? LiveDataSource else { return .terminateNow }
        // AppKit can exit immediately after willTerminate. Let the actor close its watcher first.
        Task {
            await live.stop()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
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
        try write(MenuBarPopoverView(model: model), size: CGSize(width: 356, height: 430), scheme: .dark,
                  url: directory.appendingPathComponent("08-menubar-popover-dark.png"))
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
