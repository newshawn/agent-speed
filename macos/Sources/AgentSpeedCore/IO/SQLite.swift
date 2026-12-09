import Darwin
import Foundation
import SQLite3

struct SQLiteError: Error, Equatable, CustomStringConvertible {
    var code: Int32
    var message: String

    var description: String { "SQLite error \(code): \(message)" }
}

/// One SQLite connection, used by a single thread or serial queue at a time (`SQLITE_OPEN_NOMUTEX`).
final class SQLiteConnection {
    enum Mode {
        /// `mode=ro`: never writes; the connection is also marked `query_only`.
        case readOnly
        /// `immutable=1`: reads the database file alone (no WAL, no locks) and creates nothing. Only valid while
        /// nothing writes the file.
        case immutable
        /// Strictly for private cloned snapshots inside AgentSpeed's own cache directory: allows SQLite to build
        /// a local `-shm` WAL-index for uncommitted `-wal` frames while preventing SQL writes (`query_only = 1`)
        /// and avoiding checkpoint writes back into the CoW-cloned `.db` (`wal_autocheckpoint = 0`).
        case readOnlySnapshot
        case readWriteCreate
    }

    static let defaultBusyTimeoutMs: Int32 = 2000

    private(set) var handle: OpaquePointer?

    init(path: String, mode: Mode, busyTimeoutMs: Int32 = SQLiteConnection.defaultBusyTimeoutMs) throws {
        let flags: Int32 = switch mode {
        case .readOnly: SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX
        case .immutable: SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        case .readOnlySnapshot: SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOMUTEX
        case .readWriteCreate: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX
        }
        let name = mode == .immutable ? Self.immutableURI(path) : path
        var db: OpaquePointer?
        let code = sqlite3_open_v2(name, &db, flags, nil)
        guard code == SQLITE_OK, let db else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "cannot open"
            sqlite3_close_v2(db)
            throw SQLiteError(code: code, message: message)
        }
        handle = db
        sqlite3_busy_timeout(db, busyTimeoutMs)
        sqlite3_extended_result_codes(db, 1)
        switch mode {
        case .readOnly, .immutable:
            try execute("PRAGMA query_only = 1")
        case .readOnlySnapshot:
            try execute("PRAGMA wal_autocheckpoint = 0")
            // Run WAL recovery into the private temp `-shm` before locking down `query_only = 1`.
            try execute("SELECT 1 FROM sqlite_master LIMIT 1")
            try execute("PRAGMA query_only = 1")
        case .readWriteCreate:
            break
        }
    }

    deinit { close() }

    /// `file:<percent-encoded path>?immutable=1`.
    static func immutableURI(_ path: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "/-._~")
        let escaped = path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path
        return "file:" + escaped + "?immutable=1"
    }

    func close() {
        guard let handle else { return }
        sqlite3_close_v2(handle)
        self.handle = nil
    }

    func execute(_ sql: String) throws {
        guard let handle else { throw SQLiteError(code: SQLITE_MISUSE, message: "closed") }
        let code = sqlite3_exec(handle, sql, nil, nil, nil)
        guard code == SQLITE_OK else { throw error(code) }
    }

    func prepare(_ sql: String) throws -> SQLiteStatement {
        guard let handle else { throw SQLiteError(code: SQLITE_MISUSE, message: "closed") }
        var statement: OpaquePointer?
        let code = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard code == SQLITE_OK, let statement else { throw error(code) }
        return SQLiteStatement(statement, connection: self)
    }

    /// Runs `body` inside `BEGIN IMMEDIATE … COMMIT`, rolling back when it throws.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let value = try body()
            try execute("COMMIT")
            return value
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func error(_ code: Int32) -> SQLiteError {
        SQLiteError(code: code, message: handle.map { String(cString: sqlite3_errmsg($0)) } ?? "closed")
    }
}

/// A prepared statement. Every read runs as its own short implicit transaction: the statement is reset as soon as
/// the caller is done with it, so no snapshot outlives a query.
final class SQLiteStatement {
    private let statement: OpaquePointer
    private let connection: SQLiteConnection

    fileprivate init(_ statement: OpaquePointer, connection: SQLiteConnection) {
        self.statement = statement
        self.connection = connection
    }

    deinit { sqlite3_finalize(statement) }

    private static var transient: sqlite3_destructor_type { unsafeBitCast(-1, to: sqlite3_destructor_type.self) }

    func bind(_ index: Int32, _ value: Int64) {
        sqlite3_bind_int64(statement, index, value)
    }

    func bind(_ index: Int32, _ value: Int) {
        sqlite3_bind_int64(statement, index, Int64(value))
    }

    func bind(_ index: Int32, _ value: Int64?) {
        if let value {
            sqlite3_bind_int64(statement, index, value)
        } else {
            sqlite3_bind_null(statement, index)
        }
    }

    func bind(_ index: Int32, _ value: Double) {
        sqlite3_bind_double(statement, index, value)
    }

    func bind(_ index: Int32, _ value: String) {
        sqlite3_bind_text(statement, index, value, -1, Self.transient)
    }

    func bind(_ index: Int32, _ value: String?) {
        if let value { bind(index, value) } else { sqlite3_bind_null(statement, index) }
    }

    func bind(_ index: Int32, _ value: Double?) {
        if let value { bind(index, value) } else { sqlite3_bind_null(statement, index) }
    }

    func bind(_ index: Int32, blob: UnsafeRawBufferPointer) {
        if let base = blob.baseAddress, blob.count > 0 {
            sqlite3_bind_blob(statement, index, base, Int32(blob.count), Self.transient)
        } else {
            sqlite3_bind_zeroblob(statement, index, 0)
        }
    }

    /// Advances to the next row. Returns false when done.
    func step() throws -> Bool {
        let code = sqlite3_step(statement)
        switch code {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw connection.error(code)
        }
    }

    /// Runs a statement that returns no rows, then resets it.
    func run() throws {
        defer { reset() }
        while try step() {}
    }

    /// Steps through every row, then resets the statement (also when `body` throws).
    func forEachRow(_ body: (SQLiteStatement) throws -> Void) throws {
        defer { reset() }
        while try step() { try body(self) }
    }

    func reset() {
        sqlite3_reset(statement)
        sqlite3_clear_bindings(statement)
    }

    func isNull(_ column: Int32) -> Bool {
        sqlite3_column_type(statement, column) == SQLITE_NULL
    }

    /// `SQLITE_INTEGER`, `SQLITE_FLOAT`, `SQLITE_TEXT`, `SQLITE_BLOB` or `SQLITE_NULL`.
    func type(_ column: Int32) -> Int32 {
        sqlite3_column_type(statement, column)
    }

    func int64(_ column: Int32) -> Int64 {
        sqlite3_column_int64(statement, column)
    }

    /// Nil for NULL and for values that are not integers.
    func optionalInt64(_ column: Int32) -> Int64? {
        sqlite3_column_type(statement, column) == SQLITE_INTEGER ? sqlite3_column_int64(statement, column) : nil
    }

    func double(_ column: Int32) -> Double {
        sqlite3_column_double(statement, column)
    }

    /// Nil for NULL.
    func optionalDouble(_ column: Int32) -> Double? {
        sqlite3_column_type(statement, column) == SQLITE_NULL ? nil : sqlite3_column_double(statement, column)
    }

    func string(_ column: Int32) -> String? {
        guard sqlite3_column_type(statement, column) != SQLITE_NULL,
              let text = sqlite3_column_text(statement, column) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, column))
        return String(decoding: UnsafeBufferPointer(start: text, count: count), as: UTF8.self)
    }

    /// The column's text bytes, borrowed for the duration of `body` (never copied).
    func withText<T>(_ column: Int32, _ body: (UnsafeRawBufferPointer) -> T) -> T {
        guard let text = sqlite3_column_text(statement, column) else { return body(UnsafeRawBufferPointer(start: nil, count: 0)) }
        let count = Int(sqlite3_column_bytes(statement, column))
        return body(UnsafeRawBufferPointer(start: text, count: count))
    }

    func withBlob<T>(_ column: Int32, _ body: (UnsafeRawBufferPointer) -> T) -> T {
        let pointer = sqlite3_column_blob(statement, column)
        let count = Int(sqlite3_column_bytes(statement, column))
        return body(UnsafeRawBufferPointer(start: pointer, count: pointer == nil ? 0 : count))
    }
}

/// Read-only incremental access to one blob (`sqlite3_blob_open`): only the bytes asked for are copied out, so a large
/// value is never loaded whole.
final class SQLiteBlob {
    private var blob: OpaquePointer?
    let count: Int

    init(_ connection: SQLiteConnection, table: String, column: String, rowid: Int64) throws {
        guard let handle = connection.handle else { throw SQLiteError(code: SQLITE_MISUSE, message: "closed") }
        let code = sqlite3_blob_open(handle, "main", table, column, rowid, 0, &blob)
        guard code == SQLITE_OK, let blob else {
            sqlite3_blob_close(blob)
            throw connection.error(code)
        }
        count = Int(sqlite3_blob_bytes(blob))
    }

    deinit { sqlite3_blob_close(blob) }

    /// `size` bytes from `offset`; throws for a range past the blob.
    func read(_ offset: Int, _ size: Int) throws -> [UInt8] {
        guard offset >= 0, size >= 0, offset <= count - size else {
            throw SQLiteError(code: SQLITE_ERROR, message: "read past the blob")
        }
        var bytes = [UInt8](repeating: 0, count: size)
        guard size > 0 else { return bytes }
        let code = bytes.withUnsafeMutableBytes { sqlite3_blob_read(blob, $0.baseAddress, Int32(size), Int32(offset)) }
        guard code == SQLITE_OK else { throw SQLiteError(code: code, message: "blob read failed") }
        return bytes
    }
}

/// Strictly read-only, zero-interference opener for foreign SQLite databases.
///
/// - When no non-empty `-wal` exists (`wal == nil || wal.size == 0`), opens the source file directly with
///   `?immutable=1` + `PRAGMA query_only = 1` (zero locks, zero `-shm`/`-wal` created or touched).
/// - When a non-empty `-wal` exists, clones `.db` and `.db-wal` via O(1) APFS `clonefile` (falling back to
///   `FileManager.copyItem` on `EXDEV`/`ENOTSUP`) into a private per-read UUID directory under
///   `~/Library/Caches/io.github.zoefix.agentspeed/sqlite-snap/`, opens the clone inside that private directory
///   so any `-shm` WAL-index lives solely inside AgentSpeed's cache, and removes the private directory on
///   `close()` / `deinit`. Never opens the original path in `.readOnly` mode while a non-empty WAL exists.
final class SQLiteReadOnlySnapshot {
    let connection: SQLiteConnection
    let isImmutable: Bool
    private var snapshotDirectory: String?

    static let cacheRoot: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Caches/io.github.zoefix.agentspeed/sqlite-snap", isDirectory: true)

    private static let sweepStaleOnce: Void = {
        sweepStaleDirectories(in: cacheRoot)
    }()

    /// True only when `<path>-wal` exists as a regular file with `size > 0`.
    static func hasNonEmptyWAL(_ path: String) -> Bool {
        guard let wal = FileStat.lstat(path + "-wal"), wal.isRegularFile else { return false }
        return wal.size > 0
    }

    /// Opens `path` without creating, locking, or touching any sidecar file in `path`'s directory.
    static func open(
        path: String,
        busyTimeoutMs: Int32 = SQLiteConnection.defaultBusyTimeoutMs
    ) throws -> SQLiteReadOnlySnapshot {
        guard FileStat.lstat(path)?.isRegularFile == true else {
            throw SQLiteError(code: SQLITE_CANTOPEN, message: "missing")
        }
        if hasNonEmptyWAL(path) {
            if let snapshot = try openClonedSnapshot(path: path, busyTimeoutMs: busyTimeoutMs) {
                return snapshot
            }
            // `-wal` disappeared or shrank to 0 bytes before cloning: safe to open `.immutable`.
        }
        let connection = try SQLiteConnection(path: path, mode: .immutable, busyTimeoutMs: busyTimeoutMs)
        return SQLiteReadOnlySnapshot(connection: connection, isImmutable: true, snapshotDirectory: nil)
    }

    private init(connection: SQLiteConnection, isImmutable: Bool, snapshotDirectory: String?) {
        self.connection = connection
        self.isImmutable = isImmutable
        self.snapshotDirectory = snapshotDirectory
    }

    func close() {
        connection.close()
        if let dir = snapshotDirectory {
            snapshotDirectory = nil
            try? FileManager.default.removeItem(atPath: dir)
        }
    }

    deinit { close() }

    private static func openClonedSnapshot(path: String, busyTimeoutMs: Int32) throws -> SQLiteReadOnlySnapshot? {
        _ = Self.sweepStaleOnce
        let fm = FileManager.default
        try fm.createDirectory(at: cacheRoot, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let dir = cacheRoot.appendingPathComponent("\(getpid())-\(UUID().uuidString)", isDirectory: true)
        guard mkdir(dir.path, 0o700) == 0 else {
            throw SQLiteError(code: SQLITE_CANTOPEN, message: "cannot create snapshot directory (\(errno))")
        }
        func cleanup() { try? fm.removeItem(atPath: dir.path) }

        let clonedDB = dir.appendingPathComponent("db.sqlite").path
        let clonedWAL = clonedDB + "-wal"
        do {
            try cloneOrCopy(from: path, to: clonedDB)
            let walCloned = try cloneOrCopyOptional(from: path + "-wal", to: clonedWAL)
            if !walCloned || (FileStat.lstat(clonedWAL)?.size ?? 0) == 0 {
                cleanup()
                return nil
            }
            _ = chmod(clonedDB, 0o600)
            _ = chmod(clonedWAL, 0o600)
            let connection = try SQLiteConnection(path: clonedDB, mode: .readOnlySnapshot, busyTimeoutMs: busyTimeoutMs)
            return SQLiteReadOnlySnapshot(connection: connection, isImmutable: false, snapshotDirectory: dir.path)
        } catch {
            cleanup()
            throw error
        }
    }

    private static func cloneOrCopy(from source: String, to destination: String) throws {
        if clonefile(source, destination, 0) == 0 { return }
        let err = errno
        if err == EXDEV || err == ENOTSUP || err == EOPNOTSUPP {
            try FileManager.default.copyItem(atPath: source, toPath: destination)
            return
        }
        throw SQLiteError(code: SQLITE_CANTOPEN, message: "clonefile failed (\(err))")
    }

    /// Returns `false` if `source` vanished before cloning (`ENOENT`).
    private static func cloneOrCopyOptional(from source: String, to destination: String) throws -> Bool {
        if clonefile(source, destination, 0) == 0 { return true }
        let err = errno
        if err == ENOENT { return false }
        if err == EXDEV || err == ENOTSUP || err == EOPNOTSUPP {
            do {
                try FileManager.default.copyItem(atPath: source, toPath: destination)
                return true
            } catch let nsError as NSError where nsError.domain == NSCocoaErrorDomain && nsError.code == NSFileReadNoSuchFileError {
                return false
            }
        }
        throw SQLiteError(code: SQLITE_CANTOPEN, message: "clonefile wal failed (\(err))")
    }

    /// Removes leftover snapshot directories from previous crashed/exited processes without disturbing live peers.
    static func sweepStaleDirectories(in root: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(atPath: root.path) else { return }
        let selfPid = getpid()
        for name in entries {
            let fullPath = root.appendingPathComponent(name).path
            if let dash = name.firstIndex(of: "-"), let pid = Int32(name[..<dash]), pid > 0 {
                if pid == selfPid { continue }
                if kill(pid, 0) == 0 || errno == EPERM { continue }
            }
            try? fm.removeItem(atPath: fullPath)
        }
    }
}
