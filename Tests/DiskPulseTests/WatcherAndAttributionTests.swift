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

    func testProtectedBoundaryDoesNotSwallowDescendantEventsWhenPreserved() {
        let home = "/System/Volumes/Data/Users/demo"
        let childDir = "/System/Volumes/Data/Users/demo/dp-usability-test"
        let nestedDir = "/System/Volumes/Data/Users/demo/dp-usability-test/sub"
        let coalesced = BurstCoalescer.coalesce(
            [home, childDir, nestedDir],
            watchedRoots: ["/System/Volumes/Data"],
            preserveProtectedBoundaryDescendants: true
        )
        XCTAssertTrue(coalesced.contains(home), "Direct-file change in ~ must still be kept")
        XCTAssertTrue(coalesced.contains(childDir), "Shallow ~ scan must not swallow child folder event")
        // Non-protected childDir still covers its own nestedDir if childDir is not a protected boundary
        // (here ~/dp-usability-test is depth 3 under /Users so it is also a protected top-level user dir,
        //  so nestedDir is preserved too; a deeper non-protected dir collapses normally)
        let project = "/System/Volumes/Data/Users/demo/projects/app/src"
        let projectNested = "/System/Volumes/Data/Users/demo/projects/app/src/deep"
        let projectCoalesced = BurstCoalescer.coalesce(
            [home, project, projectNested],
            watchedRoots: ["/System/Volumes/Data"],
            preserveProtectedBoundaryDescendants: true
        )
        XCTAssertEqual(projectCoalesced, [home, project])
    }

    func testLiveWatcherDeliversDirectoryAndEventID() async throws {
        let root = try temporaryDirectory()
        let resolved = try XCTUnwrap(realpath(root.path, nil))
        defer { free(resolved) }
        let expected = String(cString: resolved)
        let watcher = FSEventsWatcher(debounceSeconds: 0.1, streamLatency: 0.1)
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
