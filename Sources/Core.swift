import Foundation
import Darwin

struct Limit: Identifiable {
    let id: String
    let name: String
    let used: Double
    let minutes: Double
    let reset: Date?
    let observed: Date
    var client: Client = .codex
    var modelScope: String? = nil
    var primaryGroup = true
    var remaining: Double { max(0, min(100, 100 - used)) }
    func amountLabel(_ now: Date) -> String {
        expired(now) ? "Expired" : "\(Int(remaining))% left"
    }
    func expired(_ now: Date) -> Bool { reset.map { $0 <= now } ?? false }
    func stale(_ now: Date) -> Bool { now.timeIntervalSince(observed) > 3600 || expired(now) }
    func countdown(_ now: Date) -> String {
        guard let reset else { return "?" }
        let seconds = reset.timeIntervalSince(now)
        if seconds <= 0 { return "?" }
        if seconds >= 86400 { return "\(Int(seconds / 86400))d" }
        if seconds >= 3600 { return "\(Int(seconds / 3600))h" }
        return "<1h"
    }
}

func parseLimits(_ object: [String: Any], at date: Date) -> [Limit] {
    let id = object["limit_id"] as? String ?? object["limitId"] as? String ?? "codex"
    let name = object["limit_name"] as? String ?? object["limitName"] as? String ?? id
    return ["primary", "secondary"].compactMap { slot in
        guard let w = object[slot] as? [String: Any],
              let used = (w["used_percent"] ?? w["usedPercent"]) as? Double,
              used.isFinite else { return nil }
        let minutes = (w["window_minutes"] ?? w["windowDurationMins"]) as? Double ?? 0
        let timestamp = (w["resets_at"] ?? w["resetsAt"]) as? Double
        return Limit(id: id + ":" + slot, name: name, used: used, minutes: minutes,
                     reset: timestamp.map(Date.init(timeIntervalSince1970:)), observed: date, primaryGroup: id == "codex" || id.hasPrefix("codex:"))
    }
}

struct ResetCredit {
    let title: String
    let status: String
    let expiresAt: Date?
    var quantity: Int = 1
}

struct ResetCredits {
    let availableCount: Int?
    let credits: [ResetCredit]?
    let observed: Date
    func nextExpiry(now: Date) -> Date? {
        guard let count = availableCount, count > 0 else { return nil }
        return credits?.filter { $0.status == "available" }
            .compactMap(\.expiresAt).filter { $0 > now }.min()
    }
    func isStale(now: Date) -> Bool {
        now.timeIntervalSince(observed) > 3600 ||
        (credits?.contains { $0.status == "available" && $0.expiresAt.map { $0 <= now } == true } ?? false)
    }
}

func parseResetCredits(_ value: Any?, at observed: Date) -> ResetCredits? {
    guard let value = value as? [String: Any] else { return nil }
    let count = value["availableCount"] as? Int
    let rows = value["credits"] as? [[String: Any]]
    return ResetCredits(
        availableCount: count.flatMap { $0 >= 0 ? $0 : nil },
        credits: rows.map { rows in rows.map { row in
            ResetCredit(title: row["title"] as? String ?? "Usage limit reset",
                        status: row["status"] as? String ?? "unknown",
                        expiresAt: (row["expiresAt"] as? Double).flatMap { $0.isFinite ? Date(timeIntervalSince1970: $0) : nil })
        } }, observed: observed)
}

struct AccountUsage {
    var limits: [Limit] = []
    var resetCredits: ResetCredits?
    var checkedAt: Date?
}

struct Usage {
    var input: Int64 = 0
    var cached: Int64 = 0
    var output: Int64 = 0
    var total: Int64 { input + output }
    init(_ dict: [String: Any] = [:]) {
        input = max(0, (dict["input_tokens"] as? NSNumber)?.int64Value ?? 0)
        cached = min(input, max(0, (dict["cached_input_tokens"] as? NSNumber)?.int64Value ?? 0))
        output = max(0, (dict["output_tokens"] as? NSNumber)?.int64Value ?? 0)
    }
    static func + (a: Usage, b: Usage) -> Usage {
        var r = Usage(); r.input = a.input + b.input; r.cached = a.cached + b.cached; r.output = a.output + b.output; return r
    }
    func delta(from old: Usage) -> Usage {
        // A counter decrease starts a new cumulative segment.
        if input < old.input || output < old.output { return self }
        var r = Usage(); r.input = input - old.input; r.cached = max(0, cached - old.cached); r.output = output - old.output; return r
    }
}
struct UsageEvent {
    let key: String
    let session: String
    let date: Date
    let usage: Usage
    var client: Client = .codex
    var tone: Intensity = .unknown
}
struct SessionUsage: Identifiable {
    var id: String { client.rawValue + ":" + session }
    let client: Client
    let session: String
    var stripes: [Stripe]
    let name: String
    let usage: Usage
}
extension Array where Element == SessionUsage {
    func tokens(for client: Client) -> Int64 {
        reduce(0) { $0 + ($1.client == client ? $1.usage.total : 0) }
    }
}
struct Snapshot {
    var accounts = [Client: AccountUsage]()
    var limits: [Limit] { accounts.values.flatMap(\.limits).sorted { $0.id < $1.id } }
    var day: [SessionUsage] = []
    var week: [SessionUsage] = []
    var fileCount = 0
    var errors = 0
    var scannedAt = Date()
}

final class Journal {
    var offset: UInt64 = 0
    var pending = Data()
    var session: String
    var titles = [String: String]()
    var model: String?
    var effort: String?
    var modern = [UsageEvent]()
    var legacy = [UsageEvent]()
    var hasModern = false
    var previous = Usage()
    var limits = [String: Limit]()
    var malformed = 0
    private let fractional = ISO8601DateFormatter()
    private let plain = ISO8601DateFormatter()
    init(id: String) {
        session = id
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    }
    func date(_ value: Any?) -> Date? {
        guard let s = value as? String else { return nil }
        return fractional.date(from: s) ?? plain.date(from: s)
    }
    private static let needles = ["\"token_count\"", "\"token_usage_record\"", "\"session_meta\"", "\"turn_context\""].map { Data($0.utf8) }
    func consumeCodex(_ line: Data, cutoff: Date) {
        // Skip transcript bodies before JSON parsing; retain numeric telemetry only.
        guard Self.needles.contains(where: { candidate in line.withUnsafeBytes { bytes in candidate.withUnsafeBytes { needle in
            guard let base = bytes.baseAddress, let target = needle.baseAddress else { return false }
            return memmem(base, bytes.count, target, needle.count) != nil
        } } }) else { return }
        guard let x = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { malformed += 1; return }
        guard let p = x["payload"] as? [String: Any] else { return }
        let kind = x["type"] as? String
        if kind == "session_meta" { session = p["id"] as? String ?? session; return }
        if kind == "turn_context" {
            model = p["model"] as? String
            effort = p["effort"] as? String ?? p["reasoning_effort"] as? String
            return
        }
        let tone = Intensity(model: p["model"] as? String ?? model, effort: p["reasoning_effort"] as? String ?? effort)
        guard let at = date(x["timestamp"]) else { return }
        if kind == "token_usage_record" {
            hasModern = true
            guard at >= cutoff, let u = p["usage"] as? [String: Any] else { return }
            let response = p["response_id"] as? String
            let key = response ?? "\(session):\(x["ordinal"] ?? 0):\(x["timestamp"] ?? "")"
            modern.append(UsageEvent(key: key, session: p["session_id"] as? String ?? session, date: at, usage: Usage(u), tone: tone))
        } else if kind == "event_msg", p["type"] as? String == "token_count" {
            if let rate = p["rate_limits"] as? [String: Any] {
                for limit in parseLimits(rate, at: at) where limits[limit.id].map({ $0.observed <= at }) ?? true { limits[limit.id] = limit }
            }
            guard let info = p["info"] as? [String: Any], let total = info["total_token_usage"] as? [String: Any] else { return }
            let cumulative = Usage(total)
            let delta = cumulative.delta(from: previous)
            previous = cumulative
            if at >= cutoff && delta.total > 0 {
                legacy.append(UsageEvent(key: "\(session):\(x["timestamp"] ?? ""):\(cumulative.total)", session: session, date: at, usage: delta, tone: tone))
            }
        }
    }
    private struct ClaudeRow: Decodable {
        struct Message: Decodable {
            struct Counts: Decodable {
                let input_tokens, output_tokens, cache_creation_input_tokens, cache_read_input_tokens: Int64?
            }
            let id, model: String?
            let usage: Counts?
        }
        let type: String
        let timestamp, sessionId, customTitle, aiTitle, requestId, uuid, effort: String?
        let message: Message?
    }
    private let decoder = JSONDecoder()
    func consumeClaude(_ line: Data, cutoff: Date) {
        // Decode only metadata. The message content and tool inputs have no representation here.
        guard let row = try? decoder.decode(ClaudeRow.self, from: line) else { malformed += 1; return }
        let chat = row.sessionId ?? session
        if row.type == "custom-title", let title = row.customTitle { titles[chat] = title }
        if row.type == "ai-title", titles[chat] == nil { titles[chat] = row.aiTitle }
        guard row.type == "assistant", let at = date(row.timestamp), at >= cutoff,
              let msg = row.message, let u = msg.usage, let key = msg.id ?? row.requestId ?? row.uuid else { return }
        var usage = Usage()
        usage.cached = max(0, u.cache_read_input_tokens ?? 0)
        usage.input = max(0, u.input_tokens ?? 0) + max(0, u.cache_creation_input_tokens ?? 0) + usage.cached
        usage.output = max(0, u.output_tokens ?? 0)
        guard usage.total > 0 else { return }
        modern.append(UsageEvent(key: key, session: chat, date: at, usage: usage, client: .claude,
                                 tone: Intensity(model: msg.model, effort: row.effort)))
        hasModern = true
    }
    func read(_ url: URL, cutoff: Date, consume: (Data, Date) -> Void) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        while let chunk = try handle.read(upToCount: 256 * 1024), !chunk.isEmpty {
            offset += UInt64(chunk.count)
            let previouslyBuffered = pending.count
            pending.append(chunk)
            var start = pending.startIndex
            let ends: [Int] = pending.withUnsafeBytes { bytes in
                guard let base = bytes.baseAddress else { return [] }
                var offset = previouslyBuffered
                var positions = [Int]()
                while offset < bytes.count, let newline = memchr(base.advanced(by: offset), 10, bytes.count - offset) {
                    let index = base.distance(to: newline)
                    positions.append(pending.startIndex + index)
                    offset = index + 1
                }
                return positions
            }
            for end in ends {
                consume(pending[start..<end], cutoff)
                start = end + 1
            }
            if start > pending.startIndex { pending = Data(pending[start...]) }
            // An incomplete oversized transcript line is not telemetry.
            if pending.count > 32 * 1024 * 1024 { throw NSError(domain: "Dose", code: 1) }
        }
        modern.removeAll { $0.date < cutoff }; legacy.removeAll { $0.date < cutoff }
    }
}

final class LocalStore: @unchecked Sendable {
    private let scanLock = NSLock()
    let harnesses: [any UsageHarness]
    init(paths: LocalPaths = .standard) {
        harnesses = [CodexHarness(home: paths.codex), ClaudeHarness(paths: paths), OpenCodeHarness(database: paths.openCodeDB)]
    }
    var quotaClients: [Client] { harnesses.filter { $0.quotaRefresh != nil }.map(\.client) }

    func scan(now: Date = Date()) -> Snapshot {
        scanLock.lock(); defer { scanLock.unlock() }
        let cutoff = now.addingTimeInterval(-7 * 86400)
        var result = Snapshot()
        var events = [UsageEvent]()
        var titles = [Client: [String: String]]()
        for harness in harnesses {
            let sample = harness.scan(since: cutoff, now: now)
            if harness.quotaRefresh != nil { result.accounts[harness.client] = sample.account }
            titles[harness.client] = sample.titles
            events.append(contentsOf: sample.events)
            result.errors += sample.errors
            result.fileCount += sample.files
        }
        let chats = Dictionary(grouping: events.filter { $0.date <= now }) { $0.client.rawValue + ":" + $0.session }
        func ranked(since: Date) -> [SessionUsage] {
            chats.values.compactMap { chat -> SessionUsage? in
                let records = chat.filter { $0.date >= since && $0.usage.total > 0 }.sorted {
                    $0.date == $1.date ? $0.key < $1.key : $0.date < $1.date
                }
                guard let first = records.first else { return nil }
                var usage = Usage(), stripes = [Stripe]()
                for record in records {
                    usage = usage + record.usage
                    if stripes.last?.tone == record.tone {
                        stripes[stripes.count - 1].tokens += record.usage.total
                    } else { stripes.append(Stripe(tone: record.tone, tokens: record.usage.total)) }
                }
                return SessionUsage(client: first.client, session: first.session, stripes: stripes,
                                    name: titles[first.client]?[first.session] ?? "Chat \(first.session.prefix(8))", usage: usage)
            }.sorted { $0.usage.total == $1.usage.total ? $0.id < $1.id : $0.usage.total > $1.usage.total }
        }
        result.day = ranked(since: now.addingTimeInterval(-86400)); result.week = ranked(since: cutoff)
        result.scannedAt = now
        return result
    }
}

func preferredLimit(_ limits: [Limit]) -> Limit? {
    let primary = limits.filter(\.primaryGroup)
    return (primary.isEmpty ? limits : primary).max { $0.minutes < $1.minutes }
}
func compactNumber(_ number: Int64) -> String {
    if number >= 1_000_000 { return String(format: "%.1fM", Double(number) / 1_000_000) }
    if number >= 1_000 { return String(format: "%.0fK", Double(number) / 1_000) }
    return String(number)
}

// Snapshot timestamps may be a little ahead of this machine's clock. Always
// describe the age of the snapshot, never a countdown to a future update.
func freshnessLabel(observed: Date, now: Date) -> String {
    let seconds = max(0, now.timeIntervalSince(observed))
    if seconds < 60 { return "Updated just now" }
    if seconds < 3600 { return "Updated \(Int(seconds / 60))m ago" }
    if seconds < 86400 { return "Updated \(Int(seconds / 3600))h ago" }
    return "Updated \(Int(seconds / 86400))d ago"
}
