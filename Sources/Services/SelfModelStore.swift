import Foundation
import SQLite3

/// SelfModelStore - Durable SQLite-backed store for the self-model's "facets"
/// A facet is a stable, evidence-backed observation about the user: a pattern,
/// a recurring theme, a durable belief, or an open question. Facets carry a
/// confidence, a status lifecycle (forming → active → fading → archived), a
/// trajectory (how the statement has shifted over time), and the evidence that
/// backs them. User verdicts (confirmed / corrected / dismissed) are preserved
/// across re-computation so a user's correction is never silently overwritten.
class SelfModelStore {
    static let shared = SelfModelStore()

    private let dbPath: String
    private var db: OpaquePointer?
    private let dbLock = NSLock()
    private let fileManager = FileManager.default

    // MARK: - Initialization

    private init() {
        let homeDir = NSHomeDirectory()
        let alfredDir = AlfredPaths.dataDir

        try? fileManager.createDirectory(atPath: alfredDir, withIntermediateDirectories: true)

        dbPath = "\(alfredDir)/self_model.db"

        if sqlite3_open(dbPath, &db) == SQLITE_OK {
            sqlite3_exec(db, "PRAGMA journal_mode=WAL", nil, nil, nil)
            sqlite3_exec(db, "PRAGMA synchronous=NORMAL", nil, nil, nil)
            // Fail write-lock contention fast instead of blocking forever. Belt-and-
            // suspenders against the beginBulk deadlock (also serialized in the synthesizer).
            sqlite3_busy_timeout(db, 4000)
            initializeDatabase()
        } else {
            print("❌ SelfModelStore: Failed to open database")
        }
    }

    deinit {
        if let db = db {
            sqlite3_close(db)
        }
    }

    private func initializeDatabase() {
        let createFacets = """
        CREATE TABLE IF NOT EXISTS self_facet (
            id TEXT PRIMARY KEY,
            kind TEXT NOT NULL,
            statement TEXT NOT NULL,
            confidence REAL NOT NULL DEFAULT 0.5,
            status TEXT NOT NULL DEFAULT 'active',
            first_seen TEXT,
            last_seen TEXT,
            trajectory_json TEXT NOT NULL DEFAULT '[]',
            evidence_json TEXT NOT NULL DEFAULT '[]',
            user_verdict TEXT,
            metadata_json TEXT NOT NULL DEFAULT '{}'
        );
        CREATE INDEX IF NOT EXISTS idx_self_facet_kind ON self_facet(kind);
        CREATE INDEX IF NOT EXISTS idx_self_facet_status ON self_facet(status);

        CREATE TABLE IF NOT EXISTS facet_link (
            lens_id TEXT NOT NULL,
            belief_id TEXT NOT NULL,
            created_at TEXT,
            PRIMARY KEY (lens_id, belief_id)
        );
        CREATE INDEX IF NOT EXISTS idx_facet_link_lens ON facet_link(lens_id);
        CREATE INDEX IF NOT EXISTS idx_facet_link_belief ON facet_link(belief_id);

        CREATE TABLE IF NOT EXISTS belief_lineage (
            belief_id TEXT NOT NULL,
            theme_id TEXT NOT NULL,
            created_at TEXT,
            PRIMARY KEY (belief_id, theme_id)
        );
        CREATE INDEX IF NOT EXISTS idx_lineage_belief ON belief_lineage(belief_id);
        CREATE INDEX IF NOT EXISTS idx_lineage_theme ON belief_lineage(theme_id);

        -- Generalised lineage: any facet can crystallize out of a theme, not just beliefs.
        -- Decisions are conclusions reached inside a workspace, so they carry the same edge.
        CREATE TABLE IF NOT EXISTS facet_lineage (
            facet_id TEXT NOT NULL,
            theme_id TEXT NOT NULL,
            created_at TEXT,
            PRIMARY KEY (facet_id, theme_id)
        );
        CREATE INDEX IF NOT EXISTS idx_flineage_facet ON facet_lineage(facet_id);
        CREATE INDEX IF NOT EXISTS idx_flineage_theme ON facet_lineage(theme_id);

        -- Carry the belief edges over; belief_lineage is left in place, unused.
        INSERT OR IGNORE INTO facet_lineage (facet_id, theme_id, created_at)
            SELECT belief_id, theme_id, created_at FROM belief_lineage;

        -- Generalised support: what holds a belief up. Was lens-only (facet_link);
        -- decisions are stronger evidence than anything said to an assistant, so the
        -- edge has to accept both. `kind` records which, since only OBSERVED support
        -- can retire an aspiration.
        CREATE TABLE IF NOT EXISTS facet_support (
            support_id TEXT NOT NULL,
            belief_id TEXT NOT NULL,
            kind TEXT NOT NULL DEFAULT 'lens',
            rationale TEXT,
            created_at TEXT,
            PRIMARY KEY (support_id, belief_id)
        );
        CREATE INDEX IF NOT EXISTS idx_support_belief ON facet_support(belief_id);
        CREATE INDEX IF NOT EXISTS idx_support_src ON facet_support(support_id);

        INSERT OR IGNORE INTO facet_support (support_id, belief_id, kind, created_at)
            SELECT lens_id, belief_id, 'lens', created_at FROM facet_link;

        -- Graduation proposals: a model's guess that a decision evidences a belief.
        -- Never applied automatically — judgement can be wrong in ways counting can't.
        CREATE TABLE IF NOT EXISTS graduation_proposal (
            id TEXT PRIMARY KEY,
            belief_id TEXT NOT NULL,
            decision_id TEXT NOT NULL,
            rationale TEXT,
            status TEXT NOT NULL DEFAULT 'pending',
            created_at TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_gprop_status ON graduation_proposal(status);

        -- Now engagement: how you touch the Now surface. open/capture lift a workspace's
        -- score, snooze/dismiss bury it, both decayed. Makes the surfacing self-correcting
        -- — a bad auto-promotion gets buried by your own behaviour within a week.
        CREATE TABLE IF NOT EXISTS now_engagement (
            workspace_id TEXT NOT NULL,
            event TEXT NOT NULL,
            ts TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_now_eng_ws ON now_engagement(workspace_id);

        -- Explicit corrections from the Edit-artifact loop: remove/move an edge, or
        -- free-text feedback on a facet. The durable record of "Alfred got this wrong",
        -- owned here (synchronous) so it's never lost — pattern computation reads it.
        CREATE TABLE IF NOT EXISTS model_feedback (
            facet_id TEXT NOT NULL,
            kind TEXT NOT NULL,        -- edge_remove | edge_move | feedback
            action TEXT,
            detail TEXT,
            ts TEXT NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_model_feedback_facet ON model_feedback(facet_id);

        -- Workspace promotion: a theme is a WORKSPACE (earned) vs a TOPIC (cheap
        -- substrate). Promotion is auto by a bar, but a user override wins — promote a
        -- topic, or demote a workspace, by hand.
        CREATE TABLE IF NOT EXISTS workspace_override (
            theme_id TEXT PRIMARY KEY,
            state TEXT NOT NULL,      -- promoted | demoted
            ts TEXT
        );

        -- Merge proposals: two workspaces that look like one object. Propose-and-confirm
        -- — Alfred never silently reorganizes your work.
        CREATE TABLE IF NOT EXISTS merge_proposal (
            a_theme TEXT NOT NULL,
            b_theme TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending',
            ts TEXT,
            PRIMARY KEY (a_theme, b_theme)
        );
        CREATE INDEX IF NOT EXISTS idx_merge_status ON merge_proposal(status);

        -- Theme aliases: every OTHER wording a workspace is known by -> the workspace's facet
        -- id. A theme's id is a hash of its name, so without this a reworded or renamed theme
        -- is, to everything keyed by id, a different theme. 'derived' rows are rebuilt from
        -- renames and merges by ThemeIdentity.reconcile(); 'manual' rows are kept.
        CREATE TABLE IF NOT EXISTS theme_alias (
            name_key TEXT PRIMARY KEY,   -- lowercased, trimmed
            name TEXT NOT NULL,          -- as written, so reflections can be found by it
            theme_id TEXT NOT NULL,
            source TEXT NOT NULL DEFAULT 'derived',
            ts TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_theme_alias_theme ON theme_alias(theme_id);
        """

        var errMsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, createFacets, nil, nil, &errMsg) != SQLITE_OK {
            if let err = errMsg {
                print("❌ SelfModelStore: SQL error: \(String(cString: err))")
                sqlite3_free(errMsg)
            }
        }

        // Migration: `origin` distinguishes facets that condensed up from signal
        // ('emergent') from ones the user declared outright ('declared'). SQLite has no
        // ADD COLUMN IF NOT EXISTS, so probe the schema first.
        if !columnExists(table: "self_facet", column: "origin") {
            if sqlite3_exec(db, "ALTER TABLE self_facet ADD COLUMN origin TEXT NOT NULL DEFAULT 'emergent'", nil, nil, nil) == SQLITE_OK {
                print("✅ SelfModelStore: added `origin` column")
            }
        }
        // A user-supplied rename. Kept separate from `statement` because materialize()
        // rebuilds emergent facets from source on every run — an edit written into
        // `statement` would be silently reverted the next time it ran. Same reason
        // user_verdict is preserved rather than recomputed.
        if !columnExists(table: "self_facet", column: "user_statement") {
            if sqlite3_exec(db, "ALTER TABLE self_facet ADD COLUMN user_statement TEXT", nil, nil, nil) == SQLITE_OK {
                print("✅ SelfModelStore: added `user_statement` column")
            }
        }

        print("✅ SelfModelStore database initialized")
    }

    private func columnExists(table: String, column: String) -> Bool {
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK else { return false }
        var found = false
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let name = columnText(stmt, 1), name == column { found = true; break }
        }
        sqlite3_finalize(stmt)
        return found
    }

    // MARK: - User edits

    /// Rename a facet. Stored separately from `statement` so materialize() can keep
    /// rebuilding the synthesized text underneath without clobbering the edit.
    /// Passing nil clears the rename and the synthesized text shows through again.
    @discardableResult
    func setUserStatement(id: String, statement: String?) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE self_facet SET user_statement = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return false }
        if let s = statement, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sqlite3_bind_text(stmt, 1, (s as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else { sqlite3_bind_null(stmt, 1) }
        sqlite3_bind_text(stmt, 2, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    // MARK: - Clear / Reset

    /// Delete all facets (for reset/testing)
    func clearAll() {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return }

        sqlite3_exec(db, "DELETE FROM self_facet", nil, nil, nil)
        print("🗑️ SelfModelStore: All data cleared")
    }

    // MARK: - Insert / Upsert

    /// Metadata keys authored by hand on the Desk (front editor / pin / dismiss / people),
    /// as opposed to the machine keys the synthesizer recomputes each materialize()
    /// (temperature, state, edge, frequency, …). These are carried across a recompute.
    static let userAuthoredMetaKeys: Set<String> = [
        "owner", "stage", "next_date", "type", "decision",
        "pinned", "top_dismissed", "people_json", "people_curated",
        // The rewire's front lifecycle (docs/rewire/SPEC.md, "fronts"): the user's confirmation,
        // date and outcome must survive every recompute, or a confirmed front would vanish overnight.
        "front_state", "front_date", "outcome",
        // Machine-computed but expensive to recompute — carry forward so the nightly
        // materialize() doesn't drop the durability tag and force a re-classification.
        "durability", "durability_hash", "durability_source",
        // When this workspace was last read by the claim-synthesis pass (drives its rotation).
        "claims_at", "workspace", "support", "support_days", "rationale", "proposed", "superseded",
        // A closed question's answer, and what it was folded into. The daily materialize()
        // re-upserts the top open questions with empty metadata, so without these the answer
        // Alfred concluded would be wiped the next morning and the row would read as closed
        // with nothing to show for it.
        "answer", "answered_at", "answered_by", "answer_support", "answer_evidence", "duplicate_of"
    ]

    /// Insert a facet, or replace it if the id already exists.
    /// Preserves an existing user_verdict: INSERT OR REPLACE would wipe the row,
    /// so we read the current verdict first and re-apply it.
    func upsertFacet(
        id: String,
        kind: String,
        statement: String,
        confidence: Double,
        status: String,
        firstSeen: String?,
        lastSeen: String?,
        trajectory: [[String: String]],
        evidence: [[String: String]],
        metadata: [String: String],
        origin: String = "emergent",
        // Front edits (owner/stage/pinned/…) live in metadata but are authored by hand;
        // the daily materialize() recomputes only the machine keys and would drop the rest.
        // Default-on so convergence carries user keys forward; handlers that intentionally
        // REMOVE a user key (unpin, restore) pass false so the removal actually sticks.
        preserveUserMeta: Bool = true
    ) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        // Preserve verdict, any user rename, AND hand-authored front keys — REPLACE would
        // otherwise erase them, so every materialize() would silently undo the user's edits.
        var existingVerdict: String? = nil
        var existingUserStatement: String? = nil
        var existingMetaJson: String? = nil
        let verdictSql = "SELECT user_verdict, user_statement, metadata_json FROM self_facet WHERE id = ?"
        var vStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, verdictSql, -1, &vStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(vStmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            if sqlite3_step(vStmt) == SQLITE_ROW {
                existingVerdict = columnText(vStmt, 0)
                existingUserStatement = columnText(vStmt, 1)
                existingMetaJson = columnText(vStmt, 2)
            }
        }
        sqlite3_finalize(vStmt)

        // Carry hand-authored keys forward when the incoming write doesn't set them (i.e. a
        // recompute). A user edit that clears a key passes preserveUserMeta:false.
        var effectiveMeta = metadata
        if preserveUserMeta, let existingMeta = jsonDecode(existingMetaJson) as? [String: String] {
            for key in Self.userAuthoredMetaKeys where effectiveMeta[key] == nil {
                if let v = existingMeta[key] { effectiveMeta[key] = v }
            }
        }

        let trajectoryJson = jsonEncode(trajectory)
        let evidenceJson = jsonEncode(evidence)
        let metadataJson = jsonEncode(effectiveMeta)

        let sql = """
        INSERT OR REPLACE INTO self_facet
            (id, kind, statement, confidence, status, first_seen, last_seen, trajectory_json, evidence_json, user_verdict, metadata_json, origin, user_statement)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        """

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            print("❌ SelfModelStore: Failed to prepare upsert")
            return false
        }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (kind as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (statement as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_double(stmt, 4, confidence)
        sqlite3_bind_text(stmt, 5, (status as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if let firstSeen = firstSeen {
            sqlite3_bind_text(stmt, 6, (firstSeen as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        if let lastSeen = lastSeen {
            sqlite3_bind_text(stmt, 7, (lastSeen as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else {
            sqlite3_bind_null(stmt, 7)
        }
        sqlite3_bind_text(stmt, 8, (trajectoryJson as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 9, (evidenceJson as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if let existingVerdict = existingVerdict {
            sqlite3_bind_text(stmt, 10, (existingVerdict as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else {
            sqlite3_bind_null(stmt, 10)
        }
        sqlite3_bind_text(stmt, 11, (metadataJson as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 12, (origin as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if let us = existingUserStatement {
            sqlite3_bind_text(stmt, 13, (us as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else { sqlite3_bind_null(stmt, 13) }

        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        if !ok {
            print("❌ SelfModelStore: Failed to upsert facet '\(id)'")
        }
        return ok
    }

    // MARK: - Queries

    /// Fetch facets, optionally filtered by kind. Archived facets are excluded
    /// unless includeArchived is true. Ordered by confidence DESC.
    func getFacets(kind: String? = nil, includeArchived: Bool = false) -> [[String: Any]] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }

        var sql = """
        SELECT id, kind, statement, confidence, status, first_seen, last_seen,
               trajectory_json, evidence_json, user_verdict, metadata_json, origin, user_statement
        FROM self_facet
        WHERE 1 = 1
        """
        if !includeArchived {
            sql += " AND status <> 'archived'"
        }
        if kind != nil {
            sql += " AND kind = ?"
        }
        sql += " ORDER BY confidence DESC"

        var stmt: OpaquePointer?
        var results: [[String: Any]] = []

        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            if let kind = kind {
                sqlite3_bind_text(stmt, 1, (kind as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            while sqlite3_step(stmt) == SQLITE_ROW {
                results.append(rowToDict(stmt))
            }
        }
        sqlite3_finalize(stmt)
        return results
    }

    /// Fetch a single facet by id, or nil if it doesn't exist.
    func getFacet(id: String) -> [String: Any]? {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return nil }

        let sql = """
        SELECT id, kind, statement, confidence, status, first_seen, last_seen,
               trajectory_json, evidence_json, user_verdict, metadata_json, origin, user_statement
        FROM self_facet
        WHERE id = ?
        """

        var stmt: OpaquePointer?
        var result: [String: Any]? = nil
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            if sqlite3_step(stmt) == SQLITE_ROW {
                result = rowToDict(stmt)
            }
        }
        sqlite3_finalize(stmt)
        return result
    }

    // MARK: - Trajectory / Evidence

    /// Append a trajectory entry {from, to, date} and bump last_seen to now.
    func appendTrajectory(id: String, from: String, to: String, date: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        // Read the existing trajectory array.
        var trajectory: [[String: String]] = []
        let readSql = "SELECT trajectory_json FROM self_facet WHERE id = ?"
        var readStmt: OpaquePointer?
        var rowExists = false
        if sqlite3_prepare_v2(db, readSql, -1, &readStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(readStmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            if sqlite3_step(readStmt) == SQLITE_ROW {
                rowExists = true
                if let json = columnText(readStmt, 0),
                   let decoded = jsonDecode(json) as? [[String: String]] {
                    trajectory = decoded
                }
            }
        }
        sqlite3_finalize(readStmt)
        guard rowExists else { return false }

        trajectory.append(["from": from, "to": to, "date": date])
        let trajectoryJson = jsonEncode(trajectory)
        let now = isoNow()

        let updateSql = "UPDATE self_facet SET trajectory_json = ?, last_seen = ? WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, updateSql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (trajectoryJson as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (now as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Append an evidence entry {source_type, source_id, snippet, ts}.
    func addEvidence(id: String, sourceType: String, sourceId: String, snippet: String, ts: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        // Read the existing evidence array.
        var evidence: [[String: String]] = []
        let readSql = "SELECT evidence_json FROM self_facet WHERE id = ?"
        var readStmt: OpaquePointer?
        var rowExists = false
        if sqlite3_prepare_v2(db, readSql, -1, &readStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(readStmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            if sqlite3_step(readStmt) == SQLITE_ROW {
                rowExists = true
                if let json = columnText(readStmt, 0),
                   let decoded = jsonDecode(json) as? [[String: String]] {
                    evidence = decoded
                }
            }
        }
        sqlite3_finalize(readStmt)
        guard rowExists else { return false }

        evidence.append([
            "source_type": sourceType,
            "source_id": sourceId,
            "snippet": snippet,
            "ts": ts
        ])
        let evidenceJson = jsonEncode(evidence)

        let updateSql = "UPDATE self_facet SET evidence_json = ? WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, updateSql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (evidenceJson as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    // MARK: - Mutations

    /// Set (or clear, when verdict is nil) the user's verdict on a facet.
    func setVerdict(id: String, verdict: String?) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        let sql = "UPDATE self_facet SET user_verdict = ? WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        if let verdict = verdict {
            sqlite3_bind_text(stmt, 1, (verdict as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else {
            sqlite3_bind_null(stmt, 1)
        }
        sqlite3_bind_text(stmt, 2, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Update a facet's confidence and last_seen.
    func updateConfidence(id: String, confidence: Double, lastSeen: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        let sql = "UPDATE self_facet SET confidence = ?, last_seen = ? WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_double(stmt, 1, confidence)
        sqlite3_bind_text(stmt, 2, (lastSeen as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    // MARK: - Lens ↔ Belief links (many-to-many)
    //
    // A lens (pattern) is how a belief shows up in behaviour. Links live in their own
    // table so materialize() — which upserts facets — never disturbs them. Many-to-many:
    // a lens can support several beliefs, and a belief can hold several lenses.

    /// Attach a lens to a belief. Idempotent.
    func linkLens(lensId: String, beliefId: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        let sql = "INSERT OR IGNORE INTO facet_link (lens_id, belief_id, created_at) VALUES (?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (lensId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (beliefId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (isoNow() as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Detach a lens from a belief.
    func unlinkLens(lensId: String, beliefId: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        let sql = "DELETE FROM facet_link WHERE lens_id = ? AND belief_id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (lensId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (beliefId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Move a lens from one belief to another (unlink + link).
    func moveLens(lensId: String, fromBeliefId: String, toBeliefId: String) -> Bool {
        let removed = unlinkLens(lensId: lensId, beliefId: fromBeliefId)
        let added = linkLens(lensId: lensId, beliefId: toBeliefId)
        return removed || added
    }

    /// Ids of lenses attached to a belief.
    func getLensIds(forBelief beliefId: String) -> [String] {
        return linkedIds(sql: "SELECT lens_id FROM facet_link WHERE belief_id = ? ORDER BY created_at", key: beliefId)
    }

    /// Ids of beliefs a lens is attached to.
    func getBeliefIds(forLens lensId: String) -> [String] {
        return linkedIds(sql: "SELECT belief_id FROM facet_link WHERE lens_id = ? ORDER BY created_at", key: lensId)
    }

    /// All links as (lens_id, belief_id) pairs — lets callers build both directions in one read.
    func allLinks() -> [(lens: String, belief: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT lens_id, belief_id FROM facet_link", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var out: [(lens: String, belief: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let l = columnText(stmt, 0) ?? ""
            let b = columnText(stmt, 1) ?? ""
            if !l.isEmpty && !b.isEmpty { out.append((lens: l, belief: b)) }
        }
        sqlite3_finalize(stmt)
        return out
    }

    private func linkedIds(sql: String, key: String) -> [String] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var out: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let v = columnText(stmt, 0), !v.isEmpty { out.append(v) }
        }
        sqlite3_finalize(stmt)
        return out
    }

    // MARK: - Lineage (which theme did this facet crystallize out of?)
    //
    // Themes are the organic workstreams. Beliefs firm up around them and decisions are
    // reached inside them, so both carry the same ancestry edge — a facet can always
    // answer "where did I come from".

    /// Record that a facet crystallized from a theme. Idempotent.
    func linkFacetToTheme(facetId: String, themeId: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        let sql = "INSERT OR IGNORE INTO facet_lineage (facet_id, theme_id, created_at) VALUES (?, ?, ?)"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (facetId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (themeId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (isoNow() as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Remove a facet↔theme lineage edge.
    func unlinkFacetFromTheme(facetId: String, themeId: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM facet_lineage WHERE facet_id = ? AND theme_id = ?", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (facetId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (themeId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Delete every synthesized theme-edge for facets of a given kind, so materialize can REBUILD
    /// the lineage under the attachment gate instead of only appending to the old bled edges
    /// (facet_lineage is INSERT OR IGNORE — without this, re-materializing never removes bleed).
    @discardableResult
    /// Drop the theme edges of one facet kind, optionally sparing an origin.
    ///
    /// `backfillLineage` rebuilds belief→theme edges from the reflection stream, which would wipe
    /// the edges `ClaimSynthesizer` writes for its own claims — those have no shift to rebuild
    /// from, so they would be orphaned (and with them every workspace's claim history).
    func clearLineage(facetKind: String, sparingOrigin: String? = nil) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        var sql = "DELETE FROM facet_lineage WHERE facet_id IN (SELECT id FROM self_facet WHERE kind = ?"
        if sparingOrigin != nil { sql += " AND origin <> ?" }
        sql += ")"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (facetKind as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if let spare = sparingOrigin {
            sqlite3_bind_text(stmt, 2, (spare as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Where each merged-away theme's evidence should now be read: loser id → surviving id.
    ///
    /// Convergence re-points lineage when it merges, but the nightly rebuilds
    /// (`backfillLineage`, `materializeDecisions`) re-derive edges from the reflection stream and
    /// can land them back on the loser's id. The result, measured: 1,251 of 1,957 evidence links
    /// hanging off dismissed themes, invisible to anything that reads a live workspace. The
    /// merges themselves are recorded in `model_feedback` ("loser name → winner name"), so the
    /// mapping can be recovered rather than lost. Chains are followed, so a theme merged twice
    /// resolves to where it finally landed.
    /// The text of every question that has been answered, lowercased.
    ///
    /// Archived rows included: a question that was closed and later aged out of the active set
    /// is still answered, and the queue should not go on asking where to file it.
    func resolvedQuestionTexts() -> Set<String> {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var out: Set<String> = []
        var stmt: OpaquePointer?
        let sql = "SELECT statement FROM self_facet WHERE kind = 'question' AND user_verdict = 'resolved'"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let t = columnText(stmt, 0)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !t.isEmpty {
                    out.insert(t)
                }
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Every live workspace name → the ONE name that workspace is known by, all lowercased.
    ///
    /// A workspace has two names the moment the user renames it: the machine `statement` and
    /// their own `user_statement`. Both are real — a queued move proposal may hold either —
    /// but they are one workspace, and anything comparing workspaces by name has to collapse
    /// them or it will happily keep a proposal to move an item from a workspace into itself.
    func liveThemeCanon() -> [String: String] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [:] }
        var out: [String: String] = [:]
        var stmt: OpaquePointer?
        let sql = """
        SELECT statement, user_statement FROM self_facet
        WHERE kind = 'theme' AND status = 'active'
          AND (user_verdict IS NULL OR user_verdict != 'dismissed')
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                let machine = columnText(stmt, 0)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                let chosen = columnText(stmt, 1)?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
                // What the user called it wins as the canonical name; it is what the page shows.
                let canon = chosen.isEmpty ? machine : chosen
                guard !canon.isEmpty else { continue }
                if !machine.isEmpty { out[machine] = canon }
                if !chosen.isEmpty { out[chosen] = canon }
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Convergence as names rather than ids: merged-away workspace → the one that absorbed it,
    /// lowercased and chased through chains. `convergenceWinners` answers the same question in
    /// facet ids, which is what the lineage graph needs; anything holding a workspace by NAME —
    /// a queued move proposal, for one — needs this.
    func convergenceWinnerNames(maxHops: Int = 5) -> [String: String] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [:] }
        var direct: [String: String] = [:]
        var stmt: OpaquePointer?
        // Both kinds: 'converge' is the automatic pass, 'merge' is the user accepting a merge on
        // the Model page. They write the same "loser → winner" detail, and a queue holding a
        // workspace by name has to follow either or a hand-merged workspace looks, to the
        // reconciler, simply dead.
        //
        // The loser is taken from its facet id, not from the name in the detail string. A merge
        // records the loser by whichever name it displays, so a renamed workspace is recorded
        // under one name while everything queued earlier holds the other — the merge is then
        // invisible to anything following names. Joining to the facet gets BOTH of its names.
        let sql = """
        SELECT f.statement, f.user_statement, m.detail
        FROM model_feedback m LEFT JOIN self_facet f ON f.id = m.facet_id
        WHERE m.kind IN ('converge', 'merge') ORDER BY m.ts
        """
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let detail = columnText(stmt, 2) else { continue }
                let parts = detail.components(separatedBy: " → ")
                guard parts.count == 2 else { continue }
                let winner = parts[1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !winner.isEmpty else { continue }
                var losers = [parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
                for col in 0...1 {
                    if let n = columnText(stmt, Int32(col))?
                        .trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !n.isEmpty {
                        losers.append(n)
                    }
                }
                for loser in losers where !loser.isEmpty && loser != winner {
                    direct[loser] = winner
                }
            }
        }
        sqlite3_finalize(stmt)

        var resolved: [String: String] = [:]
        for (loser, _) in direct {
            var cur = loser, hops = 0
            while let next = direct[cur], hops < maxHops { cur = next; hops += 1 }
            if cur != loser { resolved[loser] = cur }
        }
        return resolved
    }

    func convergenceWinners(maxHops: Int = 5) -> [String: String] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [:] }

        // Theme name → id, from both the machine name and any user rename.
        var idByName: [String: String] = [:]
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT id, statement, user_statement FROM self_facet WHERE kind = 'theme'", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = columnText(stmt, 0) else { continue }
                if let name = columnText(stmt, 1), !name.isEmpty { idByName[name] = id }
                if let name = columnText(stmt, 2), !name.isEmpty { idByName[name] = id }
            }
        }
        sqlite3_finalize(stmt)
        stmt = nil

        var direct: [String: String] = [:]
        if sqlite3_prepare_v2(db, "SELECT facet_id, detail FROM model_feedback WHERE kind = 'converge' ORDER BY ts", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let loser = columnText(stmt, 0), let detail = columnText(stmt, 1) else { continue }
                let parts = detail.components(separatedBy: " → ")
                guard parts.count == 2 else { continue }
                let winnerName = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                guard let winner = idByName[winnerName], winner != loser else { continue }
                direct[loser] = winner   // later merges overwrite earlier ones
            }
        }
        sqlite3_finalize(stmt)

        var resolved: [String: String] = [:]
        for (loser, _) in direct {
            var cur = loser
            var hops = 0
            while let next = direct[cur], hops < maxHops { cur = next; hops += 1 }
            if cur != loser { resolved[loser] = cur }
        }
        return resolved
    }

    // MARK: - Theme aliases

    /// Every theme facet with both of its names, dismissed ones included — a merged-away
    /// workspace is dismissed, and its names are exactly the ones that need an alias.
    func themeFacetNames() -> [(id: String, raw: String, user: String?, verdict: String?)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var out: [(id: String, raw: String, user: String?, verdict: String?)] = []
        var stmt: OpaquePointer?
        let sql = "SELECT id, statement, user_statement, user_verdict FROM self_facet WHERE kind = 'theme' AND status <> 'archived'"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = columnText(stmt, 0) else { continue }
                let user = columnText(stmt, 2).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
                out.append((id, columnText(stmt, 1) ?? "", user, columnText(stmt, 3)))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Every merge on record, oldest first: the facet that was merged away and the NAME of the
    /// workspace it went into (a merge is recorded by the winner's name, not its id). Both the
    /// automatic pass ('converge') and a merge the user accepted on the Model page ('merge').
    func mergeRecords() -> [(loser: String, winnerName: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var out: [(loser: String, winnerName: String)] = []
        var stmt: OpaquePointer?
        let sql = "SELECT facet_id, detail FROM model_feedback WHERE kind IN ('converge', 'merge') ORDER BY ts"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let loser = columnText(stmt, 0), let detail = columnText(stmt, 1) else { continue }
                let parts = detail.components(separatedBy: " → ")
                guard parts.count == 2 else { continue }
                let winner = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
                if !winner.isEmpty { out.append((loser, winner)) }
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    func themeAliases() -> [(key: String, name: String, themeId: String, source: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var out: [(key: String, name: String, themeId: String, source: String)] = []
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT name_key, name, theme_id, source FROM theme_alias", -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let k = columnText(stmt, 0), let id = columnText(stmt, 2) else { continue }
                out.append((k, columnText(stmt, 1) ?? k, id, columnText(stmt, 3) ?? "derived"))
            }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Replace every derived alias with `rows` in one transaction. Manual rows are untouched
    /// and win where both name the same wording.
    func replaceDerivedThemeAliases(_ rows: [(key: String, name: String, themeId: String)]) {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return }
        sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        sqlite3_exec(db, "DELETE FROM theme_alias WHERE source = 'derived'", nil, nil, nil)
        var stmt: OpaquePointer?
        let sql = "INSERT OR IGNORE INTO theme_alias (name_key, name, theme_id, source, ts) VALUES (?, ?, ?, 'derived', ?)"
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            let ts = isoNow()
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            for r in rows {
                sqlite3_reset(stmt)
                sqlite3_bind_text(stmt, 1, (r.key as NSString).utf8String, -1, transient)
                sqlite3_bind_text(stmt, 2, (r.name as NSString).utf8String, -1, transient)
                sqlite3_bind_text(stmt, 3, (r.themeId as NSString).utf8String, -1, transient)
                sqlite3_bind_text(stmt, 4, (ts as NSString).utf8String, -1, transient)
                sqlite3_step(stmt)
            }
        }
        sqlite3_finalize(stmt)
        sqlite3_exec(db, "COMMIT", nil, nil, nil)
    }

    /// Record one alias by hand (a merge made by name, where no facet records it).
    @discardableResult
    func recordThemeAlias(key: String, name: String, themeId: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        let sql = "INSERT OR REPLACE INTO theme_alias (name_key, name, theme_id, source, ts) VALUES (?, ?, ?, 'manual', ?)"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, (key as NSString).utf8String, -1, transient)
        sqlite3_bind_text(stmt, 2, (name as NSString).utf8String, -1, transient)
        sqlite3_bind_text(stmt, 3, (themeId as NSString).utf8String, -1, transient)
        sqlite3_bind_text(stmt, 4, (isoNow() as NSString).utf8String, -1, transient)
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// All lineage edges as (facet_id, theme_id) pairs.
    func allLineage() -> [(facet: String, theme: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT facet_id, theme_id FROM facet_lineage", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var out: [(facet: String, theme: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let f = columnText(stmt, 0) ?? ""
            let t = columnText(stmt, 1) ?? ""
            if !f.isEmpty && !t.isEmpty { out.append((facet: f, theme: t)) }
        }
        sqlite3_finalize(stmt)
        return out
    }

    // MARK: - Support (what holds a belief up)

    /// Attach a lens or a decision to a belief as supporting evidence.
    @discardableResult
    func addSupport(supportId: String, beliefId: String, kind: String, rationale: String? = nil) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO facet_support (support_id, belief_id, kind, rationale, created_at) VALUES (?, ?, ?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (supportId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (beliefId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (kind as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if let r = rationale {
            sqlite3_bind_text(stmt, 4, (r as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else { sqlite3_bind_null(stmt, 4) }
        sqlite3_bind_text(stmt, 5, (isoNow() as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Detach a support edge (a decision or lens no longer grounds a belief).
    @discardableResult
    func removeSupport(supportId: String, beliefId: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM facet_support WHERE support_id = ? AND belief_id = ?", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (supportId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (beliefId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// All support edges: (support_id, belief_id, kind, rationale).
    func allSupport() -> [(support: String, belief: String, kind: String, rationale: String?)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT support_id, belief_id, kind, rationale FROM facet_support", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var out: [(support: String, belief: String, kind: String, rationale: String?)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((support: columnText(stmt, 0) ?? "", belief: columnText(stmt, 1) ?? "",
                        kind: columnText(stmt, 2) ?? "lens", rationale: columnText(stmt, 3)))
        }
        sqlite3_finalize(stmt)
        return out
    }

    // MARK: - Graduation proposals

    @discardableResult
    func addProposal(id: String, beliefId: String, decisionId: String, rationale: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO graduation_proposal (id, belief_id, decision_id, rationale, status, created_at) VALUES (?, ?, ?, ?, 'pending', ?)", -1, &stmt, nil) == SQLITE_OK else { return false }
        for (i, v) in [id, beliefId, decisionId, rationale, isoNow()].enumerated() {
            sqlite3_bind_text(stmt, Int32(i + 1), (v as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    func getProposals(status: String = "pending") -> [[String: Any]] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT id, belief_id, decision_id, rationale FROM graduation_proposal WHERE status = ? ORDER BY created_at DESC", -1, &stmt, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(stmt, 1, (status as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var out: [[String: Any]] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append(["id": columnText(stmt, 0) ?? "", "belief_id": columnText(stmt, 1) ?? "",
                        "decision_id": columnText(stmt, 2) ?? "", "rationale": columnText(stmt, 3) ?? ""])
        }
        sqlite3_finalize(stmt)
        return out
    }

    @discardableResult
    func setProposalStatus(id: String, status: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE graduation_proposal SET status = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (status as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    // MARK: - Workspace promotion & merge proposals

    /// Set or clear a promotion override for a theme. Pass nil to return it to auto.
    @discardableResult
    func setWorkspaceOverride(themeId: String, state: String?) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        if let s = state {
            guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO workspace_override (theme_id, state, ts) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else { return false }
            sqlite3_bind_text(stmt, 1, (themeId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 2, (s as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            sqlite3_bind_text(stmt, 3, (isoNow() as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        } else {
            guard sqlite3_prepare_v2(db, "DELETE FROM workspace_override WHERE theme_id = ?", -1, &stmt, nil) == SQLITE_OK else { return false }
            sqlite3_bind_text(stmt, 1, (themeId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// All promotion overrides: theme_id → "promoted"|"demoted".
    func workspaceOverrides() -> [String: String] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [:] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT theme_id, state FROM workspace_override", -1, &stmt, nil) == SQLITE_OK else { return [:] }
        var out: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let t = columnText(stmt, 0), let s = columnText(stmt, 1) { out[t] = s }
        }
        sqlite3_finalize(stmt)
        return out
    }

    @discardableResult
    func addMergeProposal(a: String, b: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO merge_proposal (a_theme, b_theme, status, ts) VALUES (?, ?, 'pending', ?)", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (a as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (b as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (isoNow() as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    func getMergeProposals(status: String = "pending") -> [(a: String, b: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT a_theme, b_theme FROM merge_proposal WHERE status = ?", -1, &stmt, nil) == SQLITE_OK else { return [] }
        sqlite3_bind_text(stmt, 1, (status as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        var out: [(a: String, b: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((a: columnText(stmt, 0) ?? "", b: columnText(stmt, 1) ?? ""))
        }
        sqlite3_finalize(stmt)
        return out
    }

    @discardableResult
    func setMergeStatus(a: String, b: String, status: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE merge_proposal SET status = ? WHERE a_theme = ? AND b_theme = ?", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (status as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (a as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (b as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    // MARK: - Model feedback (the Edit-artifact learning record)

    func recordModelFeedback(facetId: String, kind: String, action: String?, detail: String?) {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO model_feedback (facet_id, kind, action, detail, ts) VALUES (?, ?, ?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, (facetId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (kind as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        if let a = action { sqlite3_bind_text(stmt, 3, (a as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) } else { sqlite3_bind_null(stmt, 3) }
        if let d = detail { sqlite3_bind_text(stmt, 4, (d as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) } else { sqlite3_bind_null(stmt, 4) }
        sqlite3_bind_text(stmt, 5, (isoNow() as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    func modelFeedbackCount() -> Int {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM model_feedback", -1, &stmt, nil) == SQLITE_OK else { return 0 }
        var n = 0
        if sqlite3_step(stmt) == SQLITE_ROW { n = Int(sqlite3_column_int64(stmt, 0)) }
        sqlite3_finalize(stmt)
        return n
    }

    // MARK: - Now engagement

    /// Record a Now interaction (open / capture / snooze / dismiss) against a workspace.
    func logEngagement(workspaceId: String, event: String) {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "INSERT INTO now_engagement (workspace_id, event, ts) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, (workspaceId as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (event as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 3, (isoNow() as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    /// All engagement events (workspace_id, event, ts) for computing weights.
    func engagementEvents() -> [(workspace: String, event: String, ts: String)] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [] }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT workspace_id, event, ts FROM now_engagement", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var out: [(workspace: String, event: String, ts: String)] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            out.append((workspace: columnText(stmt, 0) ?? "", event: columnText(stmt, 1) ?? "", ts: columnText(stmt, 2) ?? ""))
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Count of recent manual captures (note/task/decision) linked to each theme, for the
    /// "authored" signal — items *you* put into a workspace.
    func captureCountsByTheme(sinceDays: Int) -> [String: Int] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [:] }
        let sql = """
        SELECT l.theme_id, COUNT(*) FROM facet_lineage l
        JOIN self_facet f ON f.id = l.facet_id
        WHERE f.origin = 'manual' AND f.metadata_json LIKE '%"captured_from":"now"%'
          AND f.first_seen >= datetime('now', '-\(sinceDays) days')
        GROUP BY l.theme_id
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [:] }
        var out: [String: Int] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let t = columnText(stmt, 0) { out[t] = Int(sqlite3_column_int64(stmt, 1)) }
        }
        sqlite3_finalize(stmt)
        return out
    }

    /// Wrap a bulk write in a transaction — materializing 1,000+ decisions one statement
    /// at a time is otherwise slow enough to be felt on the read path.
    func beginBulk() { dbLock.lock(); defer { dbLock.unlock() }
        if let db = db { sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) } }
    func endBulk() { dbLock.lock(); defer { dbLock.unlock() }
        if let db = db { sqlite3_exec(db, "COMMIT", nil, nil, nil) } }

    /// Remove every link touching a facet (used when a facet is deleted).
    func clearLinks(forFacet id: String) {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return }

        let sql = "DELETE FROM facet_link WHERE lens_id = ? OR belief_id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_step(stmt)
        sqlite3_finalize(stmt)
    }

    /// Archive a facet (status = 'archived').
    func archiveFacet(id: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        let sql = "UPDATE self_facet SET status = 'archived' WHERE id = ?"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Merge a few keys into a facet's metadata_json without disturbing the rest of the row.
    /// Used by the belief-durability pass to stamp its tag onto existing facets.
    @discardableResult
    func mergeFacetMetadata(id: String, _ keys: [String: String]) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db, !keys.isEmpty else { return false }

        var existingJson: String? = nil
        var readStmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "SELECT metadata_json FROM self_facet WHERE id = ?", -1, &readStmt, nil) == SQLITE_OK {
            sqlite3_bind_text(readStmt, 1, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            if sqlite3_step(readStmt) == SQLITE_ROW { existingJson = columnText(readStmt, 0) }
        }
        sqlite3_finalize(readStmt)

        var meta = (jsonDecode(existingJson) as? [String: String]) ?? [:]
        for (k, v) in keys { meta[k] = v }

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE self_facet SET metadata_json = ? WHERE id = ?", -1, &stmt, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(stmt, 1, (jsonEncode(meta) as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_text(stmt, 2, (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        let ok = sqlite3_step(stmt) == SQLITE_DONE
        sqlite3_finalize(stmt)
        return ok
    }

    /// Permanently delete a facet and every edge touching it.
    ///
    /// Only meaningful for manual facets — an emergent one would be recreated by the
    /// next materialize(), so those are dismissed via user_verdict instead. Edges are
    /// cleared here too; deleting only the row left lineage and support pointing at
    /// something that no longer exists.
    func deleteFacet(id: String) -> Bool {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return false }

        // (sql, number of ? placeholders)
        let statements: [(String, Int)] = [
            ("DELETE FROM self_facet WHERE id = ?", 1),
            ("DELETE FROM facet_lineage WHERE facet_id = ? OR theme_id = ?", 2),
            ("DELETE FROM facet_support WHERE support_id = ? OR belief_id = ?", 2),
            ("DELETE FROM facet_link WHERE lens_id = ? OR belief_id = ?", 2)
        ]
        var ok = false
        for (sql, binds) in statements {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { continue }
            for i in 1...binds {
                sqlite3_bind_text(stmt, Int32(i), (id as NSString).utf8String, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            let done = sqlite3_step(stmt) == SQLITE_DONE
            if sql.contains("self_facet") { ok = done }
            sqlite3_finalize(stmt)
        }
        return ok
    }

    // MARK: - Stats

    /// Count of non-archived facets per kind, e.g. ["pattern": 3, "theme": 6].
    func counts() -> [String: Int] {
        dbLock.lock()
        defer { dbLock.unlock() }
        guard let db = db else { return [:] }

        var counts: [String: Int] = [:]
        let sql = "SELECT kind, COUNT(*) FROM self_facet WHERE status <> 'archived' GROUP BY kind"
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK {
            while sqlite3_step(stmt) == SQLITE_ROW {
                if let kind = columnText(stmt, 0) {
                    counts[kind] = Int(sqlite3_column_int64(stmt, 1))
                }
            }
        }
        sqlite3_finalize(stmt)
        return counts
    }

    // MARK: - Row Mapping

    /// Map a fully-selected self_facet row (11 columns, in schema order) to a dict.
    /// Caller must hold dbLock.
    private func rowToDict(_ stmt: OpaquePointer?) -> [String: Any] {
        var row: [String: Any] = [:]
        row["id"] = columnText(stmt, 0) ?? ""
        row["kind"] = columnText(stmt, 1) ?? ""
        row["statement"] = columnText(stmt, 2) ?? ""
        // The synthesized name, before any rename. For a theme this is the name its id is the
        // hash of, and the name its reflections are filed under.
        row["raw_statement"] = row["statement"]
        row["confidence"] = sqlite3_column_double(stmt, 3)
        row["status"] = columnText(stmt, 4) ?? ""
        row["first_seen"] = columnText(stmt, 5)
        row["last_seen"] = columnText(stmt, 6)
        row["trajectory"] = (jsonDecode(columnText(stmt, 7)) as? [[String: String]]) ?? []
        row["evidence"] = (jsonDecode(columnText(stmt, 8)) as? [[String: String]]) ?? []
        if let verdict = columnText(stmt, 9) {
            row["user_verdict"] = verdict
        } else {
            row["user_verdict"] = NSNull()
        }
        row["metadata"] = (jsonDecode(columnText(stmt, 10)) as? [String: String]) ?? [:]
        row["origin"] = columnText(stmt, 11) ?? "emergent"
        // A user rename wins over the synthesized text everywhere it's read.
        if let us = columnText(stmt, 12), !us.isEmpty {
            row["statement"] = us
            row["renamed"] = true
        }
        return row
    }

    // MARK: - Helpers

    private func isoNow() -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: Date())
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }

    private func jsonEncode(_ value: Any) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: value),
              let str = String(data: data, encoding: .utf8) else {
            return "[]"
        }
        return str
    }

    private func jsonDecode(_ str: String?) -> Any? {
        guard let str = str, let data = str.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
}
