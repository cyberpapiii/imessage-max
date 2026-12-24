import Foundation
import IMessageMaxContract
import SQLite3
import Synchronization

final class Database: @unchecked Sendable {
    static let defaultPath: String = {
        ("~/Library/Messages/chat.db" as NSString).expandingTildeInPath
    }()

    private let path: String
    var fileIdentity: DatabaseFileIdentity? { DatabaseFileIdentity(path: path) }
    private let schemaCache: Mutex<(DatabaseFileIdentity, SchemaCapabilities)?>

    init(path: String = Database.defaultPath) {
        self.path = path
        self.schemaCache = Mutex(nil)
    }

    func schema() throws -> SchemaCapabilities {
        let identity = DatabaseFileIdentity(path: path)
        if let (file, cached) = schemaCache.withLock({ $0 }), identity == file { return cached }
        let conn = try openReadOnly()
        defer { sqlite3_close(conn) }
        let probed = try SchemaCapabilities(probing: conn)
        if let identity { schemaCache.withLock { $0 = (identity, probed) } }
        return probed
    }

    static func checkAccess(path: String = defaultPath) -> (ok: Bool, status: DatabaseStatus) {
        if FileManager.default.fileExists(atPath: path), !FileManager.default.isReadableFile(atPath: path) {
            return (false, .permissionDenied)
        }
        do {
            sqlite3_close(try Database(path: path).openReadOnly())
            return (true, .accessible)
        } catch DatabaseError.notFound {
            return (false, .databaseNotFound)
        } catch {
            return (false, .permissionDenied)
        }
    }

    static var queryCountForTesting: Int? {
        get { queryCounter.withLock { $0 } }
        set { queryCounter.withLock { $0 = newValue } }
    }
    private static let queryCounter = Mutex<Int?>(nil)

    static var queryPlansForTesting: [[String]]? {
        get { queryPlans.withLock { $0 } }
        set { queryPlans.withLock { $0 = newValue } }
    }
    private static let queryPlans = Mutex<[[String]]?>(nil)

    // A connection is checked out exclusively. It never holds a statement
    // or a read transaction across calls, even when the handler suspends.
    private final class Reader: @unchecked Sendable {
        let path: String
        let identity: DatabaseFileIdentity?
        let conn: OpaquePointer

        init(_ db: Database, identity: DatabaseFileIdentity?) throws {
            path = db.path
            self.identity = identity
            conn = try db.openReadOnly()
        }

        deinit { sqlite3_close(conn) }
    }

    final class CallScope: Sendable {
        private struct State: Sendable {
            var active: [ObjectIdentifier: Reader] = [:]
            var idle: Reader?
            var cancelled = false
            var queries = 0
            var opens = 0
            var queryTime = Duration.zero
            var slowestQuery = Duration.zero
        }
        private let state = Mutex(State())

        var counts: (queries: Int, opens: Int) { state.withLock { ($0.queries, $0.opens) } }

        /// Time inside SQLite, reading its rows included.
        var queryTime: (total: Duration, slowest: Duration) {
            state.withLock { ($0.queryTime, $0.slowestQuery) }
        }

        func releaseReader() { state.withLock { $0.idle = nil } }

        func cancel() {
            state.withLock { state in
                state.cancelled = true
                // sqlite3_interrupt must finish before close or reuse.
                for reader in state.active.values { sqlite3_interrupt(reader.conn) }
            }
        }

        fileprivate func withReader<T>(_ db: Database, _ body: (OpaquePointer) throws -> T) throws -> T {
            let identity = DatabaseFileIdentity(path: db.path)
            let cached = state.withLock { state -> Reader? in
                guard let idle = state.idle, identity != nil, idle.identity == identity, idle.path == db.path else { return nil }
                state.idle = nil
                return idle
            }
            let reader = try cached ?? Reader(db, identity: identity)
            let id = ObjectIdentifier(reader)
            try state.withLock { state in
                guard !state.cancelled, !Task.isCancelled else { throw DatabaseError.cancelled }
                state.active[id] = reader
                state.queries += 1
                if cached == nil { state.opens += 1 }
            }
            var reusable = false
            let start = ContinuousClock.now
            defer {
                let elapsed = ContinuousClock.now - start
                state.withLock { state in
                    state.queryTime += elapsed
                    state.slowestQuery = max(state.slowestQuery, elapsed)
                    state.active[id] = nil
                    if reusable && !state.cancelled { state.idle = reader }
                }
            }
            let result = try body(reader.conn)
            reusable = sqlite3_get_autocommit(reader.conn) != 0
            return result
        }
    }

    @TaskLocal static var currentCall: CallScope?
    @TaskLocal static var deadline: ContinuousClock.Instant?
    struct DeadlineExceeded: Error {}

    static func interruptActiveQueries(in scope: CallScope) { scope.cancel() }

    func query<T>(
        _ sql: String,
        params: [Any] = [],
        map: (SQLiteRow) throws -> T
    ) throws -> [T] {
        var results: [T] = []
        try visit(sql, params: params) { row in results.append(try map(row)) }
        return results
    }

    func visit(_ sql: String, params: [Any] = [], _ consume: (SQLiteRow) throws -> Void) throws {
        try (Self.currentCall ?? CallScope()).withReader(self) { conn in
            guard let deadline = Self.deadline else {
                return try execute(conn, sql, params: params, consume)
            }
            // A DISTINCT or empty result can spend the whole budget before
            // sqlite3_step yields even one row to the caller.
            try withUnsafePointer(to: deadline) { pointer in
                sqlite3_progress_handler(conn, 4_096, { context in
                    guard let context else { return 0 }
                    return ContinuousClock.now >= context.load(as: ContinuousClock.Instant.self) ? 1 : 0
                }, UnsafeMutableRawPointer(mutating: pointer))
                defer { sqlite3_progress_handler(conn, 0, nil, nil) }
                do {
                    try execute(conn, sql, params: params, consume)
                } catch DatabaseError.cancelled where !Task.isCancelled && ContinuousClock.now >= deadline {
                    throw DeadlineExceeded()
                }
            }
        }
    }

    private func execute(_ conn: OpaquePointer, _ sql: String, params: [Any], _ consume: (SQLiteRow) throws -> Void) throws {
        Self.queryCounter.withLock { count in
            if let current = count { count = current + 1 }
        }

        if Task.isCancelled {
            throw DatabaseError.cancelled
        }

        if Self.queryPlansForTesting != nil {
            let plan = try explain(conn, sql: sql, params: params)
            Self.queryPlans.withLock { $0?.append(plan) }
        }

        let stmt = try prepare(conn, sql: sql, params: params)
        defer { sqlite3_finalize(stmt) }

        var stepResult = sqlite3_step(stmt)
        while stepResult == SQLITE_ROW {
            if Task.isCancelled {
                sqlite3_interrupt(conn)
                throw DatabaseError.cancelled
            }
            try consume(SQLiteRow(stmt))
            stepResult = sqlite3_step(stmt)
        }
        if stepResult == SQLITE_INTERRUPT || Task.isCancelled {
            throw DatabaseError.cancelled
        }
        guard stepResult == SQLITE_DONE else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(conn)))
        }
    }

    private func openReadOnly() throws -> OpaquePointer {
        guard FileManager.default.fileExists(atPath: path) else {
            throw DatabaseError.notFound(path)
        }

        var db: OpaquePointer?
        let result = sqlite3_open_v2(
            "file:\(path)?mode=ro",
            &db,
            SQLITE_OPEN_READONLY | SQLITE_OPEN_URI,
            nil
        )

        guard result == SQLITE_OK, let db = db else {
            // SQLite allocates a connection handle even when open fails and
            // requires sqlite3_close to free it.
            if let db = db {
                sqlite3_close(db)
            }
            throw DatabaseError.permissionDenied(path)
        }

        sqlite3_busy_timeout(db, 1000)
        var errMsg: UnsafeMutablePointer<CChar>?
        let pragmaResult = sqlite3_exec(db, "PRAGMA query_only = ON", nil, nil, &errMsg)
        if pragmaResult != SQLITE_OK {
            let detail = errMsg.map { String(cString: $0) } ?? "unknown error"
            sqlite3_free(errMsg)
            sqlite3_close(db)
            throw DatabaseError.queryFailed("Failed to enforce read-only mode: \(detail)")
        }

        return db
    }

    private func explain(_ conn: OpaquePointer, sql: String, params: [Any]) throws -> [String] {
        let stmt = try prepare(conn, sql: "EXPLAIN QUERY PLAN " + sql, params: params)
        defer { sqlite3_finalize(stmt) }
        var lines: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            lines.append(SQLiteRow(stmt).string(3) ?? "")
        }
        return lines
    }

    private func prepare(
        _ conn: OpaquePointer,
        sql: String,
        params: [Any]
    ) throws -> OpaquePointer {
        var stmt: OpaquePointer?

        guard sqlite3_prepare_v2(conn, sql, -1, &stmt, nil) == SQLITE_OK,
              let stmt = stmt else {
            throw DatabaseError.queryFailed(String(cString: sqlite3_errmsg(conn)))
        }

        for (index, param) in params.enumerated() {
            let idx = Int32(index + 1)
            let rc: Int32
            switch param {
            case let value as Bool:
                rc = sqlite3_bind_int64(stmt, idx, value ? 1 : 0)
            case let value as Int:
                rc = sqlite3_bind_int64(stmt, idx, Int64(value))
            case let value as Int64:
                rc = sqlite3_bind_int64(stmt, idx, value)
            case let value as String:
                rc = sqlite3_bind_text(stmt, idx, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case let value as Double:
                rc = sqlite3_bind_double(stmt, idx, value)
            case let value as Data:
                rc = value.withUnsafeBytes { ptr in
                    sqlite3_bind_blob(stmt, idx, ptr.baseAddress, Int32(value.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            case is NSNull:
                rc = sqlite3_bind_null(stmt, idx)
            default:
                sqlite3_finalize(stmt)
                throw DatabaseError.invalidData(
                    "Unsupported SQL parameter type at index \(index): \(type(of: param))"
                )
            }
            guard rc == SQLITE_OK else {
                let message = String(cString: sqlite3_errmsg(conn))
                sqlite3_finalize(stmt)
                throw DatabaseError.queryFailed("bind failed at index \(index): \(message)")
            }
        }

        return stmt
    }
}
