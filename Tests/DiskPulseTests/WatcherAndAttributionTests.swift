import Darwin
import Foundation
import XCTest
@testable import DiskPulseCore

final class WatcherAndAttributionTests: XCTestCase {
    func testBurstCoalescesToTwoProjectRoots() {
        let roots = ["/projects/one", "/projects/two"]
        let paths = roots.flatMap { root in (0..<100).map { "\(root)/file-\($0)" } }
        XCTAssertEqual(BurstCoalescer.coalesce(paths, watchedRoots: roots), roots)
        XCTAssertEqual(BurstCoalescer.coalesce(["/a/", "/a/b", "/ab", "/ab"]), ["/a", "/ab"])
    }

    func testLiveWatcherDeliversDirectoryAndEventID() async throws {
        let root = try temporaryDirectory()
        let resolved = try XCTUnwrap(realpath(root.path, nil))
        defer { free(resolved) }
        let expected = String(cString: resolved)
        let watcher = FSEventsWatcher()
        let received = expectation(description: "FSEvents batch for the monitored directory")
        try watcher.start(paths: [root.path]) { event in
            guard event.affectedRoots.contains(expected) else { return }
            XCTAssertGreaterThan(event.lastEventId, 0)
            XCTAssertGreaterThan(event.rawEventCount, 0)
            received.fulfill()
        }
        defer { watcher.stop() }
        try Data([42]).write(to: root.appendingPathComponent("changed"))
        await fulfillment(of: [received], timeout: 6)
    }

    func testLiveAttributionFindsCurrentProcess() async throws {
        let path = try temporaryDirectory().appendingPathComponent("open-file").path
        let fd = open(path, O_RDWR | O_CREAT, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let matches = await ProcessAttributionSampler().sampleOpenProcesses(forPaths: [path])
        let match = try XCTUnwrap(matches[path])
        XCTAssertEqual(match.pid, getpid())
        XCTAssertEqual(match.confidence, .observedOpen)
        XCTAssertNotNil(match.observedAt)
    }
}
