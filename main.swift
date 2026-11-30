import AppKit
import Foundation

// MARK: - Config

// Claude (Anthropic) — OAuth credentials live in the login Keychain, written by
// Claude Code. We read AND refresh these (the item is ours to update).
let KEYCHAIN_SERVICE = "Claude Code-credentials"
let KEYCHAIN_ACCOUNT = NSUserName()
let USAGE_URL = "https://api.anthropic.com/api/oauth/usage"
let TOKEN_URL = "https://platform.claude.com/v1/oauth/token"

// ChatGPT (OpenAI) — the Codex CLI and the ChatGPT desktop app share plaintext
// OAuth tokens at ~/.codex/auth.json, and poll this same endpoint themselves.
// We only ever READ that file; see readCodexAuth for why.
let OPENAI_USAGE_URL = "https://chatgpt.com/backend-api/wham/usage"
let CODEX_AUTH_PATH  = (NSHomeDirectory() as NSString).appendingPathComponent(".codex/auth.json")

// GitHub Copilot — the quota endpoint the Copilot editor extensions poll. It
// accepts the GitHub token of any Copilot-enabled account, so we reuse a login
// that's already on this Mac (Copilot editor plugin or GitHub CLI), read-only.
let COPILOT_USAGE_URL    = "https://api.github.com/copilot_internal/user"
let GH_KEYCHAIN_SERVICE  = "gh:github.com"
let COPILOT_CONFIG_DIR   = (NSHomeDirectory() as NSString).appendingPathComponent(".config/github-copilot")
let GH_HOSTS_PATH        = (NSHomeDirectory() as NSString).appendingPathComponent(".config/gh/hosts.yml")

let GITHUB_URL  = "https://github.com/stavrop/ai-usage-monitor"
let PRIVACY_URL = "https://stavrop.github.io/ai-usage-monitor/privacy.html"
let TERMS_URL   = "https://stavrop.github.io/ai-usage-monitor/terms.html"
// Public Claude Code OAuth client id.
let OAUTH_CLIENT_ID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
// Poll interval and alert threshold are user-configurable; their defaults live in
// Settings.registerDefaults(). Polling is kept light by default to avoid rate
// limits (the usage windows are hours-to-days long, so a fast poll buys nothing).

// MARK: - Settings

/// User-visible preferences, persisted in the app's user defaults. Every value
/// has a sane default, so a fresh install behaves exactly as it did before the
/// settings pane existed.
enum Settings {
    private static let d = UserDefaults.standard

    static func registerDefaults() {
        d.register(defaults: [
            "provider.anthropic.enabled": true,
            "provider.openai.enabled": true,
            "provider.copilot.enabled": true,
            "refreshIntervalMinutes": 10,
            "alertThresholdPercent": 90,
        ])
    }

    static func isEnabled(_ p: ProviderID) -> Bool { d.bool(forKey: "provider.\(p.rawValue).enabled") }
    static func setEnabled(_ p: ProviderID, _ v: Bool) { d.set(v, forKey: "provider.\(p.rawValue).enabled") }

    /// Optional override for where a provider's credential lives, for installs
    /// that don't use the default location (CLAUDE_CONFIG_DIR, CODEX_HOME, …).
    /// Empty string means "use the default".
    static func customPath(_ p: ProviderID) -> String? {
        let v = d.string(forKey: "provider.\(p.rawValue).path") ?? ""
        return v.isEmpty ? nil : v
    }
    static func setCustomPath(_ p: ProviderID, _ v: String?) {
        d.set(v ?? "", forKey: "provider.\(p.rawValue).path")
    }

    /// Last account seen for a provider, cached so the settings pane can show
    /// who you're signed in as without making a request when it opens.
    static func accountLabel(_ p: ProviderID) -> String? {
        let v = d.string(forKey: "provider.\(p.rawValue).account") ?? ""
        return v.isEmpty ? nil : v
    }
    static func setAccountLabel(_ p: ProviderID, _ v: String?) {
        d.set(v ?? "", forKey: "provider.\(p.rawValue).account")
    }

    /// Clamped to keep a mistyped value from hammering the API or never polling.
    static var refreshInterval: TimeInterval {
        let m = d.integer(forKey: "refreshIntervalMinutes")
        return TimeInterval(min(120, max(1, m == 0 ? 10 : m)) * 60)
    }
    static var refreshIntervalMinutes: Int {
        get { min(120, max(1, d.integer(forKey: "refreshIntervalMinutes") == 0 ? 10 : d.integer(forKey: "refreshIntervalMinutes"))) }
        set { d.set(min(120, max(1, newValue)), forKey: "refreshIntervalMinutes") }
    }

    static var alertThreshold: Int {
        get { min(100, max(1, d.integer(forKey: "alertThresholdPercent") == 0 ? 90 : d.integer(forKey: "alertThresholdPercent"))) }
        set { d.set(min(100, max(1, newValue)), forKey: "alertThresholdPercent") }
    }
}

// MARK: - Models

struct Limit {
    let percent: Int
    let resetsAt: Date?
}

/// Pay-as-you-go usage credits ("extra usage") that cover you past plan limits.
/// A monthly-capped dollar balance; the API exposes used/limit but no reset time.
struct Credit {
    let usedMinor: Int
    let limitMinor: Int
    let currency: String
    let exponent: Int
    let percent: Int
    var remainingMinor: Int { max(0, limitMinor - usedMinor) }
}

/// A service we can report usage for. The app shows a section per provider and
/// only for providers whose credentials are actually present on this Mac, so a
/// machine with a single provider signed in sees exactly one section.
enum ProviderID: String, CaseIterable {
    case anthropic, openai, copilot

    var displayName: String {
        switch self {
        case .anthropic: return "Claude"
        case .openai:    return "ChatGPT"
        case .copilot:   return "Copilot"
        }
    }

    /// Single-letter prefix for the menu bar, e.g. "C 45% · G 7%".
    var badge: String {
        switch self {
        case .anthropic: return "C"
        case .openai:    return "G"
        case .copilot:   return "P"
        }
    }
}

/// One labelled usage bar in the dropdown.
struct Bucket {
    let label: String
    let limit: Limit
    /// Optional count shown before the reset time, e.g. "45/300 used".
    var detail: String? = nil
}

/// Everything we render for a single provider.
struct ProviderUsage {
    let provider: ProviderID
    let buckets: [Bucket]
    /// The bucket mirrored into the menu bar title — Claude's session and
    /// ChatGPT's primary window. Deliberately NOT "the highest bucket": the
    /// title should mean the same thing every time you glance at it.
    let headline: Limit?
    let credit: Credit?
    let creditLabel: String
    /// Free-text extra line (e.g. a ChatGPT credit balance with no known cap,
    /// which can't be drawn as a percentage bar).
    let note: String?
    /// Who this data belongs to, shown in the settings pane (e.g. an email and
    /// plan). nil when the provider's response doesn't identify the account.
    let accountLabel: String?
}

// MARK: - Credentials (Keychain)

struct Credentials: Codable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Double?        // epoch millis
    var scopes: [String]?
    var subscriptionType: String?
    var rateLimitTier: String?

    enum CodingKeys: String, CodingKey {
        case accessToken, refreshToken, expiresAt, scopes, subscriptionType, rateLimitTier
    }

    var isExpired: Bool {
        guard let e = expiresAt else { return false }
        return Date().timeIntervalSince1970 * 1000 >= (e - 60_000) // 60s slack
    }
}

enum CredError: Error { case notFound, badFormat }

func runProcess(_ launchPath: String, _ args: [String], stdin: String? = nil) -> (Int32, String, String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: launchPath)
    p.arguments = args
    let out = Pipe(); let err = Pipe()
    p.standardOutput = out; p.standardError = err
    if let stdin = stdin {
        let inPipe = Pipe()
        p.standardInput = inPipe
        try? p.run()
        inPipe.fileHandleForWriting.write(stdin.data(using: .utf8)!)
        inPipe.fileHandleForWriting.closeFile()
    } else {
        try? p.run()
    }
    let o = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    let e = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
    p.waitUntilExit()
    return (p.terminationStatus, o, e)
}

/// Where the Claude credential is being read from, for display in settings.
func anthropicSource() -> String {
    if let p = Settings.customPath(.anthropic) { return p }
    return "Keychain · \(KEYCHAIN_SERVICE)"
}

func readCredentials() throws -> Credentials {
    let json: String
    if let path = Settings.customPath(.anthropic) {
        // Custom location: a JSON file with the same shape as the Keychain item.
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8) else { throw CredError.notFound }
        json = text.trimmingCharacters(in: .whitespacesAndNewlines)
    } else {
        let (code, out, _) = runProcess("/usr/bin/security",
            ["find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT, "-w"])
        guard code == 0 else { throw CredError.notFound }
        json = out.trimmingCharacters(in: .whitespacesAndNewlines)
    }
    guard let data = json.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let oauth = obj["claudeAiOauth"] as? [String: Any],
          let credData = try? JSONSerialization.data(withJSONObject: oauth),
          let creds = try? JSONDecoder().decode(Credentials.self, from: credData)
    else { throw CredError.badFormat }
    return creds
}

func writeCredentials(_ creds: Credentials) {
    // Preserve the same wrapper shape Claude Code uses.
    var oauth: [String: Any] = [
        "accessToken": creds.accessToken,
    ]
    if let r = creds.refreshToken { oauth["refreshToken"] = r }
    if let e = creds.expiresAt { oauth["expiresAt"] = e }
    if let s = creds.scopes { oauth["scopes"] = s }
    if let s = creds.subscriptionType { oauth["subscriptionType"] = s }
    if let t = creds.rateLimitTier { oauth["rateLimitTier"] = t }
    let wrapper: [String: Any] = ["claudeAiOauth": oauth]
    guard let data = try? JSONSerialization.data(withJSONObject: wrapper),
          let str = String(data: data, encoding: .utf8) else { return }
    // -U updates if exists. Keep label/account/service identical to Claude Code's item.
    _ = runProcess("/usr/bin/security",
        ["add-generic-password", "-U", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT,
         "-l", KEYCHAIN_SERVICE, "-w", str])
}

// MARK: - Token refresh

func refreshToken(_ creds: Credentials, completion: @escaping (Credentials?) -> Void) {
    guard let refresh = creds.refreshToken else { completion(nil); return }
    var req = URLRequest(url: URL(string: TOKEN_URL)!)
    req.httpMethod = "POST"
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    let body: [String: Any] = [
        "grant_type": "refresh_token",
        "refresh_token": refresh,
        "client_id": OAUTH_CLIENT_ID,
    ]
    req.httpBody = try? JSONSerialization.data(withJSONObject: body)
    URLSession.shared.dataTask(with: req) { data, resp, _ in
        guard let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access_token"] as? String else {
            completion(nil); return
        }
        var updated = creds
        updated.accessToken = access
        if let r = obj["refresh_token"] as? String { updated.refreshToken = r }
        if let exp = obj["expires_in"] as? Double {
            updated.expiresAt = Date().timeIntervalSince1970 * 1000 + exp * 1000
        }
        writeCredentials(updated)
        completion(updated)
    }.resume()
}

// MARK: - Usage fetch

let iso = ISO8601DateFormatter()
let isoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()

func parseDate(_ s: Any?) -> Date? {
    guard let s = s as? String else { return nil }
    return isoFrac.date(from: s) ?? iso.date(from: s)
}

func parseLimit(_ d: [String: Any]?) -> Limit? {
    guard let d = d else { return nil }
    let pct = (d["percent"] as? NSNumber)?.intValue
        ?? (d["utilization"] as? NSNumber)?.intValue
    guard let p = pct else { return nil }
    return Limit(percent: p, resetsAt: parseDate(d["resets_at"]))
}

/// Parse pay-as-you-go credits. Prefers the newer `spend` block (money with
/// minor units); falls back to legacy `extra_usage` (whole credits). Returns nil
/// when credits aren't enabled or there's no positive cap to show.
func parseCredit(_ obj: [String: Any]) -> Credit? {
    if let spend = obj["spend"] as? [String: Any] {
        let enabled = (spend["enabled"] as? Bool) ?? true
        if enabled,
           let used = spend["used"] as? [String: Any],
           let limit = spend["limit"] as? [String: Any],
           let usedMinor = (used["amount_minor"] as? NSNumber)?.intValue,
           let limitMinor = (limit["amount_minor"] as? NSNumber)?.intValue,
           limitMinor > 0 {
            let currency = (limit["currency"] as? String) ?? (used["currency"] as? String) ?? "USD"
            let exponent = (limit["exponent"] as? NSNumber)?.intValue
                ?? (used["exponent"] as? NSNumber)?.intValue ?? 2
            let percent = (spend["percent"] as? NSNumber)?.intValue
                ?? Int((Double(usedMinor) / Double(limitMinor) * 100).rounded())
            return Credit(usedMinor: usedMinor, limitMinor: limitMinor,
                          currency: currency, exponent: exponent, percent: percent)
        }
    }
    // Legacy fallback: extra_usage reports whole credits (no minor units).
    if let ex = obj["extra_usage"] as? [String: Any],
       (ex["is_enabled"] as? Bool) ?? false,
       let limit = (ex["monthly_limit"] as? NSNumber)?.intValue, limit > 0 {
        let used = (ex["used_credits"] as? NSNumber)?.intValue ?? 0
        let currency = (ex["currency"] as? String) ?? "USD"
        let exponent = (ex["decimal_places"] as? NSNumber)?.intValue ?? 2
        let percent = (ex["utilization"] as? NSNumber)?.intValue
            ?? Int((Double(used) / Double(limit) * 100).rounded())
        return Credit(usedMinor: used, limitMinor: limit,
                      currency: currency, exponent: exponent, percent: percent)
    }
    return nil
}

/// A non-2xx HTTP response from the usage/token endpoints. Carries the status
/// and, for 429/503, the server's `Retry-After` hint so the caller can back off
/// for exactly as long as asked instead of guessing.
struct HTTPError: Error, LocalizedError {
    let status: Int
    let retryAfter: TimeInterval?
    var errorDescription: String? { "HTTP \(status)" }
}

/// Parse an HTTP `Retry-After` header. It may be a delay in seconds ("120") or
/// an absolute HTTP-date ("Wed, 21 Oct 2026 07:28:00 GMT"). Returns the number
/// of seconds to wait, or nil if absent/unparseable.
func parseRetryAfter(_ value: String?) -> TimeInterval? {
    guard let v = value?.trimmingCharacters(in: .whitespaces), !v.isEmpty else { return nil }
    if let secs = Double(v) { return max(0, secs) }
    let fmt = DateFormatter()
    fmt.locale = Locale(identifier: "en_US_POSIX")
    fmt.timeZone = TimeZone(identifier: "GMT")
    fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
    if let date = fmt.date(from: v) { return max(0, date.timeIntervalSince(Date())) }
    return nil
}

func fetchAnthropicUsage(token: String, completion: @escaping (Result<ProviderUsage, Error>) -> Void) {
    var req = URLRequest(url: URL(string: USAGE_URL)!)
    req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
    URLSession.shared.dataTask(with: req) { data, resp, err in
        if let err = err { completion(.failure(err)); return }
        guard let http = resp as? HTTPURLResponse else {
            completion(.failure(CredError.badFormat)); return
        }
        if http.statusCode == 401 {
            completion(.failure(HTTPError(status: 401, retryAfter: nil))); return
        }
        guard (200...299).contains(http.statusCode) else {
            // e.g. 429 rate limit, 5xx — a real failure, not empty data. Capture
            // the server's Retry-After so the caller can back off precisely.
            let ra = parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            completion(.failure(HTTPError(status: http.statusCode, retryAfter: ra))); return
        }
        guard let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            completion(.failure(CredError.badFormat)); return
        }
        // Prefer top-level five_hour / seven_day; fall back to limits[].
        var session = parseLimit(obj["five_hour"] as? [String: Any])
        var weeklyAll = parseLimit(obj["seven_day"] as? [String: Any])
        var weeklyScoped = parseLimit(obj["seven_day_sonnet"] as? [String: Any])
            ?? parseLimit(obj["seven_day_opus"] as? [String: Any])
        var scopedName: String? = (obj["seven_day_opus"] != nil && !(obj["seven_day_opus"] is NSNull)) ? "Opus" : "Sonnet"

        if let limits = obj["limits"] as? [[String: Any]] {
            for l in limits {
                let kind = l["kind"] as? String
                let lim = parseLimit(l)
                if kind == "session", session == nil { session = lim }
                if kind == "weekly_all", weeklyAll == nil { weeklyAll = lim }
                if kind == "weekly_scoped" {
                    if weeklyScoped == nil { weeklyScoped = lim }
                    if let scope = l["scope"] as? [String: Any],
                       let model = scope["model"] as? [String: Any],
                       let name = model["display_name"] as? String {
                        scopedName = name
                    }
                }
            }
        }
        // A 200 with neither bucket present is not a usable update — don't render 0%.
        guard session != nil || weeklyAll != nil else {
            completion(.failure(NSError(domain: "parse", code: -2,
                userInfo: [NSLocalizedDescriptionKey: "empty usage response"]))); return
        }
        var buckets: [Bucket] = []
        if let s = session { buckets.append(Bucket(label: "Session", limit: s)) }
        if let w = weeklyAll { buckets.append(Bucket(label: "Weekly (all)", limit: w)) }
        if let ws = weeklyScoped {
            buckets.append(Bucket(label: "Weekly (\(scopedName ?? "scoped"))", limit: ws))
        }
        // The usage endpoint doesn't name the account, so fall back to the plan
        // recorded on the credential itself.
        let plan = (obj["subscription_type"] as? String)
            ?? (obj["rate_limit_tier"] as? String)
        completion(.success(ProviderUsage(provider: .anthropic,
                                          buckets: buckets,
                                          headline: session ?? weeklyAll,
                                          credit: parseCredit(obj),
                                          creditLabel: "Credits (monthly)",
                                          note: nil,
                                          accountLabel: plan.map { "plan: \($0)" })))
    }.resume()
}

// MARK: - ChatGPT (Codex) credentials

/// Codex keeps its OAuth tokens as plaintext JSON at ~/.codex/auth.json — the
/// same file the ChatGPT desktop app and the `codex` CLI use.
///
/// We only ever READ it. Those tools own the refresh cycle, and a botched write
/// here would sign the user out of Codex entirely, so when the token has expired
/// we say so rather than trying to renew it. Opening ChatGPT or running `codex`
/// refreshes the file and we pick it up on the next poll.
struct CodexAuth {
    let accessToken: String
    let accountId: String?
    let expiresAt: Date?

    var isExpired: Bool {
        guard let e = expiresAt else { return false }   // unknown expiry: try anyway
        return Date() >= e.addingTimeInterval(-60)      // 60s slack
    }
}

/// Read the `exp` claim out of a JWT *without* verifying the signature. We only
/// need to know whether a call is worth making; the server is the real authority.
func jwtExpiry(_ token: String) -> Date? {
    let parts = token.split(separator: ".")
    guard parts.count >= 2 else { return nil }
    var b64 = String(parts[1])
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    guard let data = Data(base64Encoded: b64),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let exp = (obj["exp"] as? NSNumber)?.doubleValue else { return nil }
    return Date(timeIntervalSince1970: exp)
}

/// nil when Codex/ChatGPT isn't signed in on this Mac — in which case we simply
/// don't show a ChatGPT section at all.
func codexAuthPath() -> String { Settings.customPath(.openai) ?? CODEX_AUTH_PATH }

func readCodexAuth() -> CodexAuth? {
    guard let data = FileManager.default.contents(atPath: codexAuthPath()),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let tokens = obj["tokens"] as? [String: Any],
          let access = tokens["access_token"] as? String, !access.isEmpty else { return nil }
    return CodexAuth(accessToken: access,
                     accountId: tokens["account_id"] as? String,
                     expiresAt: jwtExpiry(access))
}

// MARK: - ChatGPT usage fetch

/// Name a rate-limit window from its length, since the API gives us seconds
/// rather than a label: 18000 → "5-hour", 604800 → "Weekly", 2592000 → "Monthly".
func windowLabel(_ seconds: Int) -> String {
    if seconds <= 0 { return "Usage" }
    if seconds < 3600 { return "\(max(1, seconds / 60))-minute" }
    if seconds == 86_400 { return "Daily" }
    if seconds == 604_800 { return "Weekly" }
    if seconds >= 2_592_000 && seconds <= 2_678_400 { return "Monthly" }
    if seconds < 86_400 { return "\(seconds / 3600)-hour" }
    return "\(seconds / 86_400)-day"
}

func parseOpenAIWindow(_ d: [String: Any]?, fallbackLabel: String? = nil) -> Bucket? {
    guard let d = d,
          let pct = (d["used_percent"] as? NSNumber)?.doubleValue else { return nil }
    var reset: Date?
    if let at = (d["reset_at"] as? NSNumber)?.doubleValue, at > 0 {
        reset = Date(timeIntervalSince1970: at)
    } else if let after = (d["reset_after_seconds"] as? NSNumber)?.doubleValue {
        reset = Date().addingTimeInterval(after)
    }
    let secs = (d["limit_window_seconds"] as? NSNumber)?.intValue ?? -1
    return Bucket(label: fallbackLabel ?? windowLabel(secs),
                  limit: Limit(percent: Int(pct.rounded()), resetsAt: reset))
}

/// ChatGPT exposes a credit balance but no cap we can derive a percentage from,
/// so it becomes a plain text line rather than a bar.
func openAICreditNote(_ obj: [String: Any]) -> String? {
    guard let c = obj["credits"] as? [String: Any] else { return nil }
    if (c["unlimited"] as? Bool) == true { return "Credits: unlimited" }
    guard (c["has_credits"] as? Bool) == true else { return nil }
    guard let balance = (c["balance"] as? NSNumber)?.doubleValue else { return nil }
    let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = 2
    let amount = f.string(from: NSNumber(value: balance)) ?? "\(balance)"
    return "Credits: \(amount) remaining"
}

func fetchOpenAIUsage(_ auth: CodexAuth,
                      completion: @escaping (Result<ProviderUsage, Error>) -> Void) {
    var req = URLRequest(url: URL(string: OPENAI_USAGE_URL)!)
    req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
    if let acct = auth.accountId, !acct.isEmpty {
        req.setValue(acct, forHTTPHeaderField: "ChatGPT-Account-Id")
    }
    URLSession.shared.dataTask(with: req) { data, resp, err in
        if let err = err { completion(.failure(err)); return }
        guard let http = resp as? HTTPURLResponse else {
            completion(.failure(CredError.badFormat)); return
        }
        if http.statusCode == 401 {
            completion(.failure(HTTPError(status: 401, retryAfter: nil))); return
        }
        guard (200...299).contains(http.statusCode) else {
            let ra = parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            completion(.failure(HTTPError(status: http.statusCode, retryAfter: ra))); return
        }
        guard let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            completion(.failure(CredError.badFormat)); return
        }
        let rl = obj["rate_limit"] as? [String: Any]
        var buckets: [Bucket] = []
        if let b = parseOpenAIWindow(rl?["primary_window"] as? [String: Any]) { buckets.append(b) }
        if let b = parseOpenAIWindow(rl?["secondary_window"] as? [String: Any]) { buckets.append(b) }
        if let b = parseOpenAIWindow(obj["code_review_rate_limit"] as? [String: Any],
                                     fallbackLabel: "Code review") { buckets.append(b) }
        // A 200 with no window at all isn't a usable update — don't render 0%.
        guard !buckets.isEmpty else {
            completion(.failure(NSError(domain: "parse", code: -2,
                userInfo: [NSLocalizedDescriptionKey: "empty usage response"]))); return
        }
        let email = obj["email"] as? String
        let plan = obj["plan_type"] as? String
        let account = [email, plan.map { "plan: \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
        completion(.success(ProviderUsage(provider: .openai,
                                          buckets: buckets,
                                          headline: buckets.first?.limit,
                                          credit: nil,
                                          creditLabel: "Credits",
                                          note: openAICreditNote(obj),
                                          accountLabel: account.isEmpty ? nil : account)))
    }.resume()
}

// MARK: - GitHub Copilot credentials

/// A GitHub OAuth token plus where it came from (for the settings pane).
///
/// Like Codex, these are READ only: GitHub tokens from the CLI and the editor
/// plugins don't expire on a timer, and their owners manage them. A revoked
/// token is reported, never replaced.
struct GitHubAuth {
    let token: String
    let source: String
}

/// Pull a token out of a credential file. Understands the Copilot editor
/// plugins' apps.json / hosts.json ({"github.com…": {"oauth_token": …}}), the
/// GitHub CLI's hosts.yml (`oauth_token: …`), and a bare token on its own.
func parseGitHubTokenFile(_ text: String) -> String? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    if let data = trimmed.data(using: .utf8),
       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
        // Prefer github.com entries over GitHub Enterprise hosts.
        let entries = obj.sorted { a, b in
            a.key.hasPrefix("github.com") && !b.key.hasPrefix("github.com")
        }
        for (_, v) in entries {
            if let d = v as? [String: Any], let t = d["oauth_token"] as? String, !t.isEmpty { return t }
        }
        return nil
    }
    // gh hosts.yml: only present when gh was set to store tokens in plaintext.
    for line in trimmed.components(separatedBy: .newlines) {
        let l = line.trimmingCharacters(in: .whitespaces)
        if l.hasPrefix("oauth_token:") {
            let t = l.dropFirst("oauth_token:".count).trimmingCharacters(in: .whitespaces)
            if !t.isEmpty { return t }
        }
    }
    if !trimmed.isEmpty, !trimmed.contains(where: { $0.isWhitespace || $0 == ":" }) { return trimmed }
    return nil
}

/// The GitHub CLI stores its token through go-keyring, which may wrap the value
/// as "go-keyring-base64:<b64>" or "go-keyring-encoded:<hex>".
func decodeGoKeyring(_ v: String) -> String {
    if v.hasPrefix("go-keyring-base64:"),
       let d = Data(base64Encoded: String(v.dropFirst("go-keyring-base64:".count))),
       let s = String(data: d, encoding: .utf8) { return s }
    if v.hasPrefix("go-keyring-encoded:") {
        let hex = Array(v.dropFirst("go-keyring-encoded:".count))
        var bytes: [UInt8] = []
        var i = 0
        while i + 1 < hex.count, let b = UInt8(String(hex[i...i + 1]), radix: 16) { bytes.append(b); i += 2 }
        if let s = String(bytes: bytes, encoding: .utf8) { return s }
    }
    return v
}

/// nil when neither a Copilot editor plugin nor the GitHub CLI is signed in —
/// in which case we don't show a Copilot section at all. Order: a custom path,
/// then the Copilot plugins' own token, then the GitHub CLI's.
func readGitHubAuth() -> GitHubAuth? {
    if let path = Settings.customPath(.copilot) {
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8),
              let t = parseGitHubTokenFile(text) else { return nil }
        return GitHubAuth(token: t, source: path)
    }
    for name in ["apps.json", "hosts.json"] {
        let path = (COPILOT_CONFIG_DIR as NSString).appendingPathComponent(name)
        if let data = FileManager.default.contents(atPath: path),
           let text = String(data: data, encoding: .utf8),
           let t = parseGitHubTokenFile(text) {
            return GitHubAuth(token: t, source: path)
        }
    }
    let (code, out, _) = runProcess("/usr/bin/security",
        ["find-generic-password", "-s", GH_KEYCHAIN_SERVICE, "-w"])
    if code == 0 {
        let t = decodeGoKeyring(out.trimmingCharacters(in: .whitespacesAndNewlines))
        if !t.isEmpty { return GitHubAuth(token: t, source: "Keychain · \(GH_KEYCHAIN_SERVICE) (GitHub CLI)") }
    }
    if let data = FileManager.default.contents(atPath: GH_HOSTS_PATH),
       let text = String(data: data, encoding: .utf8),
       let t = parseGitHubTokenFile(text) {
        return GitHubAuth(token: t, source: GH_HOSTS_PATH)
    }
    return nil
}

/// Where the Copilot token would be read from, for display in settings.
func copilotSource() -> String {
    readGitHubAuth()?.source ?? Settings.customPath(.copilot)
        ?? "\(COPILOT_CONFIG_DIR) or GitHub CLI"
}

// MARK: - GitHub Copilot usage fetch

/// The token is valid but the account has no Copilot (or no metered quota) —
/// treated like "not signed in", so a plain `gh` user sees no Copilot section.
struct CopilotNotEnabled: Error {}

/// Parse "2026-12-01T00:00:00.000Z", or the date-only "2026-12-01" (UTC).
func parseCopilotReset(_ obj: [String: Any]) -> Date? {
    if let d = parseDate(obj["quota_reset_date_utc"]) { return d }
    for key in ["quota_reset_date", "limited_user_reset_date"] {
        guard let s = obj[key] as? String else { continue }
        if let d = parseDate(s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd"
        if let d = f.date(from: s) { return d }
    }
    return nil
}

func copilotLabel(_ id: String) -> String {
    switch id {
    case "premium_interactions": return "Premium requests"
    case "chat":                 return "Chat"
    case "completions":          return "Completions"
    default:                     return id.replacingOccurrences(of: "_", with: " ").capitalized
    }
}

func fmtCount(_ n: Double) -> String {
    let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = 0
    return f.string(from: NSNumber(value: n)) ?? "\(Int(n))"
}

/// Turn the /copilot_internal/user response into bars: one per metered quota
/// (premium requests, chat, completions), skipping unlimited ones. nil when
/// nothing is metered — no Copilot, or a plan where everything is unlimited.
func parseCopilotUsage(_ obj: [String: Any]) -> ProviderUsage? {
    let reset = parseCopilotReset(obj)
    var buckets: [Bucket] = []
    var overage: [String] = []

    if let snaps = obj["quota_snapshots"] as? [String: Any] {
        // Fixed order so the menu doesn't reshuffle between polls.
        let known = ["premium_interactions", "chat", "completions"]
        let ids = known.filter { snaps[$0] != nil } + snaps.keys.filter { !known.contains($0) }.sorted()
        for id in ids {
            guard let q = snaps[id] as? [String: Any] else { continue }
            // Unlimited buckets (e.g. chat on paid plans) and ones the plan
            // doesn't include (entitlement 0) have nothing to draw.
            if (q["unlimited"] as? Bool) == true { continue }
            guard let ent = (q["entitlement"] as? NSNumber)?.doubleValue, ent > 0 else { continue }
            let remaining = (q["remaining"] as? NSNumber)?.doubleValue
                ?? (q["quota_remaining"] as? NSNumber)?.doubleValue ?? ent
            let pctLeft = (q["percent_remaining"] as? NSNumber)?.doubleValue
                ?? remaining / ent * 100
            let used = max(0, ent - remaining)
            var bucketReset = reset
            if let at = (q["quota_reset_at"] as? NSNumber)?.doubleValue, at > 0 {
                bucketReset = Date(timeIntervalSince1970: at)
            }
            buckets.append(Bucket(label: copilotLabel(id),
                                  limit: Limit(percent: Int((100 - pctLeft).rounded()), resetsAt: bucketReset),
                                  detail: "\(fmtCount(used))/\(fmtCount(ent)) used"))
            if let o = (q["overage_count"] as? NSNumber)?.doubleValue, o > 0 {
                overage.append("\(fmtCount(o)) \(copilotLabel(id).lowercased())")
            }
        }
    } else if let monthly = obj["monthly_quotas"] as? [String: Any],
              let left = obj["limited_user_quotas"] as? [String: Any] {
        // Older Copilot Free shape: totals and remaining counts, no percentages.
        for id in ["chat", "completions"] {
            guard let ent = (monthly[id] as? NSNumber)?.doubleValue, ent > 0 else { continue }
            let remaining = (left[id] as? NSNumber)?.doubleValue ?? ent
            let used = max(0, ent - remaining)
            buckets.append(Bucket(label: copilotLabel(id),
                                  limit: Limit(percent: Int((used / ent * 100).rounded()), resetsAt: reset),
                                  detail: "\(fmtCount(used))/\(fmtCount(ent)) used"))
        }
    }
    // No buckets: either no Copilot, or a plan with nothing metered (all unlimited).
    guard !buckets.isEmpty else { return nil }
    let login = obj["login"] as? String
    let plan = (obj["copilot_plan"] as? String) ?? (obj["access_type_sku"] as? String)
    let account = [login, plan.map { "plan: \($0)" }].compactMap { $0 }.joined(separator: " · ")
    return ProviderUsage(provider: .copilot,
                         buckets: buckets,
                         headline: buckets.first?.limit,
                         credit: nil,
                         creditLabel: "",
                         note: overage.isEmpty ? nil : "Overage: \(overage.joined(separator: ", "))",
                         accountLabel: account.isEmpty ? nil : account)
}

func fetchCopilotUsage(_ auth: GitHubAuth,
                       completion: @escaping (Result<ProviderUsage, Error>) -> Void) {
    var req = URLRequest(url: URL(string: COPILOT_USAGE_URL)!)
    req.setValue("token \(auth.token)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Accept")
    URLSession.shared.dataTask(with: req) { data, resp, err in
        if let err = err { completion(.failure(err)); return }
        guard let http = resp as? HTTPURLResponse else {
            completion(.failure(CredError.badFormat)); return
        }
        if http.statusCode == 401 {
            completion(.failure(HTTPError(status: 401, retryAfter: nil))); return
        }
        // 403/404: a valid GitHub login without Copilot. GitHub also answers a
        // primary rate limit with 403, so only treat it as "no Copilot" when the
        // rate-limit headers don't say we're out of requests.
        if http.statusCode == 404 ||
           (http.statusCode == 403 && http.value(forHTTPHeaderField: "x-ratelimit-remaining") != "0") {
            completion(.failure(CopilotNotEnabled())); return
        }
        guard (200...299).contains(http.statusCode) else {
            var ra = parseRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            if ra == nil, let reset = (http.value(forHTTPHeaderField: "x-ratelimit-reset")).flatMap(Double.init) {
                ra = max(0, reset - Date().timeIntervalSince1970)
            }
            // Report a primary rate limit (403 + remaining 0) as a 429 so it backs off.
            let status = http.statusCode == 403 ? 429 : http.statusCode
            completion(.failure(HTTPError(status: status, retryAfter: ra))); return
        }
        guard let data = data,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            completion(.failure(CredError.badFormat)); return
        }
        guard let usage = parseCopilotUsage(obj) else {
            completion(.failure(CopilotNotEnabled())); return
        }
        completion(.success(usage))
    }.resume()
}

// MARK: - Formatting

/// Compact relative reset for the menu bar title, e.g. "4h12m", "37m", "2d3h".
func compactReset(_ date: Date?) -> String {
    guard let date = date else { return "—" }
    let delta = date.timeIntervalSince(Date())
    if delta <= 0 { return "now" }
    let hours = Int(delta) / 3600
    let mins = (Int(delta) % 3600) / 60
    if hours >= 24 { return "\(hours / 24)d\(hours % 24)h" }
    if hours > 0 { return "\(hours)h\(mins)m" }
    return "\(mins)m"
}

func fmtReset(_ date: Date?) -> String {
    guard let date = date else { return "—" }
    let now = Date()
    let delta = date.timeIntervalSince(now)
    let df = DateFormatter()
    df.locale = Locale.current
    if delta < 0 { return "resetting…" }
    // Relative + absolute clock time.
    let hours = Int(delta) / 3600
    let mins = (Int(delta) % 3600) / 60
    var rel: String
    if hours >= 24 {
        let days = hours / 24
        let rh = hours % 24
        rel = "\(days)d \(rh)h"
    } else if hours > 0 {
        rel = "\(hours)h \(mins)m"
    } else {
        rel = "\(mins)m"
    }
    if Calendar.current.isDateInToday(date) {
        df.dateFormat = "h:mm a"
    } else {
        df.dateFormat = "EEE h:mm a"
    }
    return "in \(rel) (\(df.string(from: date)))"
}

/// Format a minor-unit money amount (e.g. 429, exp 2 → "$4.29") using the
/// currency's locale-appropriate symbol.
func fmtMoney(_ minor: Int, currency: String, exponent: Int) -> String {
    let value = Double(minor) / pow(10.0, Double(exponent))
    let f = NumberFormatter()
    f.numberStyle = .currency
    f.currencyCode = currency
    f.maximumFractionDigits = exponent
    f.minimumFractionDigits = exponent
    return f.string(from: NSNumber(value: value)) ?? "\(value) \(currency)"
}

// MARK: - Notifications

func postNotification(title: String, body: String) {
    func esc(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
         .replacingOccurrences(of: "\"", with: "\\\"")
    }
    let script = "display notification \"\(esc(body))\" with title \"\(esc(title))\" sound name \"default\""
    _ = runProcess("/usr/bin/osascript", ["-e", script])
}

// MARK: - Tip Jar / Donations

// Where the "tip" buttons link. Replace the URLs with your real donation pages;
// delete a row to hide that button, or leave DONATION_LINKS empty to disable the
// tip jar entirely. Distributed outside the Mac App Store, so these open in the
// browser (StoreKit in-app purchases require App Store distribution).
let DONATION_LINKS: [(label: String, url: String)] = [
    ("☕️  Buy me a coffee", "https://buymeacoffee.com/stavrop"),
]

/// A small, skippable "support this app" window shown on launch until the user
/// opts out. Always reopenable from the menu.
final class TipJarController: NSObject {
    static let suppressKey = "tipjar.dontShowAgain"
    private var window: NSWindow?

    static var isSuppressed: Bool { UserDefaults.standard.bool(forKey: suppressKey) }

    /// Shown automatically at launch unless disabled or the user opted out.
    func showIfNeeded() {
        guard !DONATION_LINKS.isEmpty, !TipJarController.isSuppressed else { return }
        show()
    }

    /// Shown on demand (menu item) regardless of the opt-out flag.
    func show() {
        NSApp.activate(ignoringOtherApps: true)
        if let w = window { w.center(); w.makeKeyAndOrderFront(nil); return }

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.edgeInsets = NSEdgeInsets(top: 24, left: 28, bottom: 20, right: 28)
        stack.translatesAutoresizingMaskIntoConstraints = false

        let title = NSTextField(labelWithString: "Enjoying AI Usage Monitor?")
        title.font = .boldSystemFont(ofSize: 16)
        stack.addArrangedSubview(title)

        let body = NSTextField(wrappingLabelWithString:
            "It's free and open source. If it earns a spot in your menu bar, two "
            + "small things help more than you'd think — a ⭐️ on GitHub (it's how "
            + "others find it) and, if you like, a small coffee. Thank you! 🙏")
        body.alignment = .center
        body.preferredMaxLayoutWidth = 340
        stack.addArrangedSubview(body)

        let starBtn = NSButton(title: "⭐️  Star on GitHub", target: self, action: #selector(openStar))
        starBtn.bezelStyle = .rounded
        starBtn.controlSize = .large
        stack.addArrangedSubview(starBtn)

        for (i, link) in DONATION_LINKS.enumerated() {
            let b = NSButton(title: link.label, target: self, action: #selector(openLink(_:)))
            b.tag = i
            b.bezelStyle = .rounded
            b.controlSize = .large
            stack.addArrangedSubview(b)
        }

        let bottom = NSStackView()
        bottom.orientation = .horizontal
        bottom.spacing = 12
        bottom.addArrangedSubview(NSButton(title: "Maybe later", target: self, action: #selector(dismissWindow)))
        bottom.addArrangedSubview(NSButton(title: "Don't show again", target: self, action: #selector(dontShowAgain)))
        stack.setCustomSpacing(20, after: stack.arrangedSubviews.last!)
        stack.addArrangedSubview(bottom)

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])

        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 320),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "Support"
        win.contentView = container
        win.isReleasedWhenClosed = false
        win.center()
        window = win
        win.makeKeyAndOrderFront(nil)
    }

    @objc private func openLink(_ sender: NSButton) {
        guard DONATION_LINKS.indices.contains(sender.tag),
              let url = URL(string: DONATION_LINKS[sender.tag].url) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc private func openStar() {
        if let url = URL(string: GITHUB_URL) { NSWorkspace.shared.open(url) }
    }

    @objc private func dismissWindow() { window?.close() }

    @objc private func dontShowAgain() {
        UserDefaults.standard.set(true, forKey: TipJarController.suppressKey)
        window?.close()
    }
}

// MARK: - Usage row (custom menu view with a colored bar)

/// A menu row for one usage bucket: label + percent on top, a rounded colored
/// progress bar below, and the reset time as subtext. Colors ramp with severity
/// (green → amber → red) so a nearly-exhausted bucket reads at a glance.
final class UsageRowView: NSView {
    private let label: String
    private let percent: Int
    private let resetText: String

    init(label: String, percent: Int, resetText: String) {
        self.label = label
        self.percent = max(0, min(100, percent))
        self.resetText = resetText
        super.init(frame: NSRect(x: 0, y: 0, width: 268, height: 52))
        autoresizingMask = [.width]
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) not used") }

    override var isFlipped: Bool { true }

    private func severityColors() -> (fillStart: NSColor, fillEnd: NSColor, text: NSColor) {
        if percent >= Settings.alertThreshold {
            return (NSColor(srgbRed: 1.00, green: 0.48, blue: 0.42, alpha: 1),
                    NSColor(srgbRed: 1.00, green: 0.30, blue: 0.43, alpha: 1),
                    NSColor(srgbRed: 0.95, green: 0.33, blue: 0.40, alpha: 1))
        } else if percent >= 50 {
            return (NSColor(srgbRed: 1.00, green: 0.82, blue: 0.40, alpha: 1),
                    NSColor(srgbRed: 0.96, green: 0.64, blue: 0.35, alpha: 1),
                    NSColor(srgbRed: 0.86, green: 0.56, blue: 0.15, alpha: 1))
        } else {
            return (NSColor(srgbRed: 0.22, green: 0.85, blue: 0.54, alpha: 1),
                    NSColor(srgbRed: 0.18, green: 0.77, blue: 0.71, alpha: 1),
                    NSColor(srgbRed: 0.15, green: 0.66, blue: 0.44, alpha: 1))
        }
    }

    override func draw(_ dirtyRect: NSRect) {
        let padL: CGFloat = 14, padR: CGFloat = 14
        let w = bounds.width
        let colors = severityColors()

        // Label (top-left)
        let labelAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 13, weight: .semibold),
            .foregroundColor: NSColor.labelColor,
        ]
        (label as NSString).draw(at: NSPoint(x: padL, y: 7), withAttributes: labelAttrs)

        // Percent (top-right), tinted to match severity
        let pctAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .bold),
            .foregroundColor: colors.text,
        ]
        let pctStr = "\(percent)%" as NSString
        let pctSize = pctStr.size(withAttributes: pctAttrs)
        pctStr.draw(at: NSPoint(x: w - padR - pctSize.width, y: 7), withAttributes: pctAttrs)

        // Bar track
        let barH: CGFloat = 6, barY: CGFloat = 26
        let track = NSRect(x: padL, y: barY, width: w - padL - padR, height: barH)
        NSColor.tertiaryLabelColor.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: track, xRadius: barH / 2, yRadius: barH / 2).fill()

        // Bar fill (rounded, gradient), clipped to its own rounded rect
        let fillW = track.width * CGFloat(percent) / 100.0
        if fillW > 0.5 {
            let fillRect = NSRect(x: track.minX, y: track.minY, width: max(fillW, barH), height: barH)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: fillRect, xRadius: barH / 2, yRadius: barH / 2).addClip()
            NSGradient(starting: colors.fillStart, ending: colors.fillEnd)?.draw(in: fillRect, angle: 0)
            NSGraphicsContext.restoreGraphicsState()
        }

        // Reset subtext
        let subAttrs: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 11),
            .foregroundColor: NSColor.secondaryLabelColor,
        ]
        (resetText as NSString).draw(at: NSPoint(x: padL, y: 35), withAttributes: subAttrs)
    }
}

// MARK: - Settings window

/// Small preferences window. It doesn't sign anyone in — credentials come from
/// Claude Code and ChatGPT/Codex — so its job is to show what was detected, let
/// you hide a provider you don't care about, and point at a non-default
/// credential location when someone's setup isn't in the usual place.
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    /// Called whenever a value changes, so the app can re-apply it immediately.
    var onChange: (() -> Void)?

    private var statusLabels: [ProviderID: NSTextField] = [:]
    private var sourceLabels: [ProviderID: NSTextField] = [:]
    private var accountLabels: [ProviderID: NSTextField] = [:]
    private var intervalField: NSTextField!
    private var thresholdField: NSTextField!

    convenience init() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 500),
                         styleMask: [.titled, .closable],
                         backing: .buffered, defer: false)
        w.title = "AI Usage Monitor Settings"
        w.isReleasedWhenClosed = false
        self.init(window: w)
        w.delegate = self
        w.contentView = buildBody()
        w.center()
    }

    private func label(_ text: String, size: CGFloat = NSFont.systemFontSize,
                       color: NSColor = .labelColor, bold: Bool = false) -> NSTextField {
        let l = NSTextField(labelWithString: text)
        l.font = bold ? NSFont.boldSystemFont(ofSize: size) : NSFont.systemFont(ofSize: size)
        l.textColor = color
        l.lineBreakMode = .byTruncatingMiddle
        return l
    }

    private func buildBody() -> NSView {
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 18, right: 20)
        stack.translatesAutoresizingMaskIntoConstraints = false

        stack.addArrangedSubview(label("Providers", size: 13, bold: true))
        for id in ProviderID.allCases { stack.addArrangedSubview(providerBlock(id)) }

        let sep = NSBox(); sep.boxType = .separator
        sep.translatesAutoresizingMaskIntoConstraints = false
        stack.addArrangedSubview(sep)
        sep.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -40).isActive = true

        // Refresh interval
        intervalField = NSTextField(string: "\(Settings.refreshIntervalMinutes)")
        intervalField.alignment = .right
        intervalField.target = self; intervalField.action = #selector(commitNumbers)
        intervalField.translatesAutoresizingMaskIntoConstraints = false
        intervalField.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let ir = NSStackView(views: [label("Refresh every"), intervalField, label("minutes")])
        ir.orientation = .horizontal; ir.spacing = 8
        stack.addArrangedSubview(ir)

        // Alert threshold
        thresholdField = NSTextField(string: "\(Settings.alertThreshold)")
        thresholdField.alignment = .right
        thresholdField.target = self; thresholdField.action = #selector(commitNumbers)
        thresholdField.translatesAutoresizingMaskIntoConstraints = false
        thresholdField.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let tr = NSStackView(views: [label("Notify when a bucket reaches"), thresholdField, label("%")])
        tr.orientation = .horizontal; tr.spacing = 8
        stack.addArrangedSubview(tr)

        let hint = label("Credentials come from Claude Code, the ChatGPT app / Codex CLI, and a "
                       + "Copilot editor plugin or the GitHub CLI. This app never signs you in and "
                       + "never writes ~/.codex/auth.json or your GitHub login.",
                         size: 11, color: .secondaryLabelColor)
        hint.lineBreakMode = .byWordWrapping
        hint.usesSingleLineMode = false
        hint.preferredMaxLayoutWidth = 400
        stack.addArrangedSubview(hint)

        let container = NSView()
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: container.bottomAnchor),
        ])
        return container
    }

    private func providerBlock(_ id: ProviderID) -> NSView {
        let box = NSStackView()
        box.orientation = .vertical
        box.alignment = .leading
        box.spacing = 2

        let check = NSButton(checkboxWithTitle: id.displayName, target: self, action: #selector(toggleProvider(_:)))
        check.state = Settings.isEnabled(id) ? .on : .off
        check.tag = ProviderID.allCases.firstIndex(of: id) ?? 0
        check.font = NSFont.systemFont(ofSize: 13)

        let status = label("", size: 11)
        statusLabels[id] = status
        let head = NSStackView(views: [check, status])
        head.orientation = .horizontal; head.spacing = 8
        box.addArrangedSubview(head)

        let source = label("", size: 11, color: .secondaryLabelColor)
        source.preferredMaxLayoutWidth = 400
        sourceLabels[id] = source
        box.addArrangedSubview(source)

        let account = label("", size: 11, color: .secondaryLabelColor)
        accountLabels[id] = account
        box.addArrangedSubview(account)

        let choose = NSButton(title: "Custom path…", target: self, action: #selector(chooseTapped(_:)))
        choose.bezelStyle = .rounded
        choose.controlSize = .small
        choose.tag = ProviderID.allCases.firstIndex(of: id) ?? 0
        let clear = NSButton(title: "Use default", target: self, action: #selector(clearTapped(_:)))
        clear.bezelStyle = .rounded
        clear.controlSize = .small
        clear.tag = choose.tag
        let row = NSStackView(views: [choose, clear])
        row.orientation = .horizontal; row.spacing = 6
        box.addArrangedSubview(row)

        return box
    }

    /// Re-read detection state. Called on open and after any change, so the dots
    /// reflect reality rather than whatever was true when the window was built.
    func refreshStatus() {
        for id in ProviderID.allCases {
            let detected: Bool
            let source: String
            switch id {
            case .anthropic:
                detected = (try? readCredentials()) != nil
                source = anthropicSource()
            case .openai:
                detected = readCodexAuth() != nil
                source = codexAuthPath()
            case .copilot:
                detected = readGitHubAuth() != nil
                source = copilotSource()
            }
            let enabled = Settings.isEnabled(id)
            let sl = statusLabels[id]
            if !enabled {
                sl?.stringValue = "○ disabled"
                sl?.textColor = .tertiaryLabelColor
            } else if detected {
                sl?.stringValue = "● detected"
                sl?.textColor = .systemGreen
            } else {
                sl?.stringValue = "○ not signed in"
                sl?.textColor = .secondaryLabelColor
            }
            sourceLabels[id]?.stringValue = source
            accountLabels[id]?.stringValue = Settings.accountLabel(id) ?? ""
        }
    }

    func show() {
        refreshStatus()
        intervalField.stringValue = "\(Settings.refreshIntervalMinutes)"
        thresholdField.stringValue = "\(Settings.alertThreshold)"
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }

    private func provider(for tag: Int) -> ProviderID {
        ProviderID.allCases[min(max(0, tag), ProviderID.allCases.count - 1)]
    }

    @objc private func toggleProvider(_ sender: NSButton) {
        Settings.setEnabled(provider(for: sender.tag), sender.state == .on)
        refreshStatus(); onChange?()
    }

    @objc private func chooseTapped(_ sender: NSButton) {
        let id = provider(for: sender.tag)
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        switch id {
        case .anthropic: panel.message = "Choose a JSON file holding the Claude credential."
        case .openai:    panel.message = "Choose the Codex auth.json to read (read-only)."
        case .copilot:   panel.message = "Choose a GitHub token file: Copilot apps.json/hosts.json, gh hosts.yml, or a bare token (read-only)."
        }
        panel.begin { [weak self] resp in
            guard resp == .OK, let url = panel.url else { return }
            Settings.setCustomPath(id, url.path)
            self?.refreshStatus(); self?.onChange?()
        }
    }

    @objc private func clearTapped(_ sender: NSButton) {
        Settings.setCustomPath(provider(for: sender.tag), nil)
        refreshStatus(); onChange?()
    }

    @objc private func commitNumbers() {
        if let v = Int(intervalField.stringValue) { Settings.refreshIntervalMinutes = v }
        if let v = Int(thresholdField.stringValue) { Settings.alertThreshold = v }
        intervalField.stringValue = "\(Settings.refreshIntervalMinutes)"
        thresholdField.stringValue = "\(Settings.alertThreshold)"
        onChange?()
    }

    func windowWillClose(_ notification: Notification) { commitNumbers() }
}

// MARK: - App

class AppDelegate: NSObject, NSApplicationDelegate {
    let tipJar = TipJarController()
    lazy var settingsWC: SettingsWindowController = {
        let wc = SettingsWindowController()
        wc.onChange = { [weak self] in self?.applySettings() }
        return wc
    }()
    var statusItem: NSStatusItem!
    var timer: Timer?
    var tickTimer: Timer?
    // Per-provider state. A provider only appears in these maps once it has
    // credentials on this Mac, so an unconfigured provider is silently absent
    // rather than shown as an error.
    var usageByProvider: [ProviderID: ProviderUsage] = [:]
    var errorByProvider: [ProviderID: String] = [:]
    var lastUpdated: Date?
    // Rate-limit backoff, tracked per provider: the services rate-limit
    // independently, so a 429 from one must not slow polling of the others.
    var backoffAttempt: [ProviderID: Int] = [:]
    var retryWork: [ProviderID: DispatchWorkItem] = [:]
    // Tracks the reset time we last alerted for, per bucket, so we fire once
    // per window and re-arm automatically after each reset.
    var alertedFor: [String: Date] = [:]

    func maybeAlert(_ provider: ProviderID, _ name: String, _ limit: Limit?) {
        guard let l = limit else { return }
        // Key by provider too, so identically-named buckets across providers
        // buckets can't suppress each other's notifications.
        let key = "\(provider.rawValue).\(name)"
        if l.percent < Settings.alertThreshold {
            // Below threshold: clear so a later crossing (e.g. unknown reset) re-fires.
            if l.resetsAt == nil { alertedFor[key] = nil }
            return
        }
        let windowKey = l.resetsAt ?? Date.distantFuture
        if alertedFor[key] == windowKey { return } // already alerted this window
        alertedFor[key] = windowKey
        postNotification(
            title: "\(provider.displayName) \(name) usage at \(l.percent)%",
            body: "Resets \(fmtReset(l.resetsAt))"
        )
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Settings.registerDefaults()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "AI Usage …"
        let menu = NSMenu()
        menu.autoenablesItems = false
        statusItem.menu = menu
        refresh()
        startPollTimer()
        // Lightweight, local: re-render the countdown each minute (no network).
        tickTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            self?.renderTitle()
        }
        // Gentle, skippable nudge on launch (until the user opts out).
        tipJar.showIfNeeded()
    }

    /// (Re)arm the poll timer at the interval currently configured.
    func startPollTimer() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: Settings.refreshInterval, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    /// Re-apply preferences after the settings window changes something: drop any
    /// provider that was just disabled, re-arm the timer at the new interval, and
    /// poll immediately so the effect is visible straight away.
    func applySettings() {
        for id in ProviderID.allCases where !Settings.isEnabled(id) {
            usageByProvider[id] = nil
            errorByProvider[id] = nil
            retryWork[id]?.cancel()
            retryWork[id] = nil
        }
        startPollTimer()
        rebuildMenu()
        renderTitle()
        refresh()
    }

    func setTitle(_ s: String) {
        DispatchQueue.main.async { self.statusItem.button?.title = s }
    }

    /// Render the menu bar title from the last known usage. Cheap and local — no
    /// network. With two providers this is "C 45% · G 7%"; with only one it keeps
    /// the original richer form including the reset countdown.
    func renderTitle() {
        let shown = ProviderID.allCases.compactMap { id -> (ProviderID, Limit)? in
            guard let u = usageByProvider[id], let h = u.headline else { return nil }
            return (id, h)
        }
        guard !shown.isEmpty else { return }
        if shown.count == 1 {
            let (_, h) = shown[0]
            setTitle("⛏ \(h.percent)% · \(compactReset(h.resetsAt))")
        } else {
            setTitle(shown.map { "\($0.0.badge) \($0.1.percent)%" }.joined(separator: " · "))
        }
    }

    /// Record a transient failure for ONE provider WITHOUT discarding its last
    /// good values, and without touching the other provider's numbers.
    func softError(_ provider: ProviderID, _ message: String) {
        DispatchQueue.main.async {
            self.errorByProvider[provider] = message
            if self.usageByProvider.isEmpty { self.setTitle("AI Usage ⚠️") }
            self.rebuildMenu()
        }
    }

    /// A provider with no credentials at all is simply "not configured" — hide it
    /// rather than showing a permanent error beside a working provider. But if it
    /// HAD been working, surface the loss instead of quietly dropping numbers.
    func noteMissing(_ provider: ProviderID, _ message: String) {
        DispatchQueue.main.async {
            if self.usageByProvider[provider] != nil {
                self.softError(provider, message)
            } else if self.errorByProvider[provider] != nil {
                self.errorByProvider[provider] = nil
                self.rebuildMenu()
            }
        }
    }

    /// Clear a provider's rate-limit backoff after a successful fetch.
    func clearBackoff(_ provider: ProviderID) {
        DispatchQueue.main.async {
            self.backoffAttempt[provider] = 0
            self.retryWork[provider]?.cancel()
            self.retryWork[provider] = nil
        }
    }

    /// Schedule a single retry for one provider after a 429/5xx. When the server
    /// sends Retry-After we wait AT LEAST that long (+ jitter) — never less, or
    /// we'd hammer the window and keep it armed. Without it, exponential backoff
    /// (30s, 60s, 120s, … capped at 30m) with jitter. An absolute 2h ceiling
    /// guards against an absurd server value. The steady poll timer keeps running
    /// underneath, so this only ever fetches sooner than the next scheduled poll.
    func scheduleBackoffRetry(_ provider: ProviderID, retryAfter: TimeInterval?, label: String) {
        DispatchQueue.main.async {
            let attempt = (self.backoffAttempt[provider] ?? 0) + 1
            self.backoffAttempt[provider] = attempt
            let hardCeiling: TimeInterval = 7200   // 2h absolute sanity bound
            let delay: TimeInterval
            if let ra = retryAfter {
                delay = min(hardCeiling, ra + Double.random(in: 0...15))
            } else {
                let expo = min(1800, 30 * pow(2.0, Double(attempt - 1)))
                delay = expo + Double.random(in: 0...(max(1, expo) * 0.25))
            }
            let secs = Int(delay.rounded())
            let pretty = secs >= 60 ? "\(secs / 60)m\(secs % 60)s" : "\(secs)s"
            self.softError(provider, "Rate-limited (\(label)); retrying in \(pretty)")
            self.retryWork[provider]?.cancel()
            let work = DispatchWorkItem { [weak self] in self?.refresh(provider) }
            self.retryWork[provider] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    /// Poll every provider. Each is independent: one being signed out, expired or
    /// rate-limited has no effect on the other.
    func refresh() {
        for id in ProviderID.allCases where Settings.isEnabled(id) { refresh(id) }
    }

    func refresh(_ provider: ProviderID) {
        guard Settings.isEnabled(provider) else { return }
        switch provider {
        case .anthropic: refreshAnthropic()
        case .openai:    refreshOpenAI()
        case .copilot:   refreshCopilot()
        }
    }

    func refreshAnthropic() {
        guard let creds = try? readCredentials() else {
            noteMissing(.anthropic, "No Claude credentials in keychain")
            return
        }
        if creds.isExpired {
            refreshToken(creds) { [weak self] updated in
                guard let self = self else { return }
                if let updated = updated {
                    self.loadAnthropic(token: updated.accessToken)
                } else {
                    self.softError(.anthropic, "Token expired — open Claude Code to refresh")
                }
            }
        } else {
            loadAnthropic(token: creds.accessToken)
        }
    }

    func refreshOpenAI() {
        guard let auth = readCodexAuth() else {
            noteMissing(.openai, "Not signed in to ChatGPT or Codex")
            return
        }
        // We never write auth.json, so an expired token is reported, not renewed —
        // opening ChatGPT or running `codex` refreshes it and we pick it up next poll.
        guard !auth.isExpired else {
            softError(.openai, "ChatGPT token expired — open ChatGPT to refresh")
            return
        }
        loadOpenAI(auth)
    }

    func refreshCopilot() {
        guard let auth = readGitHubAuth() else {
            noteMissing(.copilot, "Not signed in to GitHub Copilot or the GitHub CLI")
            return
        }
        fetchCopilotUsage(auth) { [weak self] result in
            guard let self = self else { return }
            if case .failure(let err) = result, err is CopilotNotEnabled {
                self.noteMissing(.copilot, "No metered Copilot quota on this GitHub account")
                return
            }
            self.handle(.copilot, result) {
                self.softError(.copilot, "GitHub auth failed — run `gh auth login` or re-sign in to Copilot")
            }
        }
    }

    /// Shared result handling. `onAuthFailure` runs for a 401, which each provider
    /// answers differently: Claude can re-mint a token, ChatGPT cannot.
    func handle(_ provider: ProviderID,
                _ result: Result<ProviderUsage, Error>,
                onAuthFailure: @escaping () -> Void) {
        switch result {
        case .success(let usage):
            clearBackoff(provider)
            DispatchQueue.main.async {
                self.usageByProvider[provider] = usage
                self.errorByProvider[provider] = nil
                Settings.setAccountLabel(provider, usage.accountLabel)
                self.lastUpdated = Date()
                self.renderTitle()
                for b in usage.buckets { self.maybeAlert(provider, b.label, b.limit) }
                self.rebuildMenu()
            }
        case .failure(let err):
            if let http = err as? HTTPError {
                if http.status == 401 { onAuthFailure(); return }
                // Rate-limited or a transient server error: keep the last-good
                // numbers on screen and retry on the server's schedule.
                if http.status == 429 || (500...599).contains(http.status) {
                    scheduleBackoffRetry(provider, retryAfter: http.retryAfter,
                                         label: "HTTP \(http.status)")
                    return
                }
            }
            softError(provider, "Last refresh failed: \((err as NSError).localizedDescription)")
        }
    }

    /// `allowRefresh` is false on the retry after a token refresh, so a token that
    /// is somehow still rejected fails once instead of looping.
    func loadAnthropic(token: String, allowRefresh: Bool = true) {
        fetchAnthropicUsage(token: token) { [weak self] result in
            guard let self = self else { return }
            self.handle(.anthropic, result) {
                guard allowRefresh, let creds = try? readCredentials() else {
                    self.softError(.anthropic, "Auth failed (401)")
                    return
                }
                refreshToken(creds) { updated in
                    if let updated = updated {
                        self.loadAnthropic(token: updated.accessToken, allowRefresh: false)
                    } else {
                        self.softError(.anthropic, "Auth failed (401)")
                    }
                }
            }
        }
    }

    func loadOpenAI(_ auth: CodexAuth) {
        fetchOpenAIUsage(auth) { [weak self] result in
            guard let self = self else { return }
            self.handle(.openai, result) {
                self.softError(.openai, "ChatGPT auth failed — open ChatGPT to refresh")
            }
        }
    }

    func rebuildMenu() {
        DispatchQueue.main.async {
            let menu = NSMenu()
            menu.autoenablesItems = false

            func header(_ title: String) {
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                menu.addItem(item)
            }

            func bucket(_ label: String, _ limit: Limit, _ detail: String?) {
                let item = NSMenuItem()
                item.isEnabled = false
                let reset = "resets \(fmtReset(limit.resetsAt))"
                item.view = UsageRowView(label: label, percent: limit.percent,
                                         resetText: detail.map { "\($0) · \(reset)" } ?? reset)
                menu.addItem(item)
            }

            // One section per provider that has something to say. Providers with
            // no credentials on this Mac contribute nothing at all.
            let sections = ProviderID.allCases.filter {
                self.usageByProvider[$0] != nil || self.errorByProvider[$0] != nil
            }
            // With a single provider the header would just be noise, so the
            // layout stays exactly as it was before ChatGPT support existed.
            let showHeaders = sections.count > 1

            for id in sections {
                if showHeaders { header(id.displayName) }

                if let err = self.errorByProvider[id] {
                    header("⚠️ \(err)")
                }

                if let u = self.usageByProvider[id] {
                    for b in u.buckets {
                        bucket(b.label, b.limit, b.detail)
                    }
                    if let c = u.credit {
                        let used = fmtMoney(c.usedMinor, currency: c.currency, exponent: c.exponent)
                        let left = fmtMoney(c.remainingMinor, currency: c.currency, exponent: c.exponent)
                        let cap = fmtMoney(c.limitMinor, currency: c.currency, exponent: c.exponent)
                        let item = NSMenuItem()
                        item.isEnabled = false
                        item.view = UsageRowView(label: u.creditLabel, percent: c.percent,
                                                 resetText: "\(used) used · \(left) left of \(cap)")
                        menu.addItem(item)
                    }
                    if let note = u.note {
                        header(note)
                    }
                }
                menu.addItem(.separator())
            }

            if let t = self.lastUpdated {
                let df = DateFormatter(); df.dateFormat = "h:mm:ss a"
                header("Updated \(df.string(from: t))")
            }

            let refreshItem = NSMenuItem(title: "Refresh Now", action: #selector(self.manualRefresh), keyEquivalent: "r")
            refreshItem.target = self
            menu.addItem(refreshItem)

            let settingsItem = NSMenuItem(title: "Settings…", action: #selector(self.openSettings), keyEquivalent: ",")
            settingsItem.target = self
            menu.addItem(settingsItem)

            if !DONATION_LINKS.isEmpty {
                let support = NSMenuItem(title: "Support this app…", action: #selector(self.openTipJar), keyEquivalent: "")
                support.target = self
                menu.addItem(support)
            }

            menu.addItem(.separator())
            let star = NSMenuItem(title: "Star on GitHub ★", action: #selector(self.openGitHub), keyEquivalent: "")
            star.target = self
            menu.addItem(star)
            let privacyItem = NSMenuItem(title: "Privacy Policy", action: #selector(self.openPrivacy), keyEquivalent: "")
            privacyItem.target = self
            menu.addItem(privacyItem)
            let termsItem = NSMenuItem(title: "Terms of Service", action: #selector(self.openTerms), keyEquivalent: "")
            termsItem.target = self
            menu.addItem(termsItem)

            let quit = NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            menu.addItem(quit)

            self.statusItem.menu = menu
        }
    }

    @objc func manualRefresh() { refresh() }

    @objc func openSettings() { settingsWC.show() }

    @objc func openTipJar() { tipJar.show() }

    @objc func openGitHub() { NSWorkspace.shared.open(URL(string: GITHUB_URL)!) }
    @objc func openPrivacy() { NSWorkspace.shared.open(URL(string: PRIVACY_URL)!) }
    @objc func openTerms() { NSWorkspace.shared.open(URL(string: TERMS_URL)!) }
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
