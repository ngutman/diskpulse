import Foundation
import DiskPulseCore

/// A rapid rise and return is one event, even if several polls crossed the threshold.
struct TrendEvent: Identifiable {
    let first: TrendAnnotation
    private(set) var timestamp: Date
    private(set) var recovery: Date?
    let before: Int64?
    private(set) var extreme: Int64?
    private(set) var after: Int64?
    private(set) var context: String?

    var id: String { first.id }
    private var mergedIDs: [String] = []

    func contains(_ annotationID: String?) -> Bool {
        guard let annotationID else { return false }
        return annotationID == id || mergedIDs.contains(annotationID)
    }

    var delta: Int64 {
        if let before, let extreme { return extreme - before }
        return first.deltaBytes
    }
    var reversal: Int64? {
        guard let after, let extreme else { return nil }
        return after - extreme
    }
    var delay: String {
        guard let recovery else { return "" }
        let seconds = Int(recovery.timeIntervalSince(timestamp).rounded())
        if seconds < 1 { return "immediately" }
        if seconds < 60 { return "\(seconds)s later" }
        return "\(seconds / 60)m \(seconds % 60)s later"
    }
    var levels: String {
        [before, extreme, after].compactMap { $0 }.map(ByteFormatting.decimalString).joined(separator: " → ")
    }

    var title: String {
        if recovery != nil { return delta > 0 ? "Temporary spike" : "Temporary dip" }
        return delta > 0 ? "Used space rose" : "Used space fell"
    }

    static func group(_ notes: [TrendAnnotation], samples: [TrendPoint]) -> [Self] {
        var events: [Self] = []
        var remaining = samples[...]
        for (index, note) in notes.enumerated() {
            let used = note.usedBytes ?? TrendSeries.exactSample(for: note, in: samples)?.usedBytes
            let context = ["Storage growth", "Space reclaimed"].contains(note.label) ? nil : note.label
            var current = Self(note, used: used, context: context)
            // A return can span several threshold crossings. After combining them,
            // check whether the complete return now pairs with the previous rise.
            while var previous = events.last, previous.include(current) {
                events.removeLast()
                current = previous
            }
            // A partial return may finish with a move below the annotation threshold.
            // Only use observed polls before the next mark, never an inferred endpoint.
            if var previous = events.last, previous.recovery == nil, current.recovery == nil,
               (previous.delta > 0) != (current.delta > 0), let partial = current.extreme,
               let baseline = previous.before, abs(partial - baseline) > abs(previous.delta) / 5 {
                let deadline = previous.first.timestamp.addingTimeInterval(TrendAnnotation.window)
                let nextMark = index + 1 < notes.count ? notes[index + 1].timestamp : .distantFuture
                while let poll = remaining.first, poll.timestamp <= deadline, poll.timestamp < nextMark {
                    remaining.removeFirst()
                    guard poll.timestamp > note.timestamp, abs(poll.usedBytes - partial) < TrendAnnotation.thresholdBytes,
                          abs(poll.usedBytes - baseline) <= abs(previous.delta) / 5 else { continue }
                    var completed = current
                    completed.timestamp = poll.timestamp
                    completed.extreme = poll.usedBytes
                    if previous.include(completed) {
                        events.removeLast()
                        current = previous
                    }
                    break
                }
            }
            events.append(current)
        }
        return events
    }

    private mutating func include(_ next: Self) -> Bool {
        guard next.recovery == nil, let before, let extreme, let used = next.extreme,
              next.timestamp.timeIntervalSince(first.timestamp) <= TrendAnnotation.window else { return false }
        if (next.delta > 0) == (delta > 0) {
            guard recovery == nil, delta > 0 ? used > extreme : used < extreme else { return false }
            timestamp = next.timestamp
            self.extreme = used
        } else {
            // A partial reversal is still a separate change unless at least 80% unwound.
            guard abs(used - before) <= abs(delta) / 5 else { return false }
            // Keep the tail of a multi-poll return, stopping at the original level.
            if let after {
                guard delta > 0 ? (used >= before && used < after) : (used <= before && used > after) else { return false }
            }
            recovery = next.timestamp
            after = used
        }
        mergedIDs.append(next.id)
        mergedIDs.append(contentsOf: next.mergedIDs)
        context = context ?? next.context
        return true
    }

    private init(_ note: TrendAnnotation, used: Int64?, context: String?) {
        first = note
        timestamp = note.timestamp
        before = used.map { $0 - note.deltaBytes }
        extreme = used
        self.context = context
    }
}

struct TrendHistory {
    struct Reading: Identifiable {
        let id: Date
        let bytes: Int64
        let segment: Int
        var gb: Double { Double(bytes) / 1e9 }
    }

    private let samples: [TrendPoint]
    let events: [TrendEvent]
    let readings: [Reading]
    let gaps: [Range<Date>]

    // Compaction can leave a usage reading in an annotation without a corresponding
    // free-space measurement. Prefer the original poll when both are available.
    func reading(at date: Date) -> (timestamp: Date, usedBytes: Int64, freeBytes: Int64?)? {
        let sample = TrendSeries.nearest(to: date, in: samples)
        let displayed = TrendSeries.closest(to: date, in: readings)
        if let sample, abs(sample.timestamp.timeIntervalSince(date)) <=
            (displayed.map { abs($0.id.timeIntervalSince(date)) } ?? .infinity) {
            return (sample.timestamp, sample.usedBytes, sample.strictFreeBytes)
        }
        return displayed.map { ($0.id, $0.bytes, nil) }
    }

    // Show a cadence only for a run of three or more similar reversals.
    func hourlyCount(for event: TrendEvent) -> Int? {
        guard event.recovery != nil else { return nil }
        let similar = events.filter { $0.recovery != nil && ($0.delta > 0) == (event.delta > 0) }
        guard let index = similar.firstIndex(where: { $0.id == event.id }) else { return nil }
        var start = index, end = index
        func hourly(_ i: Int) -> Bool {
            abs(similar[i + 1].timestamp.timeIntervalSince(similar[i].timestamp) - 3600) <= 300
        }
        while start > 0 && hourly(start - 1) { start -= 1 }
        while end + 1 < similar.count && hourly(end) { end += 1 }
        return end - start >= 2 ? end - start + 1 : nil
    }

    init(samples: [TrendPoint], notes: [TrendAnnotation]) {
        self.samples = samples
        events = TrendEvent.group(notes, samples: samples)
        var retained = Dictionary(TrendSeries.downsample(samples).map { ($0.timestamp, $0.usedBytes) },
                                  uniquingKeysWith: { _, latest in latest })
        // Restore marker readings skipped by sampling or compacted out of volume history.
        var restored: [Date] = []
        for note in notes {
            if let point = TrendSeries.exactSample(for: note, in: samples) {
                retained[point.timestamp] = point.usedBytes
            } else if let bytes = note.usedBytes {
                retained[note.timestamp] = bytes
                restored.append(note.timestamp)
            }
        }

        for event in events {
            if let time = event.recovery, let bytes = event.after { retained[time] = bytes }
        }

        // Split on real gaps, not on the distance between downsampled points.
        // Older samples can be compacted to hourly readings after a week.
        let week = (samples.last?.timestamp ?? .now).addingTimeInterval(-TimeWindow.d7.durationSeconds)
        var gaps = [Range<Date>]()
        var previous: Date?
        func observe(_ date: Date) {
            defer { previous = date }
            guard let previous, date.timeIntervalSince(previous) > (previous < week ? 7200 : 1800) else { return }
            gaps.append(previous..<date)
            for edge in [previous, date] where retained[edge] == nil {
                retained[edge] = TrendSeries.nearest(to: edge, in: samples)?.usedBytes
            }
        }
        var extra = restored[...]
        for sample in samples {
            while let date = extra.first, date < sample.timestamp { observe(extra.removeFirst()) }
            observe(sample.timestamp)
        }
        for date in extra { observe(date) }
        self.gaps = gaps
        var segment = 0
        readings = retained.sorted { $0.key < $1.key }.map { date, bytes in
            if segment < gaps.count, date >= gaps[segment].upperBound { segment += 1 }
            return Reading(id: date, bytes: bytes, segment: segment)
        }
    }
}

enum TrendSeries {
    // SQLite timestamp conversion can round by a fraction of a µs. Never substitute
    // a different poll for an older annotation with no stored reading.
    static func exactSample(for note: TrendAnnotation, in samples: [TrendPoint]) -> TrendPoint? {
        guard let point = nearest(to: note.timestamp, in: samples),
              abs(point.timestamp.timeIntervalSince(note.timestamp)) < 0.001 else { return nil }
        return point
    }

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
        closest(to: date, in: points)
    }

    static func closest<T: Identifiable>(to date: Date, in points: [T]) -> T? where T.ID == Date {
        var low = 0, high = points.count
        while low < high {
            let mid = low + (high - low) / 2
            if points[mid].id < date { low = mid + 1 } else { high = mid }
        }
        guard low > 0 else { return points.first }
        guard low < points.count else { return points.last }
        let before = points[low - 1], after = points[low]
        return date.timeIntervalSince(before.id) <= after.id.timeIntervalSince(date) ? before : after
    }
}
