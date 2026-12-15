import Foundation
import Darwin
import SQLite3

/// Reads the session logs each agent already writes on this Mac. Read-only; never touches
/// the network, the Keychain or the agents' own files. Incremental: remembers how far into
/// each file it has read, so only new lines are parsed.
final class Scanner: @unchecked Sendable {
    private(set) var cache = Cache()
    private let fm = FileManager.default
    let home: URL
    let cacheURL: URL
    let zstdPath: String?
    private(set) var skippedZst = 0
    private(set) var lastScanSeconds = 0.0
    private var lastSave = Date.distantPast
    private var dirty = false

    init() {
        home = URL(fileURLWithPath: NSHomeDirectory())
        let dir = home.appendingPathComponent("Library/Application Support/Tfire", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        cacheURL = dir.appendingPathComponent("cache.json")
        // carry the index over from the app's first name (漏刻 / Loukei) so it isn't rebuilt
        let old = home.appendingPathComponent("Library/Application Support/Loukei/cache.json")
        if !fm.fileExists(atPath: cacheURL.path), fm.fileExists(atPath: old.path) {
            try? fm.moveItem(at: old, to: cacheURL)
        }
        if let d = try? Data(contentsOf: cacheURL),
           var c = try? JSONDecoder().decode(Cache.self, from: d) {
            if c.version == 1 {
                // v2 also reads WorkBuddy quotas: re-read only the WorkBuddy sessions.
                c.files = c.files.filter { $0.value.agent != .workbuddy }
                c.version = Cache.currentVersion
            }
            if c.version == Cache.currentVersion { cache = c }
        }
        zstdPath = ["/opt/homebrew/bin/zstd", "/usr/local/bin/zstd", "/usr/bin/zstd"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    // MARK: files

    struct Candidate { let agent: Agent; let path: String; let key: String; let zst: Bool }

    private let skipDirs: Set<String> = [
        "vm_bundles", "Cache", "Code Cache", "GPUCache", "IndexedDB", "Local Storage",
        "Session Storage", "blob_storage", "Crashpad", "DawnGraphiteCache", "DawnWebGPUCache",
        "Service Worker", "WebStorage", "Partitions", "sentry", "node_modules", ".git", "tool-results",
    ]

    private func walk(_ root: URL, _ visit: (URL) -> Void) {
        guard fm.fileExists(atPath: root.path),
              let en = fm.enumerator(at: root, includingPropertiesForKeys: nil, options: [],
                                     errorHandler: { _, _ in true }) else { return }
        for case let url as URL in en {
            let name = url.lastPathComponent
            if skipDirs.contains(name) { en.skipDescendants(); continue }
            if name.hasSuffix(".jsonl") || name.hasSuffix(".jsonl.zst") { visit(url) }
        }
    }

    func candidates() -> [Candidate] {
        var out: [Candidate] = []
        // Claude Code (CLI and the desktop app's local Code sessions)
        for r in [".claude/projects", ".config/claude/projects", "Library/Application Support/Claude"] {
            walk(home.appendingPathComponent(r)) { url in
                let p = url.path
                guard p.hasSuffix(".jsonl") else { return }
                if r.hasPrefix("Library"), !p.contains("/projects/") { return }
                out.append(Candidate(agent: .claude, path: p, key: p, zst: false))
            }
        }
        // Codex (desktop app + CLI). Finished sessions get moved to archived_sessions as .zst,
        // so the key is the bare file name: a session is counted once wherever it lives.
        for r in [".codex/sessions", ".codex/archived_sessions"] {
            walk(home.appendingPathComponent(r)) { url in
                let name = url.lastPathComponent
                if name.hasSuffix(".jsonl") {
                    out.append(Candidate(agent: .codex, path: url.path, key: "codex:" + name, zst: false))
                } else if name.hasSuffix(".jsonl.zst") {
                    out.append(Candidate(agent: .codex, path: url.path, key: "codex:" + String(name.dropLast(4)), zst: true))
                }
            }
        }
        // Gemini CLI: ~/.gemini/tmp/<project>/chats/session-*.json (whole JSON, re-read on change)
        let gtmp = home.appendingPathComponent(".gemini/tmp").path
        for d in (try? fm.contentsOfDirectory(atPath: gtmp)) ?? [] {
            let chats = gtmp + "/" + d + "/chats"
            for f in (try? fm.contentsOfDirectory(atPath: chats)) ?? [] where f.hasSuffix(".json") {
                let p = chats + "/" + f
                out.append(Candidate(agent: .gemini, path: p, key: p, zst: false))
            }
        }
        // Antigravity (2.0 / CLI / IDE): ~/.gemini/antigravity*/brain/<conv>/.system_generated/logs/transcript.jsonl
        for root in [".gemini/antigravity/brain", ".gemini/antigravity-cli/brain", ".gemini/antigravity-ide/brain"] {
            let brain = home.appendingPathComponent(root).path
            for conv in (try? fm.contentsOfDirectory(atPath: brain)) ?? [] {
                let p = brain + "/" + conv + "/.system_generated/logs/transcript.jsonl"
                if fm.fileExists(atPath: p) {
                    out.append(Candidate(agent: .gemini, path: p, key: p, zst: false))
                }
            }
        }
        // WorkBuddy: ~/.workbuddy/projects/<project>/<session>.jsonl
        let wb = home.appendingPathComponent(".workbuddy/projects").path
        for d in (try? fm.contentsOfDirectory(atPath: wb)) ?? [] {
            let sub = wb + "/" + d
            for f in (try? fm.contentsOfDirectory(atPath: sub)) ?? [] where f.hasSuffix(".jsonl") {
                let p = sub + "/" + f
                out.append(Candidate(agent: .workbuddy, path: p, key: p, zst: false))
            }
        }
        return out
    }

    // MARK: scan

    @discardableResult
    func scan(forceSave: Bool = false) -> Bool {
        let start = Date()
        var changed = false
        var byKey: [String: Candidate] = [:]
        for c in candidates() {
            if let e = byKey[c.key], !e.zst { continue }   // prefer the live .jsonl
            byKey[c.key] = c
        }
        var skipped = 0
        for c in byKey.values {
            guard let attrs = try? fm.attributesOfItem(atPath: c.path) else { continue }
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0

            if c.agent == .gemini && c.path.hasSuffix(".json") {
                if let st = cache.files[c.key], st.size == size, st.mtime == mtime { continue }
                var st = FileState(agent: .gemini, path: c.path, size: size, mtime: mtime, offset: 0, recs: [],
                                   fromZst: false, codexModel: nil, codexPrevTotal: nil, agModel: nil, limits: nil, quotas: nil)
                parseGeminiCLI(&st)
                cache.files[c.key] = st; changed = true
                continue
            }
            if var st = cache.files[c.key] {
                if st.path == c.path && st.size == size && st.mtime == mtime { continue }
                if c.zst && st.path != c.path && !st.fromZst {
                    // Session was archived after we had already read it live: same data.
                    st.path = c.path; st.size = size; st.mtime = mtime; st.fromZst = true
                    cache.files[c.key] = st; changed = true
                    continue
                }
                if !c.zst && st.path == c.path && size >= st.offset {
                    readTail(&st)
                    st.size = size; st.mtime = mtime
                    cache.files[c.key] = st; changed = true
                    continue
                }
            }
            var st = FileState(agent: c.agent, path: c.path, size: size, mtime: mtime, offset: 0,
                               recs: [], fromZst: c.zst, codexModel: nil, codexPrevTotal: nil, agModel: nil, limits: nil,
                               quotas: nil)
            if c.zst {
                guard let z = zstdPath, let data = decompress(z, c.path) else { skipped += 1; continue }
                st.offset = Int64(parse(&st, data))
            } else {
                readTail(&st)
            }
            cache.files[c.key] = st
            changed = true
        }
        skippedZst = skipped
        if changed { dirty = true }
        if dirty && (forceSave || Date().timeIntervalSince(lastSave) > 300) { save() }
        lastScanSeconds = Date().timeIntervalSince(start)
        return changed
    }

    func save() {
        guard let d = try? JSONEncoder().encode(cache) else { return }
        try? d.write(to: cacheURL, options: .atomic)
        lastSave = Date(); dirty = false
    }

    private func readTail(_ st: inout FileState) {
        guard let fh = FileHandle(forReadingAtPath: st.path) else { return }
        defer { try? fh.close() }
        do { try fh.seek(toOffset: UInt64(st.offset)) } catch { return }
        guard let data = try? fh.readToEnd(), !data.isEmpty else { return }
        st.offset += Int64(parse(&st, data))
    }

    private func decompress(_ zstd: String, _ path: String) -> Data? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: zstd)
        p.arguments = ["-dc", path]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return p.terminationStatus == 0 ? data : nil
    }

    // MARK: parsing

    private static let needles: [Agent: [[UInt8]]] = [
        .claude: [Array("\"usage\"".utf8)],
        .codex: [Array("token_count".utf8), Array("turn_context".utf8)],
        .workbuddy: [Array("\"usage\"".utf8)],
        .gemini: [Array("\"input_tokens\"".utf8), Array("Model Selection".utf8)],
    ]

    /// Parses complete lines; returns the number of bytes consumed (up to the last newline).
    private func parse(_ st: inout FileState, _ data: Data) -> Int {
        let needles = Scanner.needles[st.agent] ?? []
        return data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) -> Int in
            guard let base = buf.baseAddress else { return 0 }
            let n = buf.count
            var p = 0
            while p < n {
                let start = base.advanced(by: p)
                guard let nlPtr = memchr(start, 0x0A, n - p) else { break }
                let len = start.distance(to: UnsafeRawPointer(nlPtr))
                if len > 0 {
                    var hit = false
                    for nd in needles {
                        let found: Bool = nd.withUnsafeBytes { nb -> Bool in
                            memmem(start, len, nb.baseAddress, nb.count) != nil
                        }
                        if found { hit = true; break }
                    }
                    if hit,
                       let obj = (try? JSONSerialization.jsonObject(with: Data(bytes: start, count: len))) as? [String: Any] {
                        handle(&st, obj)
                    }
                }
                p += len + 1
            }
            return p
        }
    }

    private func int(_ a: Any?) -> Int { (a as? NSNumber)?.intValue ?? 0 }

    private func handle(_ st: inout FileState, _ o: [String: Any]) {
        switch st.agent {
        case .claude:
            guard (o["type"] as? String) == "assistant",
                  let msg = o["message"] as? [String: Any],
                  let u = msg["usage"] as? [String: Any] else { return }
            let model = msg["model"] as? String ?? "?"
            if model == "<synthetic>" { return }
            let r = Rec(t: parseISO(o["timestamp"] as? String) ?? st.mtime, m: model,
                        i: int(u["input_tokens"]), cr: int(u["cache_read_input_tokens"]),
                        cw: int(u["cache_creation_input_tokens"]), o: int(u["output_tokens"]),
                        id: (msg["id"] as? String).map { $0 + ":" + ((o["requestId"] as? String) ?? "") })
            if r.total > 0 { st.recs.append(r) }

        case .codex:
            guard let p = o["payload"] as? [String: Any] else { return }
            if (o["type"] as? String) == "turn_context" {
                if let m = p["model"] as? String { st.codexModel = m }
                return
            }
            guard (p["type"] as? String) == "token_count" else { return }
            let ts = parseISO(o["timestamp"] as? String) ?? st.mtime
            if let rl = p["rate_limits"] as? [String: Any] {
                let lid = rl["limit_id"] as? String
                if lid == nil || lid == "codex" {
                    st.limits = CodexLimits(t: ts, primary: window(rl["primary"]), secondary: window(rl["secondary"]),
                                            plan: rl["plan_type"] as? String)
                }
            }
            guard let info = p["info"] as? [String: Any],
                  let last = info["last_token_usage"] as? [String: Any] else { return }
            let totalNow = int((info["total_token_usage"] as? [String: Any])?["total_tokens"])
            if let prev = st.codexPrevTotal, prev == totalNow { return }   // repeated event
            st.codexPrevTotal = totalNow
            let inp = int(last["input_tokens"]), cached = int(last["cached_input_tokens"])
            let r = Rec(t: ts, m: st.codexModel ?? "codex", i: max(0, inp - cached), cr: cached, cw: 0,
                        o: int(last["output_tokens"]), id: nil)
            if r.total > 0 { st.recs.append(r) }

        case .workbuddy:
            guard let pd = o["providerData"] as? [String: Any],
                  let u = pd["usage"] as? [String: Any] else { return }
            let inp = int(u["inputTokens"]), out = int(u["outputTokens"])
            var cached = 0
            if let d = u["inputTokensDetails"] as? [[String: Any]] {
                cached = d.reduce(0) { $0 + int($1["cached_tokens"]) }
            }
            var ts = st.mtime
            if let n = o["timestamp"] as? NSNumber { ts = n.doubleValue / 1000 }
            else if let s = o["timestamp"] as? String, let t = parseISO(s) { ts = t }
            if let q = (pd["rawUsage"] as? [String: Any])?["quota"] as? [String: Any], let m = q["model"] as? String {
                let reset = (q["reset_at"] as? NSNumber)?.doubleValue ?? Double(q["reset_at"] as? String ?? "") ?? 0
                if reset > 0 {
                    var all = st.quotas ?? [:]
                    if ts >= (all[m]?.t ?? 0) {
                        all[m] = ModelQuota(t: ts, percent: (q["percent"] as? NSNumber)?.doubleValue ?? 0, resetAt: reset)
                    }
                    st.quotas = all
                }
            }
            let r = Rec(t: ts, m: pd["model"] as? String ?? "?", i: max(0, inp - cached), cr: cached, cw: 0,
                        o: out, id: (pd["messageId"] as? String).map { "wb:" + $0 })
            if r.total > 0 { st.recs.append(r) }

        case .gemini:
            // Antigravity transcript.jsonl: track model changes + PLANNER_RESPONSE token counts
            if let text = o["content"] as? String, text.contains("Model Selection") {
                if let m = extractAntigravityModel(text) { st.agModel = m }
            }
            guard (o["type"] as? String) == "PLANNER_RESPONSE" else { return }
            let inp = int(o["input_tokens"])
            let cached = int(o["cache_read_tokens"])
            let out = int(o["output_tokens"])
            guard inp > 0 || cached > 0 || out > 0 else { return }
            let ts = parseISO(o["created_at"] as? String) ?? st.mtime
            let model = st.agModel ?? "antigravity"
            let r = Rec(t: ts, m: model, i: inp, cr: cached, cw: 0, o: out, id: nil)
            if r.total > 0 { st.recs.append(r) }
        }
    }

    private func extractAntigravityModel(_ text: String) -> String? {
        guard let r = text.range(of: "Model Selection` from ") else { return nil }
        let tail = text[r.upperBound...]
        guard let toR = tail.range(of: " to ") else { return nil }
        let afterTo = tail[toR.upperBound...]
        let end = afterTo.firstIndex(where: { $0 == "." || $0 == "\n" }) ?? afterTo.endIndex
        let name = String(afterTo[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Gemini CLI session file: {"messages":[{"timestamp","model","tokens":{input,output,cached,thoughts,tool,total}}]}
    private func parseGeminiCLI(_ st: inout FileState) {
        guard let d = fm.contents(atPath: st.path),
              let o = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let msgs = o["messages"] as? [[String: Any]] else { return }
        for m in msgs {
            guard let tk = m["tokens"] as? [String: Any] else { continue }
            let inp = int(tk["input"]), cached = int(tk["cached"])
            let r = Rec(t: parseISO(m["timestamp"] as? String) ?? st.mtime, m: m["model"] as? String ?? "gemini",
                        i: max(0, inp - cached) + int(tk["tool"]), cr: cached, cw: 0,
                        o: int(tk["output"]) + int(tk["thoughts"]), id: (m["id"] as? String).map { "gm:" + $0 })
            if r.total > 0 { st.recs.append(r) }
        }
        st.offset = Int64(d.count)
    }

    // MARK: Gemini desktop app (counts only)

    private var geminiCache: (sig: String, msgs: [GMsg])?

    /// Messages from the Gemini app's local chat index (Core Data SQLite under Caches). The
    /// database is copied first so the app's own writes are never disturbed. nil = app not found.
    func geminiAppMessages() -> [GMsg]? {
        let base = home.appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Gemini").path
        guard let users = try? fm.contentsOfDirectory(atPath: base) else { return nil }
        let stores = users.map { base + "/" + $0 + "/ChatInfo2.store" }.filter { fm.fileExists(atPath: $0) }
        guard !stores.isEmpty else { return nil }
        let sig = stores.flatMap { s in [s, s + "-wal"].map { p -> String in
            let a = try? fm.attributesOfItem(atPath: p)
            return "\((a?[.size] as? NSNumber)?.int64Value ?? 0)-\((a?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)"
        } }.joined(separator: "|")
        if let c = geminiCache, c.sig == sig { return c.msgs }

        var out: [GMsg] = []
        let tmp = NSTemporaryDirectory() + "tfire-gemini"
        for (k, s) in stores.enumerated() {
            let dir = tmp + "/\(k)"
            try? fm.removeItem(atPath: dir)
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            for suffix in ["", "-wal", "-shm"] where fm.fileExists(atPath: s + suffix) {
                try? fm.copyItem(atPath: s + suffix, toPath: dir + "/c.store" + suffix)
            }
            var db: OpaquePointer?
            guard sqlite3_open_v2(dir + "/c.store", &db, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK else {
                sqlite3_close(db); continue
            }
            var stmt: OpaquePointer?
            let q = "SELECT ZCREATEDTIME, ZISUSERTURN, ZCHATUUID FROM ZCHATMESSAGESTOREDMODEL"
            if sqlite3_prepare_v2(db, q, -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let t = sqlite3_column_double(stmt, 0) + 978_307_200      // Core Data epoch → Unix
                    let chat = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                    out.append(GMsg(t: t, user: sqlite3_column_int(stmt, 1) != 0, chat: chat))
                }
            }
            sqlite3_finalize(stmt)
            sqlite3_close(db)
        }
        geminiCache = (sig, out)
        return out
    }

    /// Latest "Quota info updated, N modes over quota" line from the Gemini app's logs.
    func geminiQuota() -> (Int, Double)? {
        let dir = home.appendingPathComponent("Library/Caches/com.google.GeminiMacOS/Logs").path
        guard let names = try? fm.contentsOfDirectory(atPath: dir) else { return nil }
        let logs = names.filter { $0.hasPrefix("diagnostic") && $0.hasSuffix(".log") }.sorted().suffix(4)
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss.SSS"
        var best: (Int, Double)?
        for name in logs {
            guard let fh = FileHandle(forReadingAtPath: dir + "/" + name) else { continue }
            let size = (try? fh.seekToEnd()) ?? 0
            try? fh.seek(toOffset: size > 400_000 ? size - 400_000 : 0)
            let text = String(decoding: (try? fh.readToEnd()) ?? Data(), as: UTF8.self)
            try? fh.close()
            for line in text.split(separator: "\n") where line.contains("modes over quota") {
                guard let r = line.range(of: "Quota info updated, ") else { continue }
                let n = Int(line[r.upperBound...].prefix { $0.isNumber }) ?? 0
                let t = f.date(from: String(line.prefix(19)))?.timeIntervalSince1970 ?? 0
                if t >= (best?.1 ?? 0) { best = (n, t) }
            }
        }
        return best
    }

    private func window(_ a: Any?) -> RateWindow? {
        guard let w = a as? [String: Any] else { return nil }
        return RateWindow(used: (w["used_percent"] as? NSNumber)?.doubleValue ?? 0,
                          windowMin: int(w["window_minutes"]),
                          resetsAt: (w["resets_at"] as? NSNumber)?.doubleValue ?? 0)
    }
}

/// Fast ISO-8601 ("2026-11-15T07:15:06.570Z" or with +08:00) → epoch seconds.
func parseISO(_ s: String?) -> Double? {
    guard let s = s else { return nil }
    let u = Array(s.utf8)
    guard u.count >= 19 else { return nil }
    func d(_ a: Int, _ n: Int) -> Int32 {
        var v: Int32 = 0
        for k in a..<(a + n) {
            let c = u[k]
            if c < 48 || c > 57 { return -1 }
            v = v * 10 + Int32(c - 48)
        }
        return v
    }
    var t = tm()
    t.tm_year = d(0, 4) - 1900; t.tm_mon = d(5, 2) - 1; t.tm_mday = d(8, 2)
    t.tm_hour = d(11, 2); t.tm_min = d(14, 2); t.tm_sec = d(17, 2)
    if t.tm_year < 0 || t.tm_mon < 0 || t.tm_mday < 0 { return nil }
    var secs = Double(timegm(&t))
    var k = 19
    if k < u.count && u[k] == 46 {
        var scale = 0.1
        k += 1
        while k < u.count, u[k] >= 48, u[k] <= 57 { secs += Double(u[k] - 48) * scale; scale /= 10; k += 1 }
    }
    // "+08:00" / "-05:00" needs u[k]...u[k+5]
    if k + 6 <= u.count, u[k] == 43 || u[k] == 45 {
        let h = d(k + 1, 2), m = d(k + 4, 2)
        if h >= 0 && m >= 0 {
            let off = Double(h) * 3600 + Double(m) * 60
            secs += (u[k] == 43 ? -off : off)
        }
    }
    return secs
}
