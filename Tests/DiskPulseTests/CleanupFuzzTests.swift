import XCTest
@testable import DiskPulseCore
@testable import DiskPulse

private actor MemoryCleanup: CleanupStore {
    let files = CleanupDemo.sample.files
    var operations = [(CleanupAction, UUID)]()
    var paused = false
    var blocked: UUID?
    var failing: UUID?
    private var continuation: CheckedContinuation<Void, Never>?

    func configure(paused: Bool = false, blocked: UUID? = nil, failing: UUID? = nil) {
        self.paused = paused
        self.blocked = blocked
        self.failing = failing
    }

    func discover() -> CleanupInventory { CleanupDemo.sample }
    func check(_ id: UUID) -> String? { blocked == id ? "Busy" : nil }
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
        CleanupReading(container: "disk", capacity: 100, free: operations.isEmpty ? 50 : 46)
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
                let lastAction = session.operation
                switch rng.nextInt(11) {
                case 0, 1, 2: session.toggle(rng.pick(files).id)
                case 3: session.clear()
                case 4: await session.review()
                case 5: session.back()
                case 6: session.confirmDeletion()
                case 7: await session.execute(.trash)
                case 8: await session.execute(.delete)
                case 9: await session.execute(.restore)
                default: await session.execute(.deleteFromTrash)
                }
                let new = await store.operations.dropFirst(prior)
                if !new.isEmpty {
                    XCTAssertEqual(new.map(\.1), oldReady, "seed \(seed), round \(round)")
                    XCTAssertEqual(Set(oldReady).count, oldReady.count)
                    for (action, id) in new {
                        XCTAssertTrue(session.selection.contains(id))
                        XCTAssertNotEqual(id, blocked)
                        XCTAssertEqual(action.fromTrash, lastAction == .trash)
                        XCTAssertEqual(oldStep, action.permanent ? .confirming : action == .trash ? .review : .trash)
                        if action.fromTrash { XCTAssertNotEqual(id, failed) }
                    }
                }
                XCTAssertFalse(session.succeeded.contains { $0.id == failed || $0.id == blocked })
                if session.step == .finished { break }
            }
        }
    }

    func testStopAndDoubleSubmission() async {
        let store = MemoryCleanup()
        await store.configure(paused: true)
        let session = CleanupSession(store: store)
        await session.load()
        for file in session.inventory.files { session.toggle(file.id) }
        await session.review()
        session.confirmDeletion()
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
