import XCTest
import DiskPulseCore
@testable import DiskPulse

final class AlertHistoryTests: XCTestCase {
    private func event(_ rule: String, _ time: Double, active: Bool) -> AlertEvent {
        AlertEvent(ruleId: rule, triggeredAt: Date(timeIntervalSince1970: time), title: "Same name",
                   detail: "Original description", observedBytes: 123, isActive: active)
    }

    func testInterleavedTransitionsCountOncePerAlertNewestFirst() throws {
        let first = event("a", 1, active: true)
        let recovered = event("a", 61, active: false)
        let second = event("a", 80, active: true)
        let other = event("b", 30, active: true)
        let histories = AlertIncident.histories([first, second, other, recovered])
        let history = try XCTUnwrap(histories["a"])
        XCTAssertEqual(history.map(\.latest), [second, recovered])
        XCTAssertEqual(history.map(\.trigger), [second, first])
        XCTAssertNil(history.first?.duration)
        XCTAssertNotNil(history.last?.duration)
        XCTAssertEqual(histories["b"]?.map(\.latest), [other])
    }

    func testPartialHistoryKeepsUnmatchedRecoveryAndDoesNotInventDuration() throws {
        let orphan = event("a", 1, active: false)
        let trigger = event("a", 2, active: true)
        let recovery = event("a", 2, active: false)
        let history = try XCTUnwrap(AlertIncident.histories([recovery, trigger, orphan])["a"])
        XCTAssertEqual(history.map(\.latest), [recovery, orphan])
        XCTAssertEqual(history.first?.trigger, trigger)
        XCTAssertNil(history.last?.trigger)
        XCTAssertNil(history.last?.duration)
        XCTAssertTrue(AlertIncident.histories([]).isEmpty)
    }

    func testLegacyEventWithoutThresholdPreservesOriginalDetail() throws {
        let json = #"{"id":"old","ruleId":"a","triggeredAt":1,"title":"Usage","detail":"Triggered at 12 GB (threshold 10 GB).","observedBytes":12000000000,"isActive":true}"#
        let decoded = try JSONDecoder().decode(AlertEvent.self, from: Data(json.utf8))
        XCTAssertNil(decoded.thresholdBytes)
        XCTAssertEqual(decoded.detail, "Triggered at 12 GB (threshold 10 GB).")
    }

    @MainActor
    func testSnoozeAndDisableKeepHistoryWithoutRecordingRecovery() async throws {
        let source = DemoDataSource()
        let model = AppViewModel(source: source)
        var rule = try XCTUnwrap(source.alertRules.first)
        let original = source.alertEvents
        XCTAssertNotNil(model.activeEvent(for: rule))
        await source.snoozeAlert(ruleId: rule.id, minutes: 60)
        XCTAssertNil(model.activeEvent(for: try XCTUnwrap(source.alertRules.first)))
        rule.isEnabled = false
        await source.updateAlertRule(rule)
        XCTAssertNil(model.activeEvent(for: rule))
        XCTAssertEqual(source.alertEvents, original)
    }
}
