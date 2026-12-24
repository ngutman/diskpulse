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

    func testViewportZoomAnchorsAtCursorAndRespectsBounds() {
        let full = start...start.addingTimeInterval(TimeWindow.h24.durationSeconds)
        let base = TrendViewport(full: full)
        XCTAssertFalse(base.isZoomed)
        XCTAssertNil(base.persistedRange)

        // Zoom 4x anchored at 25% into the 24h window.
        let anchor = start.addingTimeInterval(6 * 3600)
        let zoomed = base.zoomed(by: 0.25, anchor: anchor)
        XCTAssertTrue(zoomed.isZoomed)
        XCTAssertEqual(zoomed.visibleSpan, 6 * 3600, accuracy: 0.1)
        let anchorFraction = anchor.timeIntervalSince(zoomed.visible.lowerBound) / zoomed.visibleSpan
        XCTAssertEqual(anchorFraction, 0.25, accuracy: 0.001)

        // Zooming past minimumSpan clamps to 5 minutes.
        let maxZoom = zoomed.zoomed(by: 0.0001, anchor: anchor)
        XCTAssertEqual(maxZoom.visibleSpan, TrendViewport.minimumSpan, accuracy: 0.1)
        XCTAssertFalse(maxZoom.canZoomIn)

        // Zooming back out past fullSpan snaps cleanly to unzoomed.
        let unzoomed = zoomed.zoomed(by: 10.0, anchor: anchor)
        XCTAssertFalse(unzoomed.isZoomed)
        XCTAssertNil(unzoomed.persistedRange)
    }

    func testViewportPanBrushRevealAndLivePollStability() {
        let full = start...start.addingTimeInterval(TimeWindow.h24.durationSeconds)
        let base = TrendViewport(full: full)

        // Brush-select a 1-hour slice.
        let t1 = start.addingTimeInterval(10 * 3600)
        let t2 = start.addingTimeInterval(11 * 3600)
        let brushed = base.selecting(t1...t2)
        XCTAssertEqual(brushed.visible, t1...t2)

        // Sub-minimum brush (1 min) expands symmetrically to minimumSpan (5 min).
        let tiny = base.selecting(t1...t1.addingTimeInterval(60))
        XCTAssertEqual(tiny.visibleSpan, TrendViewport.minimumSpan, accuracy: 0.1)

        // Panning past the left edge clamps to full.lowerBound while keeping the 1h span.
        let pannedLeft = brushed.panned(by: -20 * 3600)
        XCTAssertEqual(pannedLeft.visible.lowerBound, full.lowerBound)
        XCTAssertEqual(pannedLeft.visibleSpan, 3600, accuracy: 0.1)

        // Revealing an off-screen event centers it while preserving the 1h span.
        let targetEvent = start.addingTimeInterval(18 * 3600)
        let revealed = pannedLeft.revealing(targetEvent)
        XCTAssertEqual(revealed.visibleSpan, 3600, accuracy: 0.1)
        XCTAssertTrue(revealed.visible.contains(targetEvent))
        XCTAssertEqual(targetEvent.timeIntervalSince(revealed.visible.lowerBound), 1800, accuracy: 0.1)

        // Live poll extends `full` at the right edge; zoomed viewport stays anchored on the inspected slice.
        let extendedFull = start...start.addingTimeInterval(TimeWindow.h24.durationSeconds + 300)
        let afterLivePoll = TrendViewport(full: extendedFull, visible: revealed.persistedRange)
        XCTAssertEqual(afterLivePoll.visible, revealed.visible)
    }

    func testZoomEdgesFollowCompactedReadingsOutsideTheVisibleRange() {
        let history = TrendHistory(samples: [point(0, 100), point(1200, 100)],
                                   notes: [note(300, 12, 112), note(900, -12, 100)])
        let slice = history.slice(for: start.addingTimeInterval(450)...start.addingTimeInterval(750))
        XCTAssertEqual(slice.readings.map(\.bytes), [109 * gb, 103 * gb])
        XCTAssertTrue(slice.events.isEmpty)
    }

    func testZoomEdgesUseAdjacentPollsBeforeDownsampling() {
        let samples = (0...1000).map { point(Double($0), Int64(100 + $0 % 5)) }
        let history = TrendHistory(samples: samples, notes: [])
        let slice = history.slice(for: start.addingTimeInterval(1)...start.addingTimeInterval(998))
        XCTAssertEqual(slice.readings.first?.bytes, 101 * gb)
        XCTAssertEqual(slice.readings.last?.bytes, 103 * gb)
    }

    func testHistorySliceRestoresFullPollResolutionWithoutBridgingGaps() throws {
        // 1,200 polls at 30s cadence over 10 hours (exceeds the 180-point full-period cap).
        let denseSamples: [TrendPoint] = (0..<1200).map { i in
            let used: Int64 = 100 + Int64(i % 7)
            return point(Double(i) * 30, used)
        }
        let earlyNote = note(1500, 5, 105)
        let insideNote = note(10_800, 6, 106) // at t = 3h
        let history = TrendHistory(samples: denseSamples, notes: [earlyNote, insideNote])
        XCTAssertLessThanOrEqual(history.readings.count, 185)

        // Slice a 30-minute window (t = 10_200...12_000 -> 61 raw polls).
        let low = start.addingTimeInterval(10_200)
        let high = start.addingTimeInterval(12_000)
        let slice = history.slice(for: low...high)

        // Dynamic re-sampling recovers all ~61 polls inside the 30-minute window.
        XCTAssertGreaterThanOrEqual(slice.readings.count, 60)
        XCTAssertTrue(slice.readings.allSatisfy { $0.id >= low && $0.id <= high })
        XCTAssertEqual(slice.events.map(\.id), [insideNote.id])
        // Full-period events remain untouched.
        XCTAssertEqual(history.events.count, 2)

        // Verify slicing across a sleep gap never connects segments and clamps the gap range.
        let gapped = TrendHistory(samples: [point(0, 100), point(7200, 120)], notes: [])
        let gapSlice = gapped.slice(for: start.addingTimeInterval(600)...start.addingTimeInterval(6600))
        XCTAssertTrue(gapSlice.readings.isEmpty)
        XCTAssertEqual(gapSlice.gaps, [start.addingTimeInterval(600)..<start.addingTimeInterval(6600)])
    }
}
