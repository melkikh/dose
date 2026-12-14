import Darwin
import Foundation
import zlib

// Chromium Simple Cache v5, stream 1 (response body) and stream 0 (HTTP metadata).
// Cache file names are derived from immutable keys. Inspect each new key once,
// then reopen only the usage entries. No cookie store or session token is needed.
final class ClaudeDesktopQuota {
    private var otherEntries = Set<String>()
    private let headerMagic: UInt64 = 0xfcfb6d1ba7725c30
    private let eofMagic: UInt64 = 0xf4fa6f45970d41d8
    private let maxEntry = 256 * 1024
    private let iso = ISO8601DateFormatter()
    private let fractional = ISO8601DateFormatter()
    private let httpDate = DateFormatter()
    init() {
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        httpDate.locale = Locale(identifier: "en_US_POSIX")
        httpDate.timeZone = TimeZone(secondsFromGMT: 0)
        httpDate.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
    }

    struct UsageSnapshot {
        var limits = [Limit]()
        var resets: ResetCredits?
        var resetCheckedAt: Date?
    }

    func read(_ directory: URL) -> UsageSnapshot {
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            otherEntries.removeAll()
            return UsageSnapshot()
        }
        let entries = Set(names.filter { $0.count == 18 && $0.hasSuffix("_0") })
        otherEntries.formIntersection(entries)
        var accounts = [String: UsageSnapshot]()
        for name in entries.subtracting(otherEntries).sorted() {
            let url = directory.appendingPathComponent(name)
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
            guard fd >= 0 else { continue }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? file.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  let header = try? file.read(upToCount: 24), header.count == 24 else { continue }
            let keyLength = Int(header.integer(UInt32.self, at: 12))
            guard header.integer(UInt64.self, at: 0) == headerMagic, header.integer(UInt32.self, at: 8) == 5,
                  (78...2048).contains(keyLength) else { otherEntries.insert(name); continue }
            guard let key = try? file.read(upToCount: keyLength), key.count == keyLength else { continue }
            // Query flags change independently of the account usage endpoint.
            let pattern = #"^(?:[0-9]+/[0-9]+/)?https://claude\.ai/api/organizations/[a-fA-F0-9]{8}(?:-[a-fA-F0-9]{4}){3}-[a-fA-F0-9]{12}/usage(?:\?[^\r\n#]*)?$"#
            guard let address = String(data: key, encoding: .utf8),
                  address.range(of: pattern, options: .regularExpression) != nil else { otherEntries.insert(name); continue }
            guard info.st_size <= maxEntry, let streams = try? file.read(upToCount: maxEntry),
                  let (body, observed) = response(streams, fileDate: Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec))) else { continue }
            // The plain usage response often omits grants. Match the separate
            // grant snapshot to the same organization, with its own observation time.
            guard let org = address.components(separatedBy: "/organizations/").last?.prefix(36) else { continue }
            let account = String(org).lowercased()
            var state = accounts[account] ?? UsageSnapshot()
            let windows = limits(body, observed: observed)
            let previous = state.limits.first?.observed ?? .distantPast
            if !windows.isEmpty && (observed > previous || (observed == previous && windows.count >= state.limits.count)) {
                state.limits = windows
            }
            let grants = resetCredits(body, observed: observed)
            if (address.contains("cedar_ember=1") || grants != nil) && observed >= (state.resetCheckedAt ?? .distantPast) {
                state.resetCheckedAt = observed
                state.resets = grants
            }
            accounts[account] = state
        }
        return accounts.values.max { ($0.limits.first?.observed ?? .distantPast) < ($1.limits.first?.observed ?? .distantPast) } ?? UsageSnapshot()
    }

    private func resetCredits(_ body: Data, observed: Date) -> ResetCredits? {
        struct Grant: Decodable {
            let label: String?
            let resets_left: Int
            let usable_now: Bool
            let ends_at: String?
        }
        struct Program: Decodable { let eligible: Bool?; let grants: [Grant]? }
        struct Payload: Decodable { let cedar_ember: Program? }
        guard let program = (try? JSONDecoder().decode(Payload.self, from: body))?.cedar_ember,
              let grants = program.grants, grants.allSatisfy({ $0.resets_left >= 0 }) else { return nil }
        var available = 0
        var credits = [ResetCredit]()
        for grant in grants where grant.resets_left > 0 {
            let usable = grant.usable_now && program.eligible != false
            if usable {
                let (sum, overflow) = available.addingReportingOverflow(grant.resets_left)
                guard !overflow else { return nil }
                available = sum
            }
            let expiry = grant.ends_at.flatMap { fractional.date(from: $0) ?? iso.date(from: $0) }
            credits.append(ResetCredit(title: grant.label ?? "Limit reset", status: usable ? "available" : "held",
                                       expiresAt: expiry, quantity: grant.resets_left))
        }
        return ResetCredits(availableCount: available, credits: credits, observed: observed)
    }

    private func response(_ streams: Data, fileDate: Date) -> (Data, Date)? {
        let last = streams.count - 24
        guard last >= 24, streams.integer(UInt64.self, at: last) == eofMagic else { return nil }
        let flags = streams.integer(UInt32.self, at: last + 8)
        let metadataEnd = last - (flags & 2 == 0 ? 0 : 32)
        let metadataStart = metadataEnd - Int(streams.integer(UInt32.self, at: last + 16))
        let bodyEnd = metadataStart - 24
        guard bodyEnd > 0, metadataStart <= metadataEnd, metadataEnd <= last,
              streams.integer(UInt64.self, at: bodyEnd) == eofMagic else { return nil }
        var observed = fileDate
        for field in streams[metadataStart..<metadataEnd].split(separator: 0) {
            guard field.count <= 64, let header = String(data: field, encoding: .ascii),
                  header.lowercased().hasPrefix("date:"),
                  let date = httpDate.date(from: String(header.dropFirst(5)).trimmingCharacters(in: .whitespaces)) else { continue }
            observed = date
            break
        }
        let body = streams.prefix(bodyEnd)
        if body.starts(with: [0x28, 0xb5, 0x2f, 0xfd]) {
            var output = Data(count: 64 * 1024)
            let size = output.withUnsafeMutableBytes { dest in
                body.withUnsafeBytes { src in ZSTD_decompress(dest.baseAddress, dest.count, src.baseAddress, src.count) }
            }
            guard ZSTD_isError(size) == 0 else { return nil }
            output.count = size
            return (output, observed)
        }
        if body.starts(with: [0x1f, 0x8b]) {
            var stream = z_stream()
            guard inflateInit2_(&stream, 15 + 16, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else { return nil }
            defer { inflateEnd(&stream) }
            var output = Data(count: 64 * 1024)
            let status = output.withUnsafeMutableBytes { (dest: UnsafeMutableRawBufferPointer) in
                body.withUnsafeBytes { (src: UnsafeRawBufferPointer) in
                    stream.next_in = UnsafeMutablePointer(mutating: src.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(src.count)
                    stream.next_out = dest.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(dest.count)
                    return inflate(&stream, Z_FINISH)
                }
            }
            guard status == Z_STREAM_END, stream.avail_in == 0 else { return nil }
            output.count = Int(stream.total_out)
            return (output, observed)
        }
        return (Data(body), observed)
    }

    private func limits(_ body: Data, observed: Date) -> [Limit] {
        struct Payload: Decodable {
            struct Window: Decodable { let utilization: Double?; let resets_at: String? }
            struct PlanLimit: Decodable {
                struct Scope: Decodable {
                    struct Model: Decodable { let display_name: String? }
                    let model: Model?
                }
                let kind: String
                let percent: Double?
                let resets_at: String?
                let scope: Scope?
            }
            let five_hour, seven_day: Window?
            let limits: [PlanLimit]?
        }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: body) else { return [] }
        var windows = [String: Limit]()
        func add(minutes: Int, used: Double?, resetsAt: String?, model: String? = nil) {
            guard let used, (0...100).contains(used) else { return }
            let reset = resetsAt.flatMap { fractional.date(from: $0) ?? iso.date(from: $0) }
            guard resetsAt == nil || reset != nil else { return }
            let id = "claude:\(minutes)" + (model.map { ":\($0)" } ?? "")
            windows[id] = Limit(id: id, name: "Claude", used: used, minutes: Double(minutes),
                                reset: reset, observed: observed, client: .claude, modelScope: model)
        }
        add(minutes: 300, used: payload.five_hour?.utilization, resetsAt: payload.five_hour?.resets_at)
        add(minutes: 10080, used: payload.seven_day?.utilization, resetsAt: payload.seven_day?.resets_at)
        for row in payload.limits ?? [] {
            switch row.kind {
            case "session": add(minutes: 300, used: row.percent, resetsAt: row.resets_at)
            case "weekly_all": add(minutes: 10080, used: row.percent, resetsAt: row.resets_at)
            case "weekly_scoped":
                guard let model = row.scope?.model?.display_name, !model.isEmpty else { continue }
                add(minutes: 10080, used: row.percent, resetsAt: row.resets_at, model: model)
            default: continue
            }
        }
        return windows.values.sorted { ($0.minutes, $0.id) < ($1.minutes, $1.id) }
    }
}

private extension Data {
    func integer<T: FixedWidthInteger>(_ type: T.Type, at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}
