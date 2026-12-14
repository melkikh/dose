import Foundation
import SQLite3

@main struct Tests {
    static var count = 0
    static func check(_ condition: @autoclosure () -> Bool, _ name: String) {
        count += 1
        if !condition() { fputs("FAIL: \(name)\n", stderr); exit(1) }
    }
    static func main() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func limit(_ seconds: Double) -> Limit { Limit(id: "codex:primary", name: "codex", used: 92, minutes: 10080, reset: now.addingTimeInterval(seconds), observed: now) }
        check(limit(6 * 86400 + 4000).countdown(now) == "6d", "days")
        check(limit(13 * 3600).countdown(now) == "13h", "hours")
        check(limit(3599).countdown(now) == "<1h", "under one hour")
        check(limit(0).countdown(now) == "?", "expired does not imply refill")
        check(limit(0).stale(now), "expired is stale")
        check(limit(9999).stale(now.addingTimeInterval(3601)), "old snapshot is stale")
        check(parseLimits(["primary": ["usedPercent": 130.0]], at: now).first?.remaining == 0, "clamped remaining")
        check(parseLimits(["primary": ["resetsAt": 123]], at: now).isEmpty, "missing used is unknown")
        let weekly = limit(99999)
        let short = Limit(id: "codex:secondary", name: "codex", used: 0, minutes: 300, reset: now, observed: now)
        check(preferredLimit([short, weekly])?.minutes == 10080, "weekly preferred")
        check(parseResetCredits(nil, at: now) == nil, "missing reset information is unknown")
        check(parseResetCredits(NSNull(), at: now) == nil, "null reset information is unknown")
        let countOnly = parseResetCredits(["availableCount": 3, "credits": NSNull()], at: now)!
        check(countOnly.availableCount == 3 && countOnly.credits == nil, "count-only response keeps unknown details")
        let zero = parseResetCredits(["availableCount": 0, "credits": []], at: now)!
        check(zero.availableCount == 0 && zero.credits?.isEmpty == true, "zero available is distinct from unknown")
        let capped = parseResetCredits(["availableCount": 8, "credits": [
            ["status": "available", "title": "Full reset", "expiresAt": now.addingTimeInterval(100).timeIntervalSince1970],
            ["status": "consumed", "expiresAt": now.addingTimeInterval(10).timeIntervalSince1970]
        ]], at: now)!
        check(capped.availableCount == 8, "authoritative count does not depend on capped detail rows")
        check(capped.nextExpiry(now: now) == now.addingTimeInterval(100), "consumed credits do not affect next expiry")
        check(capped.isStale(now: now.addingTimeInterval(101)), "expired available detail marks snapshot stale")
        check(capped.availableCount == 8, "expiry does not invent a new server count")
        check(parseResetCredits(["credits": []], at: now)?.availableCount == nil, "empty details do not imply zero count")
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent(".build/test-fixture-\(UUID().uuidString)")
        let dir = root.appendingPathComponent("sessions/2027/01/01")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let f = dir.appendingPathComponent("rollout.jsonl")
        let iso = ISO8601DateFormatter(); iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func line(_ type: String, _ payload: [String: Any], at: Date = Date(timeIntervalSince1970: 1_800_000_000)) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: ["type": type, "timestamp": iso.string(from: at), "payload": payload], options: [.sortedKeys]); data.append(10); return data
        }
        func usage(_ input: Int, _ output: Int) -> [String: Any] { ["input_tokens": input, "output_tokens": output, "cached_input_tokens": 50, "reasoning_output_tokens": output] }
        var content = try line("session_meta", ["id": "s1"])
        content.append(try line("event_msg", ["type": "token_count", "info": ["total_token_usage": usage(100, 20)], "rate_limits": ["limit_id": "codex", "primary": ["used_percent": 92.0, "window_minutes": 10080, "resets_at": now.addingTimeInterval(86400).timeIntervalSince1970]]]))
        let record = try line("token_usage_record", ["response_id": "r1", "session_id": "s1", "usage": usage(100, 20)])
        content.append(record); content.append(record)
        try content.write(to: f)
        try line("ignored", [:]).write(to: root.appendingPathComponent("session_index.jsonl"))
        let paths = LocalPaths(codex: root, claude: root, openCodeDB: root.appendingPathComponent("opencode.db"), claudeQuota: root.appendingPathComponent("quota.json"))
        let store = LocalStore(paths: paths)
        let clients = store.quotaClients
        let refreshModes = store.harnesses.map { harness -> String in
            switch harness.quotaRefresh {
            case .local?: return "local"
            case .account?: return "account"
            case nil: return "none"
            }
        }
        check(refreshModes == ["account", "local", "none"], "only Codex can request a live account refresh")
        check(store.harnesses.compactMap { $0.chatURL("example")?.absoluteString } == ["codex://threads/example"], "chat actions come from the harness")
        let first = store.scan(now: now)
        check(first.day.first?.usage.total == 120, "modern replaces legacy, dedup response, reasoning not added twice")
        check(first.limits.first?.remaining == 8, "snake case limits")
        check(first.day.first?.usage.cached == 50, "cache is subset of input")
        check(store.scan(now: now).day.first?.usage.total == 120, "repeated scan stable")
        let append = try FileHandle(forWritingTo: f); try append.seekToEnd()
        let second = try line("token_usage_record", ["response_id": "r2", "session_id": "s1", "usage": usage(200, 30)])
        try append.write(contentsOf: second.dropLast())
        check(store.scan(now: now).day.first?.usage.total == 120, "partial final line held")
        try append.write(contentsOf: Data([10])); try append.close()
        check(store.scan(now: now).day.first?.usage.total == 350, "partial line completed once")
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: f.path)
        check(store.scan(now: now.addingTimeInterval(86401)).day.isEmpty, "rolling day expires without new records")
        let legacy = Journal(id: "old")
        for (i, o) in [(100, 20), (100, 20), (150, 30)] {
            let data = try line("event_msg", ["type": "token_count", "info": ["total_token_usage": usage(i, o)]])
            legacy.consumeCodex(data.dropLast(), cutoff: now.addingTimeInterval(-10))
        }
        check(legacy.legacy.reduce(0) { $0 + $1.usage.total } == 180, "legacy counters use deltas")
        let historical = try line("event_msg", ["type": "token_count", "info": ["total_token_usage": usage(1000, 100)]], at: now.addingTimeInterval(-8 * 86400))
        let recent = try line("event_msg", ["type": "token_count", "info": ["total_token_usage": usage(1200, 120)]])
        let baseline = Journal(id: "baseline")
        baseline.consumeCodex(historical.dropLast(), cutoff: now.addingTimeInterval(-7 * 86400)); baseline.consumeCodex(recent.dropLast(), cutoff: now.addingTimeInterval(-7 * 86400))
        check(baseline.legacy.reduce(0) { $0 + $1.usage.total } == 220, "old baseline excluded from recent cost")
        try Data().write(to: f)
        check(store.scan(now: now).day.isEmpty, "truncated file resets cache")
        let project = root.appendingPathComponent("projects/test")
        try FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
        func jsonLine(_ object: [String: Any]) throws -> Data {
            var data = try JSONSerialization.data(withJSONObject: object)
            data.append(10)
            return data
        }
        func assistant(_ id: String, _ offset: Double, _ model: String, _ effort: String, _ output: Int) throws -> Data {
            try jsonLine(["type": "assistant", "sessionId": "s1", "timestamp": iso.string(from: now.addingTimeInterval(offset)),
                          "effort": effort, "message": ["id": id, "model": model, "content": [["text": "unused"]],
                          "usage": ["input_tokens": 10, "cache_read_input_tokens": 5, "cache_creation_input_tokens": 4, "output_tokens": output]]])
        }
        var transcript = try jsonLine(["type": "custom-title", "sessionId": "s1", "customTitle": "Fixture Claude"])
        transcript.append(try assistant("r1", -10, "claude-haiku", "low", 1))
        transcript.append(try assistant("r1", -9, "claude-haiku", "low", 3))
        transcript.append(try assistant("r2", -1, "claude-opus", "max", 2))
        transcript.append(try assistant("old", -90000, "claude-sonnet", "medium", 5))
        let claudeFile = project.appendingPathComponent("s1.jsonl")
        try transcript.write(to: claudeFile)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: claudeFile.path)

        var db: OpaquePointer?
        check(sqlite3_open(paths.openCodeDB.path, &db) == SQLITE_OK, "create OpenCode fixture")
        let millis = Int64(now.timeIntervalSince1970 * 1000)
        let sql = """
            CREATE TABLE session(id TEXT PRIMARY KEY, title TEXT);
            CREATE TABLE message(id TEXT PRIMARY KEY, session_id TEXT, data TEXT, time_created INTEGER);
            INSERT INTO session VALUES ('s1','Fixture OC');
            INSERT INTO message VALUES ('a','s1','{"role":"assistant","modelID":"glm-flash","tokens":{"input":2,"output":3,"reasoning":4,"cache":{"read":5,"write":6},"total":20}}',\(millis));
            INSERT INTO message VALUES ('u','s1','{"role":"user","tokens":{"output":100}}',\(millis));
            INSERT INTO message VALUES ('old','s1','{"role":"assistant","tokens":{"output":50}}',\(millis - 86401000));
            """
        check(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "seed OpenCode fixture")
        sqlite3_close(db)
        var codex = try line("session_meta", ["id": "s1"])
        codex.append(try line("turn_context", ["model": "gpt-mini", "effort": "xhigh"]))
        codex.append(record)
        codex.append(try line("event_msg", ["type": "token_count", "rate_limits": [
            "primary": ["used_percent": 92.0, "window_minutes": 10080]
        ]]))
        try codex.write(to: f)
        try FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: f.path)
        let all = store.scan(now: now)
        check(all.day.map(\.client) == [.codex, .claude, .openCode], "global ranking and colliding client IDs")
        check(Set(all.day.map(\.id)).count == 3, "distinct SwiftUI identity")
        check(all.day[0].stripes.first?.tone == .max, "Codex turn context drives effort")
        check(all.day[1].name == "Fixture Claude" && all.day[1].usage.total == 43, "Claude title, latest streaming count and cache")
        check(all.day[1].stripes.map(\.tone) == [.light, .max] && all.day[1].stripes.map(\.tokens) == [22, 21], "chronological model changes")
        check(all.day[2].usage.total == 20 && all.day[2].usage.cached == 5, "OpenCode counters include reasoning and cache once")
        check(all.week.map(\.client) == [.codex, .openCode, .claude] && all.week.map(\.usage.total) == [120, 70, 67], "rolling week reranks the same clients")
        check(store.scan(now: now).week.map(\.usage.total) == [120, 70, 67], "rescan is stable")

        let fourDays = now.addingTimeInterval(4 * 86400).timeIntervalSince1970
        let quota = try JSONDecoder().decode(ClaudeQuota.self, from: Data("""
          {"rate_limits":{"seven_day":{"used_percentage":12,"resets_at":\(fourDays),"irrelevant":"discard"}},"transcript_path":"discard"}
          """.utf8))
        try quota.save(to: paths.claudeQuota)
        let cached = try Data(contentsOf: paths.claudeQuota)
        check(!String(decoding: cached, as: UTF8.self).contains("discard"), "status line cache only contains numeric windows")
        let saved = try ClaudeQuota.read(paths.claudeQuota)
        check(saved.first?.client == .claude && saved.first?.remaining == 88, "Claude quota round trip")
        let desktopDir = root.appendingPathComponent("Cache_Data")
        try FileManager.default.createDirectory(at: desktopDir, withIntermediateDirectories: true)
        let keyPrefix = "1/0/https://claude.ai/api/organizations/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/"
        let payload = Data(#"{"five_hour":{"utilization":30,"resets_at":"2027-01-01T12:00:00Z"},"seven_day":{"utilization":8,"resets_at":"2027-01-07T12:00:00.456Z"}}"#.utf8)
        func bytes<T: FixedWidthInteger>(_ value: T) -> Data { withUnsafeBytes(of: value.littleEndian) { Data($0) } }
        func desktopEntry(_ path: String, body: Data, observed: String = "Fri, 20 Nov 2026 09:35:35 GMT") -> Data {
            let key = Data((keyPrefix + path).utf8)
            let footer = bytes(UInt64(0xf4fa6f45970d41d8))
            let meta = Data("status\0date: \(observed)\0".utf8)
            var file = bytes(UInt64(0xfcfb6d1ba7725c30)) + bytes(UInt32(5)) + bytes(UInt32(key.count)) + Data(count: 8)
            file += key + body + footer + Data(count: 16) + meta + Data(count: 32)
            file += footer + bytes(UInt32(3)) + Data(count: 4) + bytes(UInt32(meta.count)) + Data(count: 4)
            return file
        }
        var compressed = Data(count: ZSTD_compressBound(payload.count))
        let size = compressed.withUnsafeMutableBytes { dest in
            payload.withUnsafeBytes { src in ZSTD_compress(dest.baseAddress, dest.count, src.baseAddress, src.count, 1) }
        }
        compressed.count = size
        let cache = ClaudeDesktopQuota()
        let entryFile = desktopDir.appendingPathComponent("1111111111111111_0")
        try desktopEntry("chats", body: payload).write(to: desktopDir.appendingPathComponent("2222222222222222_0"))
        check(cache.read(desktopDir).limits.isEmpty, "only accept the exact Desktop usage URL")
        try desktopEntry("usage", body: compressed).write(to: entryFile)
        let fromDesktop = cache.read(desktopDir).limits
        check(fromDesktop.map(\.remaining) == [70, 92], "read both windows from compressed Chromium response")
        check(fromDesktop.allSatisfy { $0.observed == ISO8601DateFormatter().date(from: "2026-11-20T09:35:35Z") && $0.reset != nil },
              "keep HTTP observation and provider reset times")
        try desktopEntry("usage", body: payload).write(to: entryFile)
        check(cache.read(desktopDir).limits.count == 2, "refresh matching entries in place and accept plain JSON")
        let plan = Data(#"{"limits":[{"kind":"session","percent":8,"resets_at":"2026-11-20T17:40:00Z"},{"kind":"weekly_all","percent":13,"resets_at":"2026-11-24T22:00:00Z"},{"kind":"weekly_scoped","percent":25,"scope":{"model":{"display_name":"Fable"}},"resets_at":"2026-11-24T22:00:00Z"}]}"#.utf8)
        let planFile = desktopDir.appendingPathComponent("4444444444444444_0")
        try desktopEntry("usage?via=plan", body: plan).write(to: planFile)
        let planWindows = cache.read(desktopDir).limits
        check(planWindows.map(\.used) == [8, 13, 25], "Desktop plan popover exposes all three used percentages")
        let planDate = ISO8601DateFormatter().date(from: "2026-11-20T13:00:00Z")!
        check(planWindows.map { $0.amountLabel(planDate) } == ["92% left", "87% left", "75% left"], "Claude uses the same remaining-quota scale as Codex")
        check(first.limits.first?.amountLabel(now) == "8% left", "Codex row agrees with ring")
        check(limit(0).amountLabel(now) == "Expired", "expired quota does not show a percentage")
        check(clients == [.codex, .claude] && store.harnesses.map(\.client) == [.codex, .claude, .openCode], "harness capabilities determine quota tracks and chat sources")
        check(planWindows.last?.modelScope == "Fable", "keep model-specific weekly limit separate")
        check(tracks(planWindows.reversed(), clients: clients, now: planDate)[.claude]?.modelScope == "Fable", "ring uses the tighter model-specific weekly quota")
        check(tracks(planWindows.filter { $0.modelScope != nil }, clients: clients, now: planDate)[.claude]?.remaining == 75, "scoped weekly quota fills the ring when no general window is known")
        let roomy = Limit(id: "claude:10080:Fable", name: "Claude", used: 5, minutes: 10080, reset: planDate.addingTimeInterval(86400), observed: planDate, client: .claude, modelScope: "Fable")
        check(tracks(planWindows.filter { $0.modelScope == nil } + [roomy], clients: clients, now: planDate)[.claude]?.remaining == 87, "ring keeps the all-model weekly quota when it is tighter")
        let spentAll = Limit(id: "claude:10080", name: "Claude", used: 25, minutes: 10080, reset: planDate.addingTimeInterval(86400), observed: planDate, client: .claude)
        check(tracks([planWindows.last!, spentAll], clients: clients, now: planDate)[.claude]?.modelScope == nil, "general window wins a tie")
        var planPaths = paths
        planPaths.desktopCache = desktopDir
        planPaths.claudeQuota = root.appendingPathComponent("no-statusline.json")
        let combined = LocalStore(paths: planPaths).scan(now: now)
        check(combined.accounts[.claude]?.limits.map(\.used) == [8, 13, 25] && combined.accounts[.codex]?.limits.first?.remaining == 8,
              "shared scan keeps account windows separate")
        check(combined.accounts[.openCode] == nil && combined.day.tokens(for: .openCode) == 20, "chat-only harness contributes to usage")
        try FileManager.default.removeItem(at: planFile)
        let grantURL = desktopDir.appendingPathComponent("3333333333333333_0")
        func grants(_ json: String, path: String = "usage?cedar_ember=1&skip_spend=1") throws {
            try desktopEntry(path, body: Data(json.utf8)).write(to: grantURL)
        }
        try grants(#"{"cedar_ember":{"eligible":true,"grants":[{"resets_left":2,"usable_now":true,"label":"Full reset","ends_at":"2027-01-05T12:00:00Z"},{"resets_left":1,"usable_now":false,"label":"Session reset"},{"resets_left":0,"usable_now":false}]}}"#)
        let grantSnapshot = cache.read(desktopDir)
        check(grantSnapshot.limits.count == 2 && grantSnapshot.resets?.availableCount == 2, "join grant snapshot and windows for the same organization")
        check(grantSnapshot.resets?.credits?.last?.status == "held", "held grants are separate from usable resets")
        check(grantSnapshot.resets?.nextExpiry(now: Date(timeIntervalSince1970: 0)) == ISO8601DateFormatter().date(from: "2027-01-05T12:00:00Z"), "Claude reset expiry")
        try grants(#"{"cedar_ember":{"grants":[]}}"#)
        check(cache.read(desktopDir).resets?.availableCount == 0, "explicit empty grants means zero")
        try grants(#"{"cedar_ember":null}"#)
        let unknown = cache.read(desktopDir)
        check(unknown.resets == nil && unknown.resetCheckedAt != nil, "missing grant block is unknown after check")
        // A newer gzip response must replace an old zstd/plain response, including
        // microsecond timestamps as returned by Claude (regression: December 2026).
        let gzip = Data(base64Encoded: "H4sIAAAAAAAAE42PQWrDMBBF7/K3lctYieNIB+gJsitBKNYkmMiykRxCMLp77eDSklVgFvOZmff/TPBt144J+nvCtQ0OGnfmq38Y6z0EBo4NhxG6IoHIicdk7CwhSe6KUha0P0ipieb6pK3aq/rjKZDFKzE1/cDuP1S9A62I6nKFCjwh0BO63rFfGtemwduHCbabB/iyJ8/IOR8FGnY2Gu5OHJfNS7Rh/XV19XyefUuBW1rOTOjv0GO8sQAH95eqLmhTkDpQrSu1pCrlZlvtfl895vwD+hAqpEoBAAA=")!
        let gzipFile = desktopDir.appendingPathComponent("5555555555555555_0")
        try desktopEntry("usage?via=plan", body: gzip, observed: "Tue, 08 Dec 2026 21:37:28 GMT").write(to: gzipFile)
        let latestDesktop = cache.read(desktopDir)
        let beforeReset = ISO8601DateFormatter().date(from: "2026-12-08T21:40:00Z")!
        let afterReset = ISO8601DateFormatter().date(from: "2026-12-08T22:01:00Z")!
        check(latestDesktop.limits.map(\.remaining) == [50, 10], "new gzip snapshot wins over older cache entries")
        check(latestDesktop.limits.allSatisfy { $0.reset != nil && !$0.expired(beforeReset) && $0.expired(afterReset) }, "microsecond UTC offsets retain the reset boundary")
        check(tracks(latestDesktop.limits, clients: clients, now: beforeReset)[.claude]?.remaining == 10, "ring uses the latest scoped quota")
        check(latestDesktop.limits.allSatisfy { $0.amountLabel(afterReset) == "Expired" }, "expired snapshots never display old remaining percentages")
        check(latestDesktop.resets?.availableCount == 1 && latestDesktop.resets?.nextExpiry(now: beforeReset) != nil, "gzip grants retain their microsecond expiry")
        try FileManager.default.removeItem(at: gzipFile)
        let featureFile = desktopDir.appendingPathComponent("6666666666666666_0")
        try desktopEntry("usage?starry_waterfall=code_usage_band&skip_spend=1&future_flag=1", body: plan).write(to: featureFile)
        check(cache.read(desktopDir).limits.count == 3, "new usage query flags and keys longer than 128 bytes are accepted")
        try FileManager.default.removeItem(at: featureFile)
        try desktopEntry("usage/other?via=plan", body: plan).write(to: desktopDir.appendingPathComponent("7777777777777777_0"))
        check(cache.read(desktopDir).limits.count == 2, "usage path suffixes remain excluded")
        try desktopEntry("usage", body: Data(#"{"limits":[{"kind":"weekly_all","percent":1,"resets_at":"invalid"}]}"#.utf8)).write(to: gzipFile)
        check(cache.read(desktopDir).limits.map(\.used) == [30, 8], "invalid reset timestamp cannot create an indefinitely valid quota")
        try desktopEntry("usage", body: Data(gzip.dropLast(4))).write(to: gzipFile)
        check(cache.read(desktopDir).limits.map(\.used) == [30, 8], "truncated gzip is rejected")
        try FileManager.default.removeItem(at: gzipFile)
        try Data(repeating: 0xff, count: 64).write(to: entryFile)
        check(cache.read(desktopDir).limits.isEmpty, "corrupt cache entries never imply remaining quota")
        let openCode = Limit(id: "old-oc", name: "OpenCode", used: 10, minutes: 300, reset: now.addingTimeInterval(5000), observed: now, client: .openCode)
        let rings = tracks([weekly, openCode] + saved, clients: clients, now: now)
        check(rings[.openCode] == nil, "OpenCode never adds a quota track")
        check(Client.countdownPreference("OpenCode", clients: clients).isEmpty && Client.countdownPreference("Claude", clients: clients) == "Claude", "obsolete center pin returns to automatic")
        check(all.day.tokens(for: .openCode) == 20 && all.week.tokens(for: .openCode) == 70, "OpenCode subtotal follows selected period")
        check(Client.allCases.map { all.day.tokens(for: $0) }.reduce(0, +) == all.day.reduce(0) { $0 + $1.usage.total }, "client subtotals match all chat tokens")
        check([SessionUsage]().tokens(for: .openCode) == 0, "empty periods have no client subtotal")
        check(centerLimit(rings, clients: clients, pinned: "", now: now)?.client == .codex, "nearest weekly wins over short")
        check(centerLimit(rings, clients: clients, pinned: "Claude", now: now)?.client == .claude, "pin overrides automatic")
        check(centerLimit(tracks([Limit(id: "codex:short", name: "Codex", used: 10, minutes: 300, reset: now.addingTimeInterval(5000), observed: now)], clients: clients, now: now), clients: clients, pinned: "", now: now)?.minutes == 300, "short fallback")
        check(centerLimit([.codex: limit(-1)], clients: clients, pinned: "Codex", now: now) == nil, "expired pin stays unknown")
        check(centerLimit(rings, clients: clients, pinned: "", now: now.addingTimeInterval(5 * 86400)) == nil, "absent or expired resets do not win")
        print("PASS: \(count) checks")
    }
}
