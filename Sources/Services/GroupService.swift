import Foundation

/// Groups as a place, not a person.
///
/// A commitment has two separate facts about it: **who** it is with (an individual, or nobody in
/// particular) and **where** it was said (a direct chat, or a named group). The to-do list used to
/// treat the thread as the person, so a group — which is not somebody waiting on you — had to be
/// thrown out, and with it every promise made in one. Most of the work happens in groups.
///
/// Here a to-do keeps its group as the thread it lives on and its person only when there is one.
/// People stays a list of individuals; this is the other list, of places.
enum GroupService {

    // MARK: - Which to-dos are group to-dos

    static func isGroup(_ t: TodoStore.Todo) -> Bool {
        t.threadId.map(DeskService.isGroupThread) ?? false
    }

    // MARK: - Names

    private static let lock = NSLock()
    private static var nameCache: (at: Date, names: [String: String])?

    /// Thread id → the group's name, from the scan history (refreshed at most once a minute: the
    /// to-do list reconciles on every read, and this must not add a query to each one).
    static func names() -> [String: String] {
        lock.lock(); defer { lock.unlock() }
        if let c = nameCache, Date().timeIntervalSince(c.at) < 60 { return c.names }
        let fresh = CommitmentScanTracker.shared.threadNames()
        nameCache = (Date(), fresh)
        return fresh
    }

    static func name(of jid: String) -> String {
        let n = (names()[jid] ?? "").trimmingCharacters(in: .whitespaces)
        // A group the bridge has not named yet is stored under its own id.
        return (n.isEmpty || n.contains("@")) ? "Unnamed group" : n
    }

    /// Two letters for a group's tile. Group titles are full of punctuation ("Acme <> Beta",
    /// "Ops - urgent"), so only words that start with a letter or digit count.
    static func initials(_ name: String) -> String {
        let words = name.split(whereSeparator: { !$0.isLetter && !$0.isNumber })
        let two = words.prefix(2).compactMap { $0.first.map { String($0).uppercased() } }.joined()
        return two.isEmpty ? "#" : two
    }

    /// The individual a group commitment is with. The extractor often has nobody to name and puts
    /// the group's own title in the counterparty; that is the place, not a person.
    static func person(counterparty: String, groupJid: String) -> String? {
        let c = counterparty.trimmingCharacters(in: .whitespaces)
        guard !c.isEmpty, !c.contains("@") else { return nil }
        let g = name(of: groupJid)
        if c.caseInsensitiveCompare(g) == .orderedSame { return nil }
        if ["group", "the group", "team", "everyone", "all", "unknown", "unknown participant"].contains(c.lowercased()) { return nil }
        return c
    }

    // MARK: - Items filed under a group's name

    private static var rehomedThisProcess = false

    /// Move to-dos whose "person" is really a group onto that group.
    ///
    /// The old Notion task list stored commitments as "→ Name: title", and for a promise made in a
    /// group the name was the group's. The import read that as a person, so groups such as a team
    /// chat sat in the People tab as if they were someone. Where the name is exactly one known
    /// group, the to-do gets that group as its thread and no person. Nothing is deleted and Notion
    /// is not rewritten; the change is recorded in the to-do's history.
    @discardableResult
    static func rehome() -> Int {
        lock.lock()
        if rehomedThisProcess { lock.unlock(); return 0 }
        rehomedThisProcess = true
        lock.unlock()
        var jidsByName: [String: Set<String>] = [:]
        for (jid, raw) in names() where DeskService.isGroupThread(jid) {
            let n = raw.trimmingCharacters(in: .whitespaces).lowercased()
            if !n.isEmpty, !n.contains("@") { jidsByName[n, default: []].insert(jid) }
        }
        let store = TodoStore.shared
        var moved = 0
        for t in store.all(where: "status IN ('open', 'suggested') AND thread_id IS NULL AND person IS NOT NULL") {
            guard let p = t.person?.trimmingCharacters(in: .whitespaces).lowercased(),
                  let jids = jidsByName[p], jids.count == 1, let jid = jids.first else { continue }
            store.update(t.id, ["thread_id": jid, "person": NSNull()], markDirty: false)
            store.appendHistory(t.id, ["at": TodoStore.nowISO(), "event": "moved to the group it was filed under", "was": t.person ?? ""])
            moved += 1
        }
        if moved > 0 { print("👥 To-dos: \(moved) filed under a group's name moved to that group") }
        return moved
    }

    // MARK: - Age

    private static var agedThisProcess = false

    /// A group to-do is as old as the message it came from. A scan that reads two weeks of a group
    /// in one go finds things said ten days ago; listing them as "today" hides exactly the ones
    /// that have waited longest. Where the evidence records when it was said, that is the age.
    @discardableResult
    static func correctAges() -> Int {
        lock.lock()
        if agedThisProcess { lock.unlock(); return 0 }
        agedThisProcess = true
        lock.unlock()
        let iso = ISO8601DateFormatter()
        let store = TodoStore.shared
        var fixed = 0
        for t in store.all(where: "status IN ('open', 'suggested') AND source = 'commitment' AND evidence_at IS NOT NULL AND thread_id LIKE '%@g.us'") {
            guard let said = t.evidenceAt.flatMap({ iso.date(from: $0) }), let made = iso.date(from: t.createdAt),
                  made.timeIntervalSince(said) > 3600 else { continue }
            store.update(t.id, ["created_at": iso.string(from: said)], markDirty: false, touch: false)
            fixed += 1
        }
        if fixed > 0 { print("👥 To-dos: \(fixed) group item(s) dated to when they were said") }
        return fixed
    }

    // MARK: - Mute

    private static let mutedKey = "muted_groups"
    private static func mutedReason(_ jid: String) -> String { "You muted \(name(of: jid))" }

    static func muted() -> Set<String> {
        guard let raw = TodoStore.shared.meta(mutedKey), let data = raw.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: data)) as? [String] else { return [] }
        return Set(arr)
    }

    private static func saveMuted(_ set: Set<String>) {
        if let data = try? JSONSerialization.data(withJSONObject: set.sorted()), let s = String(data: data, encoding: .utf8) {
            TodoStore.shared.setMeta(mutedKey, s)
        }
    }

    /// Stop suggesting to-dos from a group. Anything already on the list stays — the user accepted
    /// those — and what is waiting in the tray is hidden with the reason, recoverable by unmuting.
    @discardableResult
    static func mute(_ jid: String) -> Int {
        var m = muted(); m.insert(jid); saveMuted(m)
        let store = TodoStore.shared
        var hidden = 0
        for t in store.suggestions() where t.threadId == jid {
            store.update(t.id, ["status": TodoStore.Status.dismissed.rawValue, "hidden_reason": mutedReason(jid)], markDirty: false)
            hidden += 1
        }
        return hidden
    }

    @discardableResult
    static func unmute(_ jid: String) -> Int {
        var m = muted(); m.remove(jid); saveMuted(m)
        let store = TodoStore.shared
        var restored = 0
        for t in store.hidden(days: 60) where t.threadId == jid && store.hiddenReason(t.id) == mutedReason(jid) {
            store.update(t.id, ["status": TodoStore.Status.suggested.rawValue, "hidden_reason": NSNull()], markDirty: false)
            restored += 1
        }
        return restored
    }

    // MARK: - Following through

    /// The person's own chat, for "take it to a direct chat". Exact name match only: a reply sent
    /// to the wrong person cannot be taken back, so a near match is no match.
    static func directJid(for person: String?) -> String? {
        guard let p = person?.trimmingCharacters(in: .whitespaces).lowercased(), !p.isEmpty else { return nil }
        let hits = ContactLearner.shared.getAllThreads().filter {
            !$0.isGroup && !DeskService.isGroupThread($0.threadId) && $0.threadId.contains("@")
                && $0.threadName.trimmingCharacters(in: .whitespaces).lowercased() == p
        }
        // Two different chats under one name is ambiguous, not a match.
        guard Set(hits.map { $0.threadId }).count == 1 else { return nil }
        return hits.first?.threadId
    }

    /// The fields a to-do carries about its place. Empty for anything not from a group.
    static func decorate(_ dict: [String: Any], _ t: TodoStore.Todo) -> [String: Any] {
        guard isGroup(t), let jid = t.threadId else { return dict }
        var d = dict
        d["group"] = name(of: jid)
        d["group_jid"] = jid
        d["direct_ok"] = directJid(for: t.person) != nil
        return d
    }

    // MARK: - Payloads

    private struct Bucket {
        var owe: [TodoStore.Todo] = []
        var waiting: [TodoStore.Todo] = []
        var suggested: [TodoStore.Todo] = []
    }

    private static func buckets() -> [String: Bucket] {
        let store = TodoStore.shared
        var by: [String: Bucket] = [:]
        for t in store.openMine() where isGroup(t) { by[t.threadId ?? "", default: Bucket()].owe.append(t) }
        for t in store.waiting() where isGroup(t) { by[t.threadId ?? "", default: Bucket()].waiting.append(t) }
        for t in store.suggestions() where isGroup(t) { by[t.threadId ?? "", default: Bucket()].suggested.append(t) }
        return by
    }

    /// The groups tab: every group with something open or waiting to be reviewed, plus the muted
    /// ones so a mute can be undone.
    static func list() -> [String: Any] {
        TodoService.reconcileCommitments()
        let by = buckets()
        let mutedSet = muted()

        func row(_ jid: String, _ b: Bucket) -> [String: Any] {
            let owe = b.owe.sorted { $0.createdAt < $1.createdAt }
            let wait = b.waiting.sorted { $0.createdAt < $1.createdAt }
            let oldest = (owe.first ?? wait.first ?? b.suggested.first).map { TodoService.ageDays($0.createdAt) } ?? 0
            let line = owe.first?.title
                ?? wait.first.map { "Waiting on: " + $0.title }
                ?? b.suggested.first.map { "To review: " + $0.title }
                ?? "Nothing open."
            let n = name(of: jid)
            return ["jid": jid, "name": n, "initials": initials(n),
                    "you_owe": owe.count, "they_owe": wait.count, "suggested": b.suggested.count,
                    "oldest_days": oldest, "line": line,
                    "more": max(0, owe.count + wait.count + b.suggested.count - 1),
                    "muted": mutedSet.contains(jid)]
        }

        let rows = by.map { row($0.key, $0.value) }.sorted {
            let ao = $0["you_owe"] as? Int ?? 0, bo = $1["you_owe"] as? Int ?? 0
            if (ao > 0) != (bo > 0) { return ao > 0 }          // what you owe comes first
            let a = $0["oldest_days"] as? Int ?? 0, b = $1["oldest_days"] as? Int ?? 0
            if a != b { return a > b }
            return ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "")
        }
        let quiet = mutedSet.subtracting(by.keys).map { jid -> [String: Any] in
            ["jid": jid, "name": name(of: jid), "initials": initials(name(of: jid)), "muted": true]
        }.sorted { ($0["name"] as? String ?? "") < ($1["name"] as? String ?? "") }
        return ["groups": rows, "muted": quiet,
                "you_owe": rows.reduce(0) { $0 + ($1["you_owe"] as? Int ?? 0) },
                "suggested": rows.reduce(0) { $0 + ($1["suggested"] as? Int ?? 0) }]
    }

    /// One group's page: what you owe there, what you are waiting on, what is waiting for review.
    static func detail(jid: String, schedules: [DailySchedule]) -> [String: Any] {
        TodoService.reconcileCommitments()
        let b = buckets()[jid] ?? Bucket()
        let ctx = TodoService.context(schedules: schedules)
        func plain(_ t: TodoStore.Todo) -> [String: Any] {
            var d = decorate(t.dict, t); d["age_days"] = TodoService.ageDays(t.createdAt); return d
        }
        let n = name(of: jid)
        return ["jid": jid, "name": n, "initials": initials(n), "muted": muted().contains(jid),
                "owe": b.owe.sorted { $0.createdAt < $1.createdAt }.map { TodoService.card($0, ctx: ctx) },
                "waiting": b.waiting.sorted { $0.createdAt < $1.createdAt }.map(plain),
                "suggested": b.suggested.sorted { $0.createdAt > $1.createdAt }.map(plain)]
    }

    /// Per person: how many of their open items live in groups, so the People tab can point across
    /// without counting anything twice.
    static func countsByPerson() -> [String: Int] {
        var out: [String: Int] = [:]
        let store = TodoStore.shared
        for t in store.openMine() + store.waiting() where isGroup(t) {
            if let p = t.person?.trimmingCharacters(in: .whitespaces).lowercased(), !p.isEmpty { out[p, default: 0] += 1 }
        }
        return out
    }

    /// The groups a person's open items live in.
    static func groups(for match: (TodoStore.Todo) -> Bool) -> [[String: Any]] {
        var counts: [String: Int] = [:]
        let store = TodoStore.shared
        for t in store.openMine() + store.waiting() where isGroup(t) && match(t) { counts[t.threadId ?? "", default: 0] += 1 }
        return counts.map { ["jid": $0.key, "name": name(of: $0.key), "count": $0.value] }
            .sorted { ($0["count"] as? Int ?? 0) > ($1["count"] as? Int ?? 0) }
    }

    /// One line for the reminder push: the groups you owe something in, longest-waiting first.
    static func reminderLine(limit: Int = 3) -> String? {
        TodoService.reconcileCommitments()
        let owing = buckets().filter { !$0.value.owe.isEmpty }
        guard !owing.isEmpty else { return nil }
        let parts = owing.map { (jid, b) -> (text: String, age: Int) in
            let age = b.owe.map { TodoService.ageDays($0.createdAt) }.max() ?? 0
            return ("\(name(of: jid)) \(b.owe.count)" + (age > 0 ? " (oldest \(age)d)" : ""), age)
        }.sorted { $0.age > $1.age }
        let shown = parts.prefix(limit).map { $0.text }.joined(separator: ", ")
        let extra = parts.count > limit ? " +\(parts.count - limit) more" : ""
        return "👥 You owe in groups: \(shown)\(extra)"
    }
}
