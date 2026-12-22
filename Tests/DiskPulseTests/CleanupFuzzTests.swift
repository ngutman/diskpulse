import XCTest
@testable import DiskPulseCore
@testable import DiskPulse

private actor MemoryCleanup: CleanupStore {
    nonisolated let exclusions = CleanupExclusions()
    let files = CleanupDemo.sample.files
    var operations = [(CleanupAction, UUID)]()
    var paused = false
    var blocked: UUID?
    var failing: UUID?
    private var continuation: CheckedContinuation<Void, Never>?
    private var waiting = [CheckedContinuation<Void, Never>]()
    private(set) var checks = 0
    private(set) var readings = 0
    func resumeChecks() {
        paused = false
        for waiter in waiting { waiter.resume() }
        waiting.removeAll()
    }

    func configure(paused: Bool = false, blocked: UUID? = nil, failing: UUID? = nil) {
        self.paused = paused
        self.blocked = blocked
        self.failing = failing
    }

    private var waitingToQueue: CheckedContinuation<Void, Never>?
    var isQueuePaused: Bool { waitingToQueue != nil }
    func resumeQueue() { waitingToQueue?.resume(); waitingToQueue = nil }
    func queue(_ item: ClassifiedItem) async -> CleanupFile? {
        if paused { await withCheckedContinuation { waitingToQueue = $0 } }
        return files.first { $0.path == item.path }
    }
    func discover() -> CleanupInventory { CleanupDemo.sample }
    func check(_ id: UUID) async -> String? {
        checks += 1
        if paused { await withCheckedContinuation { waiting.append($0) } }
        return blocked == id ? "Busy" : nil
    }
    func perform(_ action: CleanupAction, id: UUID) async -> String? {
        operations.append((action, id))
        if paused { await withCheckedContinuation { continuation = $0 } }
        return failing == id ? "Changed" : nil
    }

    func resume() {
        paused = false
        continuation?.resume()
        continuation = nil
    }

    func reading() async -> CleanupReading? {
        readings += 1
        return CleanupReading(container: "disk", capacity: 100, free: operations.isEmpty ? 50 : 46)
    }
}

@MainActor final class CleanupFuzzTests: XCTestCase {
    private var seed: UInt64 {
        ProcessInfo.processInfo.environment["FUZZ_SEED"].flatMap(UInt64.init) ?? 0xD15C_5AFE
    }

    func testStatefulCleanupFuzz() async {
        var rng = SeededRNG(seed: seed)
        let files = CleanupDemo.sample.files
        for round in 0..<160 {
            let store = MemoryCleanup()
            let blocked = rng.pick(files).id
            let failed = rng.pick(files).id
            await store.configure(blocked: blocked, failing: failed)
            let session = CleanupSession(store: store)
            await session.load()
            for _ in 0..<48 {
                let oldStep = session.step
                let oldReady = session.ready.map(\.id)
                let prior = await store.operations.count
                let fromTrash = !session.pendingTrash.isEmpty
                switch rng.nextInt(13) {
                case 0, 1, 2: session.toggle(rng.pick(files).id)
                case 3: session.clear()
                case 4: await session.review()
                case 5: session.back()
                case 6: session.confirmDeletion()
                case 7: await session.execute(.trash)
                case 8: await session.execute(.delete)
                case 9: await session.execute(.restore)
                case 10: await session.recheckTrash()
                case 11: session.updateExclusions(rng.nextInt(2) == 0 ? ["~/Downloads"] : [])
                default: await session.execute(.deleteFromTrash)
                }
                let new = await store.operations.dropFirst(prior)
                if !new.isEmpty {
                    XCTAssertEqual(new.map(\.1), oldReady, "seed \(seed), round \(round)")
                    XCTAssertEqual(Set(oldReady).count, oldReady.count)
                    for (action, id) in new {
                        XCTAssertTrue(session.selection.contains(id))
                        XCTAssertNotEqual(id, blocked)
                        XCTAssertEqual(action.fromTrash, fromTrash)
                        XCTAssertEqual(oldStep, action.permanent ? .confirming : action == .trash ? .review : .trash)
                        if action.fromTrash { XCTAssertNotEqual(id, failed) }
                    }
                }
                XCTAssertFalse(session.succeeded.contains { $0.id == failed || $0.id == blocked })
                if session.step == .finished && session.pendingTrash.isEmpty { break }
            }
        }
    }

    func testStoppedTrashBatchRetriesOnlyOutstandingFiles() async {
        let store = MemoryCleanup()
        let session = CleanupSession(store: store)
        await session.load()
        for file in session.inventory.files { session.toggle(file.id) }
        await session.review()
        await session.execute(.trash)
        let batch = session.ready
        await store.configure(paused: true)
        session.confirmDeletion()
        let task = Task { await session.execute(.deleteFromTrash) }
        while await store.operations.count == batch.count { await Task.yield() }
        session.stop()
        await store.resume()
        await task.value
        XCTAssertEqual(session.pendingTrash, Array(batch.dropFirst()))
        await store.configure(blocked: batch[1].id)
        await session.recheckTrash()
        XCTAssertEqual(session.ready, Array(batch.dropFirst(2)))
        await session.execute(.deleteFromTrash)
        XCTAssertEqual(session.step, .trash)
        session.confirmDeletion()
        await session.execute(.deleteFromTrash)
        XCTAssertEqual(session.pendingTrash, [batch[1]])
        await store.configure()
        await session.recheckTrash()
        await session.execute(.restore)
        XCTAssertTrue(session.pendingTrash.isEmpty)
        let attempted = await store.operations.filter { $0.0.fromTrash }.map(\.1)
        XCTAssertEqual(attempted, [batch[0].id] + batch.dropFirst(2).map(\.id) + [batch[1].id])
    }

    func testQuitDrainsInFlightWorkAndRejectsNewActions() async {
        let model = AppViewModel(source: DemoDataSource())
        let store = MemoryCleanup()
        let session = CleanupSession(store: store)
        model.cleanup = session
        await session.load()
        for file in session.inventory.files { session.toggle(file.id) }
        await session.review()
        await store.configure(paused: true)
        let batch = Task { await session.execute(.trash) }
        while await store.operations.isEmpty { await Task.yield() }
        model.cleanup = nil
        XCTAssertTrue(model.cleanup === session)
        model.beginTermination()
        XCTAssertTrue(session.stopping)
        let resume = Task {
            await Task.yield()
            await store.resume()
        }
        await model.cleanup?.waitForCompletion()
        XCTAssertEqual(session.step, .finished)
        await resume.value
        await batch.value
        await session.recheckTrash()
        await session.execute(.restore)
        model.openCleanup()
        XCTAssertTrue(model.cleanup === session)
        let attempts = await store.operations.count
        XCTAssertEqual(attempts, 1)
    }

    func testQuitShortcutIgnoresCapsLockButRequiresCommandAlone() {
        XCTAssertTrue(DiskPulseApp.isQuitShortcut("q", modifiers: .command))
        XCTAssertTrue(DiskPulseApp.isQuitShortcut("Q", modifiers: [.capsLock, .command]))
        XCTAssertFalse(DiskPulseApp.isQuitShortcut("q", modifiers: .capsLock))
        XCTAssertFalse(DiskPulseApp.isQuitShortcut("Q", modifiers: [.shift, .command]))
        XCTAssertFalse(DiskPulseApp.isQuitShortcut("q", modifiers: [.option, .command]))
        XCTAssertFalse(DiskPulseApp.isQuitShortcut("q", modifiers: [.control, .command]))
        XCTAssertFalse(DiskPulseApp.isQuitShortcut("w", modifiers: .command))
    }

    func testDemoDistinguishesFoldersFromCleanupFiles() throws {
        let items = DemoDataSource().items
        let directory = try XCTUnwrap(items.first { $0.name == "Xcode DerivedData" })
        XCTAssertEqual(directory.isDirectory, true)
        let installer = try XCTUnwrap(items.first { $0.path == CleanupDemo.sample.files.first?.path })
        XCTAssertEqual(installer.isDirectory, false)
        XCTAssertNotNil(CleanupCategory.candidate(installer))
    }

    func testMenuQuitStopsWorkBeforeDismissingAndTerminatesOnce() async {
        let model = AppViewModel(source: DemoDataSource())
        let store = MemoryCleanup()
        let session = CleanupSession(store: store) { _ in XCTFail("Quit started a folder refresh") }
        model.cleanup = session
        await session.load()
        for file in session.inventory.files { session.toggle(file.id) }
        await session.review()
        session.confirmDeletion()
        await store.configure(paused: true)
        let batch = Task { await session.execute(.delete) }
        while await store.operations.isEmpty { await Task.yield() }
        var calls = 0
        model.requestQuit { calls += 1 }
        model.requestQuit { XCTFail("Quit was submitted twice") }
        XCTAssertTrue(session.stopping)
        XCTAssertTrue(model.cleanup === session)
        XCTAssertEqual(calls, 0)
        await store.resume()
        await batch.value
        let readings = await store.readings
        XCTAssertEqual(readings, 1, "Only the pre-deletion reading should run during Quit")
        for _ in 0..<100 where model.cleanup != nil { await Task.yield() }
        model.openCleanup()
        XCTAssertNil(model.cleanup)
        XCTAssertEqual(calls, 0)
        model.cleanupDidDismiss()
        model.cleanupDidDismiss()
        XCTAssertEqual(calls, 1)
        let attempts = await store.operations.count
        XCTAssertEqual(attempts, 1)
    }

    func testStopAndDoubleSubmission() async {
        let store = MemoryCleanup()
        var refreshed = [CleanupFile]()
        let session = CleanupSession(store: store) { refreshed = $0 }
        await session.load()
        for file in session.inventory.files { session.toggle(file.id) }
        await session.review()
        session.confirmDeletion()
        await store.configure(paused: true)
        let task = Task { await session.execute(.delete) }
        while await store.operations.isEmpty { await Task.yield() }
        session.stop()
        session.back()
        await session.execute(.delete)
        await store.resume()
        await task.value
        let operations = await store.operations
        XCTAssertEqual(operations.count, 1)
        XCTAssertEqual(session.issues.count, session.selection.count - 1)
        XCTAssertEqual(session.change, -4)
        XCTAssertEqual(refreshed.map(\.id), operations.map(\.1))
        XCTAssertEqual(session.step, .finished)
    }

    func testConsentAndPartialTrashFailure() async {
        let store = MemoryCleanup()
        let session = CleanupSession(store: store)
        await session.load()
        let files = session.inventory.files
        await store.configure(blocked: files[0].id, failing: files[1].id)
        for file in files { session.toggle(file.id) }
        await session.review()
        session.confirmDeletion()
        session.back()
        await session.execute(.delete)
        let initial = await store.operations
        XCTAssertTrue(initial.isEmpty)
        await session.execute(.trash)
        XCTAssertEqual(session.ready, Array(files.dropFirst(2)))
        session.confirmDeletion()
        await session.execute(.delete)
        XCTAssertEqual(session.step, .confirming)
        await session.execute(.deleteFromTrash)
        XCTAssertEqual(session.succeeded, Array(files.dropFirst(2)))
        XCTAssertEqual(session.issues.count, 2)
    }

    func testNameAndAccountingFuzz() async {
        var rng = SeededRNG(seed: seed)
        let hazard = ["/", "\n", "\u{0}", "\u{202e}", "\u{0085}", ":"]
        for _ in 0..<2_000 {
            let prefix = String(decoding: rng.nextBytes(count: rng.nextInt(75)), as: UTF8.self)
            let invalid = prefix + rng.pick(hazard) + "test.dmg"
            XCTAssertFalse(CleanupCategory.installers.allows(invalid))
            let free = rng.nextInt64(in: Int64.min...Int64.max)
            let reading = CleanupReading(container: "disk", capacity: 1000, free: free)
            XCTAssertEqual(reading != nil, (0...1000).contains(free))
        }
        XCTAssertTrue(CleanupCategory.installers.allows("Local Installer.DMG"))
        XCTAssertFalse(CleanupCategory.installers.allows("foo.dmg.download"))
        XCTAssertFalse(CleanupCategory.installers.allows(".hidden.pkg"))
        XCTAssertTrue(CleanupCategory.packages.allows(String(repeating: "a", count: 64) + "--llvm.bottle.tar.gz"))
        XCTAssertFalse(CleanupCategory.packages.allows("db.tar.gz"))
        XCTAssertTrue(CleanupCategory.logs.allows(UUID().uuidString + ".xcactivitylog"))
        XCTAssertFalse(CleanupCategory.logs.allows("archive.xcactivitylog"))
        let large = CleanupFile(category: .logs, path: "test", bytes: .max, modified: .now)
        XCTAssertEqual(CleanupFile.total([large, large]), .max)
        let sample = CleanupReading(container: "disk", capacity: 1000, free: 500)
        XCTAssertNil(CleanupReading(container: "other", capacity: 1000, free: 500)?.change(since: sample))
        XCTAssertNil(CleanupReading(container: "statfs", capacity: 1000, free: 500))
        XCTAssertEqual(CleanupReading(container: "disk", capacity: 1000, free: 500)?.change(since: sample), 0)
    }

    func testStoppingParallelReviewDoesNotAuthorizeABatch() async throws {
        let store = MemoryCleanup()
        let session = CleanupSession(store: store)
        await session.load()
        let files = session.inventory.files
        for file in files { session.toggle(file.id) }
        await store.configure(paused: true)
        let review = Task { await session.review() }
        let deadline = ContinuousClock.now + .seconds(5)
        while await store.checks < 4 && ContinuousClock.now < deadline { await Task.yield() }
        session.stop()
        await store.resumeChecks()
        await review.value
        let checks = await store.checks
        XCTAssertEqual(checks, 4)
        XCTAssertEqual(session.step, .choose)
        XCTAssertTrue(session.ready.isEmpty)
        await session.execute(.trash)
        let operations = await store.operations
        XCTAssertTrue(operations.isEmpty)
        await session.review()
        XCTAssertEqual(session.ready, files)
    }

    func testExploreOnlyOffersExactCleanupLocations() {
        let home = "/Users/demo"
        func candidate(_ path: String, flags: APFSFlags = [], remainder: Bool = false) -> CleanupCategory? {
            let item = RuleEngine(homeDirectory: home).classify(node: ScannedNode(
                path: path, displayName: remainder ? "Downloads · other" : "file", allocatedBytes: 4096,
                logicalBytes: 7, isDirectory: false, flags: flags))
            return CleanupCategory.candidate(item, home: home)?.category
        }
        let file = "~/Downloads/Studio.dmg"
        XCTAssertEqual(candidate(file), .installers)
        XCTAssertEqual(candidate(home + "/Downloads/Studio.pkg"), .installers)
        XCTAssertEqual(candidate("/System/Volumes/Data" + home + "/Downloads/Studio.pkg"), .installers)
        XCTAssertNil(candidate(file, flags: .datalessCloud))
        XCTAssertNil(candidate(file, flags: .hardLinked))
        XCTAssertNil(candidate(file, remainder: true))
        let log = UUID().uuidString + ".xcactivitylog"
        let base = "~/Library/Developer/Xcode/DerivedData/"
        XCTAssertEqual(candidate(base + "Project-abc/Logs/Build/" + log), .logs)
        XCTAssertEqual(candidate("~/Library/Caches/Homebrew/downloads/" + String(repeating: "a", count: 64)
            + "--tool.bottle.tar.gz"), .packages)
        for path in ["/System/Volumes/Data/System/Library/AssetsV2/simulator.asset/Restore/runtime.dmg",
                     "/Users/alice/Downloads/Studio.dmg", "~/Downloads-old/A.pkg", "~/Downloads/../A.pkg",
                     "~/Downloads//A.pkg", "~/Downloads/nested/A.pkg", "~/Downloads/notes.txt",
                     base + "Project-abc/Logs/Test/" + log, base + "Project-abc/Logs/Build/../" + log] {
            XCTAssertNil(candidate(path), path)
        }
    }

    func testExploreQueueSurvivesDismissalUntilActionOrDeselection() async throws {
        let model = AppViewModel(source: DemoDataSource())
        let items = model.source.items.filter { CleanupCategory.candidate($0) != nil }
        XCTAssertEqual(items.count, 2)
        for item in items {
            let error = await model.toggleCleanup(item)
            XCTAssertNil(error)
        }
        XCTAssertNil(model.cleanup)
        XCTAssertEqual(model.cleanupQueue.count, 2)
        let first = try XCTUnwrap(items.first)
        _ = await model.toggleCleanup(first)
        XCTAssertNil(model.cleanupQueue[first.path])
        model.openCleanup()
        let session = try XCTUnwrap(model.cleanup)
        XCTAssertTrue(session.simulated)
        XCTAssertEqual(session.selected.map(\.path), Array(items.dropFirst()).map(\.path))
        XCTAssertTrue(session.ready.isEmpty)
        XCTAssertEqual(model.cleanupQueue.count, 1)
        model.cleanup = nil
        model.openCleanup()
        let reopened = try XCTUnwrap(model.cleanup)
        XCTAssertEqual(reopened.selected, session.selected)
        XCTAssertTrue(reopened.ready.isEmpty)
        reopened.clear()
        model.cleanup = nil
        XCTAssertTrue(model.cleanupQueue.isEmpty)
        model.openCleanup()
        XCTAssertTrue(model.cleanup?.selected.isEmpty == true)
    }

    func testQueueExclusionsRevokeInFlightAndDemoPicks() async throws {
        let store = MemoryCleanup()
        let model = AppViewModel(source: DemoDataSource(), cleanupStore: { store })
        let item = try XCTUnwrap(model.source.items.first { $0.path == "~/Downloads/Studio-4.1.dmg" })
        let queue = CleanupDraft(store: store, exclusions: [])
        await store.configure(paused: true)
        let add = Task { await queue.toggle(item) }
        let deadline = ContinuousClock.now + .seconds(3)
        while await !store.isQueuePaused && ContinuousClock.now < deadline { await Task.yield() }
        queue.updateExclusions(["/System/Volumes/Data" + NSHomeDirectory() + "/downloads/"])
        await store.resumeQueue()
        let error = await add.value
        XCTAssertNotNil(error)
        XCTAssertTrue(queue.files.isEmpty)
        let demo = CleanupDraft(store: CleanupDemo(), exclusions: [])
        _ = await demo.toggle(item)
        XCTAssertEqual(demo.files.count, 1)
        demo.updateExclusions(["~/Downloads"])
        XCTAssertTrue(demo.files.isEmpty)
        let blocked = await demo.toggle(item)
        XCTAssertEqual(blocked, "Excluded in Settings.")
    }

    func testProtectedAndDirectoryItemsAreNotOffered() throws {
        let engine = RuleEngine()
        for suffix in ["tvOS", "xrOS", "iOS", "watchOS"] {
            let path = "/System/Volumes/Data/System/Library/AssetsV2/com_apple_MobileAsset_\(suffix)SimulatorRuntime/A.dmg"
            let item = engine.classify(node: ScannedNode(path: path, displayName: "A.dmg", allocatedBytes: 4096,
                                                         logicalBytes: 7, isDirectory: false))
            XCTAssertNil(CleanupCategory.candidate(item))
            XCTAssertNotNil(CleanupCategory.protectionReason(item))
            XCTAssertTrue(item.safetyNote.contains("Xcode"))
        }
        let bundle = engine.classify(node: ScannedNode(path: "~/Downloads/Bundle.pkg", displayName: "Bundle.pkg",
                                                       allocatedBytes: 4096, logicalBytes: 7, isDirectory: true))
        XCTAssertNil(CleanupCategory.candidate(bundle))
        XCTAssertNotNil(CleanupCategory.protectionReason(bundle))
        let path = "~/Library/Developer/Xcode/DerivedData/Tool-abc/Logs/Build/" + UUID().uuidString + ".xcactivitylog"
        let log = engine.classify(node: ScannedNode(path: path, displayName: "Report", allocatedBytes: 4096,
                                                    logicalBytes: 7, isDirectory: false))
        XCTAssertEqual(CleanupCategory.candidate(log)?.category, .logs)
        XCTAssertFalse(log.safetyNote.contains("runtime"))
    }

    func testQuitDrainsCheckingAndFallsBackWithoutDismissal() async throws {
        let model = AppViewModel(source: DemoDataSource())
        let store = MemoryCleanup()
        let session = CleanupSession(store: store)
        model.cleanup = session
        await session.load()
        session.toggle(try XCTUnwrap(session.inventory.files.first?.id))
        await store.configure(paused: true)
        let review = Task { await session.review() }
        while await store.checks == 0 { await Task.yield() }
        var quits = 0
        model.requestQuit { quits += 1 }
        await Task.yield()
        XCTAssertTrue(model.cleanup === session)
        await store.resumeChecks()
        await review.value
        let deadline = ContinuousClock.now + .seconds(3)
        while quits == 0 && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        model.cleanupDidDismiss()
        XCTAssertEqual(quits, 1)
        XCTAssertTrue(session.ready.isEmpty)
    }

    func testCleanupReadingUsesPhysicalContainerSpace() throws {
        var plist: [String: Any] = ["Internal": true, "APFSContainerReference": "disk1",
                                    "APFSContainerSize": 1000, "APFSContainerFree": 120, "FreeSpace": 777]
        func parse() throws -> CleanupReading? {
            APFSVolumeCollector.parseCleanupReading(try PropertyListSerialization.data(
                fromPropertyList: plist, format: .binary, options: 0))
        }
        XCTAssertEqual(try parse()?.free, 120)
        plist["Internal"] = false
        XCTAssertNil(try parse())
        plist["Internal"] = true
        plist["APFSContainerFree"] = 1001
        XCTAssertNil(try parse())
        plist["APFSContainerFree"] = nil
        XCTAssertNil(try parse())
    }

    func testDemoCannotConstructLiveCleanup() async throws {
        let model = AppViewModel(source: DemoDataSource())
        model.openCleanup()
        let session = try XCTUnwrap(model.cleanup)
        XCTAssertTrue(session.simulated)
        XCTAssertTrue(session.selection.isEmpty)
        session.toggle(try XCTUnwrap(session.inventory.files.first).id)
        await session.review()
        session.confirmDeletion()
        await session.execute(.delete)
        XCTAssertGreaterThan(session.change ?? 0, 0)
    }
}
