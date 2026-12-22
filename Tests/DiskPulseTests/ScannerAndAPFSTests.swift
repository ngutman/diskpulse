import Darwin
import Foundation
import XCTest
@testable import DiskPulseCore

extension XCTestCase {
    func temporaryDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: directory) }
        return directory
    }
}

final class ScannerAndAPFSTests: XCTestCase {
    private func scan(_ directory: URL) async throws -> ScanSummary {
        try await FastFileScanner().scan(options: .init(rootPath: directory.path, minSeparateNodeBytes: 0))
    }

    func testSparseFileTracksPhysicalAndLogicalSize() async throws {
        let root = try temporaryDirectory()
        let path = root.appendingPathComponent("sparse").path
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(ftruncate(fd, 120_000_000), 0)
        let block = [UInt8](repeating: 42, count: 4096)
        XCTAssertEqual(write(fd, block, block.count), 4096)
        let result = try await scan(root)
        let file = try XCTUnwrap(result.nodes.first { $0.path == path })
        XCTAssertEqual(file.logicalBytes, 120_000_000)
        XCTAssertGreaterThan(file.allocatedBytes, 0)
        XCTAssertLessThan(file.allocatedBytes, 2_000_000)
        XCTAssertTrue(file.flags.contains(.sparse))
        let probe = await FastFileScanner().probeFiles(paths: [path])
        XCTAssertEqual(probe[path]?.allocatedBytes, file.allocatedBytes)
    }

    func testHardLinksCountPhysicalAllocationOnce() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("first")
        try Data(repeating: 7, count: 1_000_000).write(to: file)
        XCTAssertEqual(link(file.path, root.appendingPathComponent("second").path), 0)
        var metadata = stat()
        XCTAssertEqual(lstat(file.path, &metadata), 0)
        let physical = Int64(metadata.st_blocks) * 512
        let result = try await scan(root)
        XCTAssertEqual(result.totalAllocatedBytes, physical)
        XCTAssertGreaterThan(result.hardLinkSavedBytes, 0)
        XCTAssertEqual(result.hardLinkSavedBytes, physical)
        XCTAssertEqual(result.nodes.count, 2)
        XCTAssertTrue(result.nodes.allSatisfy { $0.flags.contains(.hardLinked) })
    }

    func testAPFSCloneAllocationAndSharedBlockCaveats() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("source")
        try Data(repeating: 23, count: 2_000_000).write(to: file)
        XCTAssertEqual(clonefile(file.path, root.appendingPathComponent("clone").path, 0), 0)
        let result = try await scan(root)
        XCTAssertEqual(result.totalLogicalBytes, 4_000_000)
        XCTAssertEqual(result.nodes.count, 2)
        XCTAssertTrue(result.nodes.allSatisfy { $0.allocatedBytes > 0 })
        XCTAssertEqual(result.totalAllocatedBytes, result.nodes.reduce(0) { $0 + $1.allocatedBytes })
        XCTAssertEqual(result.hardLinkSavedBytes, 0)
        for path in ["~/Library/pnpm/store", "~/.cache/uv"] {
            let item = RuleEngine().classify(node: .init(path: path, displayName: "Store",
                allocatedBytes: result.totalAllocatedBytes, logicalBytes: result.totalLogicalBytes))
            XCTAssertTrue(item.flags.contains(.cloneHeavy))
            XCTAssertTrue(item.apfsCaveat.contains("share blocks"))
        }
    }

    func testUnreadableDirectoryDoesNotAbortTraversal() async throws {
        let root = try temporaryDirectory()
        let locked = root.appendingPathComponent("locked")
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try Data([1]).write(to: root.appendingPathComponent("visible"))
        XCTAssertEqual(chmod(locked.path, 0), 0)
        defer { XCTAssertEqual(chmod(locked.path, 0o755), 0) }
        let result = try await scan(root)
        let entry = try XCTUnwrap(result.permissionLimited.first { $0.path == locked.path })
        XCTAssertTrue([EACCES, EPERM].contains(entry.errnoCode))
        XCTAssertEqual(result.totalFilesVisited, 1)
    }

    func testCloudPlaceholderNeedsOnlyMetadata() async throws {
        let root = try temporaryDirectory()
        let cloud = root.appendingPathComponent("CloudStorage")
        try FileManager.default.createDirectory(at: cloud, withIntermediateDirectories: false)
        let path = cloud.appendingPathComponent("offline").path
        let fd = open(path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(ftruncate(fd, 80_000_000), 0)
        XCTAssertEqual(close(fd), 0)
        XCTAssertEqual(chmod(path, 0), 0)
        defer { XCTAssertEqual(chmod(path, 0o600), 0) }
        let result = try await scan(root)
        XCTAssertEqual(result.datalessFileCount, 1)
        XCTAssertEqual(result.datalessLogicalBytes, 80_000_000)
        XCTAssertEqual(result.totalAllocatedBytes, 0)
        XCTAssertTrue(result.permissionLimited.isEmpty)
        XCTAssertTrue(try XCTUnwrap(result.nodes.first { $0.path == path }).flags.contains(.datalessCloud))
        XCTAssertTrue(result.trackedLargeMutableFiles.isEmpty)
        var info = stat()
        XCTAssertEqual(lstat(path, &info), 0)
        XCTAssertEqual(info.st_blocks, 0)
    }

    func testParseDiskutilBootContainer() throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Containers</key><array>
          <dict><key>ContainerReference</key><string>disk1</string><key>Internal</key><false/>
            <key>Volumes</key><array/></dict>
          <dict><key>ContainerReference</key><string>disk3</string>
            <key>CapacityCeiling</key><integer>994700000000</integer>
            <key>CapacityFree</key><integer>163300000000</integer>
            <key>Volumes</key><array>
              <dict><key>DeviceIdentifier</key><string>disk3s1</string><key>Name</key><string>Macintosh HD</string>
                <key>Roles</key><array><string>System</string></array><key>Sealed</key><true/>
                <key>CapacityInUse</key><integer>13800000000</integer></dict>
              <dict><key>DeviceIdentifier</key><string>disk3s5</string><key>Name</key><string>Data</string>
                <key>Roles</key><array><string>Data</string></array><key>FileVault</key><true/><key>Locked</key><false/>
                <key>MountPoint</key><string>/System/Volumes/Data</string>
                <key>CapacityInUse</key><integer>788900000000</integer></dict>
            </array></dict>
        </array></dict></plist>
        """
        let data = Data(xml.utf8)
        let snapshot = try APFSVolumeCollector.parseDiskutilAPFSPlist(data)
        XCTAssertEqual(snapshot.containerReference, "disk3")
        XCTAssertEqual(snapshot.capacityInUseBytes, 831_400_000_000)
        XCTAssertEqual(snapshot.strictFreeBytes, 163_300_000_000)
        XCTAssertEqual(snapshot.volumes.map(\.role), ["System", "Data"])
        XCTAssertEqual(snapshot.volumes.first?.isSealed, true)
        XCTAssertEqual(snapshot.volumes.last?.isFileVaultUnlocked, true)
        XCTAssertEqual(snapshot.volumes.last?.capacityConsumedBytes, 788_900_000_000)
        XCTAssertThrowsError(try APFSVolumeCollector.parseDiskutilAPFSPlist(data, targetContainerRef: "disk99"))
    }

    func testLiveContainerAndFreeSpace() async throws {
        let collector = APFSVolumeCollector()
        let snapshot = try await collector.collectContainerSnapshot()
        let quick = try await collector.collectQuickFreeSpace()
        XCTAssertFalse(snapshot.volumes.isEmpty)
        XCTAssertGreaterThan(snapshot.capacityInUseBytes, 0)
        XCTAssertGreaterThanOrEqual(snapshot.strictFreeBytes, 0)
        XCTAssertGreaterThan(quick.totalBytes, 0)
        XCTAssertTrue((0...quick.totalBytes).contains(quick.strictFreeBytes))
        XCTAssertGreaterThanOrEqual(quick.availableImportantBytes, 0)
    }
}
