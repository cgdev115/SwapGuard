import Foundation
import SQLite3

struct Point {
    let time, swap, compressed, disk: Int64
}

struct Leader: Codable {
    let name: String
    let pid: Int32
    let rss: Int64
    let footprint: Int64?
    init(_ row: TaskRow) {
        name = row.name; pid = row.pid; rss = row.usage.rss; footprint = row.usage.footprint
    }
}

// Confined to the sampling queue. Autocommit each system reading for recovery
// after an unclean shutdown. A page-limited cache keeps scans out of app memory.
final class History {
    private var db: OpaquePointer?
    private var checkpoint: Int64 = 0
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
    private var error: Failure { Failure("History: " + String(cString: sqlite3_errmsg(db))) }

    init(directory: URL) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("metrics.db")
        guard sqlite3_open(file.path, &db) == SQLITE_OK else {
            let failure = error; sqlite3_close(db); db = nil; throw failure
        }
        sqlite3_busy_timeout(db, 1500)
        try execute("""
        PRAGMA journal_mode=WAL;
        PRAGMA synchronous=FULL;
        PRAGMA wal_autocheckpoint=64;
        PRAGMA cache_size=-384;
        CREATE TABLE IF NOT EXISTS metrics(
          t INTEGER PRIMARY KEY, swap INTEGER, compressed INTEGER, disk INTEGER, reading BLOB, leaders BLOB
        );
        CREATE TABLE IF NOT EXISTS processes(t INTEGER PRIMARY KEY, sizes BLOB);
        """)
        try query("SELECT max(t) FROM processes") { checkpoint = sqlite3_column_int64($0, 0) }
    }

    deinit { sqlite3_close(db) }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }

    private func query(_ sql: String, blobs: [Data] = [], each: (OpaquePointer) throws -> Void = { _ in }) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error }
        defer { sqlite3_finalize(stmt) }
        for (i, blob) in blobs.enumerated() {
            let result = blob.withUnsafeBytes {
                sqlite3_bind_blob(stmt, Int32(i+1), $0.baseAddress, Int32($0.count), transient)
            }
            guard result == SQLITE_OK else { throw error }
        }
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_ROW: try each(stmt)
            case SQLITE_DONE: return
            default: throw error
            }
        }
    }

    func record(_ s: Sample, rows: [TaskRow]) throws {
        let t = s.time
        let encoder = JSONEncoder()
        let top = rows.prefix(6).map(Leader.init)
        try query("INSERT OR REPLACE INTO metrics VALUES(\(t),\(s.used),\(s.compressed),\(s.diskFree),?,?)",
                  blobs: [try encoder.encode(s), try encoder.encode(top)])
        if !rows.isEmpty && (t - checkpoint >= 300 || t < checkpoint) {
            // Fixed records of PID, start (microseconds), RSS and footprint in bytes.
            var bytes = Data(capacity: rows.count * 28)
            for row in rows {
                withUnsafeBytes(of: row.pid) { bytes.append(contentsOf: $0) }
                withUnsafeBytes(of: row.id.started) { bytes.append(contentsOf: $0) }
                withUnsafeBytes(of: row.usage.rss) { bytes.append(contentsOf: $0) }
                withUnsafeBytes(of: row.usage.footprint ?? -1) { bytes.append(contentsOf: $0) }
            }
            try query("INSERT OR REPLACE INTO processes VALUES(\(t),?)", blobs: [bytes])
            checkpoint = t
        }
        try execute("""
        DELETE FROM metrics WHERE t < \(t-604800);
        DELETE FROM processes WHERE t < \(t-86400-310);
        """)
    }

    func rates(_ rows: inout [TaskRow], at time: Int64) throws {
        for hours in [1, 6, 24] {
            let target = time - Int64(hours * 3600)
            try query("""
                SELECT t, sizes FROM processes WHERE t BETWEEN \(target-310) AND \(target+310)
                ORDER BY abs(t-\(target)) LIMIT 1
                """) { stmt in
                let elapsed = time - sqlite3_column_int64(stmt, 0)
                let data = UnsafeRawBufferPointer(start: sqlite3_column_blob(stmt, 1),
                                                  count: Int(sqlite3_column_bytes(stmt, 1)))
                guard data.count % 28 == 0 else { throw Failure("Invalid process checkpoint") }
                var old = [Identity: Usage](minimumCapacity: data.count / 28)
                for i in stride(from: 0, to: data.count, by: 28) {
                    let id = Identity(pid: data.loadUnaligned(fromByteOffset: i, as: Int32.self),
                                      started: data.loadUnaligned(fromByteOffset: i+4, as: UInt64.self))
                    let fp = data.loadUnaligned(fromByteOffset: i+20, as: Int64.self)
                    old[id] = Usage(rss: data.loadUnaligned(fromByteOffset: i+12, as: Int64.self),
                                    footprint: fp < 0 ? nil : fp)
                }
                for i in rows.indices {
                    if let previous = old[rows[i].id] {
                        rows[i].growth[hours] = Growth.measure(current: rows[i].usage, previous: previous,
                                                              elapsed: elapsed, hours: hours)
                    }
                }
            }
        }
    }

    func points(at time: Int64, days: Int) throws -> [Point] {
        let width = Int64(days * 300)
        var points = [Point]()
        // Stream in primary-key order instead of sorting the full week into
        // a temporary GROUP BY table. Keep just one extrema record per bucket.
        let start = time - Int64(days) * 86400
        try query("SELECT t,swap,compressed,disk FROM metrics WHERE t BETWEEN \(start) AND \(time) ORDER BY t") { stmt in
            let t = sqlite3_column_int64(stmt, 0)
            let swap = sqlite3_column_int64(stmt, 1)
            let compressed = sqlite3_column_int64(stmt, 2)
            let disk = sqlite3_column_int64(stmt, 3)
            if let p = points.last, p.time / width == t / width {
                let minimum = min(disk, p.disk)
                points[points.count - 1] = Point(time: t, swap: max(swap, p.swap),
                    compressed: max(compressed, p.compressed), disk: minimum < 0 ? max(disk, p.disk) : minimum)
            } else {
                points.append(Point(time: t, swap: swap, compressed: compressed, disk: disk))
            }
        }
        return points
    }

    func export(at time: Int64, rows: [TaskRow], to desktop: URL) throws -> URL {
        let stamp = ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: Double(time)))
            .replacingOccurrences(of: ":", with: "-")
        let dir = desktop.appendingPathComponent("SwapGuard-\(stamp)")
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = dir.appendingPathComponent("metrics.jsonl")
        guard fm.createFile(atPath: file.path, contents: nil) else { throw Failure("Could not create export") }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try query("SELECT reading,leaders FROM metrics WHERE t BETWEEN \(time-86400) AND \(time) ORDER BY t") { stmt in
            var line = Data("{\"metrics\":".utf8)
            for col: Int32 in [0,1] {
                if col == 1 { line.append(Data(",\"top\":".utf8)) }
                guard let ptr = sqlite3_column_blob(stmt, col) else { throw Failure("Invalid history entry") }
                line.append(ptr.assumingMemoryBound(to: UInt8.self), count: Int(sqlite3_column_bytes(stmt, col)))
            }
            line.append(Data("}\n".utf8))
            try handle.write(contentsOf: line)
        }
        try handle.synchronize()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(Array(rows.prefix(50))).write(to: dir.appendingPathComponent("processes.json"), options: .atomic)
        return dir
    }
}
