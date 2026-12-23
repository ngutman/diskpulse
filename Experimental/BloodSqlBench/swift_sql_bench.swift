import Foundation
import SQLite3

@main
struct SwiftSqlBench {
    static func exec(_ db: OpaquePointer?, _ sql: String) {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            fatalError("SQLite error: \(msg)")
        }
    }

    static func nowMs() -> Double {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return Double(ts.tv_sec) * 1000.0 + Double(ts.tv_nsec) / 1_000_000.0
    }

    static func main() {
        let dbPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "/tmp/dp-sqlite3-bench.db"
        var db: OpaquePointer?
        let t0 = nowMs()
        guard sqlite3_open(dbPath, &db) == SQLITE_OK else { fatalError("sqlite3_open failed") }
        exec(db, "CREATE TABLE IF NOT EXISTS bucket_history (ts INTEGER NOT NULL, item_id TEXT NOT NULL, allocated_bytes INTEGER NOT NULL, PRIMARY KEY (ts, item_id))")
        exec(db, "CREATE TABLE IF NOT EXISTS current_items (item_id TEXT PRIMARY KEY, name TEXT NOT NULL, allocated_bytes INTEGER NOT NULL, purpose TEXT NOT NULL)")

        for snap in 0..<20 {
            let ts = 1700000000 + snap * 300
            exec(db, "BEGIN TRANSACTION")
            for i in 0..<500 {
                exec(db, "INSERT OR REPLACE INTO bucket_history (ts, item_id, allocated_bytes) VALUES (\(ts), '/Users/demo/projects/repo-\(i)', \((i + 1) * 4096 + snap * 1024))")
            }
            exec(db, "COMMIT")
        }
        let t1 = nowMs()

        exec(db, "BEGIN TRANSACTION")
        for i in 0..<2000 {
            exec(db, "INSERT OR REPLACE INTO current_items (item_id, name, allocated_bytes, purpose) VALUES ('/Users/demo/projects/repo-\(i)', 'repo-\(i)', \((i + 1) * 8192), 'Development')")
        }
        exec(db, "COMMIT")
        let t2 = nowMs()

        var totalRows = 0
        for q in 0..<50 {
            let cutoff = 1700000000 + (q % 10) * 300
            var stmt: OpaquePointer?
            sqlite3_prepare_v2(db, "SELECT item_id, allocated_bytes FROM bucket_history WHERE ts = \(cutoff)", -1, &stmt, nil)
            while sqlite3_step(stmt) == SQLITE_ROW {
                totalRows += 1
            }
            sqlite3_finalize(stmt)
        }
        let t3 = nowMs()
        sqlite3_close(db)

        print(String(format: "sqlite3 write10k_ms=%.3f upsert2k_ms=%.3f query50_ms=%.3f total_ms=%.3f rows=%d",
                     t1 - t0, t2 - t1, t3 - t2, t3 - t0, totalRows))
    }
}
