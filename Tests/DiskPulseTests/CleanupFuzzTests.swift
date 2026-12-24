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
        // Flagged items fall back to .selected with a caution warning; remainders stay blocked.
        XCTAssertEqual(candidate(file, flags: .datalessCloud), .selected)
        XCTAssertEqual(candidate(file, flags: .hardLinked), .selected)
        XCTAssertNil(candidate(file, remainder: true))
        let log = UUID().uuidString + ".xcactivitylog"
        let base = "~/Library/Developer/Xcode/DerivedData/"
        XCTAssertEqual(candidate(base + "Project-abc/Logs/Build/" + log), .logs)
        XCTAssertEqual(candidate("~/Library/Caches/Homebrew/downloads/" + String(repeating: "a", count: 64)
            + "--tool.bottle.tar.gz"), .packages)
        // Explicit user-selected regular files under ~ map to .selected with no caution.
        for path in ["~/.tart/vms/diskpulse-bench-base/disk.img",
                     "/System/Volumes/Data" + home + "/.tart/vms/diskpulse-bench-base/disk.img",
                     "~/Downloads-old/A.pkg",
                     "~/Downloads/nested/A.pkg",
                     "~/Downloads/notes.txt",
                     "~/Library/Caches/custom/blob.bin",
                     "~/Library/Logs/custom/app.log",
                     "~/bigdump"] {
            XCTAssertEqual(candidate(path), .selected, path)
            let item = RuleEngine(homeDirectory: home).classify(node: ScannedNode(
                path: path, displayName: "file", allocatedBytes: 4096, logicalBytes: 7, isDirectory: false))
            XCTAssertNil(CleanupCategory.protectionReason(item, home: home), path)
            XCTAssertNil(CleanupCategory.caution(item, home: home), path)
        }
        // System, foreign-user, app-managed, cloud-synced, Library app-data, opaque bundles,
        // credential, Trash, and git-internal paths are allowed under .selected WITH a caution warning.
        for path in ["/System/Volumes/Data/System/Library/AssetsV2/simulator.asset/Restore/runtime.dmg",
                     "/Users/alice/Downloads/Studio.dmg",
                     base + "Project-abc/Logs/Test/" + log,
                     "~/.Trash/old.img", "~/.TRASH/old.img",
                     "~/.ssh/id_ed25519", "~/.gnupg/secring.gpg",
                     "~/Dropbox/SyncFile.dmg", "~/DROPBOX/SyncFile.dmg",
                     "~/Library/Keychains/login.keychain-db", "~/LIBRARY/KEYCHAINS/login.keychain-db",
                     "~/Library/Preferences/com.apple.finder.plist",
                     "~/Library/Mobile Documents/com~apple~CloudDocs/doc.pdf",
                     "~/Library/Application Support/DiskPulse/history.sqlite",
                     "~/Library/Containers/com.example.app/Data/state.db",
                     "~/Library/Group Containers/group.example/shared.db",
                     "~/Library/CloudStorage/iCloud/file.img",
                     "~/Backups/Archive.sparsebundle/bands/0",
                     "~/VMs/Ubuntu.vmwarevm/disk.vmdk",
                     "~/Apps/Demo.app/Contents/MacOS/Demo",
                     "~/workspace/repo/.git/objects/pack/pack.idx"] {
            XCTAssertEqual(candidate(path), .selected, path)
            let item = RuleEngine(homeDirectory: home).classify(node: ScannedNode(
                path: path, displayName: "file", allocatedBytes: 4096, logicalBytes: 7, isDirectory: false))
            XCTAssertNotNil(CleanupCategory.caution(item, home: home), path)
            XCTAssertNil(CleanupCategory.protectionReason(item, home: home), path)
        }
        // Traversal, empty segments, and root/top-level system paths stay hard-blocked.
        for path in ["~/Downloads/../A.pkg",
                     "~/Downloads//A.pkg",
                     "~/foo/../bar.img", "~/foo//bar.img",
                     base + "Project-abc/Logs/Build/../" + log,
                     "/", "~", "/System", "/Applications", "/Users", "/Library"] {
            XCTAssertNil(candidate(path), path)
            let item = RuleEngine(homeDirectory: home).classify(node: ScannedNode(
                path: path, displayName: "file", allocatedBytes: 4096, logicalBytes: 7, isDirectory: false))
            XCTAssertNotNil(CleanupCategory.protectionReason(item, home: home), path)
        }
        // Zero-byte items must still be blocked and report a protectionReason.
        let zeroBytes = ClassifiedItem(
            id: "~/scratch/empty.img", name: "empty.img", path: "~/scratch/empty.img",
            allocatedBytes: 0, logicalBytes: 0, purpose: .otherData, software: "Other",
            location: "Home", cleanup: .keepByDefault, volume: "Data", safetyNote: "",
            apfsCaveat: "", attribution: .init(confidence: .pathOwner, ownerLabel: "Other"),
            isDirectory: false
        )
        XCTAssertNil(CleanupCategory.candidate(zeroBytes, home: home))
        XCTAssertNotNil(CleanupCategory.protectionReason(zeroBytes, home: home))
    }

    func testUserSelectedQueueAddClearAndVisibleCategories() async throws {
        let model = AppViewModel(source: DemoDataSource())
        let diskImg = ClassifiedItem(
            id: "~/.tart/vms/diskpulse-bench-base/disk.img",
            name: "disk.img",
            path: "~/.tart/vms/diskpulse-bench-base/disk.img",
            allocatedBytes: 33_400_000_000,
            logicalBytes: 50_000_000_000,
            purpose: .otherData,
            software: "Other files",
            location: "Hidden home",
            cleanup: .keepByDefault,
            volume: "Data",
            safetyNote: CleanupTier.keepByDefault.defaultGuidance,
            apfsCaveat: "Sparse allocated blocks",
            flags: .sparse,
            attribution: .init(confidence: .pathOwner, ownerLabel: "Other files"),
            isDirectory: false
        )
        XCTAssertEqual(CleanupCategory.candidate(diskImg)?.category, .selected)
        // Without user picks, .selected stays hidden from CleanupView categories.
        model.openCleanup()
        let emptySession = try XCTUnwrap(model.cleanup)
        XCTAssertFalse(emptySession.visibleCategories.contains(.selected))
        model.cleanup = nil

        // Idempotent addToCleanup queues once and does not toggle off on repeat.
        let firstAdd = await model.addToCleanup(diskImg)
        let secondAdd = await model.addToCleanup(diskImg)
        XCTAssertNil(firstAdd)
        XCTAssertNil(secondAdd)
        XCTAssertEqual(model.cleanupQueue.count, 1)
        XCTAssertEqual(model.cleanupQueueBytes, 33_400_000_000)

        // Opening cleanup automatically focuses Added by you with the file selected.
        model.openCleanup()
        let session = try XCTUnwrap(model.cleanup)
        XCTAssertEqual(session.category, .selected)
        XCTAssertTrue(session.visibleCategories.contains(.selected))
        XCTAssertEqual(session.selected.map(\.path), [diskImg.path])

        // Excluding the sole .selected file falls category back to a visible category.
        session.updateExclusions(["~/.TART"])
        XCTAssertFalse(session.visibleCategories.contains(.selected))
        XCTAssertEqual(session.category, .installers)
        model.cleanup = nil

        // Clearing queue empties state cleanly.
        model.clearCleanupQueue()
        XCTAssertTrue(model.cleanupQueue.isEmpty)
        XCTAssertEqual(model.cleanupQueueBytes, 0)
    }

    func testClearDuringInFlightQueuePreventsReinsertion() async throws {
        let store = MemoryCleanup()
        let item = try XCTUnwrap(DemoDataSource().items.first { $0.path == "~/Downloads/Studio-4.1.dmg" })
        let draft = CleanupDraft(store: store, exclusions: [])
        await store.configure(paused: true)
        let addTask = Task { await draft.addAll([item]) }
        let deadline = ContinuousClock.now + .seconds(3)
        while await !store.isQueuePaused && ContinuousClock.now < deadline { await Task.yield() }
        draft.clear()
        await store.resumeQueue()
        let error = await addTask.value
        XCTAssertNotNil(error)
        XCTAssertTrue(draft.files.isEmpty)
    }

    func testStorageRowParentHintDisambiguation() {
        XCTAssertEqual(
            StorageRow.parentHint(for: "~/.tart/vms/diskpulse-bench-base/disk.img"),
            "…/diskpulse-bench-base"
        )
        XCTAssertEqual(
            StorageRow.parentHint(for: "/System/Volumes/Data/Users/demo/.tart/vms/macos-ci/disk.img"),
            "…/macos-ci"
        )
        XCTAssertEqual(StorageRow.parentHint(for: "~/disk.img"), "~")
        XCTAssertNil(StorageRow.parentHint(for: "/disk.img"))

        let colliding = [
            "~/.tart/vms/alpha/data/disk.img",
            "~/.tart/vms/beta/data/disk.img"
        ]
        let hints = StorageRow.parentHints(for: colliding)
        XCTAssertEqual(hints[colliding[0]], "…/alpha/data")
        XCTAssertEqual(hints[colliding[1]], "…/beta/data")
    }

    func testExploreQueueSurvivesDismissalUntilActionOrDeselection() async throws {
        let model = AppViewModel(source: DemoDataSource())
        let items = model.source.items.filter { CleanupCategory.candidate($0) != nil }
        XCTAssertGreaterThan(items.count, 2)
        XCTAssertTrue(items.contains { CleanupCategory.caution($0) != nil })
        for item in items {
            let error = await model.toggleCleanup(item)
            XCTAssertNil(error)
        }
        XCTAssertNil(model.cleanup)
        XCTAssertEqual(model.cleanupQueue.count, items.count)
        let first = try XCTUnwrap(items.first)
        _ = await model.toggleCleanup(first)
        XCTAssertNil(model.cleanupQueue[first.path])
        model.openCleanup()
        let session = try XCTUnwrap(model.cleanup)
        XCTAssertTrue(session.simulated)
        XCTAssertEqual(Set(session.selected.map(\.path)), Set(items.dropFirst().map(\.path)))
        XCTAssertTrue(session.ready.isEmpty)
        XCTAssertEqual(model.cleanupQueue.count, items.count - 1)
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

    func testProtectedAndDirectoryItemsOfferWithCautionWarning() throws {
        let engine = RuleEngine()
        for suffix in ["tvOS", "xrOS", "iOS", "watchOS"] {
            let path = "/System/Volumes/Data/System/Library/AssetsV2/com_apple_MobileAsset_\(suffix)SimulatorRuntime/A.dmg"
            let item = engine.classify(node: ScannedNode(path: path, displayName: "A.dmg", allocatedBytes: 4096,
                                                         logicalBytes: 7, isDirectory: false))
            XCTAssertEqual(CleanupCategory.candidate(item)?.category, .selected)
            let caution = try XCTUnwrap(CleanupCategory.caution(item))
            XCTAssertTrue(caution.isOutsideHome)
            XCTAssertTrue(caution.tags.contains("Outside ~/"))
            XCTAssertTrue(item.safetyNote.contains("Xcode"))
        }
        let bundle = engine.classify(node: ScannedNode(path: "~/Downloads/Bundle.pkg", displayName: "Bundle.pkg",
                                                       allocatedBytes: 4096, logicalBytes: 7, isDirectory: true))
        XCTAssertEqual(CleanupCategory.candidate(bundle)?.category, .selected)
        XCTAssertNotNil(CleanupCategory.caution(bundle))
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
