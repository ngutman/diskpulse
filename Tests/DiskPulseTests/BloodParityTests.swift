import XCTest
@testable import DiskPulseCore
import DiskPulseBlood

final class BloodParityTests: XCTestCase {
    func testBloodCoreVersion() {
        XCTAssertEqual(BloodRuntime.coreVersion, 1)
    }

    func testBloodScannerMatchesSwiftScannerOnTempTree() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dp-blood-parity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let subA = tempRoot.appendingPathComponent("alpha", isDirectory: true)
        let subB = tempRoot.appendingPathComponent("beta/nested", isDirectory: true)
        try FileManager.default.createDirectory(at: subA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: subB, withIntermediateDirectories: true)

        let f1 = subA.appendingPathComponent("file1.bin")
        let f2 = subB.appendingPathComponent("file2.bin")
        let fLink = subB.appendingPathComponent("file1-hardlink.bin")
        try Data(repeating: 0xAA, count: 65_536).write(to: f1)
        try Data(repeating: 0xBB, count: 131_072).write(to: f2)
        try FileManager.default.linkItem(at: f1, to: fLink)

        let opts = FileScanOptions(
            rootPath: tempRoot.path,
            volumeName: "TestVol",
            maxDetailDepth: 4,
            minSeparateNodeBytes: 1_024,
            maxTrackedLargeFiles: 10,
            excludedPrefixes: [],
            throttleIO: false
        )

        let swiftSummary = try await FastFileScanner().scan(options: opts, onProgress: nil)
        let bloodSummary = try await BloodFileScanner().scan(options: opts, onProgress: nil)

        XCTAssertEqual(bloodSummary.totalFilesVisited, swiftSummary.totalFilesVisited)
        XCTAssertEqual(bloodSummary.totalAllocatedBytes, swiftSummary.totalAllocatedBytes)
        XCTAssertEqual(bloodSummary.totalLogicalBytes, swiftSummary.totalLogicalBytes)
        XCTAssertEqual(bloodSummary.hardLinkSavedBytes, swiftSummary.hardLinkSavedBytes)
        XCTAssertEqual(bloodSummary.datalessFileCount, swiftSummary.datalessFileCount)
    }

    func testBloodRuleEngineMatchesSwiftRuleEngine() {
        let home = "/Users/demo"
        let swiftEngine = RuleEngine(homeDirectory: home, enableGitContentInspection: false)
        let bloodEngine = BloodRuleEngine(homeDirectory: home, enableGitContentInspection: false)

        let paths: [(String, String)] = [
            ("/Users/demo/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", "Docker.raw"),
            ("/Users/demo/Library/Developer/Xcode/DerivedData", "DerivedData"),
            ("/Users/demo/.cache/huggingface/hub/models--demo--Llama-3-70B-GGUF", "Local LLM weights"),
            ("/Users/demo/Pictures/Photos Library.photoslibrary", "Photos Library.photoslibrary"),
            ("/Users/demo/Library/pnpm/store", "store"),
            ("/Users/demo/projects/web-app", "web-app"),
            ("/opt/homebrew/Cellar", "Cellar"),
            ("/private/var/db", "db"),
            ("/Users/demo/Documents/report.pdf", "report.pdf")
        ]

        for (path, display) in paths {
            let node = ScannedNode(
                path: path,
                displayName: display,
                allocatedBytes: 10_000_000,
                logicalBytes: 10_000_000,
                fileCount: 1,
                isDirectory: !display.contains(".")
            )
            let sw = swiftEngine.classify(node: node)
            let bl = bloodEngine.classify(node: node)
            XCTAssertEqual(bl.purpose, sw.purpose, "purpose mismatch for \(path)")
            XCTAssertEqual(bl.software, sw.software, "software mismatch for \(path)")
            XCTAssertEqual(bl.location, sw.location, "location mismatch for \(path)")
            XCTAssertEqual(bl.cleanup, sw.cleanup, "cleanup mismatch for \(path)")
            XCTAssertEqual(bl.name, sw.name, "name mismatch for \(path)")
            XCTAssertEqual(bl.flags, sw.flags, "flags mismatch for \(path)")
        }
    }

    func testBloodDeltaEngineMatchesSwiftDeltaEngine() throws {
        let now = Date()
        let items = DiskPulseFixtures.items(now: now)
        let baseline: [String: Int64] = Dictionary(uniqueKeysWithValues: items.enumerated().map { idx, item in
            (item.id, idx % 2 == 0 ? item.allocatedBytes - 1_000_000 : item.allocatedBytes + 500_000)
        })
        let swiftDeltas = DeltaEngine.computeDeltas(current: items, baseline: baseline, window: .h2, includeUnchanged: false)
        let bloodDeltas = try BloodDeltaAlertBridge.computeDeltas(current: items, baseline: baseline, includeUnchanged: false)

        XCTAssertEqual(bloodDeltas.count, swiftDeltas.count)
        for (bl, sw) in zip(bloodDeltas, swiftDeltas) {
            XCTAssertEqual(bl.id, sw.id)
            XCTAssertEqual(bl.delta_bytes, sw.deltaBytes)
            XCTAssertEqual(bl.previous_bytes, sw.previousBytes)
        }
    }
}
