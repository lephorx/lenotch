import Foundation
import Observation
import SwiftUI

/// One usage limit window, e.g. the 5-hour session or the week.
struct UsageWindow: Identifiable, Equatable {
    let id: String
    let label: String
    /// 0...1
    let used: Double
    let resetsAt: Date?
    /// A balance to show instead of a percentage (e.g. "$12.34"); `used` is then 0
    /// while the account can make requests and 1 when it can't.
    var amount: String? = nil
    /// Extra line in the hover bubble for an amount (e.g. "$2.00 granted").
    var detail: String? = nil
    /// Shown in the ring instead of the first window.
    var isHeadline = false
}

enum ProviderUsage: Equatable {
    case loading
    case ok(plan: String?, windows: [UsageWindow])
    /// Signed in, but the reading failed or needs action (message says what).
    case problem(String)
    /// The tool isn't installed or signed in on this Mac; hidden in the notch.
    case notSetUp
}

/// Fetches usage for the enabled sources. Only polls while the widget is on screen.
@Observable
final class AIUsageService {
    /// Keyed by `UsageSource.id`.
    private(set) var usage: [String: ProviderUsage] = [:]
    @ObservationIgnored private var lastRefresh: [String: Date] = [:]
    /// Providers' usage endpoints are rate limited; don't ask more often than this.
    private static let minimumInterval: TimeInterval = 60
    /// Sources whose settings changed (e.g. another Copilot account); read again on the next poll.
    static var invalidated: Set<String> = []

    func refresh(_ sources: [UsageSource], force: Bool = false) async {
        await withTaskGroup(of: (String, ProviderUsage?).self) { group in
            for source in sources {
                if !force, !Self.invalidated.contains(source.id), let last = lastRefresh[source.id],
                   Date().timeIntervalSince(last) < Self.minimumInterval {
                    continue
                }
                Self.invalidated.remove(source.id)
                lastRefresh[source.id] = Date()
                if usage[source.id] == nil { usage[source.id] = .loading }
                group.addTask { (source.id, await Self.fetch(source)) }
            }
            for await (id, result) in group {
                // nil means "keep the previous reading" (e.g. rate limited).
                if let result { usage[id] = result }
            }
        }
    }

    /// One reading, for the Test button in Settings.
    static func test(_ provider: CustomAIProvider) async -> ProviderUsage {
        await fetch(UsageSource(provider)) ?? .problem("Rate limited, try again shortly")
    }

    private static func fetch(_ source: UsageSource) async -> ProviderUsage? {
        do {
            if let custom = source.custom { return try await CustomUsage.fetch(custom) }
            switch AIProvider(rawValue: source.id) {
            case .claude: return try await ClaudeUsage.fetch()
            case .codex: return try await CodexUsage.fetch()
            case .cursor: return try await CursorUsage.fetch()
            case .copilot: return try await CopilotUsage.fetch()
            case .grok: return try await GrokUsage.fetch()
            case .kimi: return try await KimiUsage.fetch()
            case .opencode: return try await OpenCodeUsage.fetch()
            case .amp: return try await AmpUsage.fetch()
            case .deepseek: return try await DeepSeekUsage.fetch()
            case .antigravity: return try await AntigravityUsage.fetch()
            case nil: return .notSetUp
            }
        } catch UsageError.notSetUp {
            return .notSetUp
        } catch UsageError.rateLimited {
            return nil
        } catch UsageError.problem(let message) {
            return .problem(message)
        } catch {
            return .problem("Couldn't reach \(source.title)")
        }
    }
}

enum UsageError: Error {
    case notSetUp
    case rateLimited
    case problem(String)
}

// MARK: - Shared helpers

enum UsageHTTP {
    static func get(_ url: URL, headers: [String: String], method: String = "GET", body: Data? = nil) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Lenotch", forHTTPHeaderField: "User-Agent")
        headers.forEach { request.setValue($1, forHTTPHeaderField: $0) }
        // Ephemeral: no cookie store or URL cache kept in memory between polls.
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode ?? 0 {
        case 200..<300: return data
        case 401, 403: throw UsageError.problem("Sign in again")
        case 429: throw UsageError.rateLimited
        default: throw UsageError.problem("Usage unavailable right now")
        }
    }

    /// Runs a command-line tool and returns its standard output. A tool that's still running
    /// after `timeout` seconds is stopped and counts as failed.
    static func run(_ path: String, _ arguments: [String], timeout: TimeInterval? = nil) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: path)
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            process.standardInput = FileHandle.nullDevice
            let state = RunState(continuation, process: process)
            let reader = output.fileHandleForReading
            // Read while it runs: a full pipe would block a tool with a lot to say (e.g. ps).
            reader.readabilityHandler = { handle in
                let chunk = handle.availableData
                if chunk.isEmpty { handle.readabilityHandler = nil }
                state.read(chunk)
            }
            process.terminationHandler = { state.exited($0.terminationStatus) }
            do { try process.run() } catch {
                reader.readabilityHandler = nil
                state.fail()
                return
            }
            guard let timeout else { return }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout) {
                guard state.fail() else { return }
                // Stop reading as well: a child the tool started can keep the pipe open.
                reader.readabilityHandler = nil
                guard process.isRunning else { return }
                process.terminate()
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                    if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                }
            }
        }
    }

    /// One run's output so far. It answers once: when the tool has exited and closed its
    /// output, or with nil when it failed or the timeout came first.
    private final class RunState: @unchecked Sendable {
        private let lock = NSLock()
        private var continuation: CheckedContinuation<String?, Never>?
        /// Kept until the run ends, so its handlers stay alive.
        private var process: Process?
        private var data = Data()
        private var closed = false
        private var status: Int32?

        init(_ continuation: CheckedContinuation<String?, Never>, process: Process) {
            self.continuation = continuation
            self.process = process
        }

        func read(_ chunk: Data) {
            lock.lock()
            if chunk.isEmpty { closed = true } else { data.append(chunk) }
            finishIfDone()
        }

        func exited(_ status: Int32) {
            lock.lock()
            self.status = status
            finishIfDone()
        }

        /// Answers nil; false when the run had already answered.
        @discardableResult func fail() -> Bool {
            lock.lock()
            let pending = continuation
            continuation = nil
            process = nil
            lock.unlock()
            pending?.resume(returning: nil)
            return pending != nil
        }

        /// Called with the lock held; releases it.
        private func finishIfDone() {
            guard closed, let status, let pending = continuation else { return lock.unlock() }
            continuation = nil
            process = nil
            let text = status == 0 ? String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) : nil
            lock.unlock()
            pending.resume(returning: text)
        }
    }

    static let isoDate: (String) -> Date? = { text in
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}

// MARK: - Claude Code

/// Claude Code keeps its OAuth sign-in in the login keychain; `/usr/bin/security`
/// (which Claude Code itself uses) can read it without a keychain prompt.
/// Expired tokens aren't refreshed here, since that would sign Claude Code out.
enum ClaudeUsage {
    private struct Credentials: Decodable {
        struct OAuth: Decodable {
            let accessToken: String
            let expiresAt: Double
        }
        let claudeAiOauth: OAuth
    }

    private struct Response: Decodable {
        struct Window: Decodable {
            let utilization: Double?
            let resets_at: String?
        }
        let five_hour: Window?
        let seven_day: Window?
        let seven_day_opus: Window?
        let seven_day_sonnet: Window?
    }

    static func fetch() async throws -> ProviderUsage {
        guard let json = await UsageHTTP.run("/usr/bin/security",
                                             ["find-generic-password", "-s", "Claude Code-credentials", "-w"]),
              let credentials = try? JSONDecoder().decode(Credentials.self, from: Data(json.utf8)),
              !credentials.claudeAiOauth.accessToken.isEmpty else { throw UsageError.notSetUp }
        guard credentials.claudeAiOauth.expiresAt / 1000 > Date().timeIntervalSince1970 else {
            throw UsageError.problem("Open Claude Code to refresh")
        }

        let data = try await UsageHTTP.get(URL(string: "https://api.anthropic.com/api/oauth/usage")!, headers: [
            "Authorization": "Bearer \(credentials.claudeAiOauth.accessToken)",
            "anthropic-beta": "oauth-2025-04-20",
        ])
        let response = try JSONDecoder().decode(Response.self, from: data)
        let windows = [("session", "Current session", response.five_hour), ("week", "All models", response.seven_day),
                       ("opus", "Opus", response.seven_day_opus), ("sonnet", "Sonnet", response.seven_day_sonnet)]
            .compactMap { id, label, window -> UsageWindow? in
                guard let utilization = window?.utilization else { return nil }
                return UsageWindow(id: id, label: label, used: utilization / 100,
                                   resetsAt: window?.resets_at.flatMap(UsageHTTP.isoDate))
            }
        return .ok(plan: nil, windows: windows)
    }
}

// MARK: - Codex

/// Codex keeps its ChatGPT sign-in in ~/.codex/auth.json and refreshes it itself.
enum CodexUsage {
    private struct Auth: Decodable {
        struct Tokens: Decodable {
            let access_token: String
            let account_id: String
        }
        let tokens: Tokens?
    }

    private struct Response: Decodable {
        struct Window: Decodable {
            let used_percent: Double?
            let limit_window_seconds: Double?
            let reset_at: Double?
        }
        struct RateLimit: Decodable {
            let primary_window: Window?
            let secondary_window: Window?
        }
        let plan_type: String?
        let rate_limit: RateLimit?
    }

    static func fetch() async throws -> ProviderUsage {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: url),
              let tokens = try? JSONDecoder().decode(Auth.self, from: data).tokens,
              !tokens.access_token.isEmpty else { throw UsageError.notSetUp }

        let body = try await UsageHTTP.get(URL(string: "https://chatgpt.com/backend-api/wham/usage")!, headers: [
            "Authorization": "Bearer \(tokens.access_token)",
            "ChatGPT-Account-Id": tokens.account_id,
        ])
        let response = try JSONDecoder().decode(Response.self, from: body)
        let windows = [("primary", response.rate_limit?.primary_window),
                       ("secondary", response.rate_limit?.secondary_window)]
            .compactMap { id, window -> UsageWindow? in
                guard let window, let used = window.used_percent else { return nil }
                return UsageWindow(id: id, label: label(forSeconds: window.limit_window_seconds, fallback: id),
                                   used: used / 100,
                                   resetsAt: window.reset_at.map(Date.init(timeIntervalSince1970:)))
            }
        return .ok(plan: response.plan_type?.capitalized, windows: windows)
    }

    private static func label(forSeconds seconds: Double?, fallback: String) -> String {
        switch seconds {
        case 18_000?: "5h limit"
        case 604_800?: "Weekly limit"
        case let seconds? where seconds >= 86_400: "\(Int(seconds / 86_400))-day limit"
        case let seconds?: "\(Int(seconds / 3_600))h limit"
        default: fallback == "primary" ? "5h limit" : "Weekly limit"
        }
    }
}

// MARK: - GitHub Copilot

/// Copilot's quota, authenticated with the GitHub CLI's sign-in. gh can hold several
/// accounts (e.g. a personal one and a Copilot Business one); Settings picks which.
enum CopilotUsage {
    /// An account signed in to gh, from `gh auth status`.
    struct Account: Hashable, Identifiable {
        let host: String
        let login: String
        /// gh's current account for the host, used when none is chosen.
        let active: Bool
        var id: String { "\(host)/\(login)" }
        var title: String { host == "github.com" ? login : "\(login) (\(host))" }
    }

    /// The chosen account as "host/login"; nil uses gh's active account.
    static var account: String? {
        get { UserDefaults.standard.string(forKey: "copilotAccount") }
        set { UserDefaults.standard.set(newValue, forKey: "copilotAccount") }
    }

    private static var gh: String? {
        ["/opt/homebrew/bin/gh", "/usr/local/bin/gh", "/usr/bin/gh"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Every account gh is signed in to, across hosts.
    static func accounts() async -> [Account] {
        guard let gh, let output = await UsageHTTP.run(gh, ["auth", "status", "--json", "hosts"]),
              let hosts = JSONValue.object(Data(output.utf8))?["hosts"] as? [String: [[String: Any]]] else { return [] }
        return hosts.sorted { $0.key == "github.com" || ($1.key != "github.com" && $0.key < $1.key) }
            .flatMap { host, entries in
                entries.compactMap { entry in
                    (entry["login"] as? String).map {
                        Account(host: host, login: $0, active: entry["active"] as? Bool ?? false)
                    }
                }
            }
    }


    private struct Response: Decodable {
        struct Quota: Decodable {
            let percent_remaining: Double?
            let unlimited: Bool?
        }
        let copilot_plan: String?
        let quota_reset_date: String?
        let quota_snapshots: [String: Quota]?
    }

    static func fetch(account: String? = account) async throws -> ProviderUsage {
        var host = "github.com"
        var arguments = ["auth", "token"]
        if let account, let slash = account.lastIndex(of: "/") {
            host = String(account[..<slash])
            arguments += ["--hostname", host, "--user", String(account[account.index(after: slash)...])]
        }
        guard let gh else { throw UsageError.notSetUp }
        guard let token = await UsageHTTP.run(gh, arguments), !token.isEmpty else {
            // A chosen account that gh has since signed out of should say so rather than vanish.
            if account != nil { throw UsageError.problem("Sign in to gh again") }
            throw UsageError.notSetUp
        }
        // GHE.com (data residency) has its API on api.<subdomain>.ghe.com.
        let api = host == "github.com" || host.hasSuffix(".ghe.com") ? "https://api.\(host)" : "https://\(host)/api/v3"
        let data = try await UsageHTTP.get(URL(string: "\(api)/copilot_internal/user")!, headers: [
            "Authorization": "token \(token)",
            "Accept": "application/json",
        ])
        let response = try JSONDecoder().decode(Response.self, from: data)
        guard response.copilot_plan != nil else {
            if account != nil { throw UsageError.problem("No Copilot plan on this account") }
            throw UsageError.notSetUp
        }

        let resetsAt = response.quota_reset_date.flatMap { text -> Date? in
            let formatter = DateFormatter()
            formatter.dateFormat = "yyyy-MM-dd"
            return formatter.date(from: text)
        }
        let windows = [("premium_interactions", "Premium requests"), ("chat", "Chat"), ("completions", "Completions")]
            .compactMap { key, label -> UsageWindow? in
                guard let quota = response.quota_snapshots?[key], quota.unlimited != true,
                      let remaining = quota.percent_remaining else { return nil }
                return UsageWindow(id: key, label: label, used: 1 - remaining / 100, resetsAt: resetsAt)
            }
        return .ok(plan: response.copilot_plan?.capitalized, windows: windows)
    }
}

// MARK: - JSON helpers

enum JSONValue {
    static func object(_ data: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    static func number(_ any: Any?) -> Double? {
        if let number = any as? NSNumber { return number.doubleValue }
        if let text = any as? String { return Double(text) }
        return nil
    }

    /// Reads a value by dot path, e.g. `data.limits.0.used`.
    static func value(at path: String, in root: Any) -> Any? {
        path.split(separator: ".").reduce(Optional(root)) { current, component in
            if let dictionary = current as? [String: Any] { return dictionary[String(component)] }
            if let array = current as? [Any], let index = Int(component), array.indices.contains(index) {
                return array[index]
            }
            return nil
        }
    }

    /// ISO 8601 text, or Unix seconds / milliseconds.
    static func date(_ any: Any?) -> Date? {
        if let text = any as? String {
            return UsageHTTP.isoDate(text) ?? Double(text).map(date(fromEpoch:))
        }
        return number(any).map(date(fromEpoch:))
    }

    private static func date(fromEpoch value: Double) -> Date {
        Date(timeIntervalSince1970: value > 1e12 ? value / 1000 : value)
    }
}

// MARK: - Cursor

/// The Cursor editor keeps its session in its SQLite state database.
enum CursorUsage {
    static func fetch() async throws -> ProviderUsage {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb").path
        guard FileManager.default.fileExists(atPath: path),
              let token = SQLiteReader.value(for: "cursorAuth/accessToken", inDatabase: path), !token.isEmpty
        else { throw UsageError.notSetUp }
        let account = SQLiteReader.value(for: "cursorAuth/stripeMembershipAuthId", inDatabase: path)
            .flatMap { $0.isEmpty ? nil : $0 } ?? JWT.claims(token)?["sub"] as? String
        guard let account else { throw UsageError.notSetUp }

        let data = try await UsageHTTP.get(URL(string: "https://cursor.com/api/usage-summary")!, headers: [
            "Cookie": "WorkosCursorSessionToken=\(account)::\(token)",
            "Accept": "application/json",
        ])
        guard let root = JSONValue.object(data) else { throw UsageError.problem("Unexpected response") }
        let resetsAt = JSONValue.date(root["billingCycleEnd"])
        let plan = (root["individualUsage"] as? [String: Any])?["plan"] as? [String: Any] ?? [:]
        var windows: [UsageWindow] = []
        if let auto = JSONValue.number(plan["autoPercentUsed"]) {
            windows.append(UsageWindow(id: "auto", label: "Auto usage", used: auto / 100, resetsAt: resetsAt))
        }
        if let api = JSONValue.number(plan["apiPercentUsed"]), api > 0 {
            windows.append(UsageWindow(id: "api", label: "API usage", used: api / 100, resetsAt: resetsAt))
        }
        if windows.isEmpty, let total = JSONValue.number(plan["totalPercentUsed"]) {
            windows.append(UsageWindow(id: "total", label: "Included usage", used: total / 100, resetsAt: resetsAt))
        }
        guard !windows.isEmpty else { throw UsageError.problem("Nothing metered on this plan") }
        return .ok(plan: (root["membershipType"] as? String)?.capitalized, windows: windows)
    }
}

// MARK: - Grok

/// The Grok CLI keeps its xAI session in ~/.grok/auth.json.
enum GrokUsage {
    static func fetch() async throws -> ProviderUsage {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".grok/auth.json")
        guard let data = try? Data(contentsOf: url), let root = JSONValue.object(data) else { throw UsageError.notSetUp }
        // Only sessions issued by xAI's own sign-in; prefer one that hasn't expired.
        let entries = root.compactMap { key, value -> [String: Any]? in
            guard let entry = value as? [String: Any],
                  key.components(separatedBy: "::").first == "https://auth.x.ai"
                    || entry["oidc_issuer"] as? String == "https://auth.x.ai" else { return nil }
            return entry
        }
        let entry = entries.first { (JSONValue.date($0["expires_at"]) ?? .distantFuture) > Date() } ?? entries.first
        guard let token = entry?["key"] as? String, !token.isEmpty else { throw UsageError.notSetUp }

        let body = try await UsageHTTP.get(URL(string: "https://cli-chat-proxy.grok.com/v1/billing?format=credits")!,
                                           headers: ["Authorization": "Bearer \(token)",
                                                     "X-XAI-Token-Auth": "xai-grok-cli",
                                                     "Accept": "application/json"])
        guard let config = JSONValue.object(body)?["config"] as? [String: Any] else {
            throw UsageError.problem("Unexpected response")
        }
        let resetsAt = JSONValue.date((config["currentPeriod"] as? [String: Any])?["end"])
            ?? JSONValue.date(config["billingPeriodEnd"])
        var windows: [UsageWindow] = []
        if let percent = JSONValue.number(config["creditUsagePercent"]) {
            windows.append(UsageWindow(id: "credits", label: "Credits", used: percent / 100, resetsAt: resetsAt))
        } else {
            for product in config["productUsage"] as? [[String: Any]] ?? [] {
                guard let percent = JSONValue.number(product["usagePercent"]) else { continue }
                let name = product["product"] as? String ?? "Usage"
                windows.append(UsageWindow(id: name, label: name, used: percent / 100,
                                           resetsAt: resetsAt))
            }
        }
        guard !windows.isEmpty else { throw UsageError.problem("Nothing metered yet") }
        return .ok(plan: nil, windows: windows)
    }
}

// MARK: - Kimi Code

/// The Kimi Code CLI keeps its session in ~/.kimi-code/credentials/kimi-code.json.
enum KimiUsage {
    static func fetch() async throws -> ProviderUsage {
        let home = ProcessInfo.processInfo.environment["KIMI_CODE_HOME"].map(URL.init(fileURLWithPath:))
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".kimi-code")
        guard let data = try? Data(contentsOf: home.appendingPathComponent("credentials/kimi-code.json")),
              let root = JSONValue.object(data), let token = root["access_token"] as? String, !token.isEmpty
        else { throw UsageError.notSetUp }
        if let expires = JSONValue.number(root["expires_at"]), expires < Date().timeIntervalSince1970 {
            throw UsageError.problem("Open Kimi Code to refresh")
        }

        let body = try await UsageHTTP.get(URL(string: "https://api.kimi.com/coding/v1/usages")!,
                                           headers: ["Authorization": "Bearer \(token)", "Accept": "application/json"])
        guard let response = JSONValue.object(body) else { throw UsageError.problem("Unexpected response") }
        var windows: [UsageWindow] = []
        for entry in response["limits"] as? [[String: Any]] ?? [] {
            guard let detail = entry["detail"] as? [String: Any], let window = row(detail, id: "rolling", label: "5h limit")
            else { continue }
            windows.append(window)
        }
        if let summary = response["usage"] as? [String: Any], let week = row(summary, id: "weekly", label: "Weekly limit") {
            windows.append(week)
        }
        guard !windows.isEmpty else { throw UsageError.problem("No usage limits on this account") }
        let plan = ((response["user"] as? [String: Any])?["membership"] as? [String: Any])?["level"] as? String
        return .ok(plan: plan?.replacingOccurrences(of: "LEVEL_", with: "").capitalized, windows: windows)
    }

    private static func row(_ detail: [String: Any], id: String, label: String) -> UsageWindow? {
        guard let limit = JSONValue.number(detail["limit"]), limit > 0 else { return nil }
        let used = JSONValue.number(detail["used"])
            ?? JSONValue.number(detail["remaining"]).map { limit - $0 }
        guard let used else { return nil }
        return UsageWindow(id: id, label: label, used: used / limit, resetsAt: JSONValue.date(detail["resetTime"]))
    }
}

// MARK: - OpenCode

/// OpenCode stores its Go plan key in ~/.local/share/opencode/auth.json.
enum OpenCodeUsage {
    static func fetch() async throws -> ProviderUsage {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/opencode/auth.json")
        guard let data = try? Data(contentsOf: url), let entry = JSONValue.object(data)?["opencode-go"] else {
            throw UsageError.notSetUp
        }
        let token = (entry as? String)
            ?? ["key", "apiKey", "api_key", "token", "accessToken"]
                .lazy.compactMap { (entry as? [String: Any])?[$0] as? String }.first
        guard let token, !token.isEmpty else { throw UsageError.notSetUp }

        let body = try await UsageHTTP.get(URL(string: "https://opencode.ai/zen/go/v1/usage")!,
                                           headers: ["Authorization": "Bearer \(token)", "Accept": "application/json"])
        guard let usage = JSONValue.object(body)?["usage"] as? [String: Any] else {
            throw UsageError.problem("Unexpected response")
        }
        let windows = [("rolling", "5h limit"), ("weekly", "Weekly limit"), ("monthly", "Monthly limit")].compactMap { id, label -> UsageWindow? in
            guard let entry = usage[id] as? [String: Any], let percent = JSONValue.number(entry["percent"]) else { return nil }
            return UsageWindow(id: id, label: label, used: percent / 100, resetsAt: JSONValue.date(entry["resetsAt"]))
        }
        guard !windows.isEmpty else { throw UsageError.problem("Unexpected response") }
        return .ok(plan: "Go", windows: windows)
    }
}

// MARK: - Amp

/// The Amp CLI keeps its API key in ~/.local/share/amp/secrets.json; usage comes back as display text.
enum AmpUsage {
    static func fetch() async throws -> ProviderUsage {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/share/amp/secrets.json")
        guard let data = try? Data(contentsOf: url), let root = JSONValue.object(data),
              let token = ["apiKey@https://ampcode.com/", "apiKey@https://ampcode.com"]
                .lazy.compactMap({ root[$0] as? String }).first, !token.isEmpty
        else { throw UsageError.notSetUp }

        let body = try await UsageHTTP.get(
            URL(string: "https://ampcode.com/api/internal")!,
            headers: ["Authorization": "Bearer \(token)", "Content-Type": "application/json", "Accept": "application/json"],
            method: "POST",
            body: Data(#"{"jsonrpc":"2.0","method":"userDisplayBalanceInfo","params":{},"id":1}"#.utf8))
        guard let response = JSONValue.object(body),
              let text = ((response["result"] as? [String: Any]) ?? response)["displayText"] as? String
        else { throw UsageError.problem("Unexpected response") }
        let clean = text.replacingOccurrences(of: "**", with: "")

        // "Amp Pro Subscription: 72% agent usage and 90% orb usage remaining"
        if let fields = captures(#"Amp\s+(.+?)\s+(?:Subscription|Tier):.*?([0-9.]+)%.*?([0-9.]+)%"#, in: clean),
           let agent = Double(fields[1]), let orb = Double(fields[2]) {
            return .ok(plan: fields[0], windows: [
                UsageWindow(id: "agent", label: "Agent usage", used: (100 - agent) / 100, resetsAt: nil),
                UsageWindow(id: "orb", label: "Orb usage", used: (100 - orb) / 100, resetsAt: nil),
            ])
        }
        // "Amp Free: $4.20/$10 remaining (replenishes +$0.42/hour)"
        if let fields = captures(#"Amp Free:\s*\$([0-9.]+)/\$([0-9.]+)\s+remaining"#, in: clean),
           let remaining = Double(fields[0]), let total = Double(fields[1]), total > 0 {
            return .ok(plan: "Free", windows: [
                UsageWindow(id: "free", label: "Free allowance", used: 1 - remaining / total, resetsAt: nil),
            ])
        }
        throw UsageError.problem("Couldn't read Amp's balance")
    }

    private static func captures(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
    }
}

// MARK: - DeepSeek

/// DeepSeek has no local sign-in to read. Either the user signs in to the DeepSeek Platform
/// in Lenotch's own window (the session token is kept in the keychain), which shows the
/// whole account the way platform.deepseek.com does, or enters an API key (also kept in
/// the keychain, or taken from DEEPSEEK_API_KEY), which only reports the balance.
enum DeepSeekUsage {
    private static let keychainService = "com.lephorx.Lenotch.deepseek"
    private static let keyAccount = "api-key"
    private static let sessionAccount = "platform-session"
    static let platform = URL(string: "https://platform.deepseek.com/")!

    static var apiKey: String? {
        if let key = keychainValue(keyAccount) { return key }
        return ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"].flatMap { $0.isEmpty ? nil : $0 }
    }

    /// Whether a key is saved in Lenotch (not counting the environment variable).
    static var hasSavedKey: Bool { keychainValue(keyAccount) != nil }

    /// Saves the key; an empty one removes it.
    static func saveAPIKey(_ key: String) { setKeychainValue(key, for: keyAccount) }

    /// The DeepSeek Platform session from signing in to the account in Lenotch.
    static var sessionToken: String? { keychainValue(sessionAccount) }
    static var isSignedIn: Bool { sessionToken != nil }

    /// Saves the session from the sign-in window; an empty one signs out.
    static func saveSessionToken(_ token: String) { setKeychainValue(token, for: sessionAccount) }

    private static func keychainValue(_ account: String) -> String? {
        Keychain.value(service: keychainService, account: account)
    }

    private static func setKeychainValue(_ value: String, for account: String) {
        Keychain.set(value, service: keychainService, account: account)
    }

    static func fetch() async throws -> ProviderUsage {
        if let token = sessionToken { return try await fetchAccount(token: token) }
        guard let key = apiKey else { throw UsageError.notSetUp }
        let data: Data
        do {
            data = try await UsageHTTP.get(URL(string: "https://api.deepseek.com/user/balance")!,
                                           headers: ["Authorization": "Bearer \(key)", "Accept": "application/json"])
        } catch UsageError.problem(let message) where message == "Sign in again" {
            throw UsageError.problem("Check your DeepSeek API key")
        }
        guard let root = JSONValue.object(data),
              let infos = root["balance_infos"] as? [[String: Any]], !infos.isEmpty
        else { throw UsageError.problem("Unexpected response") }
        let info = infos.first { $0["currency"] as? String == "USD" } ?? infos[0]
        let currency = info["currency"] as? String ?? "USD"
        let total = JSONValue.number(info["total_balance"]) ?? 0
        let granted = JSONValue.number(info["granted_balance"]) ?? 0
        let available = root["is_available"] as? Bool ?? (total > 0)
        return .ok(plan: nil, windows: [
            UsageWindow(id: "balance", label: "Balance", used: available ? 0 : 1, resetsAt: nil,
                        amount: format(total, currency),
                        detail: granted > 0 ? "\(format(granted, currency)) granted" : nil),
        ])
    }

    // MARK: Account (DeepSeek Platform)

    /// Reads the endpoints platform.deepseek.com's own usage page uses (as codenotch does):
    /// the account summary (wallets and total spend) and the last 30 days of tokens,
    /// requests and cost per API key and model.
    static func fetchAccount(token: String) async throws -> ProviderUsage {
        // Days at one fixed offset (whole hours), the way the Platform's own page asks: the
        // range must start and end at midnight for `tz`, so it's counted in plain 24-hour
        // days. Calendar days broke it once daylight saving time changed within the range.
        let tz = Int((Double(TimeZone.current.secondsFromGMT()) / 3600).rounded(.down)) * 3600
        let local = Int(Date().timeIntervalSince1970) + tz
        let today = local - local % 86400 - tz
        let query = "start=\(today - 29 * 86400)&end=\(today + 86400)&tz=\(tz)"
        async let summary = platformData("api/v0/users/get_user_summary", token: token)
        async let amount = platformData("api/v0/usage/by_api_key/amount?\(query)", token: token)
        async let cost = platformData("api/v0/usage/by_api_key/cost?\(query)", token: token)
        let (summaryData, amountData, costData) = try await (summary, amount, cost)

        // One wallet per currency; the one actually funded or used is the account's.
        let wallets = summaryData["normal_wallets"] as? [[String: Any]] ?? []
        let costs = summaryData["total_costs"] as? [[String: Any]] ?? []
        let readings = wallets.compactMap { wallet -> (currency: String, balance: Double, spent: Double)? in
            guard let currency = wallet["currency"] as? String, let balance = JSONValue.number(wallet["balance"])
            else { return nil }
            let spent = costs.first { $0["currency"] as? String == currency }
                .flatMap { JSONValue.number($0["amount"]) } ?? 0
            return (currency, balance, spent)
        }
        guard let wallet = readings.max(by: { $0.balance + $0.spent < $1.balance + $1.spent })
        else { throw UsageError.problem("Unexpected response") }

        var windows = [
            UsageWindow(id: "balance", label: "Balance", used: wallet.balance > 0 ? 0 : 1, resetsAt: nil,
                        amount: format(wallet.balance, wallet.currency),
                        detail: "\(format(wallet.spent, wallet.currency)) spent in total"),
        ]

        // Last 30 days: tokens and requests from `amount`, cost from `cost`.
        var tokens = 0.0, requests = 0.0
        for series in amountData["series"] as? [[String: Any]] ?? [] {
            for bucket in series["buckets"] as? [[String: Any]] ?? [] {
                let usage = bucket["usage"] as? [String: Any] ?? [:]
                tokens += ["PROMPT_CACHE_HIT_TOKEN", "PROMPT_CACHE_MISS_TOKEN", "RESPONSE_TOKEN"]
                    .reduce(0) { $0 + (JSONValue.number(usage[$1]) ?? 0) }
                requests += JSONValue.number(usage["REQUEST"]) ?? 0
            }
        }
        let currencies = costData["data"] as? [[String: Any]] ?? []
        let spending = currencies.first { $0["currency"] as? String == wallet.currency } ?? currencies.first
        var spent = 0.0
        for series in spending?["series"] as? [[String: Any]] ?? [] {
            for bucket in series["buckets"] as? [[String: Any]] ?? [] {
                spent += JSONValue.number(bucket["cost"]) ?? 0
            }
        }
        windows.append(UsageWindow(
            id: "month", label: "Last 30 days", used: 0, resetsAt: nil,
            amount: format(spent, spending?["currency"] as? String ?? wallet.currency),
            detail: "\(compact(tokens)) tokens · \(compact(requests)) requests"))
        return .ok(plan: nil, windows: windows)
    }

    /// One Platform call; returns its `data.biz_data`. The Platform answers HTTP 200 even
    /// when the session has ended, with an error `code` in the body.
    private static func platformData(_ path: String, token: String) async throws -> [String: Any] {
        let data: Data
        do {
            data = try await UsageHTTP.get(URL(string: path, relativeTo: platform)!, headers: [
                "Authorization": "Bearer \(token)", "Accept": "application/json", "x-client-platform": "web",
            ])
        } catch UsageError.problem(let message) where message == "Sign in again" {
            throw UsageError.problem("Sign in to DeepSeek again")
        }
        guard let root = JSONValue.object(data) else { throw UsageError.problem("Unexpected response") }
        if let code = JSONValue.number(root["code"]), code != 0 {
            throw UsageError.problem(code >= 40000 && code < 41000 ? "Sign in to DeepSeek again" : "Usage unavailable right now")
        }
        // A rejected request (e.g. INVALID_PARAM) has `code` 0 but a `biz_code` and no data.
        if let code = JSONValue.number(JSONValue.value(at: "data.biz_code", in: root)), code != 0 {
            throw UsageError.problem("Usage unavailable right now")
        }
        guard let biz = JSONValue.value(at: "data.biz_data", in: root) as? [String: Any]
        else { throw UsageError.problem("Unexpected response") }
        return biz
    }

    static func format(_ value: Double, _ currency: String) -> String {
        let symbol = switch currency { case "USD": "$"; case "CNY": "¥"; default: currency + " " }
        return symbol + String(format: "%.2f", value)
    }

    /// 1234 → "1.2K", 3400000 → "3.4M".
    static func compact(_ value: Double) -> String {
        switch value {
        case 1e9...: String(format: "%.1fB", value / 1e9)
        case 1e6...: String(format: "%.1fM", value / 1e6)
        case 1e3...: String(format: "%.1fK", value / 1e3)
        default: String(Int(value))
        }
    }
}

// MARK: - Antigravity

/// Google Antigravity: models share a 5-hour and a weekly limit per group (Gemini models,
/// Claude and GPT models). `agy usage` reports them with the CLI's own sign-in; without agy,
/// the app's local language server does (its port and CSRF token come from the running
/// process), and otherwise Google's Cloud Code API with the sign-in agy or the app keeps.
/// Lenotch refreshes that token itself, so signing in once is enough. Otherwise the last
/// reading stays.
enum AntigravityUsage {
    private static var lastReading: ProviderUsage?

    static func fetch() async throws -> ProviderUsage {
        if let reading = await agyUsage() {
            lastReading = reading
            return reading
        }
        let servers = await runningServers()
        // Unresponsive ports mustn't hold up the cloud fallback for long.
        let deadline = Date().addingTimeInterval(15)
        for server in servers {
            for port in await listeningPorts(server.pid) {
                guard let reading = await quotaSummary(port: port, token: server.token, deadline: deadline) else { continue }
                lastReading = reading
                return reading
            }
        }
        do {
            if let reading = try await cliUsage() {
                lastReading = reading
                return reading
            }
        } catch {
            if let lastReading { return lastReading }
            throw error
        }
        if let lastReading { return lastReading }
        guard isInstalled || !servers.isEmpty else { throw UsageError.notSetUp }
        throw UsageError.problem(servers.isEmpty ? "No Antigravity sign-in found: sign in to agy or Antigravity"
                                                 : "Antigravity is open but didn't share its usage")
    }

    private static var isInstalled: Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return agyPath != nil
            || FileManager.default.fileExists(atPath: "/Applications/Antigravity.app")
            || FileManager.default.fileExists(atPath: home.appendingPathComponent("Applications/Antigravity.app").path)
            || FileManager.default.fileExists(atPath: home.appendingPathComponent(".gemini/antigravity").path)
            || FileManager.default.fileExists(atPath: home.appendingPathComponent(".gemini/antigravity-cli").path)
    }

    /// Apps don't get the shell's PATH, so agy is looked for where its installer puts it.
    private static var agyPath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// `agy usage --json`; nil when agy isn't installed, signed out or didn't answer.
    private static func agyUsage() async -> ProviderUsage? {
        guard let agyPath, let output = await UsageHTTP.run(agyPath, ["usage", "--json"], timeout: 20),
              let root = JSONValue.object(Data(output.utf8)), root["status"] as? String == "SUCCESS" else { return nil }
        return try? reading(fromSummary: root)
    }

    /// Antigravity's language servers: their PIDs and the CSRF token from their arguments.
    private static func runningServers() async -> [(pid: String, token: String)] {
        guard let list = await UsageHTTP.run("/bin/ps", ["-axww", "-o", "pid=,command="]) else { return [] }
        return list.split(separator: "\n").compactMap { line in
            let text = line.trimmingCharacters(in: .whitespaces)
            let lower = text.lowercased()
            guard lower.contains("language_server"), lower.contains("antigravity"),
                  let space = text.firstIndex(of: " ") else { return nil }
            let arguments = text[space...].split(separator: " ").map(String.init)
            var token: String?
            // Go flags: -csrf_token=X, --csrf_token=X or either with the value as the next argument.
            for (index, argument) in arguments.enumerated() {
                let flag = argument.hasPrefix("--") ? argument.dropFirst(2) : argument.dropFirst()
                if flag.hasPrefix("csrf_token=") {
                    token = String(flag.dropFirst("csrf_token=".count))
                } else if argument.hasPrefix("-"), flag == "csrf_token", arguments.indices.contains(index + 1) {
                    token = arguments[index + 1]
                }
            }
            guard let token, !token.isEmpty else { return nil }
            return (String(text[..<space]), token)
        }
    }

    private static func listeningPorts(_ pid: String) async -> [Int] {
        guard let output = await UsageHTTP.run("/usr/sbin/lsof", ["-nP", "-a", "-p", pid, "-iTCP", "-sTCP:LISTEN", "-Fn"])
        else { return [] }
        var ports: [Int] = []
        for line in output.split(separator: "\n") where line.hasPrefix("n") {
            if let port = line.split(separator: ":").last.flatMap({ Int($0) }), !ports.contains(port) { ports.append(port) }
        }
        return ports
    }

    /// The server speaks Connect over HTTPS with a self-signed certificate (plain HTTP on some ports).
    private static func quotaSummary(port: Int, token: String, deadline: Date) async -> ProviderUsage? {
        for scheme in ["https", "http"] {
            for method in ["GetUserQuotaSummary", "RetrieveUserQuotaSummary"] {
                let left = deadline.timeIntervalSinceNow
                guard left > 0 else { return nil }
                guard let url = URL(string: "\(scheme)://127.0.0.1:\(port)/exa.language_server_pb.LanguageServerService/\(method)")
                else { continue }
                var request = URLRequest(url: url, timeoutInterval: min(5, left))
                request.httpMethod = "POST"
                request.httpBody = Data("{}".utf8)
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
                request.setValue(token, forHTTPHeaderField: "X-Codeium-Csrf-Token")
                let configuration = URLSessionConfiguration.ephemeral
                // The request's timeout only counts silence; this bounds the whole answer.
                configuration.timeoutIntervalForResource = min(5, left)
                let session = URLSession(configuration: configuration, delegate: LocalhostTrust(), delegateQueue: nil)
                defer { session.finishTasksAndInvalidate() }
                guard let (data, response) = try? await session.data(for: request),
                      (response as? HTTPURLResponse)?.statusCode == 200,
                      let root = JSONValue.object(data), let reading = try? reading(fromSummary: root) else { continue }
                return reading
            }
        }
        return nil
    }

    /// One row per group and window, e.g. "Gemini Models · 5-hour", in the order the
    /// groups come, the 5-hour limit before the weekly one. agy writes snake_case, the
    /// servers protobuf JSON; the groups can sit a few levels down ("command.data",
    /// "summary.response").
    private static func reading(fromSummary root: [String: Any]) throws -> ProviderUsage {
        guard let groups = quotaGroups(in: root) else { throw UsageError.problem("No quotas reported") }
        var windows: [UsageWindow] = []
        for group in groups {
            let name = (group["displayName"] ?? group["display_name"] ?? group["name"]) as? String ?? "Models"
            // Element by element: one malformed entry mustn't drop the group's other limits.
            let buckets = (group["buckets"] as? [Any] ?? []).compactMap { $0 as? [String: Any] }
                .filter { $0["disabled"] as? Bool != true }
                .map { (bucket: $0, window: windowLabel($0)) }
                .sorted { order($0.window) < order($1.window) }
            for (bucket, window) in buckets {
                let bucketID = (bucket["bucketId"] ?? bucket["bucket_id"] ?? bucket["id"]) as? String
                // Not a quota bucket: it names neither itself nor its window.
                guard bucketID != nil || bucket["window"] is String else { continue }
                // A limit that can't be read would leave a lower one in the ring; try another source.
                guard let remaining = remainingFraction(bucket) else { throw UsageError.problem("Unreadable quota") }
                let id = bucketID ?? "\(name)-\(window)"
                // An untouched window's reset time moves with every reading; it means nothing yet.
                let resetsAt = remaining < 1 ? JSONValue.date(bucket["resetTime"] ?? bucket["reset_time"]) : nil
                windows.append(UsageWindow(id: id, label: "\(name) · \(window)", used: 1 - remaining, resetsAt: resetsAt))
            }
        }
        guard !windows.isEmpty else { throw UsageError.problem("No quotas reported") }
        // The ring shows the limit closest to running out, whichever group or window it is.
        if let most = windows.indices.max(by: { windows[$0].used < windows[$1].used || (windows[$0].used == windows[$1].used && $0 > $1) }) {
            windows[most].isHeadline = true
        }
        return .ok(plan: nil, windows: windows)
    }

    /// 0...1, or nil when the bucket can't be read as a share. Protobuf JSON leaves out zero
    /// values, and agy's JSON omits them too, so a missing fraction means nothing is left,
    /// unless the bucket counts an amount instead.
    private static func remainingFraction(_ bucket: [String: Any]) -> Double? {
        let present = { (value: Any?) in value.flatMap { $0 is NSNull ? nil : $0 } }
        guard let value = present(bucket["remainingFraction"] ?? bucket["remaining_fraction"]) else {
            return present(bucket["remainingAmount"] ?? bucket["remaining_amount"]) == nil ? 0 : nil
        }
        // JSON true and false arrive as NSNumber too.
        if let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        guard let fraction = JSONValue.number(value), fraction.isFinite else { return nil }
        return min(max(fraction, 0), 1)
    }

    /// The first "groups" list that holds quota buckets.
    private static func quotaGroups(in object: Any, depth: Int = 0) -> [[String: Any]]? {
        guard depth < 5, let dictionary = object as? [String: Any] else { return nil }
        if let groups = (dictionary["groups"] as? [Any])?.compactMap({ $0 as? [String: Any] }),
           groups.contains(where: { $0["buckets"] != nil }) {
            return groups
        }
        for value in dictionary.values {
            if let groups = quotaGroups(in: value, depth: depth + 1) { return groups }
        }
        return nil
    }

    /// "5h" → "5-hour", "weekly" → "Weekly"; the bucket's own name otherwise.
    private static func windowLabel(_ bucket: [String: Any]) -> String {
        let window = ((bucket["window"] as? String) ?? (bucket["bucketId"] ?? bucket["bucket_id"] ?? bucket["id"]) as? String ?? "")
            .lowercased()
        if window.hasSuffix("5h") || window.contains("five") { return "5-hour" }
        if window.hasSuffix("weekly") || window.hasSuffix("week") { return "Weekly" }
        if window.hasSuffix("daily") || window.hasSuffix("day") { return "Daily" }
        let name = (bucket["displayName"] ?? bucket["display_name"] ?? bucket["name"]) as? String ?? "Limit"
        return name.replacingOccurrences(of: " Limit Remaining", with: "")
    }

    private static func order(_ window: String) -> Int {
        ["5-hour": 0, "Daily": 1, "Weekly": 2][window] ?? 3
    }

    // MARK: CLI sign-in

    /// A Google sign-in as Antigravity's tools save it (golang.org/x/oauth2's token).
    private struct CLISignIn {
        let accessToken: String
        let refreshToken: String?
        let expiry: Date?
    }

    private static let cloudCode = "https://daily-cloudcode-pa.googleapis.com/v1internal:"
    /// Cloud Code only answers Antigravity's own clients.
    private static let cloudHeaders = ["User-Agent": "antigravity", "Content-Type": "application/json"]
    /// Antigravity's OAuth client (the one its sign-ins are issued to).
    private static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    /// An access token Lenotch refreshed itself, so one sign-in keeps working without agy.
    private static var refreshed: (token: String, expiry: Date, refreshToken: String)?
    private static var clientSecret: String?
    private static var cachedAccounts: (accounts: [(service: String, account: String)], at: Date)?

    /// nil when there's no Antigravity sign-in on this Mac.
    private static func cliUsage() async throws -> ProviderUsage? {
        let token = try await accessToken()
        guard let token else { return nil }
        var headers = cloudHeaders
        headers["Authorization"] = "Bearer \(token)"

        let assist = try await UsageHTTP.get(URL(string: cloudCode + "loadCodeAssist")!, headers: headers, method: "POST",
                                             body: Data(#"{"metadata":{"ideType":"ANTIGRAVITY"}}"#.utf8))
        let account = JSONValue.object(assist) ?? [:]
        let project = (account["cloudaicompanionProject"] as? String)
            ?? JSONValue.value(at: "cloudaicompanionProject.id", in: account) as? String
        let body = (try? JSONSerialization.data(withJSONObject: project.map { ["project": $0] } ?? [:])) ?? Data("{}".utf8)
        let data = try await UsageHTTP.get(URL(string: cloudCode + "retrieveUserQuotaSummary")!, headers: headers,
                                           method: "POST", body: body)
        guard let root = JSONValue.object(data) else { throw UsageError.problem("Usage unavailable right now") }
        return try reading(fromSummary: root)
    }

    /// A fresh access token: agy's or the app's when still valid, otherwise refreshed here
    /// from their refresh token (which stays valid until that sign-in is revoked).
    private static func accessToken() async throws -> String? {
        let signIns = await storedSignIns()
        guard !signIns.isEmpty else { return nil }

        let soon = Date().addingTimeInterval(60)
        let expiry = { (signIn: CLISignIn) in signIn.expiry ?? .distantFuture }
        if let best = signIns.max(by: { expiry($0) < expiry($1) }), expiry(best) > soon { return best.accessToken }
        let refreshTokens = signIns.compactMap(\.refreshToken).filter { !$0.isEmpty }
        if let refreshed, refreshed.expiry > soon, refreshTokens.contains(refreshed.refreshToken) { return refreshed.token }

        var problem = "Sign in to Antigravity again"
        for refreshToken in refreshTokens {
            do {
                let (token, lifetime) = try await refresh(refreshToken)
                refreshed = (token, Date().addingTimeInterval(lifetime), refreshToken)
                return token
            } catch UsageError.problem(let message) {
                problem = message
            }
        }
        throw UsageError.problem(problem)
    }

    /// Every Antigravity sign-in saved on this Mac. Where it's kept depends on the version of
    /// agy and the app: the "gemini" keychain item (account "antigravity", or one per user in
    /// newer versions), the app's sign-in file, or a file store when the keychain isn't usable.
    /// All are read through /usr/bin/security or as plain files, so nothing prompts.
    private static func storedSignIns() async -> [CLISignIn] {
        var texts: [String] = []
        for account in await keychainAccounts() {
            if let secret = await UsageHTTP.run("/usr/bin/security",
                                                ["find-generic-password", "-s", account.service, "-a", account.account, "-w"]) {
                texts.append(secret)
            }
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let folders = [home.appendingPathComponent(".gemini"),
                       home.appendingPathComponent(".gemini/antigravity-cli"),
                       home.appendingPathComponent(".gemini/antigravity-ide"),
                       home.appendingPathComponent(".gemini/antigravity"),
                       home.appendingPathComponent("Library/Application Support/Antigravity")]
        for folder in folders {
            let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey])) ?? []
            for file in files {
                let name = file.lastPathComponent.lowercased()
                guard ["token", "auth", "cred", "secret", "oauth"].contains(where: name.contains),
                      let values = try? file.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                      values.isRegularFile == true, (values.fileSize ?? 0) < 512 * 1024,
                      let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                texts.append(text)
            }
        }
        var signIns: [CLISignIn] = []
        for text in texts { collectSignIns(fromText: text, into: &signIns, depth: 0) }
        // The same sign-in can be saved in more than one place.
        var seen = Set<String>()
        return signIns.filter { seen.insert($0.accessToken + "|" + ($0.refreshToken ?? "")).inserted }
    }

    /// Keychain items that may hold an Antigravity sign-in: service "gemini" (any account) and
    /// anything named after Antigravity. Only names are listed here; no secrets are read.
    private static func keychainAccounts() async -> [(service: String, account: String)] {
        // Listing the keychain takes a moment; sign-ins rarely move.
        if let cached = cachedAccounts, cached.at.timeIntervalSinceNow > -600 { return cached.accounts }
        var found: [(String, String)] = [("gemini", "antigravity")]
        defer { cachedAccounts = (found, Date()) }
        guard let dump = await UsageHTTP.run("/usr/bin/security", ["dump-keychain"]) else { return found }
        var service: String?, account: String?
        func flush() {
            if let service, let account,
               service == "gemini" || service.lowercased().contains("antigravity") || account.lowercased().contains("antigravity"),
               !found.contains(where: { $0 == (service, account) }) {
                found.append((service, account))
            }
            service = nil
            account = nil
        }
        for line in dump.split(separator: "\n") {
            if line.hasPrefix("keychain:") { flush(); continue }
            if let value = keychainValue(line, key: "svce") { service = value }
            if let value = keychainValue(line, key: "acct") { account = value }
        }
        flush()
        return found
    }

    /// `    "svce"<blob>="gemini"` → gemini.
    private static func keychainValue(_ line: Substring, key: String) -> String? {
        let text = line.trimmingCharacters(in: .whitespaces)
        let prefix = "\"\(key)\"<blob>=\""
        guard text.hasPrefix(prefix), text.hasSuffix("\"") else { return nil }
        return String(text.dropFirst(prefix.count).dropLast())
    }

    /// Finds tokens in a saved value: JSON (any nesting), go-keyring's base64 form, or base64 JSON.
    private static func collectSignIns(fromText text: String, into signIns: inout [CLISignIn], depth: Int) {
        guard depth < 6 else { return }
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("go-keyring-base64:") { text = String(text.dropFirst("go-keyring-base64:".count)) }
        if let object = try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed]) {
            collectSignIns(from: object, into: &signIns, depth: depth + 1)
        } else if text.count > 16, let data = Data(base64Encoded: text), let decoded = String(data: data, encoding: .utf8) {
            collectSignIns(fromText: decoded, into: &signIns, depth: depth + 1)
        }
    }

    private static func collectSignIns(from object: Any, into signIns: inout [CLISignIn], depth: Int) {
        guard depth < 8 else { return }
        if let dictionary = object as? [String: Any] {
            let access = (dictionary["access_token"] ?? dictionary["accessToken"]) as? String
            let refresh = (dictionary["refresh_token"] ?? dictionary["refreshToken"]) as? String
            if access?.isEmpty == false || refresh?.isEmpty == false {
                let expiry = (dictionary["expiry"] ?? dictionary["expiry_date"] ?? dictionary["expiresAt"]).flatMap(parseExpiry)
                // A refresh token alone still works: it's exchanged for an access token.
                signIns.append(CLISignIn(accessToken: access ?? "", refreshToken: refresh, expiry: access?.isEmpty == false ? expiry : .distantPast))
            }
            for value in dictionary.values { collectSignIns(from: value, into: &signIns, depth: depth + 1) }
        } else if let array = object as? [Any] {
            for value in array { collectSignIns(from: value, into: &signIns, depth: depth + 1) }
        } else if let string = object as? String, string.count > 20,
                  string.hasPrefix("{") || string.hasPrefix("go-keyring") || !string.contains(" ") {
            collectSignIns(fromText: string, into: &signIns, depth: depth + 1)
        }
    }

    /// Go writes RFC 3339 with nanoseconds ("…T13:31:50.123456789+01:00"), which
    /// ISO8601DateFormatter can't read; milliseconds since 1970 also occur.
    private static func parseExpiry(_ value: Any) -> Date? {
        if let number = JSONValue.number(value) { return Date(timeIntervalSince1970: number > 1e11 ? number / 1000 : number) }
        guard var text = value as? String else { return nil }
        if let dot = text.firstIndex(of: "."), let end = text[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) {
            text.removeSubrange(dot..<end)
        }
        return ISO8601DateFormatter().date(from: text)
    }

    private static func refresh(_ refreshToken: String) async throws -> (String, TimeInterval) {
        guard let secret = await secret() else { throw UsageError.problem("Run agy to refresh") }
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "client_id", value: clientID), URLQueryItem(name: "client_secret", value: secret),
                           URLQueryItem(name: "refresh_token", value: refreshToken),
                           URLQueryItem(name: "grant_type", value: "refresh_token")]
        let data: Data
        do {
            data = try await UsageHTTP.get(URL(string: "https://oauth2.googleapis.com/token")!,
                                           headers: ["Content-Type": "application/x-www-form-urlencoded"], method: "POST",
                                           body: Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8))
        } catch UsageError.problem {
            // invalid_grant: the sign-in was revoked or replaced.
            throw UsageError.problem("Sign in to Antigravity again")
        }
        guard let root = JSONValue.object(data), let token = root["access_token"] as? String else {
            throw UsageError.problem("Sign in to Antigravity again")
        }
        return (token, JSONValue.number(root["expires_in"]) ?? 3600)
    }

    /// Antigravity's OAuth client secret (an installed-app secret, so not confidential) isn't
    /// copied into Lenotch: it's read from the installed agy or Antigravity, once per launch.
    /// Candidates are tried against the token endpoint; the binaries hold several.
    private static func secret() async -> String? {
        if let clientSecret { return clientSecret }
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let binaries = ["\(home)/.local/bin/agy", "/Applications/Antigravity.app/Contents/Resources/bin/language_server",
                        "\(home)/Applications/Antigravity.app/Contents/Resources/bin/language_server"]
        for path in binaries {
            for candidate in secretCandidates(in: path) where await isValidSecret(candidate) {
                clientSecret = candidate
                return candidate
            }
        }
        return nil
    }

    /// "GOCSPX-" plus 28 URL-safe characters.
    private static func secretCandidates(in path: String) -> [String] {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .alwaysMapped) else { return [] }
        let marker = Data("GOCSPX-".utf8)
        var found: [String] = []
        var start = data.startIndex
        while let range = data.range(of: marker, in: start..<data.endIndex) {
            let end = range.upperBound + 28
            if end <= data.endIndex,
               let text = String(data: data[range.lowerBound..<end], encoding: .ascii),
               text.dropFirst(7).allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }),
               !found.contains(text) { found.append(text) }
            start = range.upperBound
        }
        return found
    }

    /// A wrong secret is "invalid_client"; a right one gets past that to the (bogus) grant.
    private static func isValidSecret(_ secret: String) async -> Bool {
        var request = URLRequest(url: URL(string: "https://oauth2.googleapis.com/token")!, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.httpBody = Data("client_id=\(clientID)&client_secret=\(secret)&grant_type=refresh_token&refresh_token=x".utf8)
        let session = URLSession(configuration: .ephemeral)
        defer { session.finishTasksAndInvalidate() }
        guard let (data, _) = try? await session.data(for: request), let root = JSONValue.object(data) else { return false }
        return root["error"] as? String != "invalid_client"
    }

    /// Accepts the language server's self-signed certificate, and only on 127.0.0.1.
    private final class LocalhostTrust: NSObject, URLSessionDelegate {
        func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            if challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
               challenge.protectionSpace.host == "127.0.0.1", let trust = challenge.protectionSpace.serverTrust {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                completionHandler(.performDefaultHandling, nil)
            }
        }
    }
}

// MARK: - Custom

enum CustomUsage {
    static func fetch(_ provider: CustomAIProvider) async throws -> ProviderUsage {
        guard let url = URL(string: provider.url.trimmingCharacters(in: .whitespaces)), url.scheme?.hasPrefix("http") == true
        else { throw UsageError.problem("Set a valid URL") }
        var headers = ["Accept": "application/json"]
        if let key = provider.apiKey, !provider.authHeader.isEmpty {
            headers[provider.authHeader] = provider.authPrefix + key
        }
        let data = try await UsageHTTP.get(url, headers: headers)
        guard let root = try? JSONSerialization.jsonObject(with: data) else { throw UsageError.problem("Not JSON") }

        func number(_ path: String) -> Double? { JSONValue.number(JSONValue.value(at: path, in: root)) }
        let used: Double?
        switch provider.mode {
        case .percent:
            used = number(provider.valuePath).map { $0 / 100 }
        case .usedAndLimit:
            used = number(provider.valuePath).flatMap { value in number(provider.limitPath).map { value / $0 } }
        case .remainingAndLimit:
            used = number(provider.valuePath).flatMap { value in number(provider.limitPath).map { 1 - value / $0 } }
        }
        guard let used, used.isFinite else { throw UsageError.problem("Value not found at that path") }
        let resetsAt = provider.resetPath.isEmpty ? nil : JSONValue.date(JSONValue.value(at: provider.resetPath, in: root))
        return .ok(plan: nil, windows: [UsageWindow(id: "custom", label: provider.label, used: used, resetsAt: resetsAt)])
    }
}

// MARK: - Small readers

enum JWT {
    static func claims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        return Data(base64Encoded: payload).flatMap(JSONValue.object)
    }
}
