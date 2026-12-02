// AI Usage Bar: shows, in the menu bar, how much of an AI plan is left or how much an API has cost.
//
// It finds by itself what is signed in on this Mac, and of which kind:
// - Claude Code: a Claude plan (5-hour and weekly limits) through Claude Code's sign-in in the Keychain.
//   It renews that sign-in the way Claude Code does when it expires, saves it whole and checks the copy.
// - Codex: a ChatGPT plan (its limits) or an OpenAI API key (spending this month), from ~/.codex/auth.json.
// - OpenCode: spending from OpenCode's own database, and its free-limit wait.
// - Claude API: spending this month, once an Anthropic Admin key is added from the menu.
// Neither Anthropic nor OpenAI lets a program read the credit left, so API accounts show spending,
// and what is left of a monthly budget when one is set.

import AppKit
import Foundation
import SQLite3

// MARK: - Errors

struct Failure: Error {
    let text: String
    var backoff = false     // wait longer before the next try (HTTP 429)
}

// MARK: - Keychain

enum Keychain {
    /// Runs /usr/bin/security, the same tool Claude Code uses, so macOS asks for no extra permission.
    @discardableResult
    static func runSecurity(_ args: [String], stdin: String? = nil) -> (status: Int32, out: Data) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = args
        let outPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = Pipe()
        let inPipe = Pipe()
        if stdin != nil { process.standardInput = inPipe }
        do { try process.run() } catch { return (-1, Data()) }
        if let stdin {
            inPipe.fileHandleForWriting.write(stdin.data(using: .utf8)!)
            try? inPipe.fileHandleForWriting.close()
        }
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, out)
    }

    static func read(service: String, account: String) -> String? {
        let result = runSecurity(["find-generic-password", "-a", account, "-s", service, "-w"])
        guard result.status == 0,
              let text = String(data: result.out, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return nil }
        // `security -w` prints a secret that is not plain ASCII as hex.
        if text.count % 2 == 0, text.allSatisfy(\.isHexDigit), let decoded = fromHex(text), decoded.hasPrefix("{") {
            return decoded
        }
        return text
    }

    /// Saves a secret and reads it back. The value is passed as an argument, not through `security -i`,
    /// which cuts every line at 4,096 characters and so saved a cut-off copy of long secrets.
    static func save(service: String, account: String, value: String) -> Bool {
        let hex = Data(value.utf8).map { String(format: "%02x", $0) }.joined()
        guard runSecurity(["add-generic-password", "-U", "-a", account, "-s", service, "-X", hex]).status == 0 else {
            return false
        }
        return read(service: service, account: account) == value
    }

    static func delete(service: String, account: String) {
        runSecurity(["delete-generic-password", "-a", account, "-s", service])
    }

    private static func fromHex(_ text: String) -> String? {
        var bytes = [UInt8](), index = text.startIndex
        while index < text.endIndex {
            let next = text.index(index, offsetBy: 2)
            guard let byte = UInt8(text[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return String(bytes: bytes, encoding: .utf8)
    }
}

/// Keys this app keeps itself, in the Keychain item "AI Usage Bar".
enum AppKeys {
    static let service = "AI Usage Bar"
    static let anthropicAdmin = "anthropic-admin-key"
    static let openAI = "openai-key"
    static func read(_ account: String) -> String? { Keychain.read(service: service, account: account) }
    static func save(_ account: String, _ value: String) -> Bool { Keychain.save(service: service, account: account, value: value) }
    static func delete(_ account: String) { Keychain.delete(service: service, account: account) }
}

// MARK: - Files

enum Files {
    static func home(_ path: String) -> String { NSString(string: path).expandingTildeInPath }

    static func json(_ path: String) -> [String: Any]? {
        guard let data = FileManager.default.contents(atPath: home(path)) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: home(path)))?[.modificationDate] as? Date
    }

    /// The newest modification time of the files in a folder and its subfolders, at most `depth` levels down.
    static func newest(in path: String, depth: Int) -> Date? {
        let fm = FileManager.default
        var newest: Date?
        func walk(_ url: URL, _ level: Int) {
            guard let items = try? fm.contentsOfDirectory(at: url, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey]) else { return }
            for item in items {
                let values = try? item.resourceValues(forKeys: [.contentModificationDateKey, .isDirectoryKey])
                if values?.isDirectory == true {
                    if level < depth { walk(item, level + 1) }
                } else if let date = values?.contentModificationDate, date > (newest ?? .distantPast) {
                    newest = date
                }
            }
        }
        walk(URL(fileURLWithPath: home(path)), 0)
        return newest
    }

    /// The claims of a JSON Web Token, such as the email inside a sign-in's id token.
    static func jwtClaims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var base64 = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        base64 += String(repeating: "=", count: (4 - base64.count % 4) % 4)
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

// MARK: - HTTP

enum HTTP {
    static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 20
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func send(_ request: URLRequest) async throws -> (Data, Int) {
        var request = request
        if request.value(forHTTPHeaderField: "User-Agent") == nil {
            request.setValue("ai-usage-bar", forHTTPHeaderField: "User-Agent")
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw Failure(text: "The answer could not be read.") }
            return (data, http.statusCode)
        } catch let failure as Failure {
            throw failure
        } catch {
            throw Failure(text: "No connection: \(error.localizedDescription)")
        }
    }

    static func json(_ data: Data) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure(text: "The answer could not be read.")
        }
        return json
    }

    /// The error message inside an API's error answer, if there is one.
    static func message(_ data: Data) -> String? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let error = json["error"] as? [String: Any], let text = error["message"] as? String { return text }
        return json["error"] as? String
    }
}

// MARK: - Dates and money

enum Format {
    static var utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    /// Start of this month and of today, in UTC: the providers count spending by UTC day.
    static var monthStart: Date { utc.date(from: utc.dateComponents([.year, .month], from: Date()))! }
    static var dayStart: Date { utc.startOfDay(for: Date()) }

    static func iso(_ date: Date) -> String { ISO8601DateFormatter().string(from: date) }

    static func parseISO(_ text: String?) -> Date? {
        guard let text else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }

    /// "$0.42", "$12.40", "$123", "$1.2k".
    static func money(_ dollars: Double) -> String {
        if dollars >= 1000 { return String(format: "$%.1fk", dollars / 1000) }
        if dollars >= 100 { return String(format: "$%.0f", dollars) }
        return String(format: "$%.2f", dollars)
    }

    /// Short time until a refill: "45m" under 1 hour, "2h12m" under 1 day, "1d17h" after that.
    static func refill(_ date: Date) -> String {
        let minutes = max(0, Int(date.timeIntervalSinceNow / 60))
        if minutes < 60 { return "\(minutes)m" }
        if minutes < 1440 { return String(format: "%dh%02dm", minutes / 60, minutes % 60) }
        let hours = (minutes % 1440) / 60
        return hours > 0 ? "\(minutes / 1440)d\(hours)h" : "\(minutes / 1440)d"
    }

    /// "Fri 04:00 (in 1d 10h)".
    static func reset(_ date: Date) -> String {
        let style = Date.FormatStyle().weekday(.abbreviated).hour().minute()
        return "\(date.formatted(style)) (in \(refill(date)))"
    }

    static func time(_ date: Date) -> String { date.formatted(date: .omitted, time: .shortened) }

    static func capitalized(_ text: String) -> String { text.prefix(1).uppercased() + text.dropFirst() }
}

// MARK: - What a provider shows

typealias Row = (left: String, right: String)

/// One reading of a provider. Its parts are closures so refill times count down between updates.
struct Reading {
    var account: String?            // "you@example.com · Max plan"
    var rows: () -> [Row]           // the two menu bar lines
    var summary: () -> String       // the short text beside the provider in the menu
    var details: () -> [String]     // the lines in the provider's submenu
    var low: Bool                   // 10% or less left: drawn red
}

/// A plan limit: how much of a window is used and when it refills.
struct Limit {
    let short: String       // "5h", "W"
    let name: String        // "Session (5 hours)"
    let usedPercent: Double
    let resetsAt: Date?
    var leftPercent: Int { max(0, min(100, Int((100 - usedPercent).rounded()))) }

    static func reading(_ limits: [Limit], account: String?) -> Reading {
        let shown = limits.filter { $0.short == "5h" || $0.short == "W" }
        let low = shown.contains { $0.leftPercent <= 10 }
        return Reading(
            account: account,
            rows: {
                let rows = shown.map { ("\($0.short) \($0.leftPercent)%", $0.resetsAt.map(Format.refill) ?? "") }
                return rows.isEmpty ? [("?", "")] : rows
            },
            summary: { shown.map { "\($0.short) \($0.leftPercent)%" }.joined(separator: " · ") },
            details: {
                limits.map { limit in
                    var line = "\(limit.name): \(limit.leftPercent)% left"
                    if let reset = limit.resetsAt { line += ", refills \(Format.reset(reset))" }
                    return line
                }
            },
            low: low)
    }
}

/// Spending of an API account: this month and today, in US dollars.
struct Spend {
    let month: Double
    let today: Double

    func reading(budget: Double?, account: String?) -> Reading {
        let left = budget.map { max(0, $0 - month) }
        let rows: [Row] = left.map { [(Format.money($0), "left"), (Format.money(today), "today")] }
            ?? [(Format.money(month), "month"), (Format.money(today), "today")]
        let summary = left.map { "\(Format.money($0)) left" } ?? "\(Format.money(month)) this month"
        var details = ["Spent this month: \(Format.money(month)), today: \(Format.money(today)) (US dollars, UTC days)"]
        if let budget, let left { details.append("Monthly budget \(Format.money(budget)), left \(Format.money(left))") }
        let low = budget.map { $0 > 0 && (left ?? 0) <= $0 * 0.1 } ?? false
        return Reading(account: account, rows: { rows }, summary: { summary }, details: { details }, low: low)
    }
}

// MARK: - Logos (the companies' published SVG marks, drawn as template images)

enum Logo {
    case claude, openAI, openCode

    /// Paths from Simple Icons (simple-icons@13.21.0) and opencode.ai/favicon.svg.
    var svg: String {
        switch self {
        case .claude:
            return #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="m4.7144 15.9555 4.7174-2.6471.079-.2307-.079-.1275h-.2307l-.7893-.0486-2.6956-.0729-2.3375-.0971-2.2646-.1214-.5707-.1215-.5343-.7042.0546-.3522.4797-.3218.686.0608 1.5179.1032 2.2767.1578 1.6514.0972 2.4468.255h.3886l.0546-.1579-.1336-.0971-.1032-.0972L6.973 9.8356l-2.55-1.6879-1.3356-.9714-.7225-.4918-.3643-.4614-.1578-1.0078.6557-.7225.8803.0607.2246.0607.8925.686 1.9064 1.4754 2.4893 1.8336.3643.3035.1457-.1032.0182-.0728-.164-.2733-1.3539-2.4467-1.445-2.4893-.6435-1.032-.17-.6194c-.0607-.255-.1032-.4674-.1032-.7285L6.287.1335 6.6997 0l.9957.1336.419.3642.6192 1.4147 1.0018 2.2282 1.5543 3.0296.4553.8985.2429.8318.091.255h.1579v-.1457l.1275-1.706.2368-2.0947.2307-2.6957.0789-.7589.3764-.9107.7468-.4918.5828.2793.4797.686-.0668.4433-.2853 1.8517-.5586 2.9021-.3643 1.9429h.2125l.2429-.2429.9835-1.3053 1.6514-2.0643.7286-.8196.85-.9046.5464-.4311h1.0321l.759 1.1293-.34 1.1657-1.0625 1.3478-.8804 1.1414-1.2628 1.7-.7893 1.36.0729.1093.1882-.0183 2.8535-.607 1.5421-.2794 1.8396-.3157.8318.3886.091.3946-.3278.8075-1.967.4857-2.3072.4614-3.4364.8136-.0425.0304.0486.0607 1.5482.1457.6618.0364h1.621l3.0175.2247.7892.522.4736.6376-.079.4857-1.2142.6193-1.6393-.3886-3.825-.9107-1.3113-.3279h-.1822v.1093l1.0929 1.0686 2.0035 1.8092 2.5075 2.3314.1275.5768-.3218.4554-.34-.0486-2.2039-1.6575-.85-.7468-1.9246-1.621h-.1275v.17l.4432.6496 2.3436 3.5214.1214 1.0807-.17.3521-.6071.2125-.6679-.1214-1.3721-1.9246L14.38 17.959l-1.1414-1.9428-.1397.079-.674 7.2552-.3156.3703-.7286.2793-.6071-.4614-.3218-.7468.3218-1.4753.3886-1.9246.3157-1.53.2853-1.9004.17-.6314-.0121-.0425-.1397.0182-1.4328 1.9672-2.1796 2.9446-1.7243 1.8456-.4128.164-.7164-.3704.0667-.6618.4008-.5889 2.386-3.0357 1.4389-1.882.929-1.0868-.0062-.1579h-.0546l-6.3385 4.1164-1.1293.1457-.4857-.4554.0608-.7467.2307-.2429 1.9064-1.3114Z"/></svg>"#
        case .openAI:
            return #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24"><path d="M22.2819 9.8211a5.9847 5.9847 0 0 0-.5157-4.9108 6.0462 6.0462 0 0 0-6.5098-2.9A6.0651 6.0651 0 0 0 4.9807 4.1818a5.9847 5.9847 0 0 0-3.9977 2.9 6.0462 6.0462 0 0 0 .7427 7.0966 5.98 5.98 0 0 0 .511 4.9107 6.051 6.051 0 0 0 6.5146 2.9001A5.9847 5.9847 0 0 0 13.2599 24a6.0557 6.0557 0 0 0 5.7718-4.2058 5.9894 5.9894 0 0 0 3.9977-2.9001 6.0557 6.0557 0 0 0-.7475-7.0729zm-9.022 12.6081a4.4755 4.4755 0 0 1-2.8764-1.0408l.1419-.0804 4.7783-2.7582a.7948.7948 0 0 0 .3927-.6813v-6.7369l2.02 1.1686a.071.071 0 0 1 .038.052v5.5826a4.504 4.504 0 0 1-4.4945 4.4944zm-9.6607-4.1254a4.4708 4.4708 0 0 1-.5346-3.0137l.142.0852 4.783 2.7582a.7712.7712 0 0 0 .7806 0l5.8428-3.3685v2.3324a.0804.0804 0 0 1-.0332.0615L9.74 19.9502a4.4992 4.4992 0 0 1-6.1408-1.6464zM2.3408 7.8956a4.485 4.485 0 0 1 2.3655-1.9728V11.6a.7664.7664 0 0 0 .3879.6765l5.8144 3.3543-2.0201 1.1685a.0757.0757 0 0 1-.071 0l-4.8303-2.7865A4.504 4.504 0 0 1 2.3408 7.872zm16.5963 3.8558L13.1038 8.364 15.1192 7.2a.0757.0757 0 0 1 .071 0l4.8303 2.7913a4.4944 4.4944 0 0 1-.6765 8.1042v-5.6772a.79.79 0 0 0-.407-.667zm2.0107-3.0231l-.142-.0852-4.7735-2.7818a.7759.7759 0 0 0-.7854 0L9.409 9.2297V6.8974a.0662.0662 0 0 1 .0284-.0615l4.8303-2.7866a4.4992 4.4992 0 0 1 6.6802 4.66zM8.3065 12.863l-2.02-1.1638a.0804.0804 0 0 1-.038-.0567V6.0742a4.4992 4.4992 0 0 1 7.3757-3.4537l-.142.0805L8.704 5.459a.7948.7948 0 0 0-.3927.6813zm1.0976-2.3654l2.602-1.4998 2.6069 1.4998v2.9994l-2.5974 1.4997-2.6067-1.4997Z"/></svg>"#
        case .openCode:
            return #"<svg xmlns="http://www.w3.org/2000/svg" viewBox="96 96 320 320"><path d="M320 224V352H192V224H320Z" fill-opacity="0.45"/><path fill-rule="evenodd" d="M384 416H128V96H384V416ZM320 160H192V352H320V160Z"/></svg>"#
        }
    }

    /// The logo at a size, black, as a template image: macOS colours it like menu bar text.
    func image(size: CGFloat) -> NSImage {
        let source = NSImage(data: Data(svg.utf8)) ?? NSImage()
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            source.draw(in: rect)
            return true
        }
        image.isTemplate = true
        return image
    }
}

// MARK: - Providers

@MainActor
final class Provider {
    let id: String
    let name: String
    let logo: Logo
    let interval: TimeInterval
    let page: URL
    let isSetUp: () -> Bool                 // signed in, or a key is present
    let lastUsed: () -> Date?               // when its tool was last used, for Automatic
    let load: (Double?) async throws -> Reading
    var reading: Reading?
    var lastSuccess: Date?
    var lastError: String?
    var nextDue = Date.distantPast
    var fetching = false

    init(id: String, name: String, logo: Logo, interval: TimeInterval, page: String,
         isSetUp: @escaping () -> Bool, lastUsed: @escaping () -> Date?,
         load: @escaping (Double?) async throws -> Reading) {
        self.id = id; self.name = name; self.logo = logo; self.interval = interval
        self.page = URL(string: page)!; self.isSetUp = isSetUp; self.lastUsed = lastUsed; self.load = load
    }

    var budget: Double? {
        let value = UserDefaults.standard.double(forKey: "budget.\(id)")
        return value > 0 ? value : nil
    }
}

// MARK: Claude Code

enum ClaudeCode {
    static let service = "Claude Code-credentials"
    static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    static let tokenURL = URL(string: "https://platform.claude.com/v1/oauth/token")!
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"   // Claude Code's public client id
    static let signIn = "Run `claude auth login` in Terminal."

    struct Credentials {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date
        var scopes: [String]
        var plan: String?
    }

    static func readCredentials() -> Credentials? {
        guard let text = Keychain.read(service: service, account: NSUserName()),
              let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let oauth = json["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String,
              let refresh = oauth["refreshToken"] as? String
        else { return nil }
        let expiresMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue ?? 0
        return Credentials(accessToken: access, refreshToken: refresh,
                           expiresAt: Date(timeIntervalSince1970: expiresMs / 1000),
                           scopes: oauth["scopes"] as? [String] ?? [], plan: oauth["subscriptionType"] as? String)
    }

    /// "you@example.com · Max plan · Organisation", from Claude Code's own account file.
    static func account(plan: String?) -> String? {
        let info = Files.json("~/.claude.json")?["oauthAccount"] as? [String: Any]
        let parts = [info?["emailAddress"] as? String,
                     plan.map { "\(Format.capitalized($0)) plan" },
                     info?["organizationName"] as? String]
        let text = parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return text.isEmpty ? nil : text
    }

    static func lastUsed() -> Date? {
        [Files.modified("~/.claude/history.jsonl"), Files.newest(in: "~/.claude/projects", depth: 1)]
            .compactMap { $0 }.max()
    }

    static func load() async throws -> Reading {
        guard var creds = readCredentials() else { throw Failure(text: "Claude Code is signed out. \(signIn)") }
        if creds.expiresAt < Date() { creds = try await renewAndSave(creds) }
        var limits: [Limit]
        do {
            limits = try await fetchLimits(token: creds.accessToken)
        } catch let failure as Failure where failure.text.hasSuffix("error 401.") {
            creds = try await renewAndSave(creds)
            limits = try await fetchLimits(token: creds.accessToken)
        }
        return Limit.reading(limits, account: account(plan: creds.plan))
    }

    static func fetchLimits(token: String) async throws -> [Limit] {
        var request = URLRequest(url: usageURL)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        let (data, status) = try await HTTP.send(request)
        guard status == 200 else { throw Failure(text: "Claude answered with error \(status).", backoff: status == 429) }
        let json = try HTTP.json(data)
        return [("five_hour", "5h", "Session (5 hours)"), ("seven_day", "W", "Week"),
                ("seven_day_opus", "W·O", "Week, Opus"), ("seven_day_sonnet", "W·S", "Week, Sonnet")]
            .compactMap { key, short, name in
                guard let entry = json[key] as? [String: Any],
                      let used = (entry["utilization"] as? NSNumber)?.doubleValue else { return nil }
                return Limit(short: short, name: name, usedPercent: used,
                             resetsAt: Format.parseISO(entry["resets_at"] as? String))
            }
    }

    /// Renews the sign-in the way Claude Code does and saves it into Claude Code's Keychain item.
    /// It changes only the token fields of the item as it is at that moment, saves it whole, reads it
    /// back, and puts the previous text back if the saved copy differs.
    static func renewAndSave(_ creds: Credentials) async throws -> Credentials {
        // Claude Code may have renewed it a moment ago: then use that.
        if let fresh = readCredentials(), fresh.refreshToken != creds.refreshToken, fresh.expiresAt > Date() {
            return fresh
        }
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = ["grant_type": "refresh_token", "refresh_token": creds.refreshToken, "client_id": clientID]
        if !creds.scopes.isEmpty { body["scope"] = creds.scopes.joined(separator: " ") }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, status) = try await HTTP.send(request)
        if status == 400 || status == 401 { throw Failure(text: "Claude refused to renew the sign-in. \(signIn)") }
        guard status == 200 else { throw Failure(text: "Claude answered with error \(status).", backoff: status == 429) }
        let answer = try HTTP.json(data)
        guard let access = answer["access_token"] as? String else { throw Failure(text: "The answer could not be read.") }
        var renewed = creds
        renewed.accessToken = access
        if let refresh = answer["refresh_token"] as? String { renewed.refreshToken = refresh }
        renewed.expiresAt = Date().addingTimeInterval((answer["expires_in"] as? NSNumber)?.doubleValue ?? 3600)

        guard let previous = Keychain.read(service: service, account: NSUserName()),
              var json = try? JSONSerialization.jsonObject(with: Data(previous.utf8)) as? [String: Any] else {
            throw Failure(text: "Claude Code's sign-in could not be read again to save the renewal.")
        }
        var oauth = json["claudeAiOauth"] as? [String: Any] ?? [:]
        oauth["accessToken"] = renewed.accessToken
        oauth["refreshToken"] = renewed.refreshToken
        oauth["expiresAt"] = Int64(renewed.expiresAt.timeIntervalSince1970 * 1000)
        json["claudeAiOauth"] = oauth
        guard let updated = try? JSONSerialization.data(withJSONObject: json).string,
              Keychain.save(service: service, account: NSUserName(), value: updated) else {
            _ = Keychain.save(service: service, account: NSUserName(), value: previous)
            throw Failure(text: "The renewed sign-in could not be saved; the previous one was kept. \(signIn)")
        }
        return renewed
    }
}

extension Data {
    var string: String? { String(data: self, encoding: .utf8) }
}

// MARK: Codex

enum Codex {
    static let authPath = "~/.codex/auth.json"

    static func lastUsed() -> Date? {
        [Files.modified("~/.codex/history.jsonl"), Files.modified("~/.codex/.codex-global-state.sqlite"),
         Files.newest(in: "~/.codex/sessions", depth: 3)].compactMap { $0 }.max()
    }

    static var isSetUp: Bool { Files.json(authPath) != nil || AppKeys.read(AppKeys.openAI) != nil }

    /// Codex signed in with ChatGPT shows its plan limits; signed in with an API key, its spending.
    static func load(budget: Double?) async throws -> Reading {
        let auth = Files.json(authPath)
        if let tokens = auth?["tokens"] as? [String: Any], let access = tokens["access_token"] as? String {
            return try await planReading(access: access, tokens: tokens)
        }
        guard let key = AppKeys.read(AppKeys.openAI) ?? (auth?["OPENAI_API_KEY"] as? String), !key.isEmpty else {
            throw Failure(text: "Codex is signed out. Run `codex login` in Terminal.")
        }
        let own = AppKeys.read(AppKeys.openAI) != nil
        let account = "API key …\(key.suffix(4))\(own ? " (added here)" : "")"
        let spend = try await OpenAISpend.load(key: key, keyName: own ? "The key added here" : "Codex's API key")
        return spend.reading(budget: budget, account: account)
    }

    private static func planReading(access: String, tokens: [String: Any]) async throws -> Reading {
        var request = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/wham/usage")!)
        request.setValue("Bearer \(access)", forHTTPHeaderField: "Authorization")
        if let id = tokens["account_id"] as? String { request.setValue(id, forHTTPHeaderField: "ChatGPT-Account-Id") }
        request.setValue("codex_cli_rs", forHTTPHeaderField: "User-Agent")
        let (data, status) = try await HTTP.send(request)
        if status == 401 { throw Failure(text: "Codex's sign-in has expired. Run any `codex` command in Terminal to renew it.") }
        guard status == 200 else { throw Failure(text: "ChatGPT answered with error \(status).", backoff: status == 429) }
        let json = try HTTP.json(data)
        let rate = json["rate_limit"] as? [String: Any]
        let limits = [("primary_window", "5h", "Session (5 hours)"), ("secondary_window", "W", "Week")]
            .compactMap { key, short, name -> Limit? in
                guard let window = rate?[key] as? [String: Any],
                      let used = (window["used_percent"] as? NSNumber)?.doubleValue else { return nil }
                var reset = (window["reset_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                if reset == nil, let after = (window["reset_after_seconds"] as? NSNumber)?.doubleValue {
                    reset = Date().addingTimeInterval(after)
                }
                return Limit(short: short, name: name, usedPercent: used, resetsAt: reset)
            }
        guard !limits.isEmpty else { throw Failure(text: "ChatGPT's answer had no limits in it.") }
        let claims = (tokens["id_token"] as? String).flatMap(Files.jwtClaims)
        let auth = claims?["https://api.openai.com/auth"] as? [String: Any]
        let plan = (json["plan_type"] as? String) ?? (auth?["chatgpt_plan_type"] as? String)
        let account = [claims?["email"] as? String, plan.map { "ChatGPT \(Format.capitalized($0)) plan" }]
            .compactMap { $0 }.joined(separator: " · ")
        return Limit.reading(limits, account: account.isEmpty ? nil : account)
    }
}

enum OpenAISpend {
    static func load(key: String, keyName: String) async throws -> Spend {
        let today = Int(Format.dayStart.timeIntervalSince1970)
        var month = 0.0, todaySpend = 0.0
        var page: String?
        repeat {
            var components = URLComponents(string: "https://api.openai.com/v1/organization/costs")!
            components.queryItems = [URLQueryItem(name: "start_time", value: String(Int(Format.monthStart.timeIntervalSince1970))),
                                     URLQueryItem(name: "bucket_width", value: "1d"),
                                     URLQueryItem(name: "limit", value: "31")]
            if let page { components.queryItems!.append(URLQueryItem(name: "page", value: page)) }
            var request = URLRequest(url: components.url!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            let (data, status) = try await HTTP.send(request)
            if status == 401 || status == 403 {
                throw Failure(text: "\(keyName) cannot read spending: only an OpenAI admin key (sk-admin-…) can. "
                              + "Create one at platform.openai.com → Settings → Organization → Admin keys.")
            }
            guard status == 200 else {
                throw Failure(text: "OpenAI answered with error \(status): \(HTTP.message(data) ?? "no message")",
                              backoff: status == 429)
            }
            let json = try HTTP.json(data)
            for bucket in json["data"] as? [[String: Any]] ?? [] {
                let dollars = (bucket["results"] as? [[String: Any]] ?? [])
                    .compactMap { (($0["amount"] as? [String: Any])?["value"] as? NSNumber)?.doubleValue }.reduce(0, +)
                month += dollars
                if (bucket["start_time"] as? NSNumber)?.intValue == today { todaySpend += dollars }
            }
            page = (json["has_more"] as? Bool) == true ? json["next_page"] as? String : nil
        } while page != nil
        return Spend(month: month, today: todaySpend)
    }
}

// MARK: Claude API (Anthropic Admin API)

enum AnthropicSpend {
    static func load(budget: Double?) async throws -> Reading {
        guard let key = AppKeys.read(AppKeys.anthropicAdmin) else {
            throw Failure(text: "Needs an Anthropic Admin key (sk-ant-admin…).")
        }
        let today = Format.iso(Format.dayStart)
        var month = 0.0, todaySpend = 0.0
        var page: String?
        repeat {
            var components = URLComponents(string: "https://api.anthropic.com/v1/organizations/cost_report")!
            components.queryItems = [URLQueryItem(name: "starting_at", value: Format.iso(Format.monthStart)),
                                     URLQueryItem(name: "bucket_width", value: "1d"),
                                     URLQueryItem(name: "limit", value: "31")]
            if let page { components.queryItems!.append(URLQueryItem(name: "page", value: page)) }
            var request = URLRequest(url: components.url!)
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            let (data, status) = try await HTTP.send(request)
            guard status == 200 else {
                throw Failure(text: "Anthropic answered with error \(status): \(HTTP.message(data) ?? "no message")",
                              backoff: status == 429)
            }
            let json = try HTTP.json(data)
            for bucket in json["data"] as? [[String: Any]] ?? [] {
                // Amounts are decimal strings in cents.
                let cents = (bucket["results"] as? [[String: Any]] ?? [])
                    .compactMap { Double(($0["amount"] as? String) ?? "") }.reduce(0, +)
                month += cents / 100
                if let start = Format.parseISO(bucket["starting_at"] as? String), Format.iso(start) == today {
                    todaySpend += cents / 100
                }
            }
            page = (json["has_more"] as? Bool) == true ? json["next_page"] as? String : nil
        } while page != nil
        return Spend(month: month, today: todaySpend).reading(budget: budget, account: "Admin key …\(key.suffix(4))")
    }
}

// MARK: OpenCode (its own database on this Mac)

enum OpenCode {
    static let path = Files.home("~/.local/share/opencode/opencode.db")

    static func lastUsed() -> Date? {
        [Files.modified(path + "-wal"), Files.modified(path)].compactMap { $0 }.max()
    }

    static func load(budget: Double?) async throws -> Reading {
        var db: OpaquePointer?
        guard FileManager.default.fileExists(atPath: path),
              sqlite3_open_v2("file:\(path)?mode=ro", &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK
        else {
            sqlite3_close(db)
            throw Failure(text: "OpenCode's database was not found. Open OpenCode once.")
        }
        defer { sqlite3_close(db) }
        sqlite3_busy_timeout(db, 2000)

        func text(_ sql: String, _ value: Int64? = nil) -> String? {
            var statement: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK else { return nil }
            defer { sqlite3_finalize(statement) }
            if let value { sqlite3_bind_int64(statement, 1, value) }
            guard sqlite3_step(statement) == SQLITE_ROW, let c = sqlite3_column_text(statement, 0) else { return nil }
            return String(cString: c)
        }
        let costSQL = "select coalesce(sum(cost), 0) from session_v2 where time_created >= ?"
        guard let monthText = text(costSQL, Int64(Format.monthStart.timeIntervalSince1970 * 1000)) else {
            throw Failure(text: "OpenCode's database could not be read: \(String(cString: sqlite3_errmsg(db)))")
        }
        let month = Double(monthText) ?? 0
        let today = Double(text(costSQL, Int64(Format.dayStart.timeIntervalSince1970 * 1000)) ?? "0") ?? 0
        let account = text("select email from account order by time_updated desc limit 1") ?? "Free models, not signed in"

        // The last "free usage limit" error says how long OpenCode's free models stay blocked.
        var blockedUntil: Date?
        if let raw = text("select data from session_message where data like '%provider.free-limit%' "
                          + "and time_created >= ? order by time_created desc limit 1",
                          Int64(Date().addingTimeInterval(-86400).timeIntervalSince1970 * 1000)),
           let json = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any],
           let created = ((json["time"] as? [String: Any])?["created"] as? NSNumber)?.doubleValue,
           let wait = ((json["error"] as? [String: Any])?["retryAfterMs"] as? NSNumber)?.doubleValue {
            let until = Date(timeIntervalSince1970: (created + wait) / 1000)
            if until > Date() { blockedUntil = until }
        }

        var reading = Spend(month: month, today: today).reading(budget: budget, account: account)
        if let blockedUntil {
            let spendRows = reading.rows, spendDetails = reading.details
            reading.rows = { [("limit", Format.refill(blockedUntil)), spendRows()[0]] }
            reading.summary = { "free limit, \(Format.refill(blockedUntil))" }
            reading.details = { ["Free models blocked until \(Format.reset(blockedUntil))"] + spendDetails() }
            reading.low = true
        }
        return reading
    }
}

// MARK: - Menu bar app

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    static let autosaveName = "claude-usage-bar"
    static let automatic = "automatic"

    private var statusItem: NSStatusItem!
    private var providers: [Provider] = []

    /// "automatic" or a provider id.
    private var choice: String {
        get { UserDefaults.standard.string(forKey: "selectedProvider") ?? Self.automatic }
        set { UserDefaults.standard.set(newValue, forKey: "selectedProvider") }
    }

    /// The provider of the app you last brought to the front: Claude, Codex or ChatGPT, OpenCode.
    /// nil after a terminal or code editor comes to the front, or before any of these apps did.
    private var frontProvider: String?

    /// Which provider an app belongs to, by its bundle identifier; "" for a terminal or code editor,
    /// where any of the command-line tools may be running; nil for any other app (changes nothing).
    private static func provider(forApp bundleID: String) -> String? {
        if bundleID.hasPrefix("com.openai.") { return "codex" }
        if bundleID.hasPrefix("com.anthropic.") { return "claude" }
        if bundleID.hasPrefix("ai.opencode.") { return "opencode" }
        let terminals = ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
                         "net.kovidgoyal.kitty", "com.github.wez.wezterm", "io.alacritty", "com.microsoft.VSCode",
                         "com.todesktop.230313mzl4w4u92", "dev.zed.Zed"]
        return terminals.contains(bundleID) ? "" : nil
    }

    @objc private func appActivated(_ note: Notification) {
        guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              let id = app.bundleIdentifier, let provider = Self.provider(forApp: id) else { return }
        frontProvider = provider.isEmpty ? nil : provider
        render()
    }

    /// The provider the menu bar shows. Automatic: the provider of the app last brought to the front;
    /// after a terminal or editor, the working one whose command-line tool wrote its files last.
    private var shown: Provider {
        if choice != Self.automatic, let chosen = providers.first(where: { $0.id == choice }) { return chosen }
        let working = providers.filter { $0.reading != nil }
        if let front = frontProvider, let provider = working.first(where: { $0.id == front }) { return provider }
        return working.max { ($0.lastUsed() ?? .distantPast) < ($1.lastUsed() ?? .distantPast) }
            ?? providers.first { $0.isSetUp() } ?? providers[0]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        providers = [
            Provider(id: "claude", name: "Claude Code", logo: .claude, interval: 120,
                     page: "https://claude.ai/settings/usage",
                     isSetUp: { ClaudeCode.readCredentials() != nil || Files.json("~/.claude.json") != nil },
                     lastUsed: ClaudeCode.lastUsed, load: { _ in try await ClaudeCode.load() }),
            Provider(id: "codex", name: "Codex", logo: .openAI, interval: 300,
                     page: "https://platform.openai.com/usage",
                     isSetUp: { Codex.isSetUp }, lastUsed: Codex.lastUsed, load: Codex.load),
            Provider(id: "opencode", name: "OpenCode", logo: .openCode, interval: 120,
                     page: "https://opencode.ai",
                     isSetUp: { FileManager.default.fileExists(atPath: OpenCode.path) },
                     lastUsed: OpenCode.lastUsed, load: OpenCode.load),
            Provider(id: "claude-api", name: "Claude API", logo: .claude, interval: 600,
                     page: "https://console.anthropic.com/settings/cost",
                     isSetUp: { AppKeys.read(AppKeys.anthropicAdmin) != nil }, lastUsed: { nil },
                     load: AnthropicSpend.load),
        ]
        if let i = CommandLine.arguments.firstIndex(of: "--provider"), i + 1 < CommandLine.arguments.count {
            choice = CommandLine.arguments[i + 1]
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.autosaveName = Self.autosaveName
        statusItem.behavior = []          // cannot be dragged out of the menu bar by accident
        statusItem.isVisible = true
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        render()

        if CommandLine.arguments.contains("--check") {
            Task { await check() }
            return
        }
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(refreshAllSoon), name: NSWorkspace.didWakeNotification, object: nil)
        center.addObserver(self, selector: #selector(refreshAllSoon), name: NSWorkspace.screensDidWakeNotification, object: nil)
        // Switching apps redraws at once, so Automatic follows the app in front.
        center.addObserver(self, selector: #selector(appActivated(_:)), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, let provider = Self.provider(forApp: front) {
            frontProvider = provider.isEmpty ? nil : provider
        }
        // Every 30 seconds: update the providers that are due, and redraw so refill times count down.
        let clock = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        RunLoop.main.add(clock, forMode: .common)   // keeps firing while the menu is open
        tick()
        warnIfHiddenByMacOS()
    }

    private func provider(_ id: String) -> Provider { providers.first { $0.id == id }! }

    // MARK: Refresh

    private func tick() {
        for provider in providers where provider.isSetUp() && !provider.fetching && Date() >= provider.nextDue {
            Task { await refresh(provider) }
        }
        render()
    }

    private func refresh(_ provider: Provider) async {
        provider.fetching = true
        defer { provider.fetching = false }
        var wait = provider.interval
        do {
            provider.reading = try await provider.load(provider.budget)
            provider.lastSuccess = Date()
            provider.lastError = nil
        } catch let failure as Failure {
            provider.lastError = failure.text
            if failure.backoff { wait = max(wait, 300) }
        } catch {
            provider.lastError = error.localizedDescription
        }
        provider.nextDue = Date().addingTimeInterval(wait)
        statusItem.isVisible = true
        render()
    }

    @objc private func refreshAllSoon() {
        for provider in providers { provider.nextDue = Date().addingTimeInterval(5) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in self?.tick() }
    }

    @objc private func refreshNow() {
        for provider in providers { provider.nextDue = .distantPast }
        tick()
    }

    /// `AIUsageBar --check [--provider id|automatic] [--png file]`: updates every set-up provider once,
    /// prints what each shows, saves the menu bar drawing enlarged 4 times, then exits.
    func check() async {
        for provider in providers where provider.isSetUp() { await refresh(provider) }
        for provider in providers {
            print("== \(provider.name)\(provider.isSetUp() ? "" : " (not set up)")")
            if let reading = provider.reading {
                if let account = reading.account { print("  Account: \(account)") }
                print("  Menu bar: " + reading.rows().map { "\($0.left) \($0.right)" }.joined(separator: " / "))
                print("  Summary: \(reading.summary())")
                reading.details().forEach { print("  " + $0) }
            }
            if let error = provider.lastError { print("  Error: \(error)") }
            if let used = provider.lastUsed() { print("  Last used: \(used)") }
        }
        if let image = statusItem.button?.image {
            print("Menu bar shows \(shown.name), size \(Int(image.size.width)) x \(Int(image.size.height)) points")
            if let i = CommandLine.arguments.firstIndex(of: "--png"), i + 1 < CommandLine.arguments.count {
                savePreview(image, to: CommandLine.arguments[i + 1])
            }
        }
        exit(0)
    }

    private func savePreview(_ image: NSImage, to path: String) {
        let scale: CGFloat = 4
        let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * scale),
                                   pixelsHigh: Int(image.size.height * scale), bitsPerSample: 8,
                                   samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                   colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor(red: 0.31, green: 0.42, blue: 0.77, alpha: 1).setFill()
        NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
        let tinted = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            if image.isTemplate {
                NSColor.white.set()
                rect.fill(using: .sourceAtop)
            }
            return true
        }
        tinted.draw(in: NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh))
        NSGraphicsContext.restoreGraphicsState()
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    // MARK: Drawing

    private func isWarning(_ provider: Provider) -> Bool {
        guard provider.reading != nil else { return false }
        let stale = provider.lastSuccess.map { Date().timeIntervalSince($0) > max(900, provider.interval * 3) } ?? true
        return stale || provider.lastError != nil
    }

    private func render() {
        guard let button = statusItem.button else { return }
        let provider = shown
        let rows = provider.reading?.rows() ?? [(provider.lastError != nil ? "sign in" : "…", "")]
        button.title = ""
        button.image = Self.drawTitle(logo: provider.logo, rows: rows, warn: isWarning(provider),
                                      red: provider.reading?.low ?? false)
        button.imagePosition = .imageOnly
        button.appearsDisabled = false
        button.toolTip = [provider.name, provider.reading?.account].compactMap { $0 }.joined(separator: ": ")
    }

    /// Draws the logo, then the rows: first column right-aligned, second left-aligned.
    /// A template image is coloured by macOS itself (white on a dark menu bar, black on a light one)
    /// and is never drawn faint. Red, when little is left, is drawn as is.
    private static func drawTitle(logo: Logo, rows: [Row], warn: Bool, red: Bool) -> NSImage {
        let stacked = rows.count > 1
        let font = NSFont.monospacedDigitSystemFont(ofSize: stacked ? 9.5 : 12, weight: .medium)
        let color: NSColor = red ? .systemRed : .black
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let lefts = rows.map { NSAttributedString(string: $0.left, attributes: attrs) }
        let rights = rows.map { NSAttributedString(string: $0.right, attributes: attrs) }
        let warnString = NSAttributedString(string: "⚠︎", attributes: [
            .font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: color])

        let logoSize: CGFloat = 15, logoGap: CGFloat = 3
        let logoImage = logo.image(size: logoSize)
        let leftWidth = ceil(lefts.map { $0.size().width }.max() ?? 0)
        let rightWidth = ceil(rights.map { $0.size().width }.max() ?? 0)
        let gap: CGFloat = rightWidth > 0 ? 4 : 0
        let warnWidth = warn ? ceil(warnString.size().width) + 2 : 0
        let lineHeight = ceil(font.ascender - font.descender) - (stacked ? 1 : 0)
        let height: CGFloat = 22
        let textX = logoSize + logoGap + warnWidth
        let size = NSSize(width: textX + leftWidth + gap + rightWidth, height: height)

        let image = NSImage(size: size, flipped: false) { _ in
            let logoRect = NSRect(x: 0, y: (height - logoSize) / 2, width: logoSize, height: logoSize)
            logoImage.draw(in: logoRect)
            if red {
                color.set()
                logoRect.fill(using: .sourceAtop)
            }
            if warn {
                warnString.draw(at: NSPoint(x: logoSize + logoGap, y: (height - warnString.size().height) / 2))
            }
            var y = (height + lineHeight * CGFloat(rows.count)) / 2 - lineHeight
            for (left, right) in zip(lefts, rights) {
                left.draw(at: NSPoint(x: textX + leftWidth - left.size().width, y: y))
                right.draw(at: NSPoint(x: textX + leftWidth + gap, y: y))
                y -= lineHeight
            }
            return true
        }
        image.isTemplate = !red
        return image
    }

    // MARK: Menu
    //
    // One line per set-up provider: logo, name, and a short summary. Its submenu holds the account,
    // the details, and the actions. Providers that are not set up sit in "Add".

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let auto = NSMenuItem(title: "Automatic: app in front (\(shown.name))", action: #selector(choose(_:)), keyEquivalent: "")
        auto.target = self
        auto.representedObject = Self.automatic
        auto.state = choice == Self.automatic ? .on : .off
        menu.addItem(auto)
        menu.addItem(.separator())

        let setUp = providers.filter { $0.isSetUp() }
        for provider in setUp {
            let item = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            item.attributedTitle = title(for: provider)
            item.image = provider.logo.image(size: 15)
            item.state = choice == provider.id ? .on : .off
            item.submenu = submenu(for: provider)
            menu.addItem(item)
        }

        let missing = providers.filter { !$0.isSetUp() }
        menu.addItem(.separator())
        if !missing.isEmpty {
            let add = NSMenuItem(title: "Add", action: nil, keyEquivalent: "")
            let addMenu = NSMenu()
            for provider in missing {
                let item = NSMenuItem(title: hint(for: provider), action: keyAction(for: provider), keyEquivalent: "")
                item.target = self
                item.representedObject = provider.id
                item.image = provider.logo.image(size: 15)
                addMenu.addItem(item)
            }
            add.submenu = addMenu
            menu.addItem(add)
        }
        menu.addItem(withTitle: "Refresh now", action: #selector(refreshNow), keyEquivalent: "r").target = self
        menu.addItem(withTitle: "Quit", action: #selector(quit), keyEquivalent: "q").target = self
    }

    /// "Claude Code   5h 72% · W 54%", the summary in grey.
    private func title(for provider: Provider) -> NSAttributedString {
        let text = NSMutableAttributedString(string: provider.name + "  ",
                                             attributes: [.font: NSFont.menuFont(ofSize: 0)])
        let summary = provider.reading?.summary() ?? (provider.lastError != nil ? "needs attention" : "updating…")
        let warn = isWarning(provider) || provider.reading == nil && provider.lastError != nil
        text.append(NSAttributedString(string: (warn ? "⚠︎ " : "") + summary, attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular),
            .foregroundColor: provider.reading?.low == true ? NSColor.systemRed : NSColor.secondaryLabelColor]))
        return text
    }

    private func submenu(for provider: Provider) -> NSMenu {
        let menu = NSMenu()
        func info(_ title: String) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        func action(_ title: String, _ selector: Selector) {
            let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
            item.target = self
            item.representedObject = provider.id
            menu.addItem(item)
        }
        if let account = provider.reading?.account { info(account) }
        provider.reading?.details().forEach(info)
        if let error = provider.lastError { info("⚠︎ \(error)") }
        if let lastSuccess = provider.lastSuccess { info("Updated \(Format.time(lastSuccess))") }
        menu.addItem(.separator())
        let show = NSMenuItem(title: "Show in menu bar", action: #selector(choose(_:)), keyEquivalent: "")
        show.target = self
        show.representedObject = provider.id
        show.state = choice == provider.id ? .on : .off
        menu.addItem(show)
        if provider.reading?.details().first?.hasPrefix("Spent") == true || provider.id == "claude-api" {
            action(provider.budget == nil ? "Set monthly budget…" : "Change monthly budget…", #selector(setBudget(_:)))
        }
        if let selector = keyAction(for: provider) { action(provider.id == "codex" ? "Set OpenAI key…" : "Change key…", selector) }
        action("Open \(provider.page.host ?? "page")", #selector(openPage(_:)))
        return menu
    }

    private func hint(for provider: Provider) -> String {
        switch provider.id {
        case "claude": return "Claude Code: run `claude auth login` in Terminal"
        case "codex": return "Codex: run `codex login` in Terminal, or add an OpenAI key…"
        case "opencode": return "OpenCode: open it once"
        default: return "Claude API: add an Anthropic Admin key…"
        }
    }

    private func keyAction(for provider: Provider) -> Selector? {
        ["claude-api", "codex"].contains(provider.id) ? #selector(setKey(_:)) : nil
    }

    @objc private func choose(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        choice = id
        render()
    }

    @objc private func openPage(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        NSWorkspace.shared.open(provider(id).page)
    }

    /// Asks for an API key and keeps it in the Keychain item "AI Usage Bar". An empty answer removes it.
    @objc private func setKey(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let isAnthropic = id == "claude-api"
        let account = isAnthropic ? AppKeys.anthropicAdmin : AppKeys.openAI
        let text = isAnthropic
            ? "An Anthropic Admin key, from console.anthropic.com → Settings → Admin keys. It starts with sk-ant-admin. Leave it empty to remove it."
            : "An OpenAI admin key (sk-admin-…), from platform.openai.com → Settings → Organization → Admin keys. Project keys (sk-proj-…) cannot read spending. Leave it empty to use Codex's own sign-in again."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        guard let value = ask(title: isAnthropic ? "Anthropic Admin key" : "OpenAI key", text: text, field: field) else { return }
        if !isAnthropic && value.hasPrefix("sk-proj-") {
            let alert = NSAlert()
            alert.messageText = "This is a project key"
            alert.informativeText = "OpenAI lets only an admin key (sk-admin-…) read spending. Create one at platform.openai.com → Settings → Organization → Admin keys."
            alert.runModal()
            return
        }
        if value.isEmpty {
            AppKeys.delete(account)
        } else if !AppKeys.save(account, value) {
            NSSound.beep()
        }
        provider(id).reading = nil
        provider(id).nextDue = .distantPast
        tick()
    }

    @objc private func setBudget(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 120, height: 24))
        if let budget = provider(id).budget { field.stringValue = String(format: "%.0f", budget) }
        let text = "US dollars per month. The menu bar then shows what is left of it. Leave it empty to show the spending instead."
        guard let value = ask(title: "Monthly budget for \(provider(id).name)", text: text, field: field) else { return }
        UserDefaults.standard.set(Double(value.replacingOccurrences(of: ",", with: ".")) ?? 0, forKey: "budget.\(id)")
        provider(id).nextDue = .distantPast
        tick()
    }

    private func ask(title: String, text: String, field: NSTextField) -> String? {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @objc private func quit() { NSApp.terminate(nil) }

    /// macOS (System Settings → Menu Bar) can hide any menu bar icon. If it hid this one, say so once.
    private func warnIfHiddenByMacOS() {
        let key = "NSStatusItem VisibleCC \(Self.autosaveName)"
        guard let visible = UserDefaults.standard.object(forKey: key) as? Bool, !visible else { return }
        let alert = NSAlert()
        alert.messageText = "macOS is hiding AI Usage Bar"
        alert.informativeText = "Open System Settings → Menu Bar and switch on AI Usage Bar under \"Allow in the Menu Bar\"."
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.ControlCenter-Settings.extension")!)
        }
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
    app.run()
}
