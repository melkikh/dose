import Foundation
import SQLite3

enum Client: String, CaseIterable, Identifiable {
    case codex = "Codex", claude = "Claude", openCode = "OpenCode"
    static func countdownPreference(_ rawValue: String?, clients: [Client]) -> String {
        clients.first { $0.rawValue == rawValue }?.rawValue ?? ""
    }
    var id: Self { self }
    var badge: String {
        switch self { case .codex: return "CX"; case .claude: return "CL"; case .openCode: return "OC" }
    }
}

enum Intensity: String {
    case light, standard, strong, max, unknown

    init(model: String?, effort: String?) {
        let model = model?.lowercased() ?? ""
        switch effort?.lowercased() {
        case "max", "ultra", "xhigh": self = .max
        case "high": self = .strong
        default:
            if ["opus", "-pro"].contains(where: model.contains) { self = .strong }
            else if ["haiku", "mini", "nano", "flash", "lite"].contains(where: model.contains) || effort == "low" { self = .light }
            else if ["sonnet", "gpt-", "glm-"].contains(where: model.contains) || effort == "medium" { self = .standard }
            else { self = .unknown }
        }
    }
}

struct Stripe {
    let tone: Intensity
    var tokens: Int64
}

// Each track shows the window that runs out first: the client's general window, or a
// model-specific limit of the same length when less of it remains. Prefer unexpired windows.
func tracks(_ limits: [Limit], clients: [Client], now: Date) -> [Client: Limit] {
    var result = [Client: Limit]()
    for client in clients {
        var candidates = limits.filter { $0.client == client }
        let current = candidates.filter { !$0.expired(now) }
        if !current.isEmpty { candidates = current }
        let general = preferredLimit(candidates.filter { $0.modelScope == nil })
        let window = general?.minutes ?? 10080
        let scoped = candidates.filter { $0.modelScope != nil && $0.minutes == window }
        // The general window comes first, so it wins a tie.
        result[client] = ([general].compactMap { $0 } + scoped).min { $0.remaining < $1.remaining }
    }
    return result
}

func centerLimit(_ tracks: [Client: Limit], clients: [Client], pinned: String, now: Date) -> Limit? {
    if let client = Client(rawValue: pinned) {
        guard let value = tracks[client], !value.expired(now), value.reset != nil else { return nil }
        return value
    }
    let current = clients.compactMap { tracks[$0] }.filter { ($0.reset ?? .distantPast) > now }
    let weekly = current.filter { $0.minutes == 10080 }
    return (weekly.isEmpty ? current : weekly).min { $0.reset! < $1.reset! }
}

struct LocalPaths {
    var codex: URL
    var claude: URL
    var openCodeDB: URL
    var claudeQuota: URL
    var desktopCache: URL?
    static var standard: Self {
        let user = FileManager.default.homeDirectoryForCurrentUser
        let env = ProcessInfo.processInfo.environment
        func directory(_ key: String, _ fallback: String) -> URL {
            if let value = env[key], !value.isEmpty { return URL(fileURLWithPath: value, isDirectory: true) }
            return user.appendingPathComponent(fallback)
        }
        let data = directory("XDG_DATA_HOME", ".local/share").appendingPathComponent("opencode")
        let dbPath = env["OPENCODE_DB"] ?? "opencode.db"
        return Self(codex: directory("CODEX_HOME", ".codex"), claude: directory("CLAUDE_CONFIG_DIR", ".claude"),
                    openCodeDB: URL(fileURLWithPath: dbPath, relativeTo: data.appendingPathComponent("", isDirectory: true)).standardizedFileURL,
                    claudeQuota: user.appendingPathComponent("Library/Caches/local.melkikh.dose/claude.json"),
                    desktopCache: user.appendingPathComponent("Library/Application Support/Claude/Cache/Cache_Data"))
    }
}

struct ClaudeQuota: Codable {
    struct Window: Codable {
        let used_percentage: Double
        let resets_at: Double?
    }
    struct Windows: Codable {
        let five_hour: Window?
        let seven_day: Window?
    }
    let rate_limits: Windows?

    func limits(observed: Date) -> [Limit] {
        [(300, rate_limits?.five_hour), (10080, rate_limits?.seven_day)].compactMap { minutes, window in
            guard let window, (0...100).contains(window.used_percentage) else { return nil }
            return Limit(id: "claude:\(minutes)", name: "Claude", used: window.used_percentage,
                         minutes: Double(minutes), reset: window.resets_at.map(Date.init(timeIntervalSince1970:)), observed: observed, client: .claude)
        }
    }

    // Re-encoding the typed payload excludes transcript paths, titles and all other stdin fields.
    func save(to file: URL) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        // Sessions without subscription telemetry must not erase another session's observation.
        guard !limits(observed: Date()).isEmpty else { return }
        try JSONEncoder().encode(self).write(to: file, options: .atomic)
    }

    static func read(_ file: URL) throws -> [Limit] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        let attrs = try FileManager.default.attributesOfItem(atPath: file.path)
        guard let date = attrs[.modificationDate] as? Date else { return [] }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: file)).limits(observed: date)
    }
}

struct OpenCodeUsage {
    let events: [UsageEvent]
    let names: [String: String]
    static func read(_ url: URL, since: Date) throws -> Self {
        let empty = Self(events: [], names: [:])
        guard FileManager.default.fileExists(atPath: url.path) else { return empty }
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        func failure() -> NSError { NSError(domain: "OpenCode database", code: Int(sqlite3_errcode(db))) }
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { throw failure() }
        sqlite3_busy_timeout(db, 150)
        let sql = """
            SELECT m.id, m.session_id, s.title, m.time_created,
                   json_extract(m.data,'$.modelID'), json_extract(m.data,'$.variant'),
                   json_extract(m.data,'$.tokens.input'), json_extract(m.data,'$.tokens.output'),
                   json_extract(m.data,'$.tokens.reasoning'), json_extract(m.data,'$.tokens.cache.read'),
                   json_extract(m.data,'$.tokens.cache.write')
              FROM message m JOIN session s ON s.id = m.session_id
             WHERE m.time_created >= ? AND json_extract(m.data,'$.role') = 'assistant'
            """
        var statement: OpaquePointer?
        defer { sqlite3_finalize(statement) }
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { throw failure() }
        sqlite3_bind_int64(statement, 1, Int64(since.timeIntervalSince1970 * 1000))
        func string(_ column: Int32) -> String? { sqlite3_column_text(statement, column).map { String(cString: $0) } }
        func count(_ column: Int32) -> Int64 { max(0, sqlite3_column_int64(statement, column)) }
        var events = [UsageEvent](), names = [String: String]()
        var step = sqlite3_step(statement)
        while step == SQLITE_ROW {
            if let id = string(0), let session = string(1) {
                var usage = Usage()
                usage.cached = count(9)
                usage.input = count(6) + usage.cached + count(10)
                usage.output = count(7) + count(8)
                if usage.total > 0 {
                    events.append(UsageEvent(key: id, session: session, date: Date(timeIntervalSince1970: Double(count(3)) / 1000),
                                             usage: usage, client: .openCode, tone: Intensity(model: string(4), effort: string(5))))
                    names[session] = string(2)
                }
            }
            step = sqlite3_step(statement)
        }
        guard step == SQLITE_DONE else { throw failure() }
        return Self(events: events, names: names)
    }
}
