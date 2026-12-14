import AppKit
import SwiftUI
import ServiceManagement

@MainActor final class DoseModel: ObservableObject {
    static let shared = DoseModel()
    @Published var snapshot = Snapshot()
    @Published var now = Date()
    @Published var loading = true
    @Published private(set) var refreshing = Set<Client>()
    @Published var errors = [Client: String]()
    private var checkedLocally = Set<Client>()
    private var manual = [Client: AccountUsage]()
    @Published var period = 1 { didSet { onUpdate?() } }
    @Published var pinned: String {
        didSet { UserDefaults.standard.set(pinned, forKey: "centerClient"); onUpdate?() }
    }
    let store: LocalStore
    init(store: LocalStore = LocalStore()) {
        self.store = store
        pinned = Client.countdownPreference(UserDefaults.standard.string(forKey: "centerClient"), clients: store.quotaClients)
    }
    func harness(for client: Client) -> (any UsageHarness)? {
        store.harnesses.first { $0.client == client }
    }
    private let queue = DispatchQueue(label: "dose.journals", qos: .utility)
    private var scanning = false
    var onUpdate: (() -> Void)?
    func account(for client: Client) -> AccountUsage {
        let local = snapshot.accounts[client] ?? AccountUsage()
        guard var account = manual[client] else { return local }
        var merged = Dictionary(uniqueKeysWithValues: local.limits.map { ($0.id, $0) })
        for limit in account.limits where merged[limit.id].map({ $0.observed < limit.observed }) ?? true {
            merged[limit.id] = limit
        }
        account.limits = Array(merged.values)
        return account
    }
    var limits: [Limit] {
        store.quotaClients.flatMap { account(for: $0).limits }.sorted {
            $0.minutes == $1.minutes ? $0.id < $1.id : $0.minutes > $1.minutes
        }
    }
    var rings: [Client: Limit] { tracks(limits, clients: store.quotaClients, now: now) }
    var selected: Limit? { centerLimit(rings, clients: store.quotaClients, pinned: pinned, now: now) }
    var sessions: [SessionUsage] { period == 1 ? snapshot.day : snapshot.week }
    func scan() {
        guard !scanning else { return }; scanning = true
        let store = self.store
        queue.async {
            let snapshot = store.scan()
            DispatchQueue.main.async {
                self.snapshot = snapshot; self.loading = false; self.scanning = false
                for client in self.refreshing {
                    if case .local? = self.harness(for: client)?.quotaRefresh {
                        self.checkedLocally.insert(client)
                        self.refreshing.remove(client)
                    }
                }
                self.now = Date(); self.onUpdate?()
            }
        }
    }
    func tick() { now = Date(); onUpdate?() }
    func localRefreshNote(for client: Client) -> String? {
        guard checkedLocally.contains(client), !refreshing.contains(client) else { return nil }
        guard let observed = account(for: client).checkedAt else { return "No local reset snapshot yet." }
        return "Latest local reset snapshot: " + observed.formatted(date: .abbreviated, time: .shortened)
    }
    func applyRefresh(_ account: AccountUsage, for client: Client) {
        manual[client] = account
        now = Date(); onUpdate?()
    }
    func refresh(_ client: Client) {
        guard let action = harness(for: client)?.quotaRefresh, refreshing.insert(client).inserted else { return }
        errors[client] = nil
        switch action {
        case .local: scan()
        case .account(let read):
            DispatchQueue.global(qos: .utility).async {
                let result = Result { try read() }
                DispatchQueue.main.async {
                    self.refreshing.remove(client)
                    switch result {
                    case .success(let account): self.applyRefresh(account, for: client)
                    case .failure(let error): self.errors[client] = refreshErrorMessage(error, client: client)
                    }
                }
            }
        }
    }
}

func windowName(_ minutes: Double) -> String {
    if minutes >= 10080 { return "Weekly" }
    if minutes >= 1440 { return "\(Int(minutes / 1440))d" }
    if minutes >= 60 { return "\(Int(minutes / 60))h" }
    return minutes > 0 ? "\(Int(minutes)) min" : "Limit"
}

@MainActor final class LoginSettings: ObservableObject {
    @Published private(set) var status = SMAppService.mainApp.status
    @Published private(set) var busy = false
    @Published var error: String?
    var requested: Bool { status == .enabled || status == .requiresApproval }
    func refresh() { status = SMAppService.mainApp.status }
    func setEnabled(_ enabled: Bool) {
        guard !busy else { return }
        busy = true; error = nil
        Task { @MainActor in
            defer { refresh(); busy = false }
            do {
                if enabled {
                    if SMAppService.mainApp.status == .notRegistered || SMAppService.mainApp.status == .notFound {
                        try SMAppService.mainApp.register()
                    }
                } else if SMAppService.mainApp.status != .notRegistered {
                    try await SMAppService.mainApp.unregister()
                }
            } catch {
                self.error = "Could not change launch at login (\((error as NSError).domain), code \((error as NSError).code))."
            }
        }
    }
}

struct LoginSettingsView: View {
    @StateObject private var settings = LoginSettings()
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Launch at login", isOn: Binding(get: { settings.requested }, set: { settings.setEnabled($0) }))
                .toggleStyle(.switch).controlSize(.small).font(.system(size: 12))
                .disabled(settings.busy)
            if settings.status == .requiresApproval {
                Text("Approval is required in System Settings.").font(.system(size: 11)).foregroundStyle(.secondary)
                Button("Open Login Items") { SMAppService.openSystemSettingsLoginItems() }
                    .font(.system(size: 11))
            }
            if let error = settings.error { Text(error).font(.system(size: 11)).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true) }
        }
        .onAppear { settings.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in settings.refresh() }
    }
}

struct QuotaWindowView: View {
    let title: String
    let limit: Limit
    let now: Date

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer(minLength: 4)
                Text(limit.amountLabel(now))
                    .monospacedDigit()
            }
            if let reset = limit.reset, !limit.expired(now) {
                Text("Resets \(reset.formatted(.dateTime.day().month(.abbreviated).hour().minute()))")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if limit.stale(now) {
                Text(freshnessLabel(observed: limit.observed, now: now))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }.help("\(windowName(limit.minutes)) · \(freshnessLabel(observed: limit.observed, now: now))")
    }
}

struct ResetCreditsView: View {
    @ObservedObject var model: DoseModel
    let client: Client
    let action: QuotaRefresh
    var credits: ResetCredits? { model.account(for: client).resetCredits }
    var checkedAt: Date? { model.account(for: client).checkedAt }
    var refreshing: Bool { model.refreshing.contains(client) }
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(client.rawValue)
                Spacer()
                if let count = credits?.availableCount {
                    Text("\(count) available").monospacedDigit()
                } else {
                    Text(checkedAt == nil ? action.uncheckedLabel : "Not reported")
                        .foregroundStyle(.secondary)
                }
                Button(refreshing ? "Checking…" : "Refresh") { model.refresh(client) }
                    .buttonStyle(.link).disabled(refreshing)
                    .accessibilityLabel("Refresh \(client.rawValue)")
                    .help(action.help)
            }.font(.system(size: 11))
            if let credits, credits.isStale(now: model.now) {
                Text(freshnessLabel(observed: credits.observed, now: model.now))
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if let expires = credits?.nextExpiry(now: model.now) {
                Text("Next expiry: \(expires.formatted(.dateTime.locale(Locale(identifier: "en_GB")).day().month(.abbreviated).hour().minute()))")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            if let error = model.errors[client] {
                Text(error).font(.system(size: 10)).foregroundStyle(.orange)
            }
            if let note = model.localRefreshNote(for: client) {
                Text(note).font(.system(size: 10)).foregroundStyle(.secondary)
            }
        }.help(details)
    }
    var details: String {
        guard let resets = credits else {
            return checkedAt == nil
                ? action.help
                : "\(client.rawValue) did not provide reset information. The available count is unknown."
        }
        var lines = [freshnessLabel(observed: resets.observed, now: model.now)]
        if resets.isStale(now: model.now) { lines.append("This snapshot may be outdated.") }
        if let credits = resets.credits, !credits.isEmpty {
            for credit in credits where credit.status == "available" || credit.status == "held" {
                let expiry = credit.expiresAt.map { "expires " + $0.formatted(.dateTime.locale(Locale(identifier: "en_GB")).day().month(.abbreviated).hour().minute()) } ?? "expiry not provided"
                let count = credit.quantity > 1 ? " ×\(credit.quantity)" : ""
                let state = credit.status == "held" ? " · currently unavailable" : ""
                lines.append("\(credit.title)\(count) · \(expiry)\(state)")
            }
        } else if (resets.availableCount ?? 0) > 0 { lines.append("Individual reset details were not provided.") }
        return lines.joined(separator: "\n")
    }
}

struct Panel: View {
    @ObservedObject var model: DoseModel
    @State private var showingSettings = false
    @State private var showAll = false
    var body: some View {
        VStack(alignment: .leading, spacing: 17) {
            HStack {
                Text("dose").font(.system(size: 16, weight: .bold, design: .rounded))
                Spacer()
                Button { showingSettings.toggle() } label: { Image(systemName: "gearshape").font(.system(size: 12)) }
                    .buttonStyle(.plain).foregroundStyle(showingSettings ? Color.accentColor : Color.secondary)
                    .help("Settings").accessibilityLabel("Settings")
                Button { NSApp.terminate(nil) } label: { Image(systemName: "power").font(.system(size: 12)) }
                    .buttonStyle(.plain).foregroundStyle(.secondary).help("Quit Dose")
            }
            if showingSettings {
                Picker("Center countdown", selection: $model.pinned) {
                    Text("Nearest weekly reset").tag("")
                    ForEach(model.store.quotaClients) { client in Text(client.rawValue).tag(client.rawValue) }
                }.font(.system(size: 12))
                ForEach(model.store.quotaClients) { client in
                    if model.rings[client] == nil, let harness = model.harness(for: client),
                       let setup = harness.statusLine,
                       let executable = Bundle.main.executablePath {
                        Text(setup.help).font(.system(size: 11)).foregroundStyle(.secondary)
                        Button("Copy \(client.rawValue) status line command") {
                            let quoted = "'" + executable.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(quoted + " " + setup.argument, forType: .string)
                        }.font(.system(size: 11))
                    }
                }
                LoginSettingsView()
                Divider()
            }
            HStack(spacing: 16) {
                Ring(clients: model.store.quotaClients, rings: model.rings, selected: model.selected, now: model.now)
                    .help("Each ring shows the remaining quota for its client: the general window, or a model-specific limit when less of it remains.")
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(model.store.quotaClients) { client in
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Circle().fill(client.color).frame(width: 6, height: 6)
                            if let limit = model.rings[client] {
                                QuotaWindowView(title: "\(client.rawValue) · \(windowName(limit.minutes))" + (limit.modelScope.map { " · \($0)" } ?? ""), limit: limit, now: model.now)
                            } else {
                                Text(client.rawValue)
                                Spacer()
                                if model.loading {
                                    Text("Loading").foregroundStyle(.secondary)
                                } else {
                                    Button("Refresh") { model.refresh(client) }
                                        .buttonStyle(.link).disabled(model.refreshing.contains(client))
                                        .accessibilityLabel("Refresh \(client.rawValue)")
                                }
                            }
                        }
                    }
                }.font(.system(size: 12))
            }
            ForEach(model.limits.filter { limit in model.rings[limit.client]?.id != limit.id }) { other in
                QuotaWindowView(title: "\(other.name) · \(windowName(other.minutes))" + (other.modelScope.map { " · \($0)" } ?? ""), limit: other, now: model.now)
                    .font(.system(size: 11))
            }
            VStack(alignment: .leading, spacing: 8) {
                Text("Available limit resets").font(.system(size: 12, weight: .semibold))
                ForEach(model.store.quotaClients) { client in
                    if let action = model.harness(for: client)?.quotaRefresh {
                        ResetCreditsView(model: model, client: client, action: action)
                    }
                }
            }
            Divider()
            HStack {
                Text("Usage by chat").font(.system(size: 12, weight: .semibold))
                Spacer()
                Picker("Period", selection: $model.period) {
                    Text("24h").tag(1); Text("7d").tag(7)
                }.pickerStyle(.segmented).frame(width: 106).labelsHidden()
            }
            if model.loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            } else if model.sessions.isEmpty {
                Text("No local usage records for this period.").font(.system(size: 12)).foregroundStyle(.secondary)
            } else {
                VStack(spacing: 12) {
                    ForEach(model.sessions.prefix(showAll ? model.sessions.count : 5)) { session in
                        ChatRow(session: session, url: model.harness(for: session.client)?.chatURL(session.session), maximum: model.sessions.first?.usage.total ?? 1)
                    }
                }
                if model.sessions.count > 5 {
                    Button(showAll ? "Show top 5" : "Show all \(model.sessions.count) chats") { showAll.toggle() }
                        .buttonStyle(.plain).font(.system(size: 11)).foregroundStyle(Color.accentColor)
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(compactNumber(model.sessions.reduce(0) { $0 + $1.usage.total })) tokens in \(model.sessions.count) \(model.sessions.count == 1 ? "chat" : "chats")")
                        .font(.system(size: 11, weight: .medium))
                    Text(model.store.harnesses.compactMap { harness -> String? in
                        let client = harness.client
                        let total = model.sessions.tokens(for: client)
                        return total > 0 ? "\(client.rawValue) \(compactNumber(total))" : nil
                    }.joined(separator: " · "))
                        .font(.system(size: 10)).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity, alignment: .leading)
                .help("Local chat tokens for the selected period, including cache. Bars show model tier or effort over time, from green (lighter) to violet (higher). Gray means unknown.")
            }
            if model.snapshot.errors > 0 {
                Text("Unreadable or damaged local logs: \(model.snapshot.errors). Usage may be incomplete.").font(.system(size: 10)).foregroundStyle(.orange)
            }
        }.padding(20).frame(width: 344).background(.regularMaterial)
    }
}

// Native SwiftUI owns the menu extra's window and focus.
@MainActor struct DoseApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = DoseModel.shared
    var body: some Scene {
        MenuBarExtra {
            ScrollView {
                Panel(model: model)
            }
            .frame(width: 344, height: min(520, (NSScreen.main?.visibleFrame.height ?? 800) - 48))
        } label: {
            Image(nsImage: statusImage(clients: model.store.quotaClients, rings: model.rings, selected: model.selected, now: model.now))
                .renderingMode(.original)
                .accessibilityLabel("Dose: \(model.selected.map { "\($0.client.rawValue), \(Int($0.remaining))% remaining, \($0.countdown(model.now)) until reset" } ?? "no data")")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    let model = DoseModel.shared
    var timers = [Timer]()
    private var escapeMonitor: Any?
    var diagnosticPath: String? {
        guard let i = CommandLine.arguments.firstIndex(of: "--ui-diagnostics"), CommandLine.arguments.count > i + 1 else { return nil }
        return CommandLine.arguments[i + 1]
    }
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Only handle events delivered to Dose's focused window.
        escapeMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard event.keyCode == 53, modifiers.isEmpty,
                  let window = event.window, window.isKeyWindow,
                  let button = self?.statusButton() else { return event }
            self?.writeDiagnostics(stage: "escape-received")
            button.performClick(nil)
            return nil
        }
        model.scan()
        timers.append(Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in DispatchQueue.main.async { self?.model.scan() } })
        timers.append(Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in DispatchQueue.main.async { self?.model.tick() } })
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.didWakeNotification, object: nil)
        if diagnosticPath != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                guard let self else { return }
                self.writeDiagnostics(stage: "launched")
                if CommandLine.arguments.contains("--exercise-menu") {
                    // In-process synthetic events bypass WindowServer's click
                    // activation, so activate first for this test harness only.
                    NSApp.activate(ignoringOtherApps: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.exerciseMenu() }
                }
            }
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        if let escapeMonitor { NSEvent.removeMonitor(escapeMonitor) }
    }
    @objc func wake() { model.tick(); model.scan() }

    // Use the native toggle action so SwiftUI keeps its presentation state in sync.
    func statusButton() -> NSStatusBarButton? {
        func find(_ view: NSView) -> NSStatusBarButton? {
            if let button = view as? NSStatusBarButton { return button }
            for child in view.subviews { if let button = find(child) { return button } }
            return nil
        }
        for window in NSApp.windows { if let view = window.contentView, let button = find(view) { return button } }
        return nil
    }
    func writeDiagnostics(stage: String) {
        guard let path = diagnosticPath else { return }
        let button = statusButton()
        let windows = NSApp.windows.filter { $0.isVisible && $0 != button?.window }
        let info: [String: Any] = [
            "stage": stage,
            "statusButtonFound": button != nil,
            "statusFrame": button?.window.map { NSStringFromRect($0.frame) } ?? "nil",
            "windows": windows.map { w in [
                "frame": NSStringFromRect(w.frame),
                "key": w.isKeyWindow,
                "fitsScreen": w.screen?.visibleFrame.contains(w.frame) ?? false,
                "belowMenuBar": w.frame.maxY <= (w.screen?.visibleFrame.maxY ?? 0)
            ] },
            "statusPreferences": UserDefaults.standard.dictionaryRepresentation().filter { $0.key.hasPrefix("NSStatusItem") }
        ]
        if let data = try? JSONSerialization.data(withJSONObject: info, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: URL(fileURLWithPath: path))
            try? data.write(to: URL(fileURLWithPath: path + "." + stage + ".json"))
        }
    }
    func exerciseMenu() {
        guard let button = statusButton() else { writeDiagnostics(stage: "button-missing"); return }
        // The same action used by a physical menu-bar click, spaced to catch
        // windows that immediately disappear when activation completes.
        NSApp.activate(ignoringOtherApps: true)
        button.performClick(nil)
        self.writeDiagnostics(stage: "clicked")
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            self.writeDiagnostics(stage: "first-open")
            if CommandLine.arguments.contains("--exercise-escape") {
                guard let window = NSApp.keyWindow,
                      let event = NSEvent.keyEvent(with: .keyDown, location: .zero,
                          modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                          windowNumber: window.windowNumber, context: nil,
                          characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                          isARepeat: false, keyCode: 53) else {
                    self.writeDiagnostics(stage: "escape-event-missing"); return
                }
                NSApp.sendEvent(event)
            } else {
                button.performClick(nil)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                self.writeDiagnostics(stage: "closed")
                // Closing a menu returns activation to the previous app. A real
                // menu-bar click reactivates through WindowServer; performClick
                // only sends the control action, so reproduce that prerequisite.
                NSApp.activate(ignoringOtherApps: true)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                    NSApp.activate(ignoringOtherApps: true)
                    button.performClick(nil)
                    self.writeDiagnostics(stage: "reopen-clicked")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        self.writeDiagnostics(stage: "reopened")
                    }
                }
            }
        }
    }
}

@main struct Dose {
    @MainActor static func main() {
        signal(SIGPIPE, SIG_IGN)
        if CommandLine.arguments.contains("--claude-statusline") {
            do {
                let data = FileHandle.standardInput.readDataToEndOfFile()
                let quota = try JSONDecoder().decode(ClaudeQuota.self, from: data)
                try quota.save(to: LocalPaths.standard.claudeQuota)
                let text = quota.limits(observed: Date()).map { "\(windowName($0.minutes)) \(Int($0.remaining))%" }.joined(separator: " · ")
                if !text.isEmpty { print(text) }
            } catch { fputs("Could not read Claude quota snapshot.\n", stderr); exit(1) }
            return
        }
        if CommandLine.arguments.contains("--check-login-item") {
            let service = SMAppService.mainApp
            let before = service.status
            guard before == .notRegistered || before == .notFound else {
                print("SKIP: preserving existing login-item setting (\(before.rawValue))"); return
            }
            do {
                try service.register()
                let registered = service.status
                try service.unregister()
                let restored = service.status
                print("login-item register=\(registered.rawValue) restored=\(restored.rawValue)")
                guard registered == .enabled, restored == .notRegistered || restored == .notFound else { exit(1) }
            } catch {
                let failure = error
                if service.status == .enabled || service.status == .requiresApproval {
                    do { try service.unregister() }
                    catch { fputs("Could not restore login setting: \(error)\n", stderr); exit(2) }
                }
                fputs("Login item check failed: \(failure)\n", stderr); exit(1)
            }
            return
        }
        if CommandLine.arguments.contains("--login-status") {
            print("loginItemStatus=\(SMAppService.mainApp.status.rawValue)")
            return
        }
        if CommandLine.arguments.contains("--diagnose") {
            let start = Date(); let store = LocalStore(); let s = store.scan()
            print("journals=\(s.fileCount) errors=\(s.errors) chats24h=\(s.day.count) chats7d=\(s.week.count) scanSeconds=\(Date().timeIntervalSince(start))")
            for client in Client.allCases {
                print("\(client.rawValue) chats24h=\(s.day.filter { $0.client == client }.count) chats7d=\(s.week.filter { $0.client == client }.count)")
            }
            for limit in s.limits where limit.client == .claude {
                print("Claude windowMinutes=\(Int(limit.minutes)) scoped=\(limit.modelScope != nil) usedPercent=\(Int(limit.used)) remainingPercent=\(Int(limit.remaining)) countdown=\(limit.countdown(s.scannedAt))")
            }
            if let resets = s.accounts[.claude]?.resetCredits {
                print("Claude availableResets=\(resets.availableCount.map(String.init) ?? "unknown") observed=\(resets.observed) nextExpiry=\(resets.nextExpiry(now: Date())?.description ?? "none")")
            }
            if let l = centerLimit(tracks(s.limits, clients: store.quotaClients, now: s.scannedAt), clients: store.quotaClients, pinned: "", now: s.scannedAt) { print("remaining=\(l.remaining) countdown=\(l.countdown(Date()))") }
            let second = Date(); let again = store.scan(); print("incrementalSeconds=\(Date().timeIntervalSince(second)) stable=\(s.week.reduce(0) { $0 + $1.usage.total } == again.week.reduce(0) { $0 + $1.usage.total })")
            return
        }
        if CommandLine.arguments.contains("--refresh") {
            do {
                let account = try CodexRefresh.read()
                for limit in account.limits { print("\(limit.id): remaining=\(limit.remaining), countdown=\(limit.countdown(Date()))") }
                print("availableResets=\(account.resetCredits?.availableCount.map(String.init) ?? "unknown")")
            }
            catch { fputs("\(refreshErrorMessage(error))\n", stderr); exit(1) }
            return
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if let i = CommandLine.arguments.firstIndex(of: "--preview"), CommandLine.arguments.count > i + 1 {
            let model = DoseModel(); model.snapshot = model.store.scan(); model.loading = false
            if CommandLine.arguments.contains("--preview-refresh") {
                do { model.applyRefresh(try CodexRefresh.read(), for: .codex) }
                catch { model.errors[.codex] = refreshErrorMessage(error) }
            }
            let view = NSHostingView(rootView: Panel(model: model))
            let size = view.fittingSize
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
            window.contentView = view; view.frame = NSRect(origin: .zero, size: size)
            view.layoutSubtreeIfNeeded()
            if let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                if let png = rep.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1])) }
            }
            let icon = statusImage(clients: model.store.quotaClients, rings: model.rings, selected: model.selected, now: Date())
            icon.isTemplate = false
            if let tiff = icon.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff), let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: CommandLine.arguments[i + 1] + ".icon.png"))
            }
            return
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: "local.melkikh.dose").count > 1 { return }
        // One-time migration of this app's saved menu position to AppKit's
        // verified automatic name for the single SwiftUI status item.
        let nativePosition = "NSStatusItem Preferred Position Item-0"
        if UserDefaults.standard.object(forKey: nativePosition) == nil,
           let previous = UserDefaults.standard.object(forKey: "NSStatusItem Preferred Position DoseStatusItem") {
            UserDefaults.standard.set(previous, forKey: nativePosition)
        }
        DoseApplication.main()
    }
}
