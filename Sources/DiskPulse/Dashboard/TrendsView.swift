import SwiftUI
import Charts
import DiskPulseCore

struct TrendsView: View {
    let model: AppViewModel
    @Environment(\.tahoe) private var t
    @State private var range = HistoryRange.day

    private enum HistoryRange: String, CaseIterable {
        case today = "Today", day = "24h", week = "7d", month = "30d"

        func start(_ now: Date) -> Date {
            switch self {
            case .today: Calendar.current.startOfDay(for: now)
            case .day: now.addingTimeInterval(-TimeWindow.h24.durationSeconds)
            case .week: now.addingTimeInterval(-TimeWindow.d7.durationSeconds)
            case .month: now.addingTimeInterval(-TimeWindow.d30.durationSeconds)
            }
        }
    }

    var body: some View {
        let snapshot = model.source.snapshot
        let start = range.start(snapshot.timestamp)
        // Both data sources provide samples in chronological order.
        let points = model.source.trendPoints.filter { $0.timestamp >= start }
        let annotations = model.source.trendAnnotations.filter { $0.timestamp >= start }
        ScrollView {
            VStack(spacing: 11) {
                VStack(spacing: 8) {
                    HStack {
                        Text("Internal SSD · Used space history").font(.system(size: 14, weight: .semibold))
                        Spacer()
                        Choices(options: HistoryRange.allCases, selection: $range) { $0.rawValue }
                    }
                    if points.isEmpty {
                        Text("Waiting for storage samples").foregroundStyle(t.sub).frame(height: 130)
                    } else {
                        history(points, annotations: annotations).frame(height: 130)
                    }
                    if !annotations.isEmpty {
                        HStack(spacing: 16) {
                            ForEach(annotations.suffix(3)) { note in
                                HStack(spacing: 5) {
                                    Circle().fill(t.delta(note.deltaBytes)).frame(width: 7, height: 7)
                                    Text(note.label).lineLimit(1)
                                    Text(ByteFormatting.signedDeltaString(note.deltaBytes)).foregroundStyle(t.delta(note.deltaBytes))
                                }.help(note.timestamp.formatted())
                            }
                            Spacer()
                        }.font(.system(size: 11.5)).foregroundStyle(t.sub)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10).panel(t.surface, border: t.line)
                metrics
                volumes
            }.padding(.horizontal, 18).padding(.vertical, 13)
        }
    }

    private func history(_ samples: [TrendPoint], annotations: [TrendAnnotation]) -> some View {
        let points = TrendSeries.downsample(samples)
        let values = points.map { Double($0.usedBytes) / 1e9 }
        let low = (values.min() ?? 0) - 3
        let high = (values.max() ?? 0) + 3
        return Chart {
            ForEach(points) { point in
                let gb = Double(point.usedBytes) / 1e9
                AreaMark(x: .value("Time", point.timestamp), yStart: .value("Base", low), yEnd: .value("Used", gb))
                    .foregroundStyle(LinearGradient(colors: [t.accent.opacity(0.27), t.accent.opacity(0.01)],
                                                    startPoint: .top, endPoint: .bottom))
                LineMark(x: .value("Time", point.timestamp), y: .value("Used", gb))
                    .foregroundStyle(t.accent).lineStyle(StrokeStyle(lineWidth: 2))
            }
            ForEach(annotations) { note in
                RuleMark(x: .value("Event", note.timestamp)).foregroundStyle(t.delta(note.deltaBytes).opacity(0.6))
                    .lineStyle(StrokeStyle(dash: [3, 3]))
                if let closest = TrendSeries.nearest(to: note.timestamp, in: samples) {
                    PointMark(x: .value("Time", note.timestamp), y: .value("Used", Double(closest.usedBytes) / 1e9))
                        .foregroundStyle(t.delta(note.deltaBytes)).symbolSize(50)
                }
            }
            if let latest = points.last, annotations.last?.timestamp != latest.timestamp {
                PointMark(x: .value("Time", latest.timestamp), y: .value("Used", Double(latest.usedBytes) / 1e9))
                    .foregroundStyle(t.accent)
            }
        }
        .chartYScale(domain: low...high)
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
                        Text(range == .day || range == .today ? date.formatted(date: .omitted, time: .shortened) :
                                date.formatted(.dateTime.month(.abbreviated).day())).monospacedDigit().foregroundStyle(t.sub).fixedSize()
                    }
                }
            }
        }
    }

    private var metrics: some View {
        let source = model.source
        let free = source.snapshot.strictFreeBytes
        let metrics = DeltaEngine.computeTrendMetrics(trendPoints: source.trendPoints,
            deltas7d: source.deltas[.d7] ?? [], strictFreeBytes: free)
        let net = metrics.netChangeBytes
        let hasHistory = source.trendPoints.count >= 2
        let runway = metrics.estimatedRunwayDays.map { String(format: "~%.0f days", $0) }
            ?? (hasHistory && net <= 0 ? "Stable / shrinking" : "Needs 6h+ history")
        let period = TimeWindow.d7.label(observed: source.baselineElapsedByWindow[.d7])
        return HStack(spacing: 10) {
            MetricCard(title: "7-Day Net", value: hasHistory ? ByteFormatting.signedDeltaString(net) : "—",
                       detail: "Change in container usage", color: t.delta(net))
            MetricCard(title: "Fastest Grower", value: metrics.fastestGrowerName ?? "—",
                       detail: metrics.fastestGrowerName == nil ? "No growth recorded" :
                        "\(ByteFormatting.signedDeltaString(metrics.fastestGrowerDeltaBytes)) in \(period)")
            MetricCard(title: "Est. Runway", value: runway,
                       detail: "\(ByteFormatting.decimalString(free)) free · observed pace")
        }.fixedSize(horizontal: false, vertical: true)
    }

    private var volumes: some View {
        let snapshot = model.source.snapshot
        return VStack(alignment: .leading, spacing: 10) {
            Text("APFS volumes").captionStyle(t.muted)
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 9) {
                ForEach(snapshot.volumes) { volume in
                    HStack {
                        Text(volume.name).frame(width: 106, alignment: .leading).lineLimit(1)
                        Meter(bytes: volume.capacityConsumedBytes, total: snapshot.capacityInUseBytes,
                              color: t.category(volume.role == "Data" ? .development : .systemAndCaches))
                        Text(ByteFormatting.decimalString(volume.capacityConsumedBytes)).foregroundStyle(t.sub)
                            .frame(width: 76, alignment: .trailing)
                    }.padding(.horizontal, 10).font(.system(size: 12))
                }
            }
        }.padding(13).panel(t.surface, border: t.line)
    }
}

enum TrendSeries {
    // Reserve both endpoints. Each interior bucket contributes at most two
    // samples in time order, retaining even a single-sample peak or trough.
    static func downsample(_ points: [TrendPoint]) -> [TrendPoint] {
        let limit = 180
        guard points.count > limit else { return points }
        let buckets = (limit - 2) / 2
        var result = [points[0]]
        for bucket in 0..<buckets {
            let start = 1 + bucket * (points.count - 2) / buckets
            let end = 1 + (bucket + 1) * (points.count - 2) / buckets
            var low = start, high = start
            for index in (start + 1)..<end {
                if points[index].usedBytes < points[low].usedBytes { low = index }
                if points[index].usedBytes > points[high].usedBytes { high = index }
            }
            result.append(points[min(low, high)])
            if low != high { result.append(points[max(low, high)]) }
        }
        result.append(points[points.count - 1])
        return result
    }

    static func nearest(to date: Date, in points: [TrendPoint]) -> TrendPoint? {
        var low = 0, high = points.count
        while low < high {
            let mid = low + (high - low) / 2
            if points[mid].timestamp < date { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return points.first }
        guard low < points.count else { return points.last }
        let before = points[low - 1], after = points[low]
        return date.timeIntervalSince(before.timestamp) <= after.timestamp.timeIntervalSince(date) ? before : after
    }
}
