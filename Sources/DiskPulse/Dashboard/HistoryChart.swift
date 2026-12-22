import Charts
import DiskPulseCore
import SwiftUI

struct HistoryChart: View {
    let history: TrendHistory
    let showDays: Bool
    @Environment(\.tahoe) private var t
    @State private var selectedID: String?
    @State private var hover: Date?
    @State private var hoveredID: String?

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
        VStack(spacing: 9) {
            HStack(spacing: 14) {
                key("Increase", t.growth)
                key("Decrease", t.good)
                key("Temporary", spike)
                    .help("Usage returned within 20% of the original move in five minutes.")
                Text("≥ 2 GB in 5 min").foregroundStyle(t.muted)
                Spacer()
                readout
            }
            .font(.system(size: 11.5)).foregroundStyle(t.sub)
            chart.frame(height: 144)
            if let index, let event = selected {
                t.line.frame(height: 1)
                HStack(spacing: 12) {
                    detail(event)
                    Spacer(minLength: 0)
                    controls(index)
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

    @ViewBuilder private var readout: some View {
        if let hovered {
            Text(hovered.contains(selectedID) ? "Pinned below" : "Click to pin this event")
        } else if let hover, history.gaps.contains(where: { $0.lowerBound < hover && hover < $0.upperBound }) {
            Text("No readings at \(hover.formatted(date: .abbreviated, time: .shortened))")
        } else if let hover, let point = history.reading(at: hover) {
            let free = point.freeBytes.map { "  ·  \(ByteFormatting.decimalString($0)) free" } ?? ""
            Text("\(point.timestamp.formatted(date: .abbreviated, time: .standard))  ·  \(ByteFormatting.decimalString(point.usedBytes)) used\(free)")
        } else {
            Text(events.isEmpty ? "Hover to inspect usage" : "Hover over a point for details · Click to pin")
        }
    }

    private var chart: some View {
        let values = history.readings.map(\.gb)
        let low = max(0, (values.min() ?? 0) - 3)
        let high = (values.max() ?? 0) + 3
        let highlighted = hovered ?? selected
        return Chart {
            ForEach(history.readings) { point in
                AreaMark(x: .value("Time", point.id), yStart: .value("Base", low), yEnd: .value("Used", point.gb),
                         series: .value("Segment", point.segment))
                    .foregroundStyle(LinearGradient(colors: [t.accent.opacity(0.23), t.accent.opacity(0.01)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.id), y: .value("Used", point.gb), series: .value("Segment", point.segment))
                    .foregroundStyle(t.accent).lineStyle(StrokeStyle(lineWidth: 2))
            }
            if let date = hovered?.timestamp ?? hover ?? selected?.timestamp {
                RuleMark(x: .value("Inspection", date))
                    .foregroundStyle(t.sub.opacity(0.55)).lineStyle(StrokeStyle(dash: [3, 3]))
            }
            ForEach(events) { event in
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
            if let latest = history.readings.last, events.last?.timestamp != latest.id {
                PointMark(x: .value("Time", latest.id), y: .value("Used", latest.gb))
                    .foregroundStyle(t.accent).symbolSize(32)
            }
        }
        .chartYScale(domain: low...high)
        .chartXScale(range: .plotDimension(startPadding: 7, endPadding: 7))
        .chartYAxis {
            AxisMarks(values: .automatic(desiredCount: 4)) { value in
                AxisGridLine(stroke: StrokeStyle(dash: [3, 3])).foregroundStyle(t.line)
                if let gb = value.as(Double.self) {
                    AxisValueLabel { Text(String(format: "%.0f GB", gb)).monospacedDigit().foregroundStyle(t.sub) }
                }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 7)) { value in
                if let date = value.as(Date.self) {
                    AxisValueLabel(collisionResolution: .greedy) {
                        Text(showDays ? date.formatted(.dateTime.month(.abbreviated).day()) :
                                date.formatted(date: .omitted, time: .shortened)).monospacedDigit().foregroundStyle(t.sub).fixedSize()
                    }
                }
            }
        }
        .chartOverlay { proxy in
            GeometryReader { geometry in
                if let anchor = proxy.plotFrame {
                    let plot = geometry[anchor]
                    inspection(proxy, plot: plot)
                }
            }
        }
    }

    private func position(_ event: TrendEvent, proxy: ChartProxy, plot: CGRect) -> CGPoint? {
        guard let bytes = event.extreme, let x = proxy.position(forX: event.timestamp),
              let y = proxy.position(forY: Double(bytes) / 1e9) else { return nil }
        return CGPoint(x: plot.minX + x, y: plot.minY + y)
    }

    @ViewBuilder private func inspection(_ proxy: ChartProxy, plot: CGRect) -> some View {
        let targets = events.compactMap { event in
            position(event, proxy: proxy, plot: plot).map { (event.id, $0) }
        }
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
            .onTapGesture { location in
                if let id = Self.hit(at: location, targets: targets) { selectedID = id }
            }
        ForEach(history.gaps, id: \.lowerBound) { gap in
            if let left = proxy.position(forX: gap.lowerBound), let right = proxy.position(forX: gap.upperBound),
               right - left > 95 {
                Text("No readings").font(.system(size: 11)).foregroundStyle(t.muted)
                    .position(x: plot.minX + (left + right) / 2, y: plot.midY)
                    .allowsHitTesting(false)
            }
        }
        if let event = hovered, let point = position(event, proxy: proxy, plot: plot) {
            // Open to the inside of the graph and leave the pointer and marker clear.
            tooltip(event)
                .frame(width: 282, alignment: .leading).padding(11)
                .panel(t.elevated, border: t.line, radius: 8)
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .position(x: point.x + (point.x < plot.midX ? 166 : -166), y: plot.midY)
                .allowsHitTesting(false)
        }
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

    private func controls(_ index: Int) -> some View {
        HStack(spacing: 6) {
            Button { selectedID = events[index - 1].id } label: { Image(systemName: "chevron.left") }
                .disabled(index == 0).accessibilityLabel("Previous event")
            Menu {
                ForEach(events.reversed()) { event in
                    Button {
                        selectedID = event.id
                    } label: {
                        Text("\(event.timestamp.formatted(date: .abbreviated, time: .standard))   \(event.title)   \(ByteFormatting.signedDeltaString(event.delta))")
                    }
                }
            } label: {
                Text("Event \(index + 1) of \(events.count)")
            }.fixedSize()
            Button { selectedID = events[index + 1].id } label: { Image(systemName: "chevron.right") }
                .disabled(index == events.count - 1).accessibilityLabel("Next event")
        }.controlSize(.small).fixedSize()
    }
}
