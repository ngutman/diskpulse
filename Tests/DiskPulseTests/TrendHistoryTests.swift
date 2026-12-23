import XCTest
@testable import DiskPulse
@testable import DiskPulseCore

final class TrendHistoryTests: XCTestCase {
    private let start = Date(timeIntervalSinceReferenceDate: 100_000)
    private let gb: Int64 = 1_000_000_000

    private func point(_ seconds: Double, _ used: Int64) -> TrendPoint {
        TrendPoint(timestamp: start.addingTimeInterval(seconds), usedBytes: used * gb,
                   strictFreeBytes: (500 - used) * gb, availableImportantBytes: (500 - used) * gb)
    }

    private func note(_ seconds: Double, _ delta: Int64, _ used: Int64? = nil, label: String? = nil) -> TrendAnnotation {
        TrendAnnotation(timestamp: start.addingTimeInterval(seconds),
                        label: label ?? (delta > 0 ? "Storage growth" : "Space reclaimed"),
                        deltaBytes: delta * gb, isPositiveGrowth: delta > 0, usedBytes: used.map { $0 * gb })
    }

    func testMultipleThresholdCrossingsBecomeOneSpikeWithAnObservedReturn() throws {
        let points = [point(0, 100), point(20, 103), point(40, 118), point(75, 101)]
        let notes = [note(20, 3), note(40, 15), note(75, -17)]
        let history = TrendHistory(samples: points, notes: notes)
        XCTAssertEqual(history.events.count, 1)
        let event = try XCTUnwrap(history.events.first)
        XCTAssertEqual(event.id, notes.first?.id)
        XCTAssertEqual(event.timestamp, points[2].timestamp)
        XCTAssertEqual(event.delta, 18 * gb)
        XCTAssertEqual(event.reversal, -17 * gb)
        XCTAssertEqual(event.delay, "35s later")
        XCTAssertEqual(event.after, 101 * gb)
        XCTAssertNil(event.context)
    }

    func testPartialOrLateReturnsRemainSeparateAndSpecificEvidenceSurvives() {
        let notes = [note(0, 10, 110), note(60, -5, 105), note(365, 5, 110),
                     note(900, -9, 101, label: "Build cleanup"), note(960, 9, 110)]
        let events = TrendEvent.group(notes, samples: [])
        XCTAssertEqual(events.map(\.delta), [10 * gb, -5 * gb, 5 * gb, -9 * gb])
        XCTAssertEqual(events.last?.context, "Build cleanup")
        XCTAssertEqual(events.last?.reversal, 9 * gb)
    }

    func testCompactedHistoryNeverBorrowsAnUnrelatedReadingAndDoesNotConnectSleep() throws {
        let legacy = note(200, -5)
        let archived = note(7000, 8, 115)
        let points = [point(0, 100), point(7200, 116)]
        let history = TrendHistory(samples: points, notes: [legacy, archived])
        XCTAssertNil(history.events.first?.extreme)
        XCTAssertEqual(history.readings.map(\.bytes), [100 * gb, 115 * gb, 116 * gb])
        XCTAssertNotEqual(history.readings.first?.segment, history.readings.last?.segment)
        XCTAssertEqual(history.gaps, [start..<archived.timestamp])
        XCTAssertEqual(history.readings[1].segment, history.readings.last?.segment)
    }

    func testRestoredEndpointsAndHoverUseTheSameMeasurements() throws {
        let spike = note(0, 18, 118)
        let recovery = note(60, -18, 100)
        let history = TrendHistory(samples: [point(300, 105), point(3600, 100)], notes: [spike, recovery])
        let first = try XCTUnwrap(history.readings.first)
        let last = try XCTUnwrap(history.readings.last)
        XCTAssertEqual(last.bytes - first.bytes, -18 * gb)
        let reading = try XCTUnwrap(history.reading(at: start.addingTimeInterval(61)))
        XCTAssertEqual(reading.timestamp, recovery.timestamp)
        XCTAssertEqual(reading.usedBytes, 100 * gb)
        XCTAssertNil(reading.freeBytes)
        XCTAssertEqual(history.reading(at: start.addingTimeInterval(301))?.freeBytes, 395 * gb)
    }

    func testHourlyPatternRequiresConsecutiveReversals() {
        let notes = [0.0, 3580, 7220, 15_000].flatMap { time in
            [note(time, 9, 109), note(time + 20, -9, 100)]
        }
        let history = TrendHistory(samples: [], notes: notes)
        XCTAssertEqual(history.hourlyCount(for: history.events[1]), 3)
        XCTAssertNil(history.hourlyCount(for: history.events[3]))
    }

    @MainActor
    func testHoverTargetsUseHeightToDisambiguateClosePointsAndIgnoreEmptySpace() {
        let targets = [("peak", CGPoint(x: 501, y: 12)), ("drop", CGPoint(x: 502, y: 109))]
        XCTAssertEqual(HistoryChart.hit(at: CGPoint(x: 504, y: 10), targets: targets), "peak")
        XCTAssertEqual(HistoryChart.hit(at: CGPoint(x: 498, y: 110), targets: targets), "drop")
        XCTAssertNil(HistoryChart.hit(at: CGPoint(x: 501, y: 70), targets: targets))
    }

    func testOpenFileEvidenceRequiresSameIntervalDirectionAndSimilarSize() {
        let change = ObservedFileChange(modified: start, observed: start, process: "Editor", delta: 9 * gb)
        let before = start.addingTimeInterval(-10)
        XCTAssertTrue(change.matches(10 * gb, after: before, through: start))
        XCTAssertFalse(change.matches(-10 * gb, after: before, through: start))
        XCTAssertFalse(change.matches(15 * gb, after: before, through: start))
        XCTAssertFalse(change.matches(10 * gb, after: start, through: start.addingTimeInterval(10)))
        XCTAssertFalse(change.matches(10 * gb, after: before, through: start.addingTimeInterval(-1)))
    }

    func testRecoveryInTwoPollsStillBelongsToTheSpike() throws {
        let notes = [note(0, 18, 118), note(20, -9, 109), note(40, -9, 100)]
        let events = TrendEvent.group(notes, samples: [])
        XCTAssertEqual(events.count, 1)
        let spike = try XCTUnwrap(events.first)
        XCTAssertEqual(spike.delta, 18 * gb)
        XCTAssertEqual(spike.reversal, -18 * gb)
        XCTAssertEqual(spike.delay, "40s later")
        XCTAssertEqual(spike.id, notes.first?.id)
    }

    func testReturnContinuesPastEightyPercentButDoesNotAbsorbNewChanges() {
        let notes = [note(0, 20, 120), note(15, -16, 104), note(30, -4, 100), note(45, -4, 96)]
        let events = TrendEvent.group(notes, samples: [])
        XCTAssertEqual(events.map(\.delta), [20 * gb, -4 * gb])
        XCTAssertEqual(events.first?.reversal, -20 * gb)
        XCTAssertEqual(events.first?.delay, "30s later")
    }

    func testCompactedWeekShowsSameNetAndRunwayAsTheChart() throws {
        let week = TimeWindow.d7.durationSeconds
        let points = [point(300, 100), point(week, 105)]
        let notes = [note(-1, 10, 110), note(0, 8, 118), note(60, -18, 100)]
        let change = try XCTUnwrap(DeltaEngine.computeNetChange(
            trendPoints: points, annotations: Array(notes.dropFirst()),
            since: start, asOf: start.addingTimeInterval(week)
        ))
        let metrics = DeltaEngine.computeTrendMetrics(trendPoints: points, deltas7d: [], strictFreeBytes: 395 * gb,
                                                      annotations: notes)
        // Opening-slice median ignores the brief 118 GB spike at t=0 and anchors to 100 GB.
        XCTAssertEqual(change.baselineBytes, 100 * gb)
        XCTAssertEqual(change.deltaBytes, 5 * gb)
        XCTAssertEqual(metrics.netChangeBytes, change.deltaBytes)
        XCTAssertEqual(metrics.estimatedRunwayDays ?? 0, 395.0 / 5.0 * 7.0, accuracy: 0.01)
    }

    func testOpeningSpikeAtWindowBoundaryDoesNotFlipNetChange() throws {
        // Reproduces a 24h window that starts mid-spike (~890 GB), settles to 837 GB
        // overnight with hourly spikes, then rises permanently to 875 GB.
        let day = TimeWindow.h24.durationSeconds
        var points: [TrendPoint] = [
            point(0, 890),
            point(20, 888),
            point(45, 837)
        ]
        for minute in 2...14 {
            points.append(point(Double(minute) * 60, 837))
        }
        points.append(point(14 * 3600, 837))
        points.append(point(14 * 3600 + 60, 875))
        points.append(point(day, 875))

        let change = try XCTUnwrap(DeltaEngine.computeNetChange(
            trendPoints: points, since: start, asOf: start.addingTimeInterval(day)
        ))
        XCTAssertEqual(change.baselineBytes, 837 * gb)
        XCTAssertEqual(change.latestBytes, 875 * gb)
        XCTAssertEqual(change.deltaBytes, 38 * gb)
    }

    func testRecentChangeAtWindowEndIsReflectedImmediately() throws {
        let day = TimeWindow.h24.durationSeconds
        let points = (0..<10).map { point(Double($0) * 60, 500) }
            + [point(day - 60, 500), point(day, 480)]
        let change = try XCTUnwrap(DeltaEngine.computeNetChange(
            trendPoints: points, since: start, asOf: start.addingTimeInterval(day)
        ))
        XCTAssertEqual(change.baselineBytes, 500 * gb)
        XCTAssertEqual(change.latestBytes, 480 * gb)
        XCTAssertEqual(change.deltaBytes, -20 * gb)
    }

    func testSparseOrSingleReadingNetChangeFallback() throws {
        XCTAssertNil(DeltaEngine.computeNetChange(trendPoints: [point(0, 100)], since: start))
        let pair = try XCTUnwrap(DeltaEngine.computeNetChange(
            trendPoints: [point(0, 100), point(3600, 112)], since: start, asOf: start.addingTimeInterval(3600)
        ))
        XCTAssertEqual(pair.baselineBytes, 100 * gb)
        XCTAssertEqual(pair.deltaBytes, 12 * gb)
    }

    @MainActor
    func testViewModelTopBarAndTrendsShareSingleNetChangeSource() throws {
        let demo = DemoDataSource()
        let model = AppViewModel(source: demo)
        for window in [TimeWindow.h2, .h24, .d7] {
            model.window = window
            let start = demo.snapshot.timestamp.addingTimeInterval(-window.durationSeconds)
            let expected = try XCTUnwrap(model.netChange(since: start)).deltaBytes
            XCTAssertEqual(model.net, expected)
            if window == .d7 {
                let metrics = DeltaEngine.computeTrendMetrics(
                    trendPoints: demo.trendPoints, deltas7d: demo.deltas[.d7] ?? [],
                    strictFreeBytes: demo.snapshot.strictFreeBytes,
                    annotations: demo.trendAnnotations, asOf: demo.snapshot.timestamp
                )
                XCTAssertEqual(metrics.netChangeBytes, expected)
            }
        }
    }

    func testPinnedPartialReturnStillSelectsTheSpikeAfterMerging() throws {
        let notes = [note(0, 18, 118), note(15, -9, 109), note(30, -9, 100), note(400, 5, 105)]
        let partial = TrendEvent.group(Array(notes.prefix(2)), samples: [])
        let pin = try XCTUnwrap(partial.last).id
        let events = TrendEvent.group(notes, samples: [])
        XCTAssertEqual(events.firstIndex { $0.contains(pin) }, 0)
        XCTAssertEqual(events.last?.id, notes.last?.id)
    }

    func testSubthresholdTailCompletesARecordedPartialReturnOnlyWithinTheWindow() {
        let notes = [note(15, 4, 104), note(30, -3, 101)]
        let samples = [point(0, 100), point(15, 104), point(30, 101)]
        let events = TrendEvent.group(notes, samples: samples + [point(45, 100)])
        XCTAssertEqual(events.count, 1)
        XCTAssertEqual(events.first?.reversal, -4 * gb)
        XCTAssertEqual(events.first?.delay, "30s later")
        XCTAssertEqual(TrendEvent.group(notes, samples: samples + [point(320, 100)]).count, 2)
    }

    func testSavedEventRemainsReadableAcrossVersionsAndCompaction() throws {
        struct Legacy: Codable {
            let id: String
            let timestamp: Date
            let label: String
            let deltaBytes: Int64
            let isPositiveGrowth: Bool
        }
        let old = Legacy(id: "old", timestamp: start, label: "Storage growth", deltaBytes: 10 * gb, isPositiveGrowth: true)
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let decoded = try decoder.decode(TrendAnnotation.self, from: encoder.encode(old))
        XCTAssertNil(decoded.usedBytes)
        let recovery = note(45, -10, 100)
        let rollback = try decoder.decode(Legacy.self, from: encoder.encode(recovery))
        XCTAssertEqual(rollback.deltaBytes, -10 * gb)
        let history = TrendHistory(samples: [point(0, 110), point(3600, 104)], notes: [decoded, recovery])
        XCTAssertEqual(history.events.count, 1)
        XCTAssertEqual(history.events.first?.after, 100 * gb)
    }
}
