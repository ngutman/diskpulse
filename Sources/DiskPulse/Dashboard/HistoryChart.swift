import AppKit
import Charts
import DiskPulseCore
import SwiftUI

struct HistoryChart: View {
    let history: TrendHistory
    @Binding var visibleRange: ClosedRange<Date>?
    let periodLabel: String
    @Environment(\.tahoe) private var t
    private struct DragState {
        let origin: TrendViewport
        let startX: CGFloat
        var moved = false
        var brush: ClosedRange<Date>?
    }

    @State private var selectedID: String?
    @State private var hover: Date?
    @State private var hoveredID: String?
    @State private var drag: DragState?
    @State private var pinchOrigin: TrendViewport?

    private var viewport: TrendViewport? {
        history.fullDomain.map { TrendViewport(full: $0, visible: visibleRange) }
    }
    private var slice: TrendHistory.Slice {
        guard let viewport, viewport.isZoomed else {
            return TrendHistory.Slice(readings: history.readings, events: history.events, gaps: history.gaps)
        }
        return history.slice(for: viewport.visible)
    }

    private var events: [TrendEvent] { history.events }
    private var index: Int? {
        events.firstIndex { $0.contains(selectedID) } ?? events.indices.last
    }
    private var selected: TrendEvent? { index.map { events[$0] } }
    private var hovered: TrendEvent? {
        guard let hoveredID else { return nil }
        return events.first { $0.contains(hoveredID) }
    }
    private var spike: Color { t.category(.containersAndVMs) }

    private func color(_ event: TrendEvent) -> Color {
        event.recovery == nil ? t.delta(event.delta) : spike
    }

    var body: some View {
        let activeViewport = viewport
        let activeSlice = slice
        VStack(spacing: 9) {
            HStack(spacing: 14) {
                key("Increase", t.growth)
                key("Decrease", t.good)
                key("Temporary", spike)
                    .help("Usage returned within 20% of the original move in five minutes.")
                Text("≥ 2 GB in 5 min").foregroundStyle(t.muted)
                Spacer()
                readout(viewport: activeViewport)
            }
            .font(.system(size: 11.5)).foregroundStyle(t.sub)
            chart(viewport: activeViewport, slice: activeSlice).frame(height: 144)
            if let activeViewport, activeViewport.isZoomed {
                overviewScrubBar(viewport: activeViewport)
            }
            if let index, let event = selected {
                t.line.frame(height: 1)
                HStack(spacing: 12) {
                    detail(event)
                    Spacer(minLength: 0)
                    controls(index, viewport: activeViewport)
                }
            } else {
                Text("No changes of 2 GB or more within five minutes")
                    .font(.system(size: 12)).foregroundStyle(t.sub)
            }
        }
    }

    private func key(_ name: String, _ color: Color) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(name)
        }
    }

    @ViewBuilder private func readout(viewport: TrendViewport?) -> some View {
        if let brushRange = drag?.brush {
            let span = brushRange.upperBound.timeIntervalSince(brushRange.lowerBound)
            Text("Zoom to \(Self.rangeLabel(for: brushRange)) (\(Self.durationLabel(span)))")
                .foregroundStyle(t.accent)
        } else if let hovered {
            Text(hovered.contains(selectedID) ? "Pinned below" : "Click to pin this event")
        } else if let hover, history.gaps.contains(where: { $0.lowerBound < hover && hover < $0.upperBound }) {
            Text("No readings at \(hover.formatted(date: .abbreviated, time: .shortened))")
        } else if let hover, let point = history.reading(at: hover) {
            let free = point.freeBytes.map { "  ·  \(ByteFormatting.decimalString($0)) free" } ?? ""
            Text("\(point.timestamp.formatted(date: .abbreviated, time: .standard))  ·  \(ByteFormatting.decimalString(point.usedBytes)) used\(free)")
        } else if let viewport, viewport.isZoomed {
            Text("Drag to pan · Pinch or ⌥-scroll to zoom · Double-click to reset")
        } else if let viewport, viewport.isZoomable {
            Text(events.isEmpty ? "Drag to zoom · Pinch or ⌥-scroll" : "Drag to zoom · Hover to inspect · Click to pin")
        } else {
            Text(events.isEmpty ? "Hover to inspect usage" : "Hover over a point for details · Click to pin")
        }
    }

    private func chart(viewport: TrendViewport?, slice: TrendHistory.Slice) -> some View {
        let isZoomed = viewport?.isZoomed ?? false
        let ySource = slice.readings.isEmpty ? history.readings : slice.readings
        let values = ySource.map(\.gb)
        let minVal = values.min() ?? 0
        let maxVal = values.max() ?? 0
        let ySpan = max(0, maxVal - minVal)
        let yPad = isZoomed ? max(0.5, ySpan * 0.14) : 3.0
        let low = max(0, minVal - yPad)
        let high = maxVal + yPad
        let useDecimalY = isZoomed && (high - low) < 12
        let highlighted = hovered ?? selected
        let xSpan = viewport?.visibleSpan ?? 86_400

        return Chart {
            ForEach(slice.readings) { point in
                AreaMark(x: .value("Time", point.id), yStart: .value("Base", low), yEnd: .value("Used", point.gb),
                         series: .value("Segment", point.segment))
                    .foregroundStyle(LinearGradient(colors: [t.accent.opacity(0.23), t.accent.opacity(0.01)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.id), y: .value("Used", point.gb), series: .value("Segment", point.segment))
                    .foregroundStyle(t.accent).lineStyle(StrokeStyle(lineWidth: 2))
            }
            if let date = hovered?.timestamp ?? hover ?? selected?.timestamp,
               viewport.map({ $0.visible.contains(date) }) ?? true {
                RuleMark(x: .value("Inspection", date))
                    .foregroundStyle(t.sub.opacity(0.55)).lineStyle(StrokeStyle(dash: [3, 3]))
            }
            ForEach(slice.events) { event in
                if let bytes = event.extreme {
                    PointMark(x: .value("Time", event.timestamp), y: .value("Used", Double(bytes) / 1e9))
                        .symbol {
                            Circle().fill(color(event)).frame(width: 8, height: 8)
                                .overlay(Circle().stroke(t.base, lineWidth: 1))
                                .background(Circle().stroke(color(event), lineWidth: 1.5).padding(-2)
                                    .opacity(event.id == highlighted?.id ? 1 : 0))
                        }
                        .accessibilityLabel(event.title)
                        .accessibilityValue(ByteFormatting.signedDeltaString(event.delta))
                }
            }
            if let latest = history.readings.last,
               slice.events.last?.timestamp != latest.id,
               viewport.map({ $0.visible.contains(latest.id) }) ?? true {
                PointMark(x: .value("Time", latest.id), y: .value("Used", latest.gb))
                    .foregroundStyle(t.accent).symbolSize(32)
            }
        }
        .chartYScale(domain: low...high)
        .modifier(ChartXDomainModifier(domain: isZoomed ? viewport?.visible : nil))
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(dash: [3, 3])).foregroundStyle(t.line)
                if let gb = value.as(Double.self) {
                    AxisValueLabel {
                        Text(String(format: useDecimalY ? "%.1f GB" : "%.0f GB", gb))
                            .monospacedDigit().foregroundStyle(t.sub)
                    }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 7)) { value in
                if let date = value.as(Date.self) {
                    AxisValueLabel(collisionResolution: .greedy) {
                        Text(Self.axisLabel(for: date, span: xSpan))
                            .monospacedDigit().foregroundStyle(t.sub).fixedSize()
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    inspection(proxy, plot: plot, viewport: viewport, slice: slice)
                }
            }
        }
    }

    private func position(_ event: TrendEvent, proxy: ChartProxy, plot: CGRect) -> CGPoint? {
        guard let bytes = event.extreme, let x = proxy.position(forX: event.timestamp),
              let y = proxy.position(forY: Double(bytes) / 1e9) else { return nil }
        return CGPoint(x: plot.minX + x, y: plot.minY + y)
    }

    @ViewBuilder private func inspection(
        _ proxy: ChartProxy,
        plot: CGRect,
        viewport: TrendViewport?,
        slice: TrendHistory.Slice
    ) -> some View {
        let targets = slice.events.compactMap { event in
            position(event, proxy: proxy, plot: plot).map { (event.id, $0) }
        }
        let canZoom = viewport?.isZoomable ?? false

        Rectangle().fill(.clear).contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let location) = phase, plot.contains(location) {
                    hoveredID = Self.hit(at: location, targets: targets)
                    hover = hoveredID == nil ? proxy.value(atX: location.x - plot.minX, as: Date.self) : nil
                } else {
                    hover = nil
                    hoveredID = nil
                }
            }
            .simultaneousGesture(
                TapGesture(count: 2).onEnded {
                    if viewport?.isZoomed == true {
                        visibleRange = nil
                        drag = nil
                    }
                }
            )
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard plot.width > 0 else { return }
                        if drag == nil {
                            guard let viewport, plot.contains(value.startLocation) else { return }
                            drag = DragState(origin: viewport, startX: value.startLocation.x)
                        }
                        guard var state = drag else { return }
                        let dx = value.location.x - state.startX
                        if abs(dx) >= 6 { state.moved = true }
                        guard state.moved, canZoom else {
                            drag = state
                            return
                        }
                        hoveredID = nil
                        hover = nil
                        if state.origin.isZoomed {
                            let deltaSeconds = -Double(dx / plot.width) * state.origin.visibleSpan
                            visibleRange = state.origin.panned(by: deltaSeconds).persistedRange
                        } else {
                            let clampedStart = min(max(state.startX - plot.minX, 0), plot.width)
                            let clampedCurrent = min(max(value.location.x - plot.minX, 0), plot.width)
                            if let d0 = proxy.value(atX: clampedStart, as: Date.self),
                               let d1 = proxy.value(atX: clampedCurrent, as: Date.self) {
                                state.brush = d0 <= d1 ? d0...d1 : d1...d0
                            }
                        }
                        drag = state
                    }
                    .onEnded { value in
                        let finished = drag
                        drag = nil
                        if finished?.moved != true {
                            if let id = Self.hit(at: value.location, targets: targets) {
                                selectedID = id
                            }
                        } else if let state = finished, !state.origin.isZoomed, let selectedBrush = state.brush {
                            visibleRange = state.origin.selecting(selectedBrush).persistedRange
                        }
                    }
            )
            .simultaneousGesture(
                MagnifyGesture()
                    .onChanged { value in
                        guard canZoom, value.magnification > 0 else { return }
                        if pinchOrigin == nil { pinchOrigin = viewport }
                        guard let origin = pinchOrigin else { return }
                        let anchor = hovered?.timestamp ?? hover ?? selected?.timestamp ?? origin.midpoint
                        visibleRange = origin.zoomed(by: 1.0 / Double(value.magnification), anchor: anchor).persistedRange
                    }
                    .onEnded { _ in
                        pinchOrigin = nil
                    }
            )
            .background(
                ChartScrollMonitor(
                    isZoomed: viewport?.isZoomed ?? false,
                    canZoom: canZoom,
                    onZoom: { factor, fractionX in
                        guard let viewport, plot.width > 0 else { return }
                        let clampedFrac = min(max(fractionX, 0), 1)
                        let anchor = viewport.visible.lowerBound.addingTimeInterval(viewport.visibleSpan * clampedFrac)
                        visibleRange = viewport.zoomed(by: factor, anchor: anchor).persistedRange
                    },
                    onPan: { deltaX in
                        guard let viewport, viewport.isZoomed, plot.width > 0 else { return }
                        let deltaSeconds = -Double(deltaX / plot.width) * viewport.visibleSpan
                        visibleRange = viewport.panned(by: deltaSeconds).persistedRange
                    }
                )
                .frame(width: plot.width, height: plot.height)
                .position(x: plot.midX, y: plot.midY)
            )

        if let brushRange = drag?.brush,
           let x0 = proxy.position(forX: brushRange.lowerBound),
           let x1 = proxy.position(forX: brushRange.upperBound) {
            let left = plot.minX + min(x0, x1)
            let width = max(2, abs(x1 - x0))
            Rectangle()
                .fill(t.accent.opacity(0.18))
                .overlay(Rectangle().stroke(t.accent, lineWidth: 1))
                .frame(width: width, height: plot.height)
                .position(x: left + width / 2, y: plot.midY)
                .allowsHitTesting(false)
        }

        ForEach(slice.gaps, id: \.lowerBound) { gap in
            if let left = proxy.position(forX: gap.lowerBound), let right = proxy.position(forX: gap.upperBound),
               right - left > 95 {
                Text("No readings").font(.system(size: 11)).foregroundStyle(t.muted)
                    .position(x: plot.minX + (left + right) / 2, y: plot.midY)
                    .allowsHitTesting(false)
            }
        }
        if drag?.brush == nil, let event = hovered, let point = position(event, proxy: proxy, plot: plot) {
            // Open to the inside of the graph and leave the pointer and marker clear.
            tooltip(event)
                .frame(width: 282, alignment: .leading).padding(11)
                .panel(t.elevated, border: t.line, radius: 8)
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .position(x: point.x + (point.x < plot.midX ? 166 : -166), y: plot.midY)
                .allowsHitTesting(false)
        }
    }

    private func overviewScrubBar(viewport: TrendViewport) -> some View {
        let factorText = String(format: "%.0f×", max(1, viewport.zoomFactor.rounded()))
        return HStack(spacing: 8) {
            Text(factorText)
                .font(.system(size: 10.5, weight: .medium)).monospacedDigit()
                .foregroundStyle(t.muted)
                .frame(minWidth: 28, alignment: .leading)
            GeometryReader { geo in
                let width = max(1, geo.size.width)
                let height = geo.size.height
                let fullSpan = max(1, viewport.fullSpan)
                let startFrac = viewport.visible.lowerBound.timeIntervalSince(viewport.full.lowerBound) / fullSpan
                let spanFrac = viewport.visibleSpan / fullSpan
                let thumbWidth = max(16, CGFloat(spanFrac) * width)
                let maxX = max(0, width - thumbWidth)
                let thumbX = min(maxX, max(0, CGFloat(startFrac) * width))

                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(t.track)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(t.line, lineWidth: 0.7)
                        )
                    sparkline(in: CGSize(width: width, height: height), full: viewport.full)
                        .stroke(t.accent.opacity(0.45), lineWidth: 1)
                        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                    RoundedRectangle(cornerRadius: 3, style: .continuous)
                        .fill(t.accent.opacity(0.24))
                        .overlay(
                            RoundedRectangle(cornerRadius: 3, style: .continuous)
                                .strokeBorder(t.accent.opacity(0.85), lineWidth: 1)
                        )
                        .frame(width: thumbWidth, height: max(4, height - 2))
                        .offset(x: thumbX)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let frac = min(max(Double(value.location.x / width), 0), 1)
                            let targetCenter = viewport.full.lowerBound.addingTimeInterval(frac * fullSpan)
                            visibleRange = viewport.centered(on: targetCenter).persistedRange
                        }
                )
            }
            .frame(height: 14)
            Text(periodLabel)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(t.muted)
                .frame(minWidth: 28, alignment: .trailing)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Zoom overview scrubber")
        .accessibilityValue("\(factorText) zoom within \(periodLabel)")
    }

    private func sparkline(in size: CGSize, full: ClosedRange<Date>) -> Path {
        let points = history.readings
        guard points.count > 1 else { return Path() }
        let span = max(1, full.upperBound.timeIntervalSince(full.lowerBound))
        let values = points.map(\.gb)
        let lo = values.min() ?? 0
        let hi = max(lo + 1, values.max() ?? lo + 1)
        var path = Path()
        var previousSegment: Int?
        for point in points {
            let x = CGFloat(point.id.timeIntervalSince(full.lowerBound) / span) * size.width
            let yNorm = (point.gb - lo) / (hi - lo)
            let y = size.height - 2 - CGFloat(yNorm) * max(1, size.height - 4)
            if previousSegment != point.segment {
                path.move(to: CGPoint(x: x, y: y))
            } else {
                path.addLine(to: CGPoint(x: x, y: y))
            }
            previousSegment = point.segment
        }
        return path
    }

    // Compare both axes: a spike and a nearby drop can share the same screen column.
    static func hit(at point: CGPoint, targets: [(String, CGPoint)]) -> String? {
        var closest: String?
        var radius: CGFloat = 14
        for (id, target) in targets {
            let distance = hypot(target.x - point.x, target.y - point.y)
            if distance < radius {
                closest = id
                radius = distance
            }
        }
        return closest
    }

    static func axisLabel(for date: Date, span: TimeInterval) -> String {
        if span <= 900 {
            return date.formatted(date: .omitted, time: .standard)
        }
        if span <= 36 * 3600 {
            return date.formatted(date: .omitted, time: .shortened)
        }
        return date.formatted(.dateTime.month(.abbreviated).day())
    }

    static func rangeLabel(for range: ClosedRange<Date>) -> String {
        let span = range.upperBound.timeIntervalSince(range.lowerBound)
        let sameDay = Calendar.current.isDate(range.lowerBound, inSameDayAs: range.upperBound)
        if span <= 900 {
            let start = range.lowerBound.formatted(date: .omitted, time: .standard)
            let end = range.upperBound.formatted(date: .omitted, time: .standard)
            return "\(start)–\(end)"
        }
        if sameDay || span <= 24 * 3600 {
            let start = range.lowerBound.formatted(date: .omitted, time: .shortened)
            let end = range.upperBound.formatted(date: .omitted, time: .shortened)
            return "\(start)–\(end)"
        }
        let start = range.lowerBound.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        let end = range.upperBound.formatted(.dateTime.month(.abbreviated).day().hour().minute())
        return "\(start)–\(end)"
    }

    private static func durationLabel(_ seconds: TimeInterval) -> String {
        let mins = max(1, Int((seconds / 60).rounded()))
        if mins < 60 { return "\(mins)m" }
        let hours = mins / 60
        let rem = mins % 60
        if hours < 24 { return rem == 0 ? "\(hours)h" : "\(hours)h \(rem)m" }
        let days = hours / 24
        let remHours = hours % 24
        return remHours == 0 ? "\(days)d" : "\(days)d \(remHours)h"
    }

    private func tooltip(_ event: TrendEvent) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                key(event.title, color(event)).fontWeight(.semibold)
                Spacer()
                Text(ByteFormatting.signedDeltaString(event.delta))
                    .foregroundStyle(t.delta(event.delta)).fontWeight(.semibold)
            }.font(.system(size: 13))
            Text(event.timestamp.formatted(date: .abbreviated, time: .standard)).foregroundStyle(t.sub)
            Text(event.levels + " used")
            if let reversal = event.reversal {
                HStack {
                    Text(ByteFormatting.signedDeltaString(reversal)).foregroundStyle(t.delta(reversal))
                    Text(event.delay)
                    Spacer()
                    Text("Net " + ByteFormatting.signedDeltaString(event.delta + reversal))
                }
            }
            Text(event.context ?? "APFS only · No matching app recorded").foregroundStyle(t.sub).lineLimit(2)
        }.font(.system(size: 11.5)).monospacedDigit().fixedSize(horizontal: false, vertical: true)
    }

    private func detail(_ event: TrendEvent) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Image(systemName: event.recovery != nil ? "waveform.path" : event.delta > 0 ? "arrow.up.right" : "arrow.down.right")
                    .foregroundStyle(color(event))
                Text(event.title)
                Text(ByteFormatting.signedDeltaString(event.delta)).foregroundStyle(t.delta(event.delta))
                if let reversal = event.reversal {
                    Text("then").foregroundStyle(t.sub).fontWeight(.regular)
                    Text(ByteFormatting.signedDeltaString(reversal)).foregroundStyle(t.delta(reversal))
                    Text(event.delay).foregroundStyle(t.sub).fontWeight(.regular)
                    if let count = history.hourlyCount(for: event) {
                        Text("·  \(count) events about an hour apart").font(.system(size: 11.5)).foregroundStyle(t.sub)
                    }
                }
                if event.extreme == nil { Text("Reading unavailable").foregroundStyle(t.muted) }
            }.font(.system(size: 13, weight: .semibold))
            HStack(spacing: 8) {
                Text(event.timestamp.formatted(date: .abbreviated, time: .standard))
                if !event.levels.isEmpty {
                    Text("·")
                    Text(event.levels)
                }
                Text("·")
                Text(event.context ?? "Source unknown")
                    .help(event.context ?? "APFS recorded the change without identifying a file or app.")
            }.font(.system(size: 11.5)).foregroundStyle(t.sub).lineLimit(1)
        }
    }

    private func selectEvent(_ event: TrendEvent, viewport: TrendViewport?) {
        selectedID = event.id
        if let viewport, viewport.isZoomed {
            visibleRange = viewport.revealing(event.timestamp).persistedRange
        }
    }

    private func controls(_ index: Int, viewport: TrendViewport?) -> some View {
        HStack(spacing: 6) {
            Button { selectEvent(events[index - 1], viewport: viewport) } label: { Image(systemName: "chevron.left") }
                .disabled(index == 0).accessibilityLabel("Previous event")
            Menu {
                ForEach(events.reversed()) { event in
                    Button {
                        selectEvent(event, viewport: viewport)
                    } label: {
                        Text("\(event.timestamp.formatted(date: .abbreviated, time: .standard))   \(event.title)   \(ByteFormatting.signedDeltaString(event.delta))")
                    }
                }
            } label: {
                Text("Event \(index + 1) of \(events.count)")
            }.fixedSize()
            Button { selectEvent(events[index + 1], viewport: viewport) } label: { Image(systemName: "chevron.right") }
                .disabled(index == events.count - 1).accessibilityLabel("Next event")
        }.controlSize(.small).fixedSize()
    }
}

private struct ChartXDomainModifier: ViewModifier {
    let domain: ClosedRange<Date>?

    func body(content: Content) -> some View {
        if let domain {
            content.chartXScale(domain: domain, range: .plotDimension(startPadding: 7, endPadding: 7))
        } else {
            content.chartXScale(range: .plotDimension(startPadding: 7, endPadding: 7))
        }
    }
}

/// Non-intrusive scroll monitor for Option+wheel zoom and horizontal trackpad panning when zoomed.
/// Leaves ordinary vertical scrolling untouched so `TrendsView`'s `ScrollView` works naturally.
private struct ChartScrollMonitor: NSViewRepresentable {
    let isZoomed: Bool
    let canZoom: Bool
    let onZoom: (Double, Double) -> Void
    let onPan: (CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        context.coordinator.isZoomed = isZoomed
        context.coordinator.canZoom = canZoom
        context.coordinator.onZoom = onZoom
        context.coordinator.onPan = onPan
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }

    @MainActor
    final class Coordinator {
        weak var view: NSView?
        var isZoomed = false
        var canZoom = false
        var onZoom: ((Double, Double) -> Void)?
        var onPan: ((CGFloat) -> Void)?
        private var monitor: Any?

        func attach(to view: NSView) {
            self.view = view
            guard monitor == nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let view = self.view, let window = view.window, event.window === window else {
                    return event
                }
                let local = view.convert(event.locationInWindow, from: nil)
                guard view.bounds.contains(local), view.bounds.width > 0 else { return event }

                if event.modifierFlags.contains(.option), self.canZoom, abs(event.scrollingDeltaY) > 0.01 {
                    let step = max(-40, min(40, event.scrollingDeltaY))
                    let factor = exp(-Double(step) * 0.025)
                    let fractionX = Double(local.x / view.bounds.width)
                    self.onZoom?(factor, fractionX)
                    return nil
                }

                if self.isZoomed,
                   abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY),
                   abs(event.scrollingDeltaX) > 0.5 {
                    let deltaX = event.hasPreciseScrollingDeltas ? event.scrollingDeltaX : event.scrollingDeltaX * 14
                    self.onPan?(deltaX)
                    return nil
                }

                return event
            }
        }

        func detach() {
            if let monitor {
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
            }
        }
    }
}
