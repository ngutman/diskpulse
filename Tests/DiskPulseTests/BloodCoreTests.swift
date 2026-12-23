import XCTest
@testable import DiskPulseCore

final class BloodCoreTests: XCTestCase {
    func testBloodCoreVersion() {
        XCTAssertEqual(BloodRuntime.coreVersion, 1)
    }

    func testBloodScannerDeduplicatesHardLinksAndMeasuresAllocations() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("dp-blood-core-\(UUID().uuidString)", isDirectory: true)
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

        let summary = try await FastFileScanner().scan(options: opts, onProgress: nil)

        XCTAssertEqual(summary.totalFilesVisited, 3)
        XCTAssertEqual(summary.totalLogicalBytes, 65_536 + 131_072 + 65_536)
        XCTAssertEqual(summary.hardLinkSavedBytes, 65_536)
        XCTAssertEqual(summary.totalAllocatedBytes, 65_536 + 131_072)
        XCTAssertEqual(summary.datalessFileCount, 0)
    }

    func testBloodRuleEngineBatchClassification() {
        let engine = RuleEngine(homeDirectory: "/Users/demo", enableGitContentInspection: false)
        let nodes: [ScannedNode] = [
            ScannedNode(path: "/Users/demo/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", displayName: "Docker.raw", allocatedBytes: 10_000_000, logicalBytes: 10_000_000, fileCount: 1, isDirectory: false),
            ScannedNode(path: "/Users/demo/Library/Developer/Xcode/DerivedData", displayName: "DerivedData", allocatedBytes: 10_000_000, logicalBytes: 10_000_000, fileCount: 1, isDirectory: true),
            ScannedNode(path: "/Users/demo/.cache/huggingface/hub/models--demo--Llama-3-70B-GGUF", displayName: "Local LLM weights", allocatedBytes: 10_000_000, logicalBytes: 10_000_000, fileCount: 1, isDirectory: true)
        ]

        let batch = engine.classifyBatch(nodes)
        XCTAssertEqual(batch.count, 3)
        XCTAssertEqual(batch[0].software, "Docker")
        XCTAssertEqual(batch[0].purpose, .containersAndVMs)
        XCTAssertTrue(batch[0].flags.contains(.sparse))
        XCTAssertEqual(batch[1].software, "Xcode & developer tools")
        XCTAssertEqual(batch[1].purpose, .development)
        XCTAssertEqual(batch[2].software, "Local AI models")
        XCTAssertEqual(batch[2].purpose, .aiAndModels)
    }

    func testShallowDirectFilesOnlyNeverRecursesIntoSubdirectories() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dp-blood-shallow-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("Library/DeepFolder", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(repeating: 0x11, count: 4_096).write(to: root.appendingPathComponent("direct.txt"))
        try Data(repeating: 0x22, count: 1_048_576).write(to: nested.appendingPathComponent("huge-nested.bin"))

        var opts = FileScanOptions(
            rootPath: root.path,
            volumeName: "Data",
            maxDetailDepth: 4,
            minSeparateNodeBytes: 50_000_000,
            excludedPrefixes: [],
            throttleIO: false
        )
        opts.shallowDirectFilesOnly = true
        opts.parallelize = false

        let summary = try await FastFileScanner().scan(options: opts)
        XCTAssertEqual(summary.totalFilesVisited, 1, "shallow scan must not recurse into subdirectories")
        XCTAssertLessThan(summary.totalAllocatedBytes, 100_000, "nested 1 MiB file must not be double-counted")
        XCTAssertFalse(summary.nodes.contains { $0.displayName.hasPrefix("Data") },
                       "subtree scan must use folder basename, not volume name 'Data · other'")
    }

    func testOpaqueAppBundleEmitsAsSingleNodeAndNotRootRemainder() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("dp-blood-opaque-\(UUID().uuidString)", isDirectory: true)
        let appContents = root.appendingPathComponent("Applications/SampleApp.app/Contents/MacOS", isDirectory: true)
        try FileManager.default.createDirectory(at: appContents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        try Data(repeating: 0xAB, count: 262_144).write(to: appContents.appendingPathComponent("SampleApp"))
        try Data(repeating: 0xCD, count: 4_096).write(to: root.appendingPathComponent("root.txt"))

        let opts = FileScanOptions(
            rootPath: root.path,
            volumeName: "Data",
            maxDetailDepth: 5,
            minSeparateNodeBytes: 65_536,
            maxTrackedLargeFiles: 10,
            excludedPrefixes: [],
            throttleIO: false
        )

        let summary = try await FastFileScanner().scan(options: opts)
        let appPath = root.appendingPathComponent("Applications/SampleApp.app").path
        let appNode = summary.nodes.first { $0.path == appPath }
        XCTAssertNotNil(appNode, "Opaque .app bundle >= minSeparateNodeBytes must emit as its own node")
        XCTAssertEqual(appNode?.displayName, "SampleApp.app")
        XCTAssertGreaterThanOrEqual(appNode?.allocatedBytes ?? 0, 262_144)
        XCTAssertFalse(summary.nodes.contains { $0.path.hasPrefix(appPath + "/") },
                       "Opaque .app bundle must not emit separate child nodes inside the bundle")
        let rootNode = summary.nodes.first { $0.path == root.path }
        XCTAssertLessThan(rootNode?.allocatedBytes ?? 0, 65_536,
                          "Opaque .app bundle bytes must not spill into root remainder")

        // Incremental scan rooted directly at the opaque bundle must match full scan parity
        var incOpts = FileScanOptions(
            rootPath: appPath,
            volumeName: "Data",
            maxDetailDepth: 5,
            minSeparateNodeBytes: 65_536,
            maxTrackedLargeFiles: 10,
            excludedPrefixes: [],
            throttleIO: false
        )
        incOpts.parallelize = false
        let incSummary = try await FastFileScanner().scan(options: incOpts)
        XCTAssertEqual(incSummary.nodes.count, 1, "Incremental scan rooted at an opaque bundle must emit only the bundle node")
        XCTAssertEqual(incSummary.nodes.first?.path, appPath)
        XCTAssertEqual(incSummary.nodes.first?.displayName, "SampleApp.app")
        XCTAssertGreaterThanOrEqual(incSummary.nodes.first?.allocatedBytes ?? 0, 262_144)
    }

    func testIncrementalDepthZeroRollsUpSmallFilesIntoSingleFolderNode() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dp-blood-rollup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        for idx in 0..<25 {
            try Data(repeating: UInt8(idx), count: 4_096).write(to: dir.appendingPathComponent("tiny-\(idx).cache"))
        }

        var opts = FileScanOptions(
            rootPath: dir.path,
            volumeName: "Data",
            maxDetailDepth: 12,
            minSeparateNodeBytes: 50_000_000,
            maxTrackedLargeFiles: 0,
            excludedPrefixes: [],
            throttleIO: false
        )
        opts.parallelize = false

        let summary = try await FastFileScanner().scan(options: opts)
        XCTAssertEqual(summary.totalFilesVisited, 25)
        XCTAssertEqual(summary.nodes.count, 1, "Small direct files at depth 0 must roll into a single folder node")
        XCTAssertEqual(summary.nodes.first?.path, dir.path)
        XCTAssertEqual(summary.nodes.first?.fileCount, 25)
    }
}
