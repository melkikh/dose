import Foundation
import SQLite3

struct HarnessSample {
    var events = [UsageEvent]()
    var titles = [String: String]()
    var account = AccountUsage()
    var files = 0
    var errors = 0
}

// A local refresh runs the same disk-only scan as the timer. Only an explicit
// account refresh invokes the signed-in client.
enum QuotaRefresh {
    case local
    case account(() throws -> AccountUsage)

    var help: String {
        switch self {
        case .local: return "Read the latest locally saved quota data."
        case .account: return "Check account limits and reset credits through the signed-in client."
        }
    }
    var uncheckedLabel: String {
        switch self {
        case .local: return "No local data"
        case .account: return "Not checked"
        }
    }
}

protocol UsageHarness {
    var client: Client { get }
    var quotaRefresh: QuotaRefresh? { get }
    var statusLine: (argument: String, help: String)? { get }
    func chatURL(_ session: String) -> URL?
    func scan(since cutoff: Date, now: Date) -> HarnessSample
}

extension UsageHarness {
    var quotaRefresh: QuotaRefresh? { nil }
    var statusLine: (argument: String, help: String)? { nil }
    func chatURL(_ session: String) -> URL? { nil }
}

// Each harness owns its incremental journal cache. LocalStore serializes scans.
private final class JournalFiles {
    private var journals = [String: Journal]()
    private var signatures = [String: String]()
    private var inodes = [String: String]()

    func read(roots: [URL], since cutoff: Date, keepNewest: Bool = false, errors: inout Int,
              parse: (Journal, Data, Date) -> Void) -> [Journal] {
        let fm = FileManager.default
        var files = [(URL, Date, Int, String)]()
        var enumerationErrors = 0
        for root in roots {
            guard fm.fileExists(atPath: root.path) else { continue }
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .fileResourceIdentifierKey], options: [.skipsHiddenFiles], errorHandler: { _, _ in enumerationErrors += 1; return true }) else { errors += 1; continue }
            for case let url as URL in enumerator where url.pathExtension == "jsonl" {
                guard let v = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .fileResourceIdentifierKey]), v.isRegularFile == true else { continue }
                files.append((url, v.contentModificationDate ?? .distantPast, v.fileSize ?? 0, String(describing: v.fileResourceIdentifier)))
            }
        }
        let newest = keepNewest ? files.max { $0.1 < $1.1 }?.0.path : nil
        let eligible = files.filter { $0.1 >= cutoff || $0.0.path == newest }
        let eligiblePaths = Set(eligible.map { $0.0.path })
        journals = journals.filter { eligiblePaths.contains($0.key) }
        for (url, modified, size, inode) in eligible {
            let path = url.path
            let signature = "\(modified.timeIntervalSince1970):\(size):\(inode)"
            if let old = signatures[path], old != signature, let j = journals[path], (UInt64(size) <= j.offset || inodes[path] != inode) { journals.removeValue(forKey: path) }
            if signatures[path] != signature || journals[path] == nil {
                let journal = journals[path] ?? Journal(id: url.deletingPathExtension().lastPathComponent)
                do { try journal.read(url, cutoff: cutoff) { parse(journal, $0, $1) }; journals[path] = journal; signatures[path] = signature; inodes[path] = inode }
                catch { errors += 1 }
            }
        }
        errors += enumerationErrors + journals.values.reduce(0) { $0 + $1.malformed }
        return Array(journals.values)
    }
}

final class CodexHarness: UsageHarness {
    let client = Client.codex
    let quotaRefresh: QuotaRefresh? = .account(CodexRefresh.read)
    let home: URL
    private let journalFiles = JournalFiles()
    init(home: URL) { self.home = home }

    func chatURL(_ session: String) -> URL? { URL(string: "codex://threads/\(session)") }

    func scan(since cutoff: Date, now: Date) -> HarnessSample {
        var sample = HarnessSample()
        let roots = ["sessions", "archived_sessions"].map { home.appendingPathComponent($0) }
        let journals = journalFiles.read(roots: roots, since: cutoff, keepNewest: true, errors: &sample.errors) {
            $0.consumeCodex($1, cutoff: $2)
        }
        var limits = [String: Limit]()
        var seen = Set<String>()
        for journal in journals {
            for limit in journal.limits.values where limits[limit.id].map({ $0.observed < limit.observed }) ?? true {
                limits[limit.id] = limit
            }
            for event in journal.hasModern ? journal.modern : journal.legacy where event.date >= cutoff && seen.insert(event.key).inserted {
                sample.events.append(event)
            }
        }
        sample.titles = chatTitles()
        sample.files = journals.count
        sample.account.limits = Array(limits.values)
        return sample
    }

    private func chatTitles() -> [String: String] {
        var names = [String: String]()
        if let data = try? Data(contentsOf: home.appendingPathComponent("session_index.jsonl")) {
            for line in data.split(separator: 10) {
                if let x = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any], let id = x["id"] as? String, let name = x["thread_name"] as? String { names[id] = name }
            }
        }
        // SQLite is opened read-only and only the chat id/title columns are selected.
        if let entries = try? FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: nil) {
            let databases = entries.filter { $0.lastPathComponent.hasPrefix("state_") && $0.pathExtension == "sqlite" }
                .sorted { $0.lastPathComponent.compare($1.lastPathComponent, options: .numeric) == .orderedDescending }
            if let dbURL = databases.first {
                var db: OpaquePointer?
                if sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK {
                    sqlite3_busy_timeout(db, 100)
                    var statement: OpaquePointer?
                    let queries = ["SELECT id, COALESCE(NULLIF(name, ''), title) FROM threads", "SELECT id, title FROM threads"]
                    for query in queries {
                        if sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK { break }
                        sqlite3_finalize(statement); statement = nil
                    }
                    if let statement {
                        while sqlite3_step(statement) == SQLITE_ROW {
                            if let id = sqlite3_column_text(statement, 0), let title = sqlite3_column_text(statement, 1) {
                                let value = String(cString: title)
                                if !value.isEmpty { names[String(cString: id)] = String(value.prefix(200)) }
                            }
                        }
                        sqlite3_finalize(statement)
                    }
                }
                if let db { sqlite3_close(db) }
            }
        }
        return names
    }
}

final class ClaudeHarness: UsageHarness {
    let client = Client.claude
    let quotaRefresh: QuotaRefresh? = .local
    let statusLine: (argument: String, help: String)? = ("--claude-statusline",
        "Claude Desktop saves quota from its Usage page. Claude Code can also supply a snapshot through its status line.")
    private let paths: LocalPaths
    private let journalFiles = JournalFiles()
    private let desktopQuota = ClaudeDesktopQuota()
    init(paths: LocalPaths) { self.paths = paths }

    func scan(since cutoff: Date, now: Date) -> HarnessSample {
        var sample = HarnessSample()
        let journals = journalFiles.read(roots: [paths.claude.appendingPathComponent("projects")], since: cutoff, errors: &sample.errors) {
            $0.consumeClaude($1, cutoff: $2)
        }
        var latest = [String: UsageEvent]()
        for journal in journals {
            sample.titles.merge(journal.titles) { first, _ in first }
            for event in journal.modern where event.date >= cutoff && event.date <= now {
                // Streaming updates can repeat an answer with larger counters.
                if let old = latest[event.key], old.date > event.date ||
                    (old.date == event.date && old.usage.total >= event.usage.total) { continue }
                latest[event.key] = event
            }
        }
        sample.files = journals.count
        sample.events = Array(latest.values)
        do { sample.account.limits = try ClaudeQuota.read(paths.claudeQuota) }
        catch { sample.errors += 1 }
        if let cache = paths.desktopCache {
            let desktop = desktopQuota.read(cache)
            sample.account.resetCredits = desktop.resets
            sample.account.checkedAt = desktop.resetCheckedAt
            if let observed = desktop.limits.first?.observed, observed >= (sample.account.limits.first?.observed ?? .distantPast) {
                sample.account.limits = desktop.limits
            }
        }
        return sample
    }
}

struct OpenCodeHarness: UsageHarness {
    let client = Client.openCode
    let database: URL
    func scan(since cutoff: Date, now: Date) -> HarnessSample {
        do {
            let usage = try OpenCodeUsage.read(database, since: cutoff)
            return HarnessSample(events: usage.events, titles: usage.names)
        } catch { return HarnessSample(errors: 1) }
    }
}
