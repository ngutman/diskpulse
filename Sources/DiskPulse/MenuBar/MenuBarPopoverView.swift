import AppKit
import SwiftUI
import DiskPulseCore

struct MenuBarLabel: View {
    let model: AppViewModel

    private var freeBytes: Int64 {
        let snap = model.source.snapshot
        let raw = model.menuBarIncludePurgeable
            ? max(snap.strictFreeBytes, snap.availableImportantBytes)
            : snap.strictFreeBytes
        let ceiling = max(0, snap.capacityCeilingBytes)
        return max(0, min(ceiling, raw))
    }

    private var usedFraction: Double {
        let snap = model.source.snapshot
        guard snap.capacityCeilingBytes > 0 else { return 0 }
        let used = max(0, snap.capacityCeilingBytes - freeBytes)
        return min(1, max(0, Double(used) / Double(snap.capacityCeilingBytes)))
    }

    private var growthBytes: Int64 { max(0, model.net) }

    private var iconState: SectorPieIcon.State {
        let snap = model.source.snapshot
        let lowAlert = model.source.alertRules.contains { $0.kind == .lowFreeSpace && model.activeEvent(for: $0) != nil }
        if lowAlert || (model.hasSnapshot && snap.capacityCeilingBytes > 0 && Double(freeBytes) / Double(snap.capacityCeilingBytes) < 0.10) {
            return .lowSpace
        }
        let safeGB = model.menuBarSurgeThresholdGB.isFinite ? min(100.0, max(0.5, model.menuBarSurgeThresholdGB)) : 1.0
        let surgeThresholdBytes = Int64((safeGB * 1_000_000_000).rounded())
        if growthBytes >= surgeThresholdBytes { return .surging }
        return .calm
    }

    var body: some View {
        let growthFraction = model.source.snapshot.capacityCeilingBytes > 0
            ? Double(growthBytes) / Double(model.source.snapshot.capacityCeilingBytes) : 0
        let icon = SectorPieIcon.image(
            usedFraction: model.hasSnapshot ? usedFraction : 0.25,
            growthFraction: iconState == .surging ? growthFraction : 0,
            state: iconState
        )
        let freeGB = Double(freeBytes) / 1e9
        let growthGB = Double(growthBytes) / 1e9
        let freeText = model.hasSnapshot ? String(format: "%.0fG", freeGB) : "…"

        HStack(spacing: 4) {
            Image(nsImage: icon)
            switch model.menuBarReadout {
            case .iconOnly:
                EmptyView()
            case .compact:
                if iconState == .surging {
                    Text(String(format: "%@ +%.1f", freeText, growthGB))
                } else {
                    Text(freeText)
                }
            case .stacked:
                let sub = iconState == .surging
                    ? String(format: "+%.1fG", growthGB)
                    : (iconState == .lowSpace ? "LOW" : "FREE")
                Image(nsImage: SectorPieIcon.stackedTextImage(top: freeText, bottom: sub, state: iconState))
            }
        }
        .monospacedDigit()
    }
}

@MainActor
enum SectorPieIcon {
    enum State { case calm, surging, lowSpace }

    /// Draws the 16×16pt Minimalist Sector Pie at native Retina resolution.
    /// Calm mode uses `isTemplate = true` so macOS tints it natively for Dark & Light menu bars.
    static func image(usedFraction: Double, growthFraction: Double, state: State) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let img = NSImage(size: size, flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            let center = CGPoint(x: 8, y: 8)
            let outerR: CGFloat = 6.1
            let pieR: CGFloat = 4.65
            let safeUsed = usedFraction.isFinite ? usedFraction : 0
            let safeGrowth = growthFraction.isFinite ? growthFraction : 0
            let used = CGFloat(min(1, max(0.02, safeUsed)))

            let ringColor: NSColor
            let fillColor: NSColor
            let growthColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1)

            switch state {
            case .calm:
                ringColor = NSColor.black.withAlphaComponent(0.78)
                fillColor = NSColor.black.withAlphaComponent(0.92)
            case .surging:
                ringColor = growthColor
                fillColor = NSColor.labelColor.withAlphaComponent(0.88)
            case .lowSpace:
                let red = NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
                ringColor = red
                fillColor = red
            }

            // Crisp outer ring
            ctx.setStrokeColor(ringColor.cgColor)
            ctx.setLineWidth(1.3)
            ctx.addArc(center: center, radius: outerR, startAngle: 0, endAngle: .pi * 2, clockwise: false)
            ctx.strokePath()

            // Pie wedge sweeping clockwise from 12 o'clock (π/2 in non-flipped CG coords)
            let startAngle = CGFloat.pi / 2
            let totalSweep = used * .pi * 2
            let growthSweep: CGFloat = state == .surging
                ? min(totalSweep * 0.45, max(0.28, CGFloat(min(1, max(0, safeGrowth))) * .pi * 2))
                : 0
            let steadyEnd = startAngle - (totalSweep - growthSweep)

            if totalSweep - growthSweep > 0.01 {
                ctx.setFillColor(fillColor.cgColor)
                ctx.move(to: center)
                ctx.addArc(center: center, radius: pieR, startAngle: startAngle, endAngle: steadyEnd, clockwise: true)
                ctx.closePath()
                ctx.fillPath()
            }

            if growthSweep > 0.01 {
                let growthEnd = startAngle - totalSweep
                ctx.setFillColor(growthColor.cgColor)
                ctx.move(to: center)
                ctx.addArc(center: center, radius: pieR, startAngle: steadyEnd, endAngle: growthEnd, clockwise: true)
                ctx.closePath()
                ctx.fillPath()
            }
            return true
        }
        img.isTemplate = (state == .calm)
        return img
    }

    /// Renders crisp 2-line tabular menu-bar text (9pt top + 8pt bottom) aligned cleanly with the 16pt pie.
    static func stackedTextImage(top: String, bottom: String, state: State) -> NSImage {
        let topAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 9.2, weight: .semibold),
            .foregroundColor: state == .calm ? NSColor.black : NSColor.labelColor
        ]
        let subColor: NSColor
        switch state {
        case .calm: subColor = NSColor.black.withAlphaComponent(0.65)
        case .surging: subColor = NSColor(calibratedRed: 0.96, green: 0.62, blue: 0.04, alpha: 1)
        case .lowSpace: subColor = NSColor(calibratedRed: 0.94, green: 0.27, blue: 0.27, alpha: 1)
        }
        let botAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 7.8, weight: state == .calm ? .medium : .bold),
            .foregroundColor: subColor
        ]
        let topSize = (top as NSString).size(withAttributes: topAttrs)
        let botSize = (bottom as NSString).size(withAttributes: botAttrs)
        let width = max(1, ceil(max(topSize.width, botSize.width)))
        let img = NSImage(size: NSSize(width: width, height: 18), flipped: false) { _ in
            (top as NSString).draw(at: NSPoint(x: width - topSize.width, y: 8), withAttributes: topAttrs)
            (bottom as NSString).draw(at: NSPoint(x: width - botSize.width, y: 0), withAttributes: botAttrs)
            return true
        }
        img.isTemplate = (state == .calm)
        return img
    }
}

struct MenuBarPopoverView: View {
    @Bindable var model: AppViewModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.tahoe) private var t

    var body: some View {
        let disk = model.source.snapshot
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(model.hasSnapshot ? ByteFormatting.decimalString(disk.strictFreeBytes) + " free" : "Checking storage…")
                        .font(.system(size: 19, weight: .semibold))
                    Spacer()
                    DeltaBadge(bytes: model.net, windowLabel: model.window.rawValue)
                }
                Text("\(ByteFormatting.decimalString(disk.capacityInUseBytes)) of \(ByteFormatting.decimalString(disk.capacityCeilingBytes)) · +\(ByteFormatting.decimalString(disk.purgeableBytes)) purgeable")
                    .foregroundStyle(t.sub).font(.system(size: 12)).opacity(model.hasSnapshot ? 1 : 0)
                CapacityBarView(model: model, compact: true) { show(.explore) }
            }.padding(15)
            t.line.frame(height: 0.7)
            HStack {
                if model.windowLabel == model.window.rawValue {
                    Text("Top movers").captionStyle(t.muted)
                } else {
                    Text(model.windowLabel).font(.system(size: 11)).foregroundStyle(t.sub)
                }
                Spacer()
                Choices(options: TimeWindow.toolbarWindows,
                        selection: $model.window, pills: true) { $0.rawValue }
            }.padding(.horizontal, 15).frame(height: 38)
            let movers = model.topMovers
            if movers.isEmpty {
                Text("No changes yet").foregroundStyle(t.sub).padding()
            }
            ForEach(movers.prefix(5)) { entry in
                Button {
                    model.selectedMover = entry.id
                    show(.changed)
                } label: {
                    HStack(spacing: 9) {
                        Capsule().fill(t.category(entry.item.purpose)).frame(width: 5, height: 23)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.item.name).font(.system(size: 12.5, weight: .semibold))
                            Text(entry.isAbsentFromLatestScan
                                 ? "Not in latest scan"
                                 : ByteFormatting.decimalString(entry.item.allocatedBytes) + " · " + entry.item.software)
                                .font(.system(size: 11)).foregroundStyle(t.sub)
                        }.lineLimit(1)
                        Spacer()
                        DeltaBadge(bytes: entry.deltaBytes)
                    }.padding(.horizontal, 15).frame(height: 42).contentShape(Rectangle())
                }.buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                HealthDot(model: model)
                Text(model.status).lineLimit(1)
                if !model.source.isScanning { Text("·  \(model.source.monitoringMode.rawValue)") }
                Spacer()
                Text(String(format: "%.1f%% CPU", model.source.estimatedCPUPercent))
            }.font(.system(size: 11)).foregroundStyle(t.sub).padding(.horizontal, 15).frame(height: 31)
            t.line.frame(height: 0.7)
            HStack(spacing: 8) {
                Button("Explore Snapshot") { model.resetExplore(); show(.explore) }.buttonStyle(GlassButton())
                Menu {
                    Picker("Menu Bar Style", selection: $model.menuBarReadout) {
                        ForEach(MenuBarReadout.allCases, id: \.self) { style in
                            Text(style.rawValue).tag(style)
                        }
                    }
                    Divider()
                    Toggle("Include Purgeable (Match Finder)", isOn: $model.menuBarIncludePurgeable)
                    Toggle("Show in Dock", isOn: $model.showInDock)
                    Divider()
                    Button("Settings…") {
                        openWindow(id: "settings")
                        NSApp.activate(ignoringOtherApps: true)
                    }
                    Button("Quit DiskPulse") { model.requestQuit() }
                } label: {
                    Image(systemName: "slider.horizontal.3").font(.system(size: 12))
                }
                .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                .help("Menu bar readout options")
                Spacer()
                Button("What Changed ↗") { show(.changed) }.buttonStyle(GlassButton(primary: true))
            }.padding(.horizontal, 15).frame(height: 53).background(t.chrome)
        }
        .frame(width: 356, height: 430).monospacedDigit().foregroundStyle(t.ink).background(t.base)
    }

    private func show(_ tab: DashboardTab) {
        model.tab = tab
        openWindow(id: "dashboard")
        NSApp.activate(ignoringOtherApps: true)
    }
}
