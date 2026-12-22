import Foundation
import SQLite3

/// One connection. All statement lifetimes and transactions are enclosed by the lock.
public final class StorageDatabase: StoragePersisting, @unchecked Sendable {
    private let lock = NSLock()
    private let db: OpaquePointer
    private let diagnostics: DiagnosticsRecorder?
    private var baselineCache: [TimeWindow: (timestamp: Double, bytes: [String: Int64])] = [:]

    private struct DatabaseError: LocalizedError {
        let errorDescription: String?
        init(_ db: OpaquePointer?) { errorDescription = String(cString: sqlite3_errmsg(db)) }
        init(version: Int32) { errorDescription = "Storage schema version \(version) requires a newer DiskPulse." }
    }

    public init(path: String, diagnostics: DiagnosticsRecorder? = nil) throws {
        self.diagnostics = diagnostics
        let file = (path as NSString).expandingTildeInPath
        if file != ":memory:" {
            try FileManager.default.createDirectory(at: URL(fileURLWithPath: file).deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        guard sqlite3_open(file, &handle) == SQLITE_OK, let handle else {
            let error = DatabaseError(handle)
            sqlite3_close(handle)
            throw error
        }
        db = handle
        sqlite3_busy_timeout(db, 5000)
        try execute("PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA temp_store=MEMORY; PRAGMA wal_autocheckpoint=1000;")
        let version = try query("PRAGMA user_version", []) { sqlite3_column_int($0, 0) }.first ?? 0
        guard version <= 1 else { throw DatabaseError(version: version) }
        if version == 0 { try migrateToV1() }
    }

    // Unversioned installs already have some or all of these tables.
    private func migrateToV1() throws {
        try execute("""
            BEGIN IMMEDIATE;
            CREATE TABLE IF NOT EXISTS volume_samples (
                timestamp REAL PRIMARY KEY, used INTEGER NOT NULL, free INTEGER NOT NULL,
                important INTEGER NOT NULL, swap INTEGER NOT NULL
            ) WITHOUT ROWID;
            CREATE TABLE IF NOT EXISTS bucket_history (timestamp REAL PRIMARY KEY, payload BLOB NOT NULL) WITHOUT ROWID;
            ALTER TABLE bucket_history ADD COLUMN omitted_bytes INTEGER;
            CREATE TABLE IF NOT EXISTS current_items (id TEXT PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS kv_state (id TEXT PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS alert_rules (id TEXT PRIMARY KEY, payload BLOB NOT NULL);
            CREATE TABLE IF NOT EXISTS alert_events (id TEXT PRIMARY KEY, timestamp REAL NOT NULL, payload BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS alerts_by_time ON alert_events(timestamp);
            CREATE TABLE IF NOT EXISTS trend_annotations (id TEXT PRIMARY KEY, timestamp REAL NOT NULL, payload BLOB NOT NULL);
            CREATE INDEX IF NOT EXISTS annotations_by_time ON trend_annotations(timestamp);
            PRAGMA user_version=1;
            COMMIT;
            """)
    }

    deinit { sqlite3_close_v2(db) }

    public func saveContainerSample(_ snapshot: APFSContainerSnapshot) throws {
        let swap = snapshot.volumes.first { $0.role == "VM" || $0.name == "VM" }?.capacityConsumedBytes ?? 0
        try lock.withLock {
            try run("INSERT OR REPLACE INTO volume_samples VALUES (?, ?, ?, ?, ?)", [
                .date(snapshot.timestamp), .int(snapshot.capacityInUseBytes), .int(snapshot.strictFreeBytes),
                .int(snapshot.availableImportantBytes), .int(swap)
            ])
        }
        diagnostics?.recordSQLiteWrite(table: "volume_samples", payloadBytes: 40)
    }

    public func loadTrendPoints(window: TimeWindow, now: Date) throws -> [TrendPoint] {
        try lock.withLock {
            try query("SELECT timestamp, used, free, important, swap FROM volume_samples WHERE timestamp BETWEEN ? AND ? ORDER BY timestamp",
                      [.date(now.addingTimeInterval(-window.durationSeconds)), .date(now)]) { row in
                TrendPoint(timestamp: Date(timeIntervalSince1970: sqlite3_column_double(row, 0)),
                           usedBytes: sqlite3_column_int64(row, 1), strictFreeBytes: sqlite3_column_int64(row, 2),
                           availableImportantBytes: sqlite3_column_int64(row, 3), vmSwapBytes: sqlite3_column_int64(row, 4))
            }
        }
    }

    public func saveBucketSnapshot(timestamp: Date, items: [ClassifiedItem]) throws {
        let bytes = Dictionary(items.map { ($0.id, $0.allocatedBytes) }, uniquingKeysWith: { _, latest in latest })
        var retained = bytes
        var omitted: Value = .null
        if bytes.count > 500 {
            let ranked = bytes.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
            retained = Dictionary(uniqueKeysWithValues: ranked.prefix(500).map { ($0.key, $0.value) })
            omitted = .int(ranked.dropFirst(500).reduce(0) { $0 + $1.value })
        }
        let payload = try JSONEncoder().encode(retained)
        try lock.withLock {
            try run("INSERT OR REPLACE INTO bucket_history (timestamp, payload, omitted_bytes) VALUES (?, ?, ?)",
                    [.date(timestamp), .blob(payload), omitted])
            baselineCache.removeAll()
        }
        diagnostics?.recordSQLiteWrite(table: "bucket_history", payloadBytes: Int64(payload.count))
    }

    public func loadOmittedBucketBytes(at timestamp: Date) throws -> Int64? {
        try lock.withLock {
            try query("SELECT omitted_bytes FROM bucket_history WHERE timestamp = ? AND omitted_bytes IS NOT NULL",
                      [.date(timestamp)]) { sqlite3_column_int64($0, 0) }.first
        }
    }

    public func clearBucketHistory(before timestamp: Date) throws {
        try lock.withLock {
            try run("DELETE FROM bucket_history WHERE timestamp < ?", [.date(timestamp)])
            baselineCache.removeAll()
        }
    }

    public func loadBaselineBytes(window: TimeWindow, now: Date) throws -> [String: Int64] {
        try loadBaselineWithTimestamp(window: window, now: now).bytesById
    }

    public func loadBaselineWithTimestamp(window: TimeWindow, now: Date) throws -> (bytesById: [String: Int64], timestamp: Date?) {
        try lock.withLock {
            // The cutoff moves even without a write. Seek the timestamp before
            // reusing a decoded map, and avoid fetching its blob on cache hits.
            let sql = """
                SELECT COALESCE(
                    (SELECT MAX(timestamp) FROM bucket_history WHERE timestamp <= ?),
                    (SELECT MIN(timestamp) FROM bucket_history WHERE timestamp <= ?))
                """
            let dates = try query(sql, [.date(now.addingTimeInterval(-window.durationSeconds)), .date(now)]) { row -> Double? in
                sqlite3_column_type(row, 0) == SQLITE_NULL ? nil : sqlite3_column_double(row, 0)
            }
            guard let stamp = dates.first ?? nil else { return ([:], nil) }
            let date = Date(timeIntervalSince1970: stamp)
            if let cached = baselineCache[window], cached.timestamp == stamp { return (cached.bytes, date) }
            let bytes = try query("SELECT payload FROM bucket_history WHERE timestamp = ?", [.date(date)]) {
                try decode([String: Int64].self, $0)
            }.first ?? [:]
            baselineCache[window] = (stamp, bytes)
            return (bytes, date)
        }
    }

    public func saveCurrentItems(_ items: [ClassifiedItem]) throws {
        try saveState(items, table: "current_items", id: "current")
    }

    public func loadCurrentItems() throws -> [ClassifiedItem] {
        try loadState([ClassifiedItem].self, table: "current_items", id: "current") ?? []
    }

    public func saveLastFSEventId(_ eventId: UInt64) throws {
        // JSON preserves the full unsigned range, unlike SQLite's signed INTEGER.
        try saveState(eventId, table: "kv_state", id: "lastFSEventId")
    }

    public func loadLastFSEventId() throws -> UInt64? {
        try loadState(UInt64.self, table: "kv_state", id: "lastFSEventId")
    }

    public func saveAlertRules(_ rules: [AlertRule]) throws {
        try saveState(rules, table: "alert_rules", id: "rules")
    }

    public func loadAlertRules() throws -> [AlertRule] {
        try loadState([AlertRule].self, table: "alert_rules", id: "rules") ?? []
    }

    public func saveAlertEvent(_ event: AlertEvent) throws {
        try saveState(event, table: "alert_events", id: event.id, timestamp: event.triggeredAt)
    }

    public func loadRecentAlertEvents(limit: Int) throws -> [AlertEvent] {
        try lock.withLock {
            try query("SELECT payload FROM alert_events ORDER BY timestamp DESC, rowid DESC LIMIT ?", [.int(Int64(max(0, limit)))]) {
                try decode(AlertEvent.self, $0)
            }
        }
    }

    public func saveTrendAnnotation(_ annotation: TrendAnnotation) throws {
        try saveState(annotation, table: "trend_annotations", id: annotation.id, timestamp: annotation.timestamp)
    }

    public func loadTrendAnnotations(window: TimeWindow, now: Date) throws -> [TrendAnnotation] {
        try lock.withLock {
            try query("SELECT payload FROM trend_annotations WHERE timestamp BETWEEN ? AND ? ORDER BY timestamp, rowid",
                      [.date(now.addingTimeInterval(-window.durationSeconds)), .date(now)]) { try decode(TrendAnnotation.self, $0) }
        }
    }

    public func compactOldSamples(now: Date) throws {
        let start = ContinuousClock.now
        let day = now.addingTimeInterval(-86_400)
        let week = now.addingTimeInterval(-7 * 86_400)
        let cutoff = now.addingTimeInterval(-90 * 86_400)
        try lock.withLock {
            try execute("BEGIN IMMEDIATE")
            do {
                try run("DELETE FROM bucket_history WHERE timestamp < ?", [.date(cutoff)])
                try run("DELETE FROM volume_samples WHERE timestamp < ?", [.date(cutoff)])
                // Retain actual observations so free, swap and used always describe the same instant.
                for (table, start, end, interval) in [
                    ("volume_samples", cutoff, week, 3600), ("volume_samples", week, day, 300),
                    ("bucket_history", cutoff, week, 21_600), ("bucket_history", week, day, 1800)
                ] {
                    try run("""
                        DELETE FROM \(table) WHERE timestamp >= ?1 AND timestamp < ?2
                        AND timestamp NOT IN (
                            SELECT MAX(timestamp) FROM \(table) WHERE timestamp >= ?1 AND timestamp < ?2
                            GROUP BY CAST(timestamp / ?3 AS INTEGER)
                        )
                        """, [.date(start), .date(end), .int(Int64(interval))])
                }
                try execute("COMMIT")
                baselineCache.removeAll()
            } catch {
                try? execute("ROLLBACK")
                throw error
            }
        }
        let elapsed = ContinuousClock.now - start
        let ms = Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        diagnostics?.recordSQLiteCompaction(durationMs: ms)
    }

    // Whole-array replacements are atomic and preserve order. Table names are private constants.
    private func saveState<T: Encodable>(_ value: T, table: String, id: String, timestamp: Date? = nil) throws {
        let payload = try JSONEncoder().encode(value)
        try lock.withLock {
            if let timestamp {
                try run("INSERT OR REPLACE INTO \(table) (id, timestamp, payload) VALUES (?, ?, ?)",
                        [.text(id), .date(timestamp), .blob(payload)])
            } else {
                try run("INSERT OR REPLACE INTO \(table) (id, payload) VALUES (?, ?)", [.text(id), .blob(payload)])
            }
        }
        diagnostics?.recordSQLiteWrite(table: table, payloadBytes: Int64(payload.count))
    }

    private func loadState<T: Decodable>(_ type: T.Type, table: String, id: String) throws -> T? {
        try lock.withLock {
            try query("SELECT payload FROM \(table) WHERE id = ?", [.text(id)]) { try decode(type, $0) }.first
        }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ row: OpaquePointer) throws -> T {
        guard let bytes = sqlite3_column_blob(row, 0) else { throw DatabaseError(db) }
        return try JSONDecoder().decode(type, from: Data(bytes: bytes, count: Int(sqlite3_column_bytes(row, 0))))
    }

    private enum Value {
        case null, int(Int64), date(Date), text(String), blob(Data)
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw DatabaseError(db) }
    }

    private func run(_ sql: String, _ bindings: [Value]) throws {
        _ = try query(sql, bindings) { _ in () }
    }

    private func query<T>(_ sql: String, _ bindings: [Value], read: (OpaquePointer) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw DatabaseError(db) }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            let result: Int32
            switch value {
            case .null: result = sqlite3_bind_null(statement, index)
            case .date(let date): result = sqlite3_bind_double(statement, index, date.timeIntervalSince1970)
            case .int(let number): result = sqlite3_bind_int64(statement, index, number)
            case .text(let text): result = sqlite3_bind_text(statement, index, text, -1, transient)
            case .blob(let data):
                result = data.withUnsafeBytes { sqlite3_bind_blob64(statement, index, $0.baseAddress, UInt64($0.count), transient) }
            }
            guard result == SQLITE_OK else { throw DatabaseError(db) }
        }
        var rows = [T]()
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: rows.append(try read(statement))
            case SQLITE_DONE: return rows
            default: throw DatabaseError(db)
            }
        }
    }
}
