import Foundation

/// One workspace, however it is worded.
///
/// A theme's facet id is a hash of its name. That holds until the name changes: convergence
/// renames the surviving workspace, the user renames one on the Model page, a merge retires a
/// name — and from then on the id still hashes the ORIGINAL wording while the extractor is
/// shown, and files new reflections under, the new one. The new wording hashes to an id nothing
/// else shares, so the activity lands on a brand-new theme and the real workspace, with all its
/// beliefs and decisions, goes quiet and drops off the Desk.
///
/// This keeps the other wordings: `theme_alias` maps each one to the workspace's facet id.
/// `id(for:)` is what `SelfModelSynthesizer.stableId("theme", …)` now answers with, so every
/// caller holding a name resolves to the workspace. `reconcile()` rebuilds the aliases from the
/// renames on record, then repairs what the mismatch left behind:
/// reflections filed under an alias are moved onto the workspace's own name (with the existing
/// `mergeThemes`), and a duplicate facet that grew under the alias is folded into the workspace
/// the same way a convergence loser is.
enum ThemeIdentity {
    private static let lock = NSLock()
    private static let reconcileLock = NSLock()
    private static var aliasCache: [String: String]?        // name key → workspace facet id
    private static var storedNames: [String: String] = [:]  // workspace facet id → its own name
    private static var lastReconcile: Date?

    static func key(_ name: String) -> String {
        name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// The workspace a theme name belongs to: its alias target, else the hash of the name.
    static func id(for name: String) -> String {
        snapshot().aliases[key(name)] ?? SelfModelSynthesizer.hashedId("theme", name)
    }

    /// As `id(for:)`, for callers that also apply the materializer's near-duplicate collapse:
    /// an explicit alias on the wording wins, then the alias (or hash) of its canonical form —
    /// the same id the materializer files that wording's facet under.
    static func id(for name: String, canon: [String: String]) -> String {
        if let hit = snapshot().aliases[key(name)] { return hit }
        return id(for: canon[name] ?? name)
    }

    /// The name a workspace's reflections are filed under, when `id` is an alias target.
    static func storedName(forId id: String) -> String? {
        snapshot().names[id]
    }

    /// The name to file a theme under: the workspace's own name when `name` is a known alias,
    /// otherwise `name` unchanged. Applied to every extraction before it is saved, so a
    /// reflection tagged with a workspace's display name still lands on the workspace.
    static func canonicalName(_ name: String) -> String {
        let s = snapshot()
        guard let id = s.aliases[key(name)], let stored = s.names[id], !stored.isEmpty else { return name }
        return stored
    }

    /// Record that `name` now means the workspace `intoName` belongs to — for a merge made by
    /// name, which leaves no facet-level trace for reconcile() to derive it from.
    static func recordMerge(from name: String, into intoName: String) {
        let target = id(for: intoName)
        guard target != SelfModelSynthesizer.hashedId("theme", name) else { return }
        SelfModelStore.shared.recordThemeAlias(key: key(name), name: name, themeId: target)
        invalidate()
    }

    static func invalidate() {
        lock.lock(); aliasCache = nil; lock.unlock()
    }

    private static func snapshot() -> (aliases: [String: String], names: [String: String]) {
        lock.lock()
        if let a = aliasCache { let n = storedNames; lock.unlock(); return (a, n) }
        lock.unlock()
        // Read outside the lock: the store takes its own, and nothing here may nest under it.
        let store = SelfModelStore.shared
        var aliases: [String: String] = [:]
        for r in store.themeAliases() { aliases[r.key] = r.themeId }
        var names: [String: String] = [:]
        if !aliases.isEmpty {
            let targets = Set(aliases.values)
            for f in store.themeFacetNames() where targets.contains(f.id) { names[f.id] = f.raw }
        }
        lock.lock(); aliasCache = aliases; storedNames = names; lock.unlock()
        return (aliases, names)
    }

    // MARK: - Merged-away workspaces

    /// Dismissed workspace → the open workspace it was merged into, following chains.
    ///
    /// For READING only. A merge dismisses the loser and moves its beliefs and decisions, but
    /// the reflections often stay filed under the loser's name (see `reconcile()` on why they
    /// are not moved here). A surface that hides dismissed workspaces would then hide that
    /// activity altogether; this says which live workspace to show it under instead. Nothing
    /// is rewritten, so a merge that turns out wrong can still be undone cleanly.
    ///
    /// A merge is recorded by the winner's NAME. Several facets can carry one name — a renamed
    /// survivor and the duplicate that grew under its new name — so the winner is the facet
    /// with that name that is not the loser itself, an open one for preference.
    static func mergedInto() -> [String: String] {
        let store = SelfModelStore.shared
        let facets = store.themeFacetNames()
        let byId = Dictionary(facets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        var idsByName: [String: [String]] = [:]
        for f in facets {
            idsByName[key(f.raw), default: []].append(f.id)
            if let u = f.user, key(u) != key(f.raw) { idsByName[key(u), default: []].append(f.id) }
        }
        func isOpen(_ id: String) -> Bool {
            let v = byId[id]?.verdict
            return byId[id] != nil && v != "dismissed" && v != "done"
        }
        var direct: [String: String] = [:]
        for r in store.mergeRecords() {
            let candidates = (idsByName[key(r.winnerName)] ?? []).filter { $0 != r.loser }
            guard let winner = candidates.first(where: isOpen) ?? candidates.first else { continue }
            direct[r.loser] = winner            // a later merge of the same facet overrides
        }
        var out: [String: String] = [:]
        for f in facets where f.verdict == "dismissed" {
            var cur = f.id
            var seen: Set<String> = [cur]
            while !isOpen(cur), let next = direct[cur], !seen.contains(next) { seen.insert(next); cur = next }
            if cur != f.id, isOpen(cur) { out[f.id] = cur }
        }
        return out
    }

    // MARK: - Reconcile

    struct Report { var aliases = 0, renamed = 0, folded = 0 }

    /// Run `reconcile()` unless one ran in the last ten minutes. For read paths (the Desk),
    /// which need the repair to have happened but must not pay for it on every request.
    static func ensureReconciled() {
        lock.lock()
        let fresh = lastReconcile.map { Date().timeIntervalSince($0) < 600 } ?? false
        lock.unlock()
        if !fresh { reconcile() }
    }

    /// Rebuild the derived aliases, then move stray reflections and duplicate facets onto the
    /// workspace they belong to. Idempotent: a second run finds nothing to do.
    @discardableResult
    static func reconcile() -> Report {
        guard reconcileLock.try() else { return Report() }
        defer { reconcileLock.unlock() }
        let store = SelfModelStore.shared
        let facets = store.themeFacetNames()
        var report = Report()
        guard !facets.isEmpty else { return report }
        let byId = Dictionary(facets.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        func hashed(_ name: String) -> String { SelfModelSynthesizer.hashedId("theme", name) }

        // duplicate → the workspace it is a second wording of.
        //
        // Deliberately NOT seeded from convergence or accepted merges. Those join two different
        // workspaces, and many never reached the reflections (the merge was made by display
        // name, which after a rename is not the name the reflections carry). Completing them
        // here would move a hundred-odd reflections between workspaces on the strength of old
        // automatic clusters — a decision about what belongs together, not about what a
        // workspace is called. This pass only ever says "these two wordings are one workspace".
        var redirect: [String: String] = [:]
        func rep(_ id: String) -> String {
            var cur = id
            var seen: Set<String> = [id]
            while let next = redirect[cur], !seen.contains(next) { seen.insert(next); cur = next }
            return cur
        }
        // A renamed workspace S and a separate facet D whose own name is S's new name are the
        // same workspace: D grew because new reflections were filed under the rename. S keeps
        // the history, so D folds into S — unless S has since been dismissed (merged away or
        // removed by the user), in which case D is the live one and is left alone.
        for f in facets where f.verdict != "dismissed" {
            guard let u = f.user, key(u) != key(f.raw) else { continue }
            let d = hashed(u)
            guard d != f.id, byId[d] != nil, redirect[d] == nil, rep(f.id) != d else { continue }
            redirect[d] = f.id
        }
        // Never fold live activity into a workspace the user removed or closed.
        func open(_ id: String) -> Bool {
            let v = byId[id]?.verdict
            return byId[id] != nil && v != "dismissed" && v != "done"
        }

        // Aliases: every name of every facet → the workspace it ended up in. Dismissed facets
        // first so a live workspace's own claim on a wording is the one that sticks.
        var rows: [String: (key: String, name: String, themeId: String)] = [:]
        let ordered = facets.sorted { ($0.verdict == "dismissed" ? 0 : 1) < ($1.verdict == "dismissed" ? 0 : 1) }
        for f in ordered {
            let r = rep(f.id)
            guard open(r) else { continue }
            for name in [f.raw, f.user ?? ""] where !name.trimmingCharacters(in: .whitespaces).isEmpty {
                let h = hashed(name)
                if h == r { continue }                                  // its own hash already
                if byId[h] != nil, rep(h) != r { continue }             // that wording is another workspace's own name
                rows[key(name)] = (key(name), name, r)
            }
        }
        store.replaceDerivedThemeAliases(Array(rows.values))
        invalidate()
        let aliases = snapshot().aliases
        report.aliases = aliases.count

        // Reflections filed under an alias → the workspace's own name.
        for name in ReflectionStore.shared.allThemeNames() {
            guard let target = aliases[key(name)], let stored = byId[target]?.raw,
                  !stored.isEmpty, key(stored) != key(name) else { continue }
            if let moved = ReflectionStore.shared.mergeThemes(source: name, target: stored), moved > 0 { report.renamed += 1 }
        }

        // A still-visible duplicate facet → folded into its workspace, as convergence would.
        let overrides = store.workspaceOverrides()
        var lineageByTheme: [String: [String]] = [:]
        for l in store.allLineage() { lineageByTheme[l.theme, default: []].append(l.facet) }
        for f in facets where f.verdict != "dismissed" {
            let r = rep(f.id)
            guard r != f.id, open(r), let winner = byId[r] else { continue }
            for facetId in lineageByTheme[f.id] ?? [] {
                _ = store.unlinkFacetFromTheme(facetId: facetId, themeId: f.id)
                _ = store.linkFacetToTheme(facetId: facetId, themeId: r)
            }
            // What the user set on the copy they could see — owner, pin, dates — goes with it.
            let from = (store.getFacet(id: f.id)?["metadata"] as? [String: String]) ?? [:]
            let have = (store.getFacet(id: r)?["metadata"] as? [String: String]) ?? [:]
            var carry: [String: String] = [:]
            for k in SelfModelStore.userAuthoredMetaKeys where have[k] == nil {
                if let v = from[k], !v.isEmpty { carry[k] = v }
            }
            if !carry.isEmpty { _ = store.mergeFacetMetadata(id: r, carry) }
            if overrides[f.id] == "promoted", overrides[r] == nil {
                _ = store.setWorkspaceOverride(themeId: r, state: "promoted")
            }
            if f.verdict == "done" { _ = store.setVerdict(id: r, verdict: "done") }
            _ = store.setVerdict(id: f.id, verdict: "dismissed")
            store.recordModelFeedback(facetId: f.id, kind: "converge", action: nil,
                                      detail: "\(f.user ?? f.raw) → \(winner.user ?? winner.raw)")
            report.folded += 1
        }

        lock.lock(); lastReconcile = Date(); lock.unlock()
        if report.renamed > 0 || report.folded > 0 {
            print("🧭 ThemeIdentity: \(report.aliases) aliases · \(report.renamed) reworded themes moved · \(report.folded) duplicate workspaces folded")
            // The workspace's recurrence and frequency were computed without the activity that
            // just moved onto it; recompute so it is promoted on what it really has. A no-op
            // when this pass is itself running inside materialize().
            SelfModelSynthesizer.materialize()
        }
        return report
    }
}
