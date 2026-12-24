#if DEBUG
import XCTest
import os
@testable import DiskPulseCore
@testable import DiskPulse

/// Tiny, disposable files. Never use the user's Downloads or Trash, even on failure.
@MainActor final class CleanupE2ETests: XCTestCase {
    private let manager = FileManager.default
    private func fixture() throws -> URL {
        let home = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: home, withIntermediateDirectories: false)
        addTeardownBlock { try FileManager.default.removeItem(at: home) }
        for directory in ["Downloads", ".Trash"] {
            try manager.createDirectory(at: home.appendingPathComponent(directory), withIntermediateDirectories: false)
        }
        return home
    }

    @discardableResult
    private func write(_ home: URL, _ name: String, _ value: String = "fixture") throws -> URL {
        let url = home.appendingPathComponent(name)
        try Data(value.utf8).write(to: url)
        return url
    }

    private func prepare(_ home: URL) async -> CleanupSession {
        let session = CleanupSession(store: CleanupExecutor(fixtureHome: home.path))
        await session.load()
        for file in session.inventory.files { session.toggle(file.id) }
        await session.review()
        return session
    }

    func testExploreSelectionRequiresUnchangedIdentityAndFreshReview() async throws {
        let home = try fixture()
        let keep = try write(home, "Downloads/First.pkg")
        let swap = try write(home, "Downloads/Second.pkg")
        let excluded = try write(home, "Downloads/Excluded.pkg")
        let store = CleanupExecutor(fixtureHome: home.path, exclusions: ["~/Downloads/Excluded.pkg"])
        let paths = [keep, swap, excluded].map(\.path)
        let metadata = await FastFileScanner().probeFiles(paths: paths)
        func item(_ url: URL) throws -> ClassifiedItem {
            let info = try XCTUnwrap(metadata[url.path])
            return RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
                path: "/System/Volumes/Data" + url.path, displayName: url.lastPathComponent,
                allocatedBytes: info.allocatedBytes, logicalBytes: info.logicalBytes,
                isDirectory: false, modifiedAt: info.modifiedAt))
        }
        let first = await store.queue(try item(keep))
        let second = await store.queue(try item(swap))
        let skipped = await store.queue(try item(excluded))
        XCTAssertNil(skipped)
        let ids = try [XCTUnwrap(first).id, XCTUnwrap(second).id]
        let early = await store.check(ids[0])
        XCTAssertNotNil(early)
        try manager.moveItem(at: swap, to: home.appendingPathComponent("saved"))
        try write(home, "Downloads/Second.pkg")
        let session = CleanupSession(store: store, queued: Set(ids))
        await session.load()
        XCTAssertEqual(session.selected.map(\.id), [ids[0]])
        XCTAssertEqual(session.inventory.files.first?.id, ids[0])
        XCTAssertEqual(session.inventory.files.count, 2)
        XCTAssertTrue(session.inventory.notices.contains { $0.contains("unselected") })
        await session.execute(.trash)
        XCTAssertTrue(manager.fileExists(atPath: keep.path))
        await session.review()
        XCTAssertEqual(session.ready.map(\.id), [ids[0]])
        await session.execute(.trash)
        XCTAssertEqual(session.succeeded.map(\.id), [ids[0]])
        XCTAssertEqual(try Data(contentsOf: swap), Data("fixture".utf8))
        XCTAssertTrue(manager.fileExists(atPath: excluded.path))
    }

    func testTrashUnavailableDoesNotSelectPermanentDeletion() async throws {
        let home = try fixture()
        let source = try write(home, "Downloads/Safe.pkg")
        try manager.moveItem(at: home.appendingPathComponent(".Trash"), to: home.appendingPathComponent("elsewhere"))
        let session = await prepare(home)
        XCTAssertTrue(session.trashIssue?.contains("~/.Trash") == true)
        XCTAssertFalse(session.trashIssue?.contains("Full Disk Access") == true)
        await session.execute(.trash)
        await session.execute(.delete)
        XCTAssertEqual(session.step, .review)
        XCTAssertTrue(manager.fileExists(atPath: source.path))
        XCTAssertNil(session.operation)
        try manager.moveItem(at: home.appendingPathComponent("elsewhere"), to: home.appendingPathComponent(".Trash"))
        await session.review()
        XCTAssertNil(session.trashIssue)
        XCTAssertEqual(session.ready.count, 1)
        XCTAssertTrue(manager.fileExists(atPath: source.path))
        XCTAssertNil(session.operation)
        await session.execute(.trash)
        XCTAssertEqual(session.pendingTrash.count, 1)
    }

    func testTrashDoesNotNeedDirectoryListingForMoveOrRecovery() async throws {
        let home = try fixture()
        let trash = home.appendingPathComponent(".Trash")
        let original = try write(home, "Downloads/File.pkg")
        let neighbor = try write(home, ".Trash/File.pkg", "prior")
        try manager.setAttributes([.posixPermissions: 0o300], ofItemAtPath: trash.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: trash.path) }
        XCTAssertThrowsError(try manager.contentsOfDirectory(atPath: trash.path))
        let session = await prepare(home)
        XCTAssertNil(session.trashIssue)
        await session.execute(.trash)
        let moved = try XCTUnwrap(session.pendingTrash.first)
        XCTAssertNotEqual(session.trashPaths[moved.id], "~/.Trash/File.pkg")
        XCTAssertFalse(manager.fileExists(atPath: original.path))
        await session.execute(.restore)
        XCTAssertTrue(session.pendingTrash.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data("fixture".utf8))
        XCTAssertEqual(try Data(contentsOf: neighbor), Data("prior".utf8))
        let second = await prepare(home)
        await second.execute(.trash)
        second.confirmDeletion()
        await second.execute(.deleteFromTrash)
        XCTAssertEqual(second.succeeded.map(\.name), ["File.pkg"])
        XCTAssertEqual(try Data(contentsOf: neighbor), Data("prior".utf8))
    }

    func testDelayedMetadataUpdateOnlyAllowedAfterOurTrashMove() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/File.pkg")
        let trash = home.appendingPathComponent(".Trash/File.pkg")
        let initial = await prepare(home)
        XCTAssertEqual(setxattr(original.path, "com.diskpulse.test", "a", 1, 0, 0), 0)
        initial.confirmDeletion()
        await initial.execute(.delete)
        XCTAssertTrue(initial.succeeded.isEmpty)
        let session = await prepare(home)
        await session.execute(.trash)
        XCTAssertEqual(setxattr(trash.path, "com.diskpulse.test", "b", 1, 0, 0), 0)
        await session.execute(.restore)
        XCTAssertEqual(session.succeeded.map(\.name), ["File.pkg"])
        XCTAssertEqual(try Data(contentsOf: original), Data("fixture".utf8))
    }

    private nonisolated static func rewriteKeepingSizeAndMtime(_ url: URL) throws {
        var original = stat()
        XCTAssertEqual(lstat(url.path, &original), 0)
        let handle = try FileHandle(forWritingTo: url)
        try handle.write(contentsOf: Data("edited!".utf8))
        try handle.close()
        var times = [original.st_atimespec, original.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW), 0)
    }

    func testWriteDuringClaimWithRestoredSizeAndMtimeBlocksDeletion() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/File.pkg")
        let store = CleanupExecutor(fixtureHome: home.path) {
            try Self.rewriteKeepingSizeAndMtime(original)
        }
        let session = CleanupSession(store: store)
        await session.load()
        session.toggle(try XCTUnwrap(session.inventory.files.first?.id))
        await session.review()
        session.confirmDeletion()
        await session.execute(.delete)
        XCTAssertTrue(session.succeeded.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data("edited!".utf8))
    }

    func testTrashWriteWithRestoredSizeAndMtimeBlocksDeletion() async throws {
        let home = try fixture()
        try write(home, "Downloads/File.pkg")
        let trash = home.appendingPathComponent(".Trash/File.pkg")
        let session = await prepare(home)
        await session.execute(.trash)
        session.confirmDeletion()
        try Self.rewriteKeepingSizeAndMtime(trash)
        await session.execute(.deleteFromTrash)
        XCTAssertTrue(session.succeeded.isEmpty)
        await session.recheckTrash()
        XCTAssertTrue(session.ready.isEmpty)
        XCTAssertEqual(try Data(contentsOf: trash), Data("edited!".utf8))
    }

    func testTrashAccessRevokedAfterReviewDoesNotDeleteOrLeaveClaim() async throws {
        let home = try fixture()
        let trash = home.appendingPathComponent(".Trash")
        let file = try write(home, "Downloads/Protected.pkg")
        let session = await prepare(home)
        XCTAssertNil(session.trashIssue)
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: trash.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: trash.path) }
        await session.execute(.trash)
        XCTAssertEqual(session.issues.count, 1)
        XCTAssertTrue(session.succeeded.isEmpty)
        XCTAssertTrue(session.pendingTrash.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data("fixture".utf8))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: file.deletingLastPathComponent().path), ["Protected.pkg"])
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: trash.path).isEmpty)
    }

    func testTrashLinkSwappedAfterReviewIsRejected() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/File.pkg")
        let trash = home.appendingPathComponent(".Trash")
        let elsewhere = home.appendingPathComponent("other")
        let session = await prepare(home)
        try manager.moveItem(at: trash, to: elsewhere)
        try manager.createSymbolicLink(at: trash, withDestinationURL: elsewhere)
        await session.execute(.trash)
        XCTAssertTrue(session.succeeded.isEmpty)
        XCTAssertTrue(try manager.contentsOfDirectory(atPath: elsewhere.path).isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data("fixture".utf8))
    }

    func testTrashCollisionDeletesOnlyDisambiguatedFile() async throws {
        let home = try fixture()
        let existing = try write(home, ".Trash/File.pkg", "prior")
        try write(home, "Downloads/File.pkg")
        let session = await prepare(home)
        await session.execute(.trash)
        let moved = try XCTUnwrap(session.pendingTrash.first)
        let target = try XCTUnwrap(session.trashPaths[moved.id])
        XCTAssertNotEqual(target, "~/.Trash/File.pkg")
        session.confirmDeletion()
        await session.execute(.deleteFromTrash)
        XCTAssertEqual(session.succeeded.map(\.id), [moved.id])
        XCTAssertEqual(try Data(contentsOf: existing), Data("prior".utf8))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: home.appendingPathComponent(".Trash").path), ["File.pkg"])
    }

    func testSmallInstallerInExploreUsesExistingMetadataAndKeepsTotals() async throws {
        let home = try fixture()
        try write(home, "Downloads/Small.pkg")
        try write(home, "Downloads/Ignore.txt")
        var options = FileScanOptions(rootPath: NSHomeDirectory() + "/Downloads")
        options.filesystemRoot = home.appendingPathComponent("Downloads").path
        let result = try await FastFileScanner().scan(options: options)
        XCTAssertTrue(result.nodes.contains { $0.displayName == "Small.pkg" })
        XCTAssertFalse(result.nodes.contains { $0.displayName == "Ignore.txt" })
        XCTAssertEqual(result.totalAllocatedBytes, result.nodes.reduce(0) { $0 + $1.allocatedBytes })
    }

    func testDiscoveryWarnsOnlyWhenAnEntryWasOmitted() async throws {
        let home = try fixture()
        try write(home, "Downloads/File.pkg")
        let store = CleanupExecutor(fixtureHome: home.path)
        await store.setLimits(entries: 1, projects: 10)
        let exact = await store.discover()
        XCTAssertEqual(exact.files.count, 1)
        XCTAssertFalse(exact.notices.contains { $0.contains("limited") })
        try write(home, "Downloads/Another.pkg")
        let over = await store.discover()
        XCTAssertEqual(over.files.count, 1)
        XCTAssertTrue(over.notices.contains { $0.contains("limited") })
    }

    func testIndependentBudgetsAndExplicitQueueOutsideProjectLimit() async throws {
        let home = try fixture()
        for i in 0..<4 { try write(home, "Downloads/Other-\(i).txt") }
        let packages = CleanupCategory.packages.root
        let logs = CleanupCategory.logs.root + "/App-abc/Logs/Build"
        for path in [packages, logs] {
            try manager.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        try write(home, packages + "/" + String(repeating: "a", count: 64) + "--tool.bottle.tar.gz")
        let log = try write(home, logs + "/" + UUID().uuidString + ".xcactivitylog")
        let metadata = await FastFileScanner().probeFiles(paths: [log.path])
        let info = try XCTUnwrap(metadata[log.path])
        let item = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(path: log.path,
            displayName: log.lastPathComponent, allocatedBytes: info.allocatedBytes, logicalBytes: info.logicalBytes,
            isDirectory: false, modifiedAt: info.modifiedAt))
        let store = CleanupExecutor(fixtureHome: home.path)
        await store.setLimits(entries: 2, projects: 0)
        let queued = await store.queue(item)
        let id = try XCTUnwrap(queued?.id)
        let session = CleanupSession(store: store, queued: [id])
        await session.load()
        XCTAssertEqual(session.selected.map(\.id), [id])
        XCTAssertEqual(session.selected.first?.project, "App-abc")
        XCTAssertEqual(session.groups[.packages]?.count, 1)
        XCTAssertTrue(session.inventory.notices.contains { $0.contains("limited") })
        await store.unqueue(id)
        let next = await store.discover()
        XCTAssertFalse(next.files.contains { $0.id == id })
    }

    func testReviewSharesImageProbeAndExecutionChecksAgain() async throws {
        let home = try fixture()
        let files = try (0..<4).map { try write(home, "Downloads/Test-\($0).dmg") }
        let store = CleanupExecutor(fixtureHome: home.path)
        let probes = OSAllocatedUnfairLock(initialState: 0)
        await store.setImageProbe {
            probes.withLock { $0 += 1 }
            try? await Task.sleep(for: .milliseconds(100))
            return []
        }
        let session = CleanupSession(store: store)
        await session.load()
        for file in session.inventory.files { session.toggle(file.id) }
        await session.review()
        XCTAssertEqual(probes.withLock { $0 }, 1)
        XCTAssertEqual(session.ready.count, 4)
        await store.setImageProbe { files.map(\.path) }
        await session.execute(.trash)
        XCTAssertTrue(session.succeeded.isEmpty)
        XCTAssertEqual(session.issues.count, 4)
        XCTAssertTrue(session.issues.values.allSatisfy { $0.contains("Eject") })
        await store.setImageProbe { nil }
        let issue = await store.check(try XCTUnwrap(session.inventory.files.first?.id))
        XCTAssertTrue(issue?.contains("verify mounted") == true)
        for file in files { XCTAssertTrue(manager.fileExists(atPath: file.path)) }
    }

    func testCancelledCheckCannotAuthorizeAnOperation() async throws {
        let home = try fixture()
        let file = try write(home, "Downloads/Test.dmg")
        let store = CleanupExecutor(fixtureHome: home.path)
        let list = await store.discover()
        let id = try XCTUnwrap(list.files.first?.id)
        let started = OSAllocatedUnfairLock(initialState: false)
        await store.setImageProbe {
            started.withLock { $0 = true }
            try? await Task.sleep(for: .milliseconds(100))
            return []
        }
        let task = Task { await store.check(id) }
        while !started.withLock({ $0 }) { await Task.yield() }
        task.cancel()
        let issue = await task.value
        XCTAssertNotNil(issue)
        let refused = await store.perform(.trash, id: id)
        XCTAssertTrue(refused?.contains("Review") == true)
        XCTAssertTrue(manager.fileExists(atPath: file.path))
    }

    /// Opt in with CLEANUP_BENCHMARK=1 to time real APFS and image checks on four disposable files.
    func testFourFileBenchmark() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLEANUP_BENCHMARK"] == "1", "Opt-in timing run")
        let clock = ContinuousClock()
        for index in 1...7 {
            for ext in ["pkg", "dmg"] {
                let home = try fixture()
                for n in 1...4 { try write(home, "Downloads/Benchmark-\(n).\(ext)") }
                let session = CleanupSession(store: CleanupExecutor(fixtureHome: home.path))
                await session.load()
                for file in session.inventory.files { session.toggle(file.id) }
                let start = clock.now
                await session.review()
                let reviewed = clock.now
                XCTAssertEqual(session.ready.count, 4, "\(session.issues)")
                session.confirmDeletion()
                let confirmed = clock.now
                await session.execute(.delete)
                let finished = clock.now
                XCTAssertEqual(session.succeeded.count, 4, "\(session.issues)")
                XCTAssertNotNil(session.change)
                func ms(_ duration: Duration) -> Int { Int(duration / .milliseconds(1)) }
                print("BENCH \(ext) \(index) review_ms=\(ms(reviewed - start)) delete_ms=\(ms(finished - confirmed))")
            }
        }
    }

    func testConfirmedDeletionKeepsUnselectedAndSkipsReplacement() async throws {
        let home = try fixture()
        let first = try write(home, "Downloads/First.pkg")
        let second = try write(home, "Downloads/Second.pkg")
        let kept = try write(home, "Downloads/Keep.pkg")
        let session = CleanupSession(store: CleanupExecutor(fixtureHome: home.path))
        await session.load()
        for file in session.inventory.files where file.name != "Keep.pkg" { session.toggle(file.id) }
        await session.review()
        XCTAssertEqual(session.ready.count, 2, "\(session.issues)")
        await session.execute(.delete)
        XCTAssertTrue(manager.fileExists(atPath: first.path))
        session.confirmDeletion()
        try manager.moveItem(at: second, to: home.appendingPathComponent("saved"))
        try write(home, "Downloads/Second.pkg", "replacement")
        await session.execute(.delete)
        XCTAssertEqual(session.succeeded.map(\.name), ["First.pkg"], "\(session.issues)")
        XCTAssertFalse(manager.fileExists(atPath: first.path))
        XCTAssertEqual(try Data(contentsOf: second), Data("replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: kept), Data("fixture".utf8))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: home.appendingPathComponent("Downloads").path).count, 2)
    }

    func testTrashRestoreAndScopedPermanentRemoval() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/Studio.dmg")
        let unrelated = try write(home, ".Trash/Unrelated.pkg")
        let trashed = home.appendingPathComponent(".Trash/Studio.dmg")
        let session = await prepare(home)
        await session.execute(.trash)
        XCTAssertEqual(session.step, .trash, "\(session.issues)")
        XCTAssertFalse(manager.fileExists(atPath: original.path))
        XCTAssertTrue(manager.fileExists(atPath: trashed.path))
        await session.execute(.restore)
        XCTAssertEqual(try Data(contentsOf: original), Data("fixture".utf8))
        let second = await prepare(home)
        await second.execute(.trash)
        second.confirmDeletion()
        await second.execute(.deleteFromTrash)
        XCTAssertEqual(second.succeeded.count, 1, "\(second.issues)")
        XCTAssertFalse(manager.fileExists(atPath: trashed.path))
        XCTAssertTrue(manager.fileExists(atPath: unrelated.path))
    }

    func testPutBackNeverOverwritesAndTrashReplacementSurvives() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/File.pkg")
        let session = await prepare(home)
        await session.execute(.trash)
        try write(home, "Downloads/File.pkg", "new")
        await session.execute(.restore)
        XCTAssertEqual(session.issues.count, 1)
        XCTAssertEqual(try Data(contentsOf: original), Data("new".utf8))
        let trash = home.appendingPathComponent(".Trash/File.pkg")
        XCTAssertEqual(try Data(contentsOf: trash), Data("fixture".utf8))
        let next = await prepare(home)
        await next.execute(.trash)
        let moved = try XCTUnwrap(next.succeeded.first)
        let uniquePath = try XCTUnwrap(next.trashPaths[moved.id])
        XCTAssertNotEqual(uniquePath, "~/.Trash/File.pkg")
        XCTAssertEqual(try Data(contentsOf: trash), Data("fixture".utf8))
        await next.execute(.restore)
        XCTAssertTrue(next.trashPaths.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data("new".utf8))
        try manager.moveItem(at: trash, to: home.appendingPathComponent("saved"))
        let last = await prepare(home)
        await last.execute(.trash)
        last.confirmDeletion()
        try manager.moveItem(at: trash, to: home.appendingPathComponent("saved2"))
        try write(home, ".Trash/File.pkg", "another")
        await last.execute(.deleteFromTrash)
        XCTAssertTrue(last.succeeded.isEmpty)
        await last.recheckTrash()
        XCTAssertEqual(last.step, .finished)
        XCTAssertTrue(last.ready.isEmpty)
        XCTAssertEqual(try Data(contentsOf: trash), Data("another".utf8))
    }

    func testRetryOnlyUnresolvedTrashAfterCollision() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/Retry.pkg")
        try write(home, "Downloads/Restored.pkg")
        let session = await prepare(home)
        await session.execute(.trash)
        try write(home, "Downloads/Retry.pkg", "collision")
        await session.execute(.restore)
        XCTAssertEqual(session.succeeded.map(\.name), ["Restored.pkg"])
        XCTAssertEqual(session.pendingTrash.map(\.name), ["Retry.pkg"])
        try manager.moveItem(at: original, to: home.appendingPathComponent("saved"))
        await session.recheckTrash()
        XCTAssertEqual(session.ready.map(\.name), ["Retry.pkg"])
        await session.execute(.restore)
        XCTAssertTrue(session.pendingTrash.isEmpty)
        XCTAssertTrue(session.issues.isEmpty)
        XCTAssertEqual(try Data(contentsOf: original), Data("fixture".utf8))
    }

    func testSettingsRevokeOpenConfirmation() async throws {
        let home = try fixture()
        let target = try write(home, "Downloads/File.pkg")
        let model = AppViewModel(source: DemoDataSource())
        let defaults = UserDefaults.standard
        let old = defaults.object(forKey: AppViewModel.excludedPathsKey)
        defer { defaults.set(old, forKey: AppViewModel.excludedPathsKey) }
        model.excludedPaths = []
        let session = await prepare(home)
        model.cleanup = session
        session.confirmDeletion()
        XCTAssertTrue(model.addExcludedPath("~/Downloads"))
        XCTAssertEqual(session.step, .choose)
        XCTAssertTrue(session.selection.isEmpty)
        await session.execute(.delete)
        XCTAssertTrue(manager.fileExists(atPath: target.path))
    }

    func testExclusionAfterClaimRollsBackAndRequiresFreshConsent() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/File.pkg")
        let trash = home.appendingPathComponent(".Trash/File.pkg")
        let store = CleanupExecutor(fixtureHome: home.path)
        let session = CleanupSession(store: store)
        await session.load()
        session.toggle(try XCTUnwrap(session.inventory.files.first?.id))
        await session.review()
        await session.execute(.trash)
        session.confirmDeletion()
        session.updateExclusions(["~/.Trash"])
        await session.execute(.deleteFromTrash)
        await session.recheckTrash()
        XCTAssertTrue(session.ready.isEmpty)
        session.updateExclusions([])
        await session.recheckTrash()
        session.confirmDeletion()
        let exclusions = store.exclusions
        await store.setBeforeUnlink { exclusions.update([original.path]) }
        await session.execute(.deleteFromTrash)
        XCTAssertTrue(session.issues.values.first?.contains("returned to Trash") == true)
        XCTAssertFalse(manager.fileExists(atPath: original.path))
        XCTAssertEqual(try Data(contentsOf: trash), Data("fixture".utf8))
        await session.recheckTrash()
        XCTAssertTrue(session.ready.isEmpty)
        session.updateExclusions([])
        await session.recheckTrash()
        XCTAssertEqual(session.ready.map(\.name), ["File.pkg"])
        await session.execute(.deleteFromTrash)
        XCTAssertTrue(manager.fileExists(atPath: trash.path))
        await session.execute(.restore)
        XCTAssertEqual(try Data(contentsOf: original), Data("fixture".utf8))
    }

    func testBusyTrashRollbackIdentifiesTrash() async throws {
        try await busyTrashRollbackIdentifiesTrash(legacy: true)
        try await busyTrashRollbackIdentifiesTrash(legacy: false)
    }

    private func busyTrashRollbackIdentifiesTrash(legacy: Bool) async throws {
        let home = try fixture()
        try write(home, "Downloads/File.pkg")
        let trash = home.appendingPathComponent(".Trash/File.pkg")
        let handle = OSAllocatedUnfairLock<FileHandle?>(initialState: nil)
        let store = CleanupExecutor(fixtureHome: home.path) {
            if FileManager.default.fileExists(atPath: trash.path) {
                try handle.withLock { $0 = try FileHandle(forReadingFrom: trash) }
            }
        }
        if legacy { await store.useLegacyCheck() }
        let list = await store.discover()
        let id = try XCTUnwrap(list.files.first?.id)
        let review = await store.check(id)
        XCTAssertNil(review)
        let move = await store.perform(.trash, id: id)
        XCTAssertNil(move)
        let issue = await store.perform(.deleteFromTrash, id: id)
        try handle.withLock { try $0?.close() }
        XCTAssertTrue(issue?.contains("returned to Trash") == true, "\(issue ?? "missing error")")
        XCTAssertTrue(manager.fileExists(atPath: trash.path))
        let retry = await store.check(id)
        XCTAssertNil(retry)
    }

    func testReplacementBetweenFinalCheckAndMoveIsReturnedIntact() async throws {
        let home = try fixture()
        let target = try write(home, "Downloads/Installer.pkg")
        let saved = home.appendingPathComponent("saved")
        let store = CleanupExecutor(fixtureHome: home.path) {
            try FileManager.default.moveItem(at: target, to: saved)
            try Data("substitute".utf8).write(to: target)
        }
        let inventory = await store.discover()
        let id = try XCTUnwrap(inventory.files.first?.id)
        let issue = await store.check(id)
        XCTAssertNil(issue)
        let error = await store.perform(.delete, id: id)
        XCTAssertTrue(error?.contains("changed during the move") == true, "\(error ?? "missing error")")
        XCTAssertEqual(try Data(contentsOf: target), Data("substitute".utf8))
        XCTAssertEqual(try Data(contentsOf: saved), Data("fixture".utf8))
    }

    func testPutBackDoesNotTrashANewDownloadAfterTheMove() async throws {
        let home = try fixture()
        let original = try write(home, "Downloads/Original.pkg")
        let saved = home.appendingPathComponent("saved")
        let trash = home.appendingPathComponent(".Trash/Original.pkg")
        let store = CleanupExecutor(fixtureHome: home.path)
        let list = await store.discover()
        let id = try XCTUnwrap(list.files.first?.id)
        let check = await store.check(id)
        XCTAssertNil(check)
        let move = await store.perform(.trash, id: id)
        XCTAssertNil(move)
        await store.setAfterMove {
            try? FileManager.default.moveItem(at: original, to: saved)
            try? Data("new download".utf8).write(to: original, options: .withoutOverwriting)
        }
        let issue = await store.perform(.restore, id: id)
        XCTAssertNotNil(issue)
        XCTAssertEqual(try Data(contentsOf: saved), Data("fixture".utf8))
        XCTAssertEqual(try Data(contentsOf: original), Data("new download".utf8))
        XCTAssertFalse(manager.fileExists(atPath: trash.path))
    }

    func testReviewPreservesRelocatedPutBackPath() async throws {
        let home = try fixture()
        try write(home, "Downloads/File.pkg")
        let downloads = home.appendingPathComponent("Downloads")
        let relocated = home.appendingPathComponent("saved")
        let store = CleanupExecutor(fixtureHome: home.path)
        let session = CleanupSession(store: store)
        await session.load()
        session.toggle(try XCTUnwrap(session.inventory.files.first?.id))
        await session.review()
        await session.execute(.trash)
        await store.setAfterMove { try? FileManager.default.moveItem(at: downloads, to: relocated) }
        await session.execute(.restore)
        let saved = relocated.appendingPathComponent("File.pkg")
        let issue = try XCTUnwrap(session.issues.values.first)
        XCTAssertTrue(issue.contains(saved.path))
        XCTAssertTrue(session.pendingTrash.isEmpty)
        await session.recheckTrash()
        XCTAssertEqual(session.issues.values.first, issue)
        XCTAssertTrue(session.ready.isEmpty)
        XCTAssertEqual(try Data(contentsOf: saved), Data("fixture".utf8))
    }

    func testParentRenamedDuringClaimRestoresThroughPinnedDirectory() async throws {
        let home = try fixture()
        try write(home, "Downloads/Original.pkg")
        let source = home.appendingPathComponent("Downloads")
        let saved = home.appendingPathComponent("saved")
        let store = CleanupExecutor(fixtureHome: home.path) {
            try FileManager.default.moveItem(at: source, to: saved)
            try FileManager.default.createDirectory(at: source, withIntermediateDirectories: false)
            try Data("new".utf8).write(to: source.appendingPathComponent("Original.pkg"))
        }
        let inventory = await store.discover()
        let id = try XCTUnwrap(inventory.files.first?.id)
        let check = await store.check(id)
        XCTAssertNil(check)
        let issue = await store.perform(.delete, id: id)
        XCTAssertNotNil(issue)
        XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("Original.pkg")), Data("fixture".utf8))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("Original.pkg")), Data("new".utf8))
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: saved.path), ["Original.pkg"])
    }

    func testParentMovedAfterClaimPreventsPermanentRemoval() async throws {
        let home = try fixture()
        try write(home, "Downloads/Original.pkg")
        let source = home.appendingPathComponent("Downloads")
        let saved = home.appendingPathComponent("saved")
        let store = CleanupExecutor(fixtureHome: home.path)
        await store.setBeforeUnlink { try? FileManager.default.moveItem(at: source, to: saved) }
        let list = await store.discover()
        let id = try XCTUnwrap(list.files.first?.id)
        let check = await store.check(id)
        XCTAssertNil(check)
        let issue = await store.perform(.delete, id: id)
        XCTAssertTrue(issue?.contains(saved.path) == true)
        XCTAssertEqual(try manager.contentsOfDirectory(atPath: saved.path), ["Original.pkg"])
        XCTAssertEqual(try Data(contentsOf: saved.appendingPathComponent("Original.pkg")), Data("fixture".utf8))
    }

    func testRollbackCollisionKeepsBothFilesAndRecoveryPath() async throws {
        let home = try fixture()
        try write(home, "Downloads/Original.pkg")
        let trash = home.appendingPathComponent(".Trash")
        let relocated = home.appendingPathComponent("relocated")
        let target = relocated.appendingPathComponent("Original.pkg")
        let store = CleanupExecutor(fixtureHome: home.path)
        let list = await store.discover()
        let id = try XCTUnwrap(list.files.first?.id)
        let check = await store.check(id)
        XCTAssertNil(check)
        let move = await store.perform(.trash, id: id)
        XCTAssertNil(move)
        await store.setBeforeUnlink {
            try? FileManager.default.moveItem(at: trash, to: relocated)
            try? Data("other".utf8).write(to: target, options: .withoutOverwriting)
        }
        let issue = await store.perform(.deleteFromTrash, id: id)
        let contents = try manager.contentsOfDirectory(atPath: relocated.path)
        let folder = try XCTUnwrap(contents.first { $0.hasPrefix(".diskpulse-") })
        let saved = relocated.appendingPathComponent(folder).appendingPathComponent("Original.pkg")
        XCTAssertTrue(issue?.contains(saved.path) == true)
        let retry = await store.check(id)
        XCTAssertEqual(retry, issue)
        let denied = await store.perform(.deleteFromTrash, id: id)
        XCTAssertNotNil(denied)
        XCTAssertEqual(try Data(contentsOf: saved), Data("fixture".utf8))
        XCTAssertEqual(try Data(contentsOf: target), Data("other".utf8))
    }

    func testRefusesDeletionIfOpenedAfterActivityCheck() async throws {
        try await refusesDeletionIfOpenedAfterActivityCheck(legacy: true)
        try await refusesDeletionIfOpenedAfterActivityCheck(legacy: false)
    }

    private func refusesDeletionIfOpenedAfterActivityCheck(legacy: Bool) async throws {
        let home = try fixture()
        let target = try write(home, "Downloads/Busy.pkg")
        let handle = OSAllocatedUnfairLock<FileHandle?>(initialState: nil)
        let store = CleanupExecutor(fixtureHome: home.path) {
            try handle.withLock { $0 = try FileHandle(forReadingFrom: target) }
        }
        if legacy { await store.useLegacyCheck() }
        let inventory = await store.discover()
        let id = try XCTUnwrap(inventory.files.first?.id)
        let check = await store.check(id)
        XCTAssertNil(check)
        let issue = await store.perform(.delete, id: id)
        try handle.withLock { try $0?.close() }
        XCTAssertNotNil(issue)
        XCTAssertEqual(try Data(contentsOf: target), Data("fixture".utf8))
    }

    func testOnlyScopedPackageDownloadsAndBuildLogsAreDiscovered() async throws {
        let home = try fixture()
        let packages = CleanupCategory.packages.root
        let builds = CleanupCategory.logs.root + "/Example-abc/Logs/Build"
        for path in [packages, builds, "Downloads/subfolder"] {
            try manager.createDirectory(at: home.appendingPathComponent(path), withIntermediateDirectories: true)
        }
        let package = try write(home, packages + "/" + String(repeating: "a", count: 64) + "--test.bottle.tar.gz")
        let log = try write(home, builds + "/" + UUID().uuidString + ".xcactivitylog")
        let protected = try write(home, builds + "/LogStoreManifest.plist")
        let nested = try write(home, "Downloads/subfolder/Nested.pkg")
        try write(home, packages + "/partial.tar.gz.incomplete")
        let session = await prepare(home)
        XCTAssertEqual(Set(session.ready.map(\.category)), [.packages, .logs])
        session.confirmDeletion()
        await session.execute(.delete)
        XCTAssertFalse(manager.fileExists(atPath: package.path))
        XCTAssertFalse(manager.fileExists(atPath: log.path))
        XCTAssertTrue(manager.fileExists(atPath: protected.path))
        XCTAssertTrue(manager.fileExists(atPath: nested.path))
    }

    func testLinksExclusionsOpenFilesAndSwappedParent() async throws {
        let home = try fixture()
        let other = try write(home, "personal")
        try manager.createSymbolicLink(at: home.appendingPathComponent("Downloads/link.pkg"), withDestinationURL: other)
        try manager.linkItem(at: other, to: home.appendingPathComponent("Downloads/hard.pkg"))
        try write(home, "Downloads/Private.pkg")
        let file = try write(home, "Downloads/Ready.pkg")
        let store = CleanupExecutor(fixtureHome: home.path, exclusions: ["~/Downloads/private.pkg"])
        let list = await store.discover()
        XCTAssertEqual(list.files.map(\.name), ["Ready.pkg"])
        let id = try XCTUnwrap(list.files.first?.id)
        let denied = await store.perform(.delete, id: id)
        XCTAssertNotNil(denied)
        let handle = try FileHandle(forReadingFrom: file)
        let busy = await store.check(id)
        XCTAssertNotNil(busy)
        try handle.close()
        let issue = await store.check(id)
        XCTAssertNil(issue)
        let folder = home.appendingPathComponent("Downloads")
        let saved = home.appendingPathComponent("old")
        try manager.moveItem(at: folder, to: saved)
        try manager.createSymbolicLink(at: folder, withDestinationURL: saved)
        let error = await store.perform(.delete, id: id)
        XCTAssertNotNil(error)
        XCTAssertEqual(try Data(contentsOf: file), Data("fixture".utf8))
        XCTAssertEqual(try Data(contentsOf: other), Data("fixture".utf8))
    }

    func testUserSelectedDiskImageEndToEndTrashRestoreAndPermanentDelete() async throws {
        let home = try fixture()
        let vmDir = ".tart/vms/diskpulse-bench-base"
        let otherDir = ".tart/vms/other-vm"
        for dir in [vmDir, otherDir] {
            try manager.createDirectory(at: home.appendingPathComponent(dir), withIntermediateDirectories: true)
        }
        let target = try write(home, vmDir + "/disk.img", "vm-disk-contents")
        let untouched = try write(home, otherDir + "/disk.img", "keep-me")
        let store = CleanupExecutor(fixtureHome: home.path)

        // Never auto-discovered before explicit user queuing.
        let initial = await store.discover()
        XCTAssertTrue(initial.files.isEmpty)

        // Simulate full-scan whole-second mtime precision (BloodNodeDTO drops nanoseconds).
        var st = stat()
        XCTAssertEqual(lstat(target.path, &st), 0)
        let wholeSecondModified = Date(timeIntervalSince1970: TimeInterval(st.st_mtimespec.tv_sec))
        let item = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "/System/Volumes/Data" + target.path,
            displayName: "disk.img",
            allocatedBytes: Int64(st.st_blocks) * 512,
            logicalBytes: Int64(st.st_size),
            isDirectory: false,
            modifiedAt: wholeSecondModified
        ))
        let queuedRaw = await store.queue(item)
        let queued = try XCTUnwrap(queuedRaw)
        XCTAssertEqual(queued.category, .selected)
        XCTAssertEqual(queued.path, "~/.tart/vms/diskpulse-bench-base/disk.img")

        let session = CleanupSession(store: store, category: .selected, queued: [queued.id])
        await session.load()
        XCTAssertEqual(session.selected.map(\.id), [queued.id])
        XCTAssertTrue(session.visibleCategories.contains(.selected))

        // Move to Trash, then Put Back, then permanently delete.
        await session.review()
        XCTAssertEqual(session.ready.map(\.id), [queued.id])
        await session.execute(.trash)
        XCTAssertFalse(manager.fileExists(atPath: target.path))
        XCTAssertEqual(session.pendingTrash.map(\.id), [queued.id])

        await session.execute(.restore)
        XCTAssertTrue(session.pendingTrash.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), Data("vm-disk-contents".utf8))

        // Re-queue and permanently delete.
        let store2 = CleanupExecutor(fixtureHome: home.path)
        let queued2Raw = await store2.queue(item)
        let queued2 = try XCTUnwrap(queued2Raw)
        let session2 = CleanupSession(store: store2, category: .selected, queued: [queued2.id])
        await session2.load()
        await session2.review()
        session2.confirmDeletion()
        await session2.execute(.delete)
        XCTAssertEqual(session2.succeeded.map(\.id), [queued2.id])
        XCTAssertFalse(manager.fileExists(atPath: target.path))
        XCTAssertEqual(try Data(contentsOf: untouched), Data("keep-me".utf8))
    }

    func testUserSelectedDiskImageBlockedWhenAttachedOrOpen() async throws {
        let home = try fixture()
        let vmDir = ".tart/vms/active-vm"
        try manager.createDirectory(at: home.appendingPathComponent(vmDir), withIntermediateDirectories: true)
        let target = try write(home, vmDir + "/disk.img", "running-vm-disk")
        let store = CleanupExecutor(fixtureHome: home.path)
        await store.setImageProbe { [target.path] }

        var st = stat()
        XCTAssertEqual(lstat(target.path, &st), 0)
        let item = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: target.path,
            displayName: "disk.img",
            allocatedBytes: Int64(st.st_blocks) * 512,
            logicalBytes: Int64(st.st_size),
            isDirectory: false
        ))
        let queuedRaw = await store.queue(item)
        let queued = try XCTUnwrap(queuedRaw)
        _ = await store.discover()

        // Blocked while attached as a disk image.
        let attachedIssue = await store.check(queued.id)
        XCTAssertEqual(attachedIssue, "Eject the mounted image first.")

        // Blocked while open by a process (e.g. VM runtime).
        await store.setImageProbe { [] }
        let handle = try FileHandle(forReadingFrom: target)
        let busyIssue = await store.check(queued.id)
        XCTAssertNotNil(busyIssue)
        try handle.close()

        // Passes once idle and unmounted.
        let readyIssue = await store.check(queued.id)
        XCTAssertNil(readyIssue)
    }

    func testExtensionlessUserSelectedFileTrashCollision() async throws {
        let home = try fixture()
        try manager.createDirectory(at: home.appendingPathComponent("scratch"), withIntermediateDirectories: false)
        let existing = try write(home, ".Trash/bigdump", "prior")
        let target = try write(home, "scratch/bigdump", "new-dump")
        let store = CleanupExecutor(fixtureHome: home.path)

        var st = stat()
        XCTAssertEqual(lstat(target.path, &st), 0)
        let item = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: target.path,
            displayName: "bigdump",
            allocatedBytes: Int64(st.st_blocks) * 512,
            logicalBytes: Int64(st.st_size),
            isDirectory: false
        ))
        let queuedRaw = await store.queue(item)
        let queued = try XCTUnwrap(queuedRaw)
        let session = CleanupSession(store: store, category: .selected, queued: [queued.id])
        await session.load()
        await session.review()
        await session.execute(.trash)
        let trashPath = try XCTUnwrap(session.trashPaths[queued.id])
        XCTAssertFalse(trashPath.hasSuffix("."), "Extensionless collision must not leave a trailing dot: \(trashPath)")
        XCTAssertNotEqual(trashPath, "~/.Trash/bigdump")
        session.confirmDeletion()
        await session.execute(.deleteFromTrash)
        XCTAssertEqual(session.succeeded.map(\.id), [queued.id])
        XCTAssertEqual(try Data(contentsOf: existing), Data("prior".utf8))
    }

    func testReadOnlyParentFailsDuringCheckAndSymlinksAreRejectedForSelectedFiles() async throws {
        let home = try fixture()
        let roDir = home.appendingPathComponent("readonly-vm")
        try manager.createDirectory(at: roDir, withIntermediateDirectories: true)
        let roFile = try write(home, "readonly-vm/disk.img", "immutable-parent")

        var st = stat()
        XCTAssertEqual(lstat(roFile.path, &st), 0)
        let roItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: roFile.path, displayName: "disk.img",
            allocatedBytes: Int64(st.st_blocks) * 512, logicalBytes: Int64(st.st_size), isDirectory: false
        ))
        let store = CleanupExecutor(fixtureHome: home.path)
        let queuedRaw = await store.queue(roItem)
        let queued = try XCTUnwrap(queuedRaw)
        _ = await store.discover()

        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roDir.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roDir.path) }
        let checkIssue = await store.check(queued.id)
        XCTAssertEqual(checkIssue, "Folder is read-only or not writable.")

        // Intermediate symlink and leaf symlink must both be rejected by queue(_:).
        let realDir = home.appendingPathComponent("real-dir")
        try manager.createDirectory(at: realDir, withIntermediateDirectories: true)
        let realTarget = try write(home, "real-dir/disk.img", "target")
        let symDir = home.appendingPathComponent("sym-dir")
        try manager.createSymbolicLink(at: symDir, withDestinationURL: realDir)
        let viaSymDir = symDir.appendingPathComponent("disk.img")
        let leafSym = realDir.appendingPathComponent("leaf-link.img")
        try manager.createSymbolicLink(at: leafSym, withDestinationURL: realTarget)

        var stReal = stat()
        XCTAssertEqual(lstat(realTarget.path, &stReal), 0)
        let symDirItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: viaSymDir.path, displayName: "disk.img",
            allocatedBytes: Int64(stReal.st_blocks) * 512, logicalBytes: Int64(stReal.st_size), isDirectory: false
        ))
        let leafSymItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: leafSym.path, displayName: "leaf-link.img",
            allocatedBytes: Int64(stReal.st_blocks) * 512, logicalBytes: Int64(stReal.st_size), isDirectory: false
        ))
        let symDirQueued = await store.queue(symDirItem)
        let leafSymQueued = await store.queue(leafSymItem)
        XCTAssertNil(symDirQueued)
        XCTAssertNil(leafSymQueued)
    }

    func testUncheckingSelectedFileAndReopeningDoesNotResurrectIt() async throws {
        let home = try fixture()
        let vmDir = ".tart/vms/reopen-test"
        try manager.createDirectory(at: home.appendingPathComponent(vmDir), withIntermediateDirectories: true)
        let target = try write(home, vmDir + "/disk.img", "payload")
        var st = stat()
        XCTAssertEqual(lstat(target.path, &st), 0)
        let item = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/" + vmDir + "/disk.img", displayName: "disk.img",
            allocatedBytes: Int64(st.st_blocks) * 512, logicalBytes: Int64(st.st_size), isDirectory: false
        ))

        let store = CleanupExecutor(fixtureHome: home.path)
        let draft = CleanupDraft(store: store, exclusions: [])
        let err = await draft.add(item)
        XCTAssertNil(err)
        XCTAssertEqual(draft.files.count, 1)

        // Simulate unchecking inside CleanupSession, dismissing (retain empty), and immediately reopening.
        draft.retain([])
        let reopened = CleanupSession(store: store, category: .selected, queued: [],
                                      beforeLoad: { await draft.drainUnqueues() })
        await reopened.load()
        XCTAssertTrue(reopened.groups[.selected, default: []].isEmpty)
        XCTAssertFalse(reopened.visibleCategories.contains(.selected))
        XCTAssertEqual(reopened.category, .installers)
    }

    func testCaseInsensitiveExclusionBlocksSelectedFile() async throws {
        let home = try fixture()
        let vmDir = ".tart/vms/case-test"
        try manager.createDirectory(at: home.appendingPathComponent(vmDir), withIntermediateDirectories: true)
        let target = try write(home, vmDir + "/disk.img", "payload")
        var st = stat()
        XCTAssertEqual(lstat(target.path, &st), 0)
        let item = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/" + vmDir + "/disk.img", displayName: "disk.img",
            allocatedBytes: Int64(st.st_blocks) * 512, logicalBytes: Int64(st.st_size), isDirectory: false
        ))
        let store = CleanupExecutor(fixtureHome: home.path, exclusions: ["~/.TART"])
        let queued = await store.queue(item)
        XCTAssertNil(queued)
    }

    func testDirectoryBundleTrashRestoreAndPermanentDelete() async throws {
        let home = try fixture()
        let appBundle = home.appendingPathComponent("Apps/Demo.app")
        let nestedDir = appBundle.appendingPathComponent("Contents/MacOS")
        let siblingBundle = home.appendingPathComponent("Apps/Keep.app")
        try manager.createDirectory(at: nestedDir, withIntermediateDirectories: true)
        try manager.createDirectory(at: siblingBundle, withIntermediateDirectories: true)
        let binary = try write(home, "Apps/Demo.app/Contents/MacOS/Demo", "macho-payload")
        let keepFile = try write(home, "Apps/Keep.app/keep.txt", "untouched")

        let item = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/Apps/Demo.app",
            displayName: "Demo.app",
            allocatedBytes: 12_288,
            logicalBytes: 12_288,
            isDirectory: true
        ))
        let store = CleanupExecutor(fixtureHome: home.path)
        let queuedRaw = await store.queue(item)
        let queued = try XCTUnwrap(queuedRaw)
        XCTAssertEqual(queued.category, .selected)
        XCTAssertTrue(queued.isDirectory)
        XCTAssertEqual(queued.caution?.tags.contains("App bundle"), true)

        // Move bundle to Trash and Put Back.
        let session = CleanupSession(store: store, category: .selected, queued: [queued.id])
        await session.load()
        await session.review()
        XCTAssertEqual(session.ready.map(\.id), [queued.id])
        await session.execute(.trash)
        XCTAssertFalse(manager.fileExists(atPath: appBundle.path))
        XCTAssertEqual(session.pendingTrash.map(\.id), [queued.id])

        await session.execute(.restore)
        XCTAssertTrue(session.pendingTrash.isEmpty)
        XCTAssertEqual(try Data(contentsOf: binary), Data("macho-payload".utf8))

        // Re-queue and permanently delete recursively.
        let store2 = CleanupExecutor(fixtureHome: home.path)
        let queued2Raw = await store2.queue(item)
        let queued2 = try XCTUnwrap(queued2Raw)
        let session2 = CleanupSession(store: store2, category: .selected, queued: [queued2.id])
        await session2.load()
        await session2.review()
        session2.confirmDeletion()
        await session2.execute(.delete)
        XCTAssertEqual(session2.succeeded.map(\.id), [queued2.id])
        XCTAssertFalse(manager.fileExists(atPath: appBundle.path))
        XCTAssertEqual(try Data(contentsOf: keepFile), Data("untouched".utf8))
    }

    func testProtectedGitAndOutsideHomeItemsCanBeQueuedAndDeletedWithCaution() async throws {
        let home = try fixture()
        let externalRoot = URL(fileURLWithPath: "/private/tmp").appendingPathComponent(UUID().uuidString)
        try manager.createDirectory(at: externalRoot, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: externalRoot) }

        let gitPackDir = home.appendingPathComponent("repo/.git/objects/pack")
        try manager.createDirectory(at: gitPackDir, withIntermediateDirectories: true)
        let gitPack = try write(home, "repo/.git/objects/pack/pack-abc.pack", "git-pack-bytes")
        let outsideFile = externalRoot.appendingPathComponent("runtime.dmg")
        try Data("external-runtime".utf8).write(to: outsideFile)

        var stGit = stat()
        XCTAssertEqual(lstat(gitPack.path, &stGit), 0)
        var stOut = stat()
        XCTAssertEqual(lstat(outsideFile.path, &stOut), 0)

        let engine = RuleEngine(homeDirectory: home.path)
        let gitItem = engine.classify(node: ScannedNode(
            path: gitPack.path, displayName: gitPack.lastPathComponent,
            allocatedBytes: Int64(stGit.st_blocks) * 512, logicalBytes: Int64(stGit.st_size),
            isDirectory: false
        ))
        let outItem = engine.classify(node: ScannedNode(
            path: outsideFile.path, displayName: outsideFile.lastPathComponent,
            allocatedBytes: Int64(stOut.st_blocks) * 512, logicalBytes: Int64(stOut.st_size),
            isDirectory: false
        ))

        let store = CleanupExecutor(fixtureHome: home.path)
        let qGitRaw = await store.queue(gitItem)
        let qOutRaw = await store.queue(outItem)
        let qGit = try XCTUnwrap(qGitRaw)
        let qOut = try XCTUnwrap(qOutRaw)
        XCTAssertEqual(qGit.caution?.tags.contains("Protected (.git)"), true)
        XCTAssertEqual(qGit.caution?.isOutsideHome, false)
        XCTAssertEqual(qOut.caution?.isOutsideHome, true)
        XCTAssertEqual(qOut.caution?.tags.contains("Outside ~/"), true)

        let session = CleanupSession(store: store, category: .selected, queued: [qGit.id, qOut.id])
        await session.load()
        await session.review()
        XCTAssertEqual(Set(session.ready.map(\.id)), Set([qGit.id, qOut.id]))
        session.confirmDeletion()
        await session.execute(.delete)
        XCTAssertEqual(Set(session.succeeded.map(\.id)), Set([qGit.id, qOut.id]))
        XCTAssertFalse(manager.fileExists(atPath: gitPack.path))
        XCTAssertFalse(manager.fileExists(atPath: outsideFile.path))
    }

    func testDirectorySafetyGuardsExclusionsSymlinksMountedImagesTypeSwapAndPreflight() async throws {
        let home = try fixture()

        // 1. Excluded child blocks queuing the ancestor directory.
        let projects = home.appendingPathComponent("Projects")
        try manager.createDirectory(at: projects.appendingPathComponent("keep-me"), withIntermediateDirectories: true)
        try write(home, "Projects/keep-me/secret.txt", "keep")
        let projectsItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/Projects", displayName: "Projects",
            allocatedBytes: 4096, logicalBytes: 4096, isDirectory: true
        ))
        let excludedStore = CleanupExecutor(fixtureHome: home.path, exclusions: ["~/Projects/keep-me"])
        let excludedQueued = await excludedStore.queue(projectsItem)
        XCTAssertNil(excludedQueued)

        // 2. Directory containing a symlink unlinks only the symlink, leaving external target untouched.
        let externalTarget = try write(home, "external-target.txt", "preserve-me")
        let symFolder = home.appendingPathComponent("WithSymlink")
        try manager.createDirectory(at: symFolder, withIntermediateDirectories: false)
        try manager.createSymbolicLink(at: symFolder.appendingPathComponent("link.txt"), withDestinationURL: externalTarget)
        let symFolderItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/WithSymlink", displayName: "WithSymlink",
            allocatedBytes: 4096, logicalBytes: 4096, isDirectory: true
        ))
        let symStore = CleanupExecutor(fixtureHome: home.path)
        let symQueuedRaw = await symStore.queue(symFolderItem)
        let symQueued = try XCTUnwrap(symQueuedRaw)
        let symSession = CleanupSession(store: symStore, category: .selected, queued: [symQueued.id])
        await symSession.load()
        await symSession.review()
        symSession.confirmDeletion()
        await symSession.execute(.delete)
        XCTAssertEqual(symSession.succeeded.map(\.id), [symQueued.id])
        XCTAssertFalse(manager.fileExists(atPath: symFolder.path))
        XCTAssertEqual(try Data(contentsOf: externalTarget), Data("preserve-me".utf8))

        // 3. Directory containing a mounted disk image is blocked during check.
        let vmFolder = home.appendingPathComponent("MountedVMs")
        try manager.createDirectory(at: vmFolder, withIntermediateDirectories: false)
        let dmg = try write(home, "MountedVMs/Active.dmg", "mounted-dmg")
        let vmFolderItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/MountedVMs", displayName: "MountedVMs",
            allocatedBytes: 4096, logicalBytes: 4096, isDirectory: true
        ))
        let mountStore = CleanupExecutor(fixtureHome: home.path)
        await mountStore.setImageProbe { [dmg.path] }
        let mountQueuedRaw = await mountStore.queue(vmFolderItem)
        let mountQueued = try XCTUnwrap(mountQueuedRaw)
        _ = await mountStore.discover()
        let mountIssue = await mountStore.check(mountQueued.id)
        XCTAssertEqual(mountIssue, "Eject the mounted image first.")

        // 4. File-to-directory swap between scan and queue(_:) is rejected.
        let swapped = home.appendingPathComponent("SwappedEntry")
        try manager.createDirectory(at: swapped, withIntermediateDirectories: false)
        let staleFileItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/SwappedEntry", displayName: "SwappedEntry",
            allocatedBytes: 4096, logicalBytes: 4096, isDirectory: false
        ))
        let swapStore = CleanupExecutor(fixtureHome: home.path)
        let swapQueued = await swapStore.queue(staleFileItem)
        XCTAssertNil(swapQueued)

        // 5. Mid-tree read-only subdirectory fails preflight before unlinking any siblings.
        let roParent = home.appendingPathComponent("PartialRO")
        let roSub = roParent.appendingPathComponent("locked-sub")
        try manager.createDirectory(at: roSub, withIntermediateDirectories: true)
        let sibling = try write(home, "PartialRO/aaa-sibling.txt", "must-survive")
        let nested = try write(home, "PartialRO/locked-sub/inside.txt", "locked")
        try manager.setAttributes([.posixPermissions: 0o500], ofItemAtPath: roSub.path)
        defer { try? manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: roSub.path) }

        let roItem = RuleEngine(homeDirectory: home.path).classify(node: ScannedNode(
            path: "~/PartialRO", displayName: "PartialRO",
            allocatedBytes: 8192, logicalBytes: 8192, isDirectory: true
        ))
        let roStore = CleanupExecutor(fixtureHome: home.path)
        let roQueuedRaw = await roStore.queue(roItem)
        let roQueued = try XCTUnwrap(roQueuedRaw)
        let roSession = CleanupSession(store: roStore, category: .selected, queued: [roQueued.id])
        await roSession.load()
        await roSession.review()
        roSession.confirmDeletion()
        await roSession.execute(.delete)
        XCTAssertTrue(roSession.succeeded.isEmpty)
        XCTAssertNotNil(roSession.issues[roQueued.id])
        XCTAssertEqual(try Data(contentsOf: sibling), Data("must-survive".utf8))
        XCTAssertEqual(try Data(contentsOf: nested), Data("locked".utf8))
    }

    func testRealIdleCheckDetectsOpenHandleViaSystemWideScan() async throws {
        let home = try fixture()
        let file = try write(home, "Downloads/Open.dmg", "payload")
        let store = CleanupExecutor(fixtureHome: home.path)
        await store.useRealIdleCheck()
        let session = CleanupSession(store: store)
        await session.load()
        let id = try XCTUnwrap(session.inventory.files.first?.id)
        session.toggle(id)

        let handle = try FileHandle(forReadingFrom: file)
        await session.review()
        XCTAssertTrue(session.ready.isEmpty)
        XCTAssertEqual(session.issues[id], "File in use or activity could not be checked.")
        try handle.close()

        session.back()
        await session.review()
        XCTAssertEqual(session.ready.map(\.id), [id])
    }
}
#endif
