import Foundation
import SQLite3

/// Tracks commitment scanning history for incremental updates
/// Remembers what threads we've scanned and when, enabling efficient delta scans
class CommitmentScanTracker {
    static let shared = CommitmentScanTracker()

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        return f
    }()

    /// `commitment_extractions` stores timestamps in TWO shapes, and a reader that knows only one
    /// of them fails silently: `extracted_at` comes from the column's CURRENT_TIMESTAMP default
    /// ("2026-03-13 11:30:59", UTC, no T and no zone) while `closed_at` is written by
    /// ISO8601DateFormatter ("2026-03-17T06:50:02Z"). ISO8601DateFormatter returns nil for the
    /// first shape, so every reader that used it on `extracted_at` silently got nil — which is how
    /// `markCommitmentClosed` came to report daysOpen = 0 for every commitment it ever closed.
    private static let currentTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        f.timeZone = TimeZone(identifier: "UTC")
        f.locale = Locale(identifier: "en_US_POSIX")
        return f
    }()

    static func parseStoredTimestamp(_ value: String) -> Date? {
        if let d = isoFormatter.date(from: value) { return d }
        return currentTimestampFormatter.date(from: value)
    }

    private let dbPath: URL
    private var db: OpaquePointer?
    private let dbLock = NSLock()

    private init() {
        let alfredDir = AlfredPaths.dataURL

        try? FileManager.default.createDirectory(at: alfredDir, withIntermediateDirectories: true)

        self.dbPath = alfredDir.appendingPathComponent("commitment_scan.db")

        setupDatabase()
    }

    deinit {
        sqlite3_close(db)
    }

    // MARK: - Database Setup

    private func setupDatabase() {
        guard sqlite3_open(dbPath.path, &db) == SQLITE_OK else {
            print("⚠️ Failed to open commitment scan database")
            return
        }

        sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
        sqlite3_exec(db, "PRAGMA synchronous=NORMAL", nil, nil, nil)

        // Thread scan history - tracks when each thread was last scanned
        let createThreadHistoryTable = """
        CREATE TABLE IF NOT EXISTS thread_scan_history (
            thread_id TEXT PRIMARY KEY,
            thread_name TEXT,
            platform TEXT,
            last_scanned_at DATETIME,
            last_message_timestamp DATETIME,
            messages_scanned INTEGER DEFAULT 0,
            commitments_found INTEGER DEFAULT 0
        )
        """

        // Commitment extraction log - tracks what we've extracted
        let createExtractionLogTable = """
        CREATE TABLE IF NOT EXISTS commitment_extractions (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            commitment_hash TEXT UNIQUE,
            thread_id TEXT,
            extracted_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            commitment_type TEXT,
            title TEXT,
            counterparty TEXT,
            confidence REAL,
            was_closed BOOLEAN DEFAULT 0,
            closed_at DATETIME
        )
        """

        // Closure detection log - tracks closure signals we've detected
        let createClosureLogTable = """
        CREATE TABLE IF NOT EXISTS closure_detections (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            commitment_hash TEXT,
            detected_at DATETIME DEFAULT CURRENT_TIMESTAMP,
            closure_signal TEXT,
            confidence REAL,
            auto_closed BOOLEAN DEFAULT 0,
            user_confirmed BOOLEAN
        )
        """

        var errMsg: UnsafeMutablePointer<CChar>?
        sqlite3_exec(db, createThreadHistoryTable, nil, nil, &errMsg)
        sqlite3_exec(db, createExtractionLogTable, nil, nil, &errMsg)
        sqlite3_exec(db, createClosureLogTable, nil, nil, &errMsg)

        // Per-item user affordances (non-destructive): a display-title override (the commitment_hash
        // stays the identity, so auto-closure/dedup keep working) and a snooze-until timestamp.
        sqlite3_exec(db, "ALTER TABLE commitment_extractions ADD COLUMN user_title TEXT", nil, nil, nil)
        sqlite3_exec(db, "ALTER TABLE commitment_extractions ADD COLUMN snooze_until DATETIME", nil, nil, nil)

        // Performance indexes
        // The words a commitment was extracted from. Kept beside the extraction, keyed by the same
        // hash, so every later surface can show its source instead of a bare title.
        sqlite3_exec(db, """
        CREATE TABLE IF NOT EXISTS commitment_evidence (
            commitment_hash TEXT PRIMARY KEY,
            quote TEXT,
            said_by TEXT,
            said_at TEXT,
            recorded_at DATETIME DEFAULT CURRENT_TIMESTAMP
        )
        """, nil, nil, nil)
        // One sentence saying what the commitment is about, written by the extractor.
        sqlite3_exec(db, "ALTER TABLE commitment_evidence ADD COLUMN because TEXT", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_ce_thread_open ON commitment_extractions(thread_id, was_closed)", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_ce_was_closed ON commitment_extractions(was_closed)", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_cd_commitment_hash ON closure_detections(commitment_hash)", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_cd_pending ON closure_detections(auto_closed, user_confirmed)", nil, nil, nil)
        sqlite3_exec(db, "CREATE INDEX IF NOT EXISTS idx_tsh_last_scanned ON thread_scan_history(last_scanned_at)", nil, nil, nil)

        print("✓ Commitment scan database ready")
    }

    // MARK: - Thread Scan History

    /// Get the last scan time for a thread (returns nil if never scanned)
    func getLastScanTime(threadId: String) -> Date? {
        dbLock.lock()
        defer { dbLock.unlock() }

        let query = "SELECT last_scanned_at FROM thread_scan_history WHERE thread_id = ?"
        var stmt: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, threadId)

        if sqlite3_step(stmt) == SQLITE_ROW {
            if let datePtr = sqlite3_column_text(stmt, 0) {
                let dateStr = String(cString: datePtr)
                let formatter = Self.isoFormatter
                return formatter.date(from: dateStr)
            }
        }

        return nil
    }

    /// Get the last message timestamp we processed for a thread
    func getLastMessageTimestamp(threadId: String) -> Date? {
        dbLock.lock()
        defer { dbLock.unlock() }

        let query = "SELECT last_message_timestamp FROM thread_scan_history WHERE thread_id = ?"
        var stmt: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, threadId)

        if sqlite3_step(stmt) == SQLITE_ROW {
            if let datePtr = sqlite3_column_text(stmt, 0) {
                let dateStr = String(cString: datePtr)
                let formatter = Self.isoFormatter
                return formatter.date(from: dateStr)
            }
        }

        return nil
    }

    /// Record that we scanned a thread
    func recordThreadScan(
        threadId: String,
        threadName: String,
        platform: String,
        lastMessageTimestamp: Date,
        messagesScanned: Int,
        commitmentsFound: Int
    ) {
        dbLock.lock()
        defer { dbLock.unlock() }

        let formatter = Self.isoFormatter
        let now = formatter.string(from: Date())
        let lastMsgTime = formatter.string(from: lastMessageTimestamp)

        let sql = """
        INSERT OR REPLACE INTO thread_scan_history
        (thread_id, thread_name, platform, last_scanned_at, last_message_timestamp, messages_scanned, commitments_found)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, threadId)
        bindText(stmt, 2, threadName)
        bindText(stmt, 3, platform)
        bindText(stmt, 4, now)
        bindText(stmt, 5, lastMsgTime)
        sqlite3_bind_int(stmt, 6, Int32(messagesScanned))
        sqlite3_bind_int(stmt, 7, Int32(commitmentsFound))

        sqlite3_step(stmt)
    }

    /// Get all threads that need scanning (not scanned recently or never scanned)
    /// Thread id → the name it was last scanned under (a group's title, or a person's name).
    func threadNames() -> [String: String] {
        dbLock.lock()
        defer { dbLock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT thread_id, thread_name FROM thread_scan_history WHERE thread_name IS NOT NULL", -1, &stmt, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(stmt) }
        var out: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let id = sqlite3_column_text(stmt, 0), let name = sqlite3_column_text(stmt, 1) else { continue }
            out[String(cString: id)] = String(cString: name)
        }
        return out
    }

    func getThreadsNeedingScan(maxAge: TimeInterval = 3600) -> [String] {
        dbLock.lock()
        defer { dbLock.unlock() }

        let cutoff = Date().addingTimeInterval(-maxAge)
        let formatter = Self.isoFormatter
        let cutoffStr = formatter.string(from: cutoff)

        let query = """
        SELECT thread_id FROM thread_scan_history
        WHERE last_scanned_at < ? OR last_scanned_at IS NULL
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, cutoffStr)

        var threads: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let idPtr = sqlite3_column_text(stmt, 0) {
                threads.append(String(cString: idPtr))
            }
        }

        return threads
    }

    // MARK: - Commitment Extraction Tracking

    /// Check if we've already extracted a commitment (by hash)
    func hasExtractedCommitment(hash: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }

        let query = "SELECT 1 FROM commitment_extractions WHERE commitment_hash = ?"
        var stmt: OpaquePointer?

        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, hash)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// Record a commitment extraction
    func recordExtraction(
        hash: String,
        threadId: String,
        type: String,
        title: String,
        counterparty: String,
        confidence: Double
    ) {
        dbLock.lock()
        defer { dbLock.unlock() }

        let sql = """
        INSERT OR IGNORE INTO commitment_extractions
        (commitment_hash, thread_id, commitment_type, title, counterparty, confidence)
        VALUES (?, ?, ?, ?, ?, ?)
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, hash)
        bindText(stmt, 2, threadId)
        bindText(stmt, 3, type)
        bindText(stmt, 4, title)
        bindText(stmt, 5, counterparty)
        sqlite3_bind_double(stmt, 6, confidence)

        sqlite3_step(stmt)
    }

    /// Keep the message a commitment came from. First writer wins: a rescan must not replace the
    /// original words with a later paraphrase.
    func recordEvidence(hash: String, quote: String, saidBy: String?, saidAt: Date?, because: String? = nil) {
        let q = quote.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return }
        dbLock.lock()
        defer { dbLock.unlock() }
        var stmt: OpaquePointer?
        let sql = "INSERT OR IGNORE INTO commitment_evidence (commitment_hash, quote, said_by, said_at, because) VALUES (?, ?, ?, ?, ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, hash)
        bindText(stmt, 2, String(q.prefix(600)))
        if let s = saidBy { bindText(stmt, 3, s) } else { sqlite3_bind_null(stmt, 3) }
        if let d = saidAt { bindText(stmt, 4, Self.isoFormatter.string(from: d)) } else { sqlite3_bind_null(stmt, 4) }
        if let b = because?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty { bindText(stmt, 5, String(b.prefix(300))) } else { sqlite3_bind_null(stmt, 5) }
        sqlite3_step(stmt)
    }

    func evidence(hash: String) -> (quote: String, saidBy: String?, saidAt: String?, because: String?)? {
        dbLock.lock()
        defer { dbLock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT quote, said_by, said_at, because FROM commitment_evidence WHERE commitment_hash = ?", -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, hash)
        guard sqlite3_step(stmt) == SQLITE_ROW, let q = sqlite3_column_text(stmt, 0) else { return nil }
        return (String(cString: q), sqlite3_column_text(stmt, 1).map { String(cString: $0) },
                sqlite3_column_text(stmt, 2).map { String(cString: $0) },
                sqlite3_column_text(stmt, 3).map { String(cString: $0) })
    }

    /// The extraction a title + counterparty came from, open or closed, newest first. Lets a to-do
    /// that arrived by another road (the old Notion import) find its thread and its real age.
    func findExtraction(title: String, counterparty: String) -> (hash: String, threadId: String, extractedAt: Date?)? {
        dbLock.lock()
        defer { dbLock.unlock() }
        var stmt: OpaquePointer?
        let sql = """
        SELECT commitment_hash, thread_id, extracted_at FROM commitment_extractions
        WHERE LOWER(TRIM(COALESCE(NULLIF(user_title,''), title))) = LOWER(TRIM(?))
          AND LOWER(TRIM(counterparty)) = LOWER(TRIM(?)) AND thread_id IS NOT NULL AND thread_id != ''
        ORDER BY extracted_at DESC LIMIT 1
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, title); bindText(stmt, 2, counterparty)
        guard sqlite3_step(stmt) == SQLITE_ROW, let h = sqlite3_column_text(stmt, 0), let t = sqlite3_column_text(stmt, 1) else { return nil }
        let at = sqlite3_column_text(stmt, 2).map { String(cString: $0) }.flatMap { Self.parseStoredTimestamp($0) }
        return (String(cString: h), String(cString: t), at)
    }

    /// Reset all commitment extractions (used after hash algorithm changes)
    func resetExtractions() {
        dbLock.lock()
        defer { dbLock.unlock() }

        let sql = "DELETE FROM commitment_extractions"
        sqlite3_exec(db, sql, nil, nil, nil)
        print("🗑️  Local commitment_extractions table cleared for re-hashing")
    }

    /// Get open commitments for a thread (not yet closed)
    func getOpenCommitmentsForThread(threadId: String) -> [(hash: String, title: String, type: String, counterparty: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }

        let query = """
        SELECT commitment_hash, title, commitment_type, counterparty
        FROM commitment_extractions
        WHERE thread_id = ? AND was_closed = 0
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, threadId)

        var results: [(String, String, String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hash = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let type = String(cString: sqlite3_column_text(stmt, 2))
            let counterparty = String(cString: sqlite3_column_text(stmt, 3))
            results.append((hash, title, type, counterparty))
        }

        return results
    }

    /// Get all open commitments across all threads (not yet closed). Includes source
    /// thread + extraction confidence so the Desk can show per-item "why this is here".
    func getAllOpenCommitments() -> [(hash: String, title: String, type: String, counterparty: String, extractedAt: String, threadId: String, confidence: Double)] {
        dbLock.lock()
        defer { dbLock.unlock() }

        // Display the user's edited title when present; hide items snoozed to a future time.
        let query = """
        SELECT commitment_hash, COALESCE(NULLIF(user_title,''), title), commitment_type, counterparty, extracted_at, thread_id, confidence
        FROM commitment_extractions
        WHERE was_closed = 0
          AND (snooze_until IS NULL OR snooze_until <= CURRENT_TIMESTAMP)
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var results: [(String, String, String, String, String, String, Double)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hash = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let type = String(cString: sqlite3_column_text(stmt, 2))
            let counterparty = String(cString: sqlite3_column_text(stmt, 3))
            let extractedAt = sqlite3_column_text(stmt, 4).map { String(cString: $0) } ?? "unknown"
            let threadId = sqlite3_column_text(stmt, 5).map { String(cString: $0) } ?? ""
            let confidence = sqlite3_column_double(stmt, 6)
            results.append((hash, title, type, counterparty, extractedAt, threadId, confidence))
        }

        return results
    }

    // MARK: - Per-item affordances (edit / snooze)

    /// Non-destructive rename: stores a display-title override. The commitment_hash — and therefore
    /// auto-closure and dedup — stay tied to the original text. Empty string clears the override.
    @discardableResult
    func setCommitmentTitle(hash: String, title: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql = "UPDATE commitment_extractions SET user_title = ? WHERE commitment_hash = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, title)
        bindText(stmt, 2, hash)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    /// Snooze an item off the desk until `until` (nil un-snoozes). Snoozed items are excluded from
    /// getAllOpenCommitments until the time passes, then reappear on their own.
    @discardableResult
    func snoozeCommitment(hash: String, until: Date?) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        let sql = "UPDATE commitment_extractions SET snooze_until = ? WHERE commitment_hash = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(stmt) }
        if let until = until {
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss"; f.timeZone = TimeZone(identifier: "UTC")
            bindText(stmt, 1, f.string(from: until))
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        bindText(stmt, 2, hash)
        return sqlite3_step(stmt) == SQLITE_DONE
    }

    // MARK: - Closure Detection

    /// Record a closure detection (skips if user already rejected or a pending detection exists)
    func recordClosureDetection(
        commitmentHash: String,
        closureSignal: String,
        confidence: Double,
        autoClosed: Bool
    ) {
        dbLock.lock()
        defer { dbLock.unlock() }

        // Skip if user already rejected a closure for this commitment
        // or if there's already a pending detection (user_confirmed IS NULL)
        let checkSql = """
        SELECT COUNT(*) FROM closure_detections
        WHERE commitment_hash = ? AND (user_confirmed = 0 OR user_confirmed IS NULL)
        """
        var checkStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, checkSql, -1, &checkStmt, nil) == SQLITE_OK {
            bindText(checkStmt, 1, commitmentHash)
            if sqlite3_step(checkStmt) == SQLITE_ROW {
                let count = sqlite3_column_int(checkStmt, 0)
                sqlite3_finalize(checkStmt)
                if count > 0 {
                    return // Already rejected or already pending — don't re-create
                }
            } else {
                sqlite3_finalize(checkStmt)
            }
        }

        let sql = """
        INSERT INTO closure_detections
        (commitment_hash, closure_signal, confidence, auto_closed)
        VALUES (?, ?, ?, ?)
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, commitmentHash)
        bindText(stmt, 2, closureSignal)
        sqlite3_bind_double(stmt, 3, confidence)
        sqlite3_bind_int(stmt, 4, autoClosed ? 1 : 0)

        sqlite3_step(stmt)
    }

    /// Mark a commitment as closed and record completion in learning system
    func markCommitmentClosed(hash: String, closureMethod: String = "unknown") {
        // First, look up commitment details before closing (need counterparty, type, extracted_at)
        var counterparty = ""
        var commitmentType = ""
        var daysOpen = 0
        var wasOverdue = false
        // Whether this commitment was ALREADY closed before this call. Closing an already-closed
        // commitment must be a no-op, not a second completion event -- see the guard below.
        var alreadyClosed = false

        dbLock.lock()
        let lookupSql = "SELECT counterparty, commitment_type, extracted_at, was_closed FROM commitment_extractions WHERE commitment_hash = ?"
        var lookupStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, lookupSql, -1, &lookupStmt, nil) == SQLITE_OK {
            bindText(lookupStmt, 1, hash)
            if sqlite3_step(lookupStmt) == SQLITE_ROW {
                if let cp = sqlite3_column_text(lookupStmt, 0) {
                    counterparty = String(cString: cp)
                }
                if let ct = sqlite3_column_text(lookupStmt, 1) {
                    commitmentType = String(cString: ct)
                }
                if let ea = sqlite3_column_text(lookupStmt, 2) {
                    let extractedStr = String(cString: ea)
                    if let extractedDate = Self.parseStoredTimestamp(extractedStr) {
                        daysOpen = max(0, Calendar.current.dateComponents([.day], from: extractedDate, to: Date()).day ?? 0)
                        // Consider overdue if open more than 14 days
                        wasOverdue = daysOpen > 14
                    }
                }
                alreadyClosed = sqlite3_column_int(lookupStmt, 3) == 1
            }
        }
        sqlite3_finalize(lookupStmt)

        // Now mark as closed
        let formatter = Self.isoFormatter
        let now = formatter.string(from: Date())

        // `AND was_closed = 0` keeps the ORIGINAL closure time. Without it a second closer
        // rewrites closed_at to its own clock and the real closure date is lost.
        let sql = "UPDATE commitment_extractions SET was_closed = 1, closed_at = ? WHERE commitment_hash = ? AND was_closed = 0"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            dbLock.unlock()
            return
        }

        bindText(stmt, 1, now)
        bindText(stmt, 2, hash)

        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
        dbLock.unlock()

        // Record in learning system (outside lock to avoid deadlock).
        //
        // Only for a commitment that was actually OPEN until this call. Two separate reverse-sync
        // passes exist -- Phase 1.5 of the background commitment scan and
        // `syncCommitmentsFromNotion` -- and both ask Notion for the status of every open
        // commitment and close the ones marked Done. Each takes its own snapshot of the open set,
        // so when they overlap both close the same commitments and, before this guard, both wrote a
        // "completed" row: 192 commitments produced 192 `notion-manual` plus 192
        // `notion-reverse-sync` events on 2026-11-03, inflating every completion count on that path
        // about twofold. Guarding here fixes the whole class rather than one pair of callers,
        // because any future duplicate closer is equally harmless.
        if !counterparty.isEmpty && !alreadyClosed {
            WorkflowLearningService.shared.recordCommitmentCompleted(
                hash: hash,
                counterparty: counterparty,
                commitmentType: commitmentType,
                daysOpen: daysOpen,
                wasOverdue: wasOverdue,
                closureMethod: closureMethod
            )
        }
    }

    // MARK: - Stale Sweep

    /// How long an open commitment may sit before the sweep closes it.
    static let staleCommitmentDays = 30

    /// Close every open commitment Alfred first saw more than `olderThanDays` ago.
    ///
    /// The age used is `extracted_at`, which is when Alfred first noticed the commitment — the
    /// same clock the Desk shows as "age_days", so this sweeps exactly what the user sees as old.
    ///
    /// It deliberately does NOT go through `markCommitmentClosed`. That reports the closure to
    /// `WorkflowLearningService` as a *completed* commitment, and a swept commitment was abandoned,
    /// not completed. Feeding a few hundred abandonments in as "completed after 90 days" would
    /// teach the learning system the opposite of the truth — and it has only just been revived
    /// after a four-month stall, so it has little real signal to outweigh them.
    ///
    /// Returns the hashes it closed. They are also appended to ~/.alfred/stale_sweep_log.jsonl so
    /// a sweep can be undone later with `reopenCommitment(hash:)`.
    @discardableResult
    func sweepStaleCommitments(olderThanDays: Int = CommitmentScanTracker.staleCommitmentDays)
        -> [String]
    {
        guard olderThanDays >= 1 else { return [] }

        dbLock.lock()

        // Compared with SQLite's own `datetime()` rather than a formatted Swift string, because
        // this table stores two different shapes: `extracted_at` comes from the column's
        // CURRENT_TIMESTAMP default ("2026-03-13 11:30:59") while `closed_at` is written by
        // ISO8601DateFormatter ("2026-03-17T06:50:02Z"). datetime() parses both.
        let modifier = "-\(olderThanDays) days"
        var hashes: [String] = []
        var titles: [String: String] = [:]

        let selectSql = """
        SELECT commitment_hash, title FROM commitment_extractions
        WHERE was_closed = 0
          AND extracted_at IS NOT NULL
          AND datetime(extracted_at) < datetime('now', ?)
        """
        var selStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, selectSql, -1, &selStmt, nil) == SQLITE_OK {
            bindText(selStmt, 1, modifier)
            while sqlite3_step(selStmt) == SQLITE_ROW {
                guard let h = sqlite3_column_text(selStmt, 0) else { continue }
                let hash = String(cString: h)
                hashes.append(hash)
                if let t = sqlite3_column_text(selStmt, 1) {
                    titles[hash] = String(cString: t)
                }
            }
        }
        sqlite3_finalize(selStmt)

        guard !hashes.isEmpty else {
            dbLock.unlock()
            print("🧹 Stale commitment sweep: 0 open commitments older than \(olderThanDays)d")
            return []
        }

        let now = Self.isoFormatter.string(from: Date())
        let updateSql = """
        UPDATE commitment_extractions SET was_closed = 1, closed_at = ?
        WHERE was_closed = 0
          AND extracted_at IS NOT NULL
          AND datetime(extracted_at) < datetime('now', ?)
        """
        var updStmt: OpaquePointer?
        var closed = 0
        if sqlite3_prepare_v2(db, updateSql, -1, &updStmt, nil) == SQLITE_OK {
            bindText(updStmt, 1, now)
            bindText(updStmt, 2, modifier)
            if sqlite3_step(updStmt) == SQLITE_DONE {
                closed = Int(sqlite3_changes(db))
            }
        }
        sqlite3_finalize(updStmt)
        dbLock.unlock()

        appendStaleSweepLog(hashes: hashes, titles: titles, olderThanDays: olderThanDays, closedAt: now)
        print("🧹 Stale commitment sweep: closed \(closed) commitment(s) older than \(olderThanDays)d "
              + "(selected \(hashes.count)); undo list in ~/.alfred/stale_sweep_log.jsonl")
        return hashes
    }

    /// One JSON line per sweep, so what it closed stays recoverable after the fact.
    private func appendStaleSweepLog(hashes: [String], titles: [String: String],
                                      olderThanDays: Int, closedAt: String) {
        let path = AlfredPaths.data("stale_sweep_log.jsonl")
        let entry: [String: Any] = [
            "swept_at": closedAt,
            "older_than_days": olderThanDays,
            "count": hashes.count,
            "items": hashes.map { ["hash": $0, "title": titles[$0] ?? ""] }
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: entry),
              var line = String(data: data, encoding: .utf8) else { return }
        line += "\n"
        if let handle = FileHandle(forWritingAtPath: path) {
            handle.seekToEndOfFile()
            handle.write(Data(line.utf8))
            try? handle.close()
        } else {
            try? line.write(toFile: path, atomically: true, encoding: .utf8)
        }
    }

    /// Reopen a previously-closed commitment (Undo of a Desk "clear"). Local only —
    /// the Notion side is reopened best-effort by the caller. The Desk queue reads
    /// `was_closed = 0`, so this alone restores the row.
    func reopenCommitment(hash: String) {
        dbLock.lock()
        defer { dbLock.unlock() }

        let sql = "UPDATE commitment_extractions SET was_closed = 0, closed_at = NULL WHERE commitment_hash = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, hash)
        sqlite3_step(stmt)
    }

    /// Reject a closure detection (user says it's not actually closed)
    func rejectClosureDetection(hash: String) {
        dbLock.lock()
        defer { dbLock.unlock() }

        let sql = "UPDATE closure_detections SET user_confirmed = 0 WHERE commitment_hash = ? AND user_confirmed IS NULL"

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, hash)
        sqlite3_step(stmt)

        print("❌ User rejected closure for commitment: \(hash.prefix(8))...")
    }

    /// Clean up orphaned closure detections that reference non-existent commitment extractions
    func cleanupOrphanedData() -> (orphanedClosures: Int, stalePending: Int) {
        dbLock.lock()
        defer { dbLock.unlock() }

        // Count orphaned closure_detections
        var orphanedCount = 0
        let countSql = """
        SELECT COUNT(*) FROM closure_detections cd
        LEFT JOIN commitment_extractions ce ON cd.commitment_hash = ce.commitment_hash
        WHERE ce.commitment_hash IS NULL
        """
        var countStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, countSql, -1, &countStmt, nil) == SQLITE_OK {
            if sqlite3_step(countStmt) == SQLITE_ROW {
                orphanedCount = Int(sqlite3_column_int(countStmt, 0))
            }
        }
        sqlite3_finalize(countStmt)

        // Delete orphaned closure_detections
        let deleteSql = """
        DELETE FROM closure_detections WHERE commitment_hash NOT IN (
            SELECT commitment_hash FROM commitment_extractions
        )
        """
        sqlite3_exec(db, deleteSql, nil, nil, nil)

        // Count and clean stale pending (user_confirmed IS NULL but older than 30 days)
        var staleCount = 0
        let staleCountSql = """
        SELECT COUNT(*) FROM closure_detections
        WHERE user_confirmed IS NULL AND detected_at < datetime('now', '-30 days')
        """
        var staleStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, staleCountSql, -1, &staleStmt, nil) == SQLITE_OK {
            if sqlite3_step(staleStmt) == SQLITE_ROW {
                staleCount = Int(sqlite3_column_int(staleStmt, 0))
            }
        }
        sqlite3_finalize(staleStmt)

        // Auto-reject stale pending closures (30+ days old)
        let staleCleanSql = """
        UPDATE closure_detections SET user_confirmed = 0
        WHERE user_confirmed IS NULL AND detected_at < datetime('now', '-30 days')
        """
        sqlite3_exec(db, staleCleanSql, nil, nil, nil)

        print("🧹 Cleaned \(orphanedCount) orphaned closure detections, \(staleCount) stale pending")
        return (orphanedClosures: orphanedCount, stalePending: staleCount)
    }

    /// Get pending closure detections that need user confirmation
    func getPendingClosureConfirmations() -> [(hash: String, title: String, signal: String, confidence: Double)] {
        dbLock.lock()
        defer { dbLock.unlock() }

        let query = """
        SELECT cd.commitment_hash, ce.title, cd.closure_signal, cd.confidence
        FROM closure_detections cd
        JOIN commitment_extractions ce ON cd.commitment_hash = ce.commitment_hash
        WHERE cd.auto_closed = 0 AND cd.user_confirmed IS NULL AND ce.was_closed = 0
        ORDER BY cd.detected_at DESC
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var results: [(String, String, String, Double)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hash = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let signal = String(cString: sqlite3_column_text(stmt, 2))
            let confidence = sqlite3_column_double(stmt, 3)
            results.append((hash, title, signal, confidence))
        }

        return results
    }

    /// Get recent auto-closures (for UI transparency — shows what Alfred auto-closed)
    func getRecentAutoClosures(limit: Int = 10) -> [(hash: String, title: String, signal: String, confidence: Double, closedAt: String, reason: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }

        let query = """
        SELECT cd.commitment_hash, ce.title, cd.closure_signal, cd.confidence, ce.closed_at,
               COALESCE(
                   CASE WHEN cd.user_confirmed = 1 THEN 'user_confirmed'
                        WHEN cd.auto_closed = 1 THEN 'auto_closed'
                        ELSE 'unknown' END,
                   'unknown'
               ) as closure_method
        FROM closure_detections cd
        JOIN commitment_extractions ce ON cd.commitment_hash = ce.commitment_hash
        WHERE ce.was_closed = 1
          AND (cd.auto_closed = 1 OR cd.user_confirmed = 1)
        ORDER BY ce.closed_at DESC
        LIMIT ?
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_int(stmt, 1, Int32(limit))

        var results: [(String, String, String, Double, String, String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let hash = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let signal = String(cString: sqlite3_column_text(stmt, 2))
            let confidence = sqlite3_column_double(stmt, 3)
            let closedAt = sqlite3_column_text(stmt, 4).flatMap { String(cString: $0) } ?? ""
            let reason = String(cString: sqlite3_column_text(stmt, 5))
            results.append((hash, title, signal, confidence, closedAt, reason))
        }

        return results
    }

    // MARK: - Stats

    /// Get scan statistics
    func getStats() -> CommitmentScanStats {
        var stats = CommitmentScanStats()

        // Single compound query for all DB stats
        dbLock.lock()

        let compoundQuery = """
        SELECT
            (SELECT COUNT(*) FROM thread_scan_history) as threads_tracked,
            (SELECT COUNT(*) FROM commitment_extractions) as total_extracted,
            (SELECT COUNT(*) FROM commitment_extractions WHERE was_closed = 0) as open_count,
            (SELECT COUNT(*) FROM commitment_extractions WHERE was_closed = 1) as closed_count,
            (SELECT COUNT(DISTINCT cd.commitment_hash) FROM closure_detections cd JOIN commitment_extractions ce ON cd.commitment_hash = ce.commitment_hash WHERE cd.auto_closed = 1) as auto_closed,
            (SELECT COUNT(DISTINCT cd.commitment_hash) FROM closure_detections cd JOIN commitment_extractions ce ON cd.commitment_hash = ce.commitment_hash WHERE cd.auto_closed = 0 AND cd.user_confirmed IS NULL AND ce.was_closed = 0) as pending,
            (SELECT MAX(last_scanned_at) FROM thread_scan_history) as last_scan
        """

        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, compoundQuery, -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                stats.threadsTracked = Int(sqlite3_column_int(stmt, 0))
                stats.totalExtracted = Int(sqlite3_column_int(stmt, 1))
                stats.openCommitments = Int(sqlite3_column_int(stmt, 2))
                stats.closedCount = Int(sqlite3_column_int(stmt, 3))
                stats.autoClosedCount = Int(sqlite3_column_int(stmt, 4))
                stats.pendingClosures = Int(sqlite3_column_int(stmt, 5))
                if let datePtr = sqlite3_column_text(stmt, 6) {
                    let dateStr = String(cString: datePtr)
                    let formatter = Self.isoFormatter
                    stats.lastScanTime = formatter.date(from: dateStr)
                }
            }
            sqlite3_finalize(stmt)
        }

        dbLock.unlock()

        // Get scan coverage from FavoritesService and ContactLearner (outside DB lock)
        let favorites = FavoritesService.shared.getFavorites()
        stats.favoritesCount = favorites.contacts.count + favorites.groups.count

        let allThreads = ContactLearner.shared.getAllThreads()
        let activeThreads = allThreads.filter { thread in
            let totalMessages = thread.participationHistory.reduce(0) { $0 + $1.totalMessages }
            return totalMessages >= 5 && thread.avgParticipation > 0
        }
        stats.activeThreadsCount = activeThreads.count

        return stats
    }

    /// Get all open commitment hashes (for bidirectional Notion sync)
    func getOpenCommitmentHashes() -> [String] {
        dbLock.lock()
        defer { dbLock.unlock() }

        let query = "SELECT commitment_hash FROM commitment_extractions WHERE was_closed = 0"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        var hashes: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let hashPtr = sqlite3_column_text(stmt, 0) {
                hashes.append(String(cString: hashPtr))
            }
        }
        return hashes
    }

    // MARK: - Helpers

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        value.withCString { cString in
            _ = sqlite3_bind_text(stmt, index, cString, -1, SQLITE_TRANSIENT)
        }
    }
}

// MARK: - Data Models

struct CommitmentScanStats: Codable {
    var threadsTracked: Int = 0
    var totalExtracted: Int = 0
    var openCommitments: Int = 0
    var closedCount: Int = 0
    var autoClosedCount: Int = 0
    var pendingClosures: Int = 0
    var lastScanTime: Date?
    var favoritesCount: Int = 0
    var activeThreadsCount: Int = 0
}
