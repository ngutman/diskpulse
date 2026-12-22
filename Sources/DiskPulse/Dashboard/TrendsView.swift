import SwiftUI
import DiskPulseCore

struct TrendsView: View {
    let model: AppViewModel
    @Environment(\.tahoe) private var t
    @State private var range = HistoryRange.day

    private enum HistoryRange: String, CaseIterable {
        case today = "Today", day = "24h", week = "7d", month = "30d"

        func label(_ elapsed: TimeInterval) -> String? {
            switch self {
            case .today: nil
            case .day: TimeWindow.h24.label(observed: elapsed)
            case .week: TimeWindow.d7.label(observed: elapsed)
            case .month: TimeWindow.d30.label(observed: elapsed)
            }
        }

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
        let history = TrendHistory(samples: points, notes: annotations)
        ScrollView {
            VStack(spacing: 11) {
                VStack(spacing: 9) {
                    HStack(spacing: 10) {
                        Text("Used space").font(.system(size: 15, weight: .semibold))
                        if let first = history.readings.first, let last = history.readings.last, first.id != last.id {
                            DeltaBadge(bytes: last.bytes - first.bytes,
                                       windowLabel: range.label(last.id.timeIntervalSince(first.id)))
                                .help("Net change between the first and last readings in this chart")
                        }
                        Spacer()
                        Choices(options: HistoryRange.allCases, selection: $range) { $0.rawValue }
                    }
                    if history.readings.isEmpty {
                        Text("Waiting for storage samples").foregroundStyle(t.sub).frame(height: 130)
                    } else {
                        HistoryChart(history: history, showDays: range == .week || range == .month)
                            .id(range)
                    }
                }.padding(.horizontal, 14).padding(.vertical, 10).panel(t.surface, border: t.line)
                metrics
                volumes
            }.padding(.horizontal, 18).padding(.vertical, 13)
        }
    }

    private var metrics: some View {
        let source = model.source
        let free = source.snapshot.strictFreeBytes
        let metrics = DeltaEngine.computeTrendMetrics(trendPoints: source.trendPoints,
            deltas7d: source.deltas[.d7] ?? [], strictFreeBytes: free,
            annotations: source.trendAnnotations, asOf: source.snapshot.timestamp)
        let net = metrics.netChangeBytes
        let hasHistory = metrics.hasHistory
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
