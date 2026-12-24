import CFNetwork
import Darwin
import Foundation

enum IPCheckSite: String, Sendable {
    case ipify = "api.ipify.org"
    case claude = "claude.ai"

    var url: URL {
        switch self {
        case .ipify: return URL(string: "https://" + rawValue + "/")!
        case .claude: return URL(string: "https://claude.ai/cdn-cgi/trace?ks=" + UUID().uuidString)!
        }
    }

    var byteLimit: Int { self == .claude ? 4096 : 64 }
}

enum IPDiagnostics {
    // A slow VPN often needs more than a second for a reply; a missing reply is not a pause by itself.
    static let monitorTimeout: TimeInterval = 2.5

    static func validIP(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var address = in_addr()
        guard !value.utf8.contains(0), inet_pton(AF_INET, value, &address) == 1 else { return nil }
        return value
    }

    static func allowedIPs(_ input: String) -> [String]? {
        var addresses: [String] = []
        for part in input.components(separatedBy: ",") {
            guard let ip = validIP(part) else { return nil }
            if !addresses.contains(ip) { addresses.append(ip) }
        }
        return addresses
    }

    // This request uses the proxy configuration chosen by the macOS URL loading system.
    // It is a diagnostic comparison only and cannot grant a permit.
    static func systemProbe(site: IPCheckSite, configuration config: URLSessionConfiguration = .ephemeral) async -> String {
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForResource = 8
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let endpoint = site.url
            let (data, reply) = try await session.data(from: endpoint)
            guard let http = reply as? HTTPURLResponse, http.url == endpoint else { return "unexpected response URL or protocol" }
            guard http.statusCode == 200 else { return "HTTP " + String(http.statusCode) }
            return result(data, status: 0, site: site)
        } catch { return "error domain=\((error as NSError).domain) code=\((error as NSError).code)" }
    }

    static func allowsLocalRun(expected: String, direct: String, socks: String?) -> Bool {
        guard let allowed = allowedIPs(expected), allowed.contains(direct) else { return false }
        return socks.map { allowed.contains($0) } ?? true
    }

    static func result(_ data: Data, status: Int32, site: IPCheckSite = .ipify) -> String {
        guard status == 0 else {
            switch status {
            case 7: return "connection failed (curl 7)"
            case 63: return "response exceeded size limit (curl 63)"
            case 28: return "timeout (curl 28)"
            default: return "curl error (code " + String(status) + ")"
            }
        }
        let value = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard data.count <= site.byteLimit else { return "response too large" }
        if site == .claude {
            let lines = value.components(separatedBy: .newlines)
            let hosts = lines.filter { $0.hasPrefix("h=") }
            let ips = lines.filter { $0.hasPrefix("ip=") }
            if value.hasPrefix("<") { return "HTML received instead of trace" }
            guard hosts == ["h=claude.ai"] else { return "missing or unexpected trace host" }
            guard ips.count == 1 else { return "missing or duplicate trace IP" }
            let raw = String(ips[0].dropFirst(3))
            var v6 = in6_addr()
            if !raw.utf8.contains(0), inet_pton(AF_INET6, raw, &v6) == 1 {
                return "trace returned IPv6, rule requires IPv4"
            }
            return validIP(raw) ?? "invalid trace IP"
        }
        return validIP(value) ?? "invalid IPv4 response"
    }

    static let traceURL = URL(string: "https://1.1.1.1/cdn-cgi/trace")!

    /// HTTPS request made the same way the protected apps make theirs: through the macOS system proxy
    /// when one is set (proxy-mode VPN clients), otherwise through the default route (TUN mode).
    /// Cloudflare's trace returns the client IPv4 and its country in one reply.
    static func trace(timeout: TimeInterval) async -> TraceResult {
        await trace(url: traceURL, expectHost: nil, timeout: timeout)
    }

    /// `/cdn-cgi/trace` of any site behind Cloudflare. With `expectHost` the reply must come from that site
    /// (`h=` line), so a captive portal or a challenge page is never read as an address.
    static func trace(url: URL, expectHost: String?, timeout: TimeInterval) async -> TraceResult {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.waitsForConnectivity = false
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (data, reply) = try await session.data(from: url)
            guard let http = reply as? HTTPURLResponse else { return TraceResult(ip: nil, country: nil, detail: "unexpected response") }
            guard http.statusCode == 200 else { return TraceResult(ip: nil, country: nil, detail: "HTTP \(http.statusCode)") }
            guard data.count <= 4096 else { return TraceResult(ip: nil, country: nil, detail: "response too large") }
            let text = String(decoding: data, as: UTF8.self)
            if text.hasPrefix("<") { return TraceResult(ip: nil, country: nil, detail: "HTML instead of trace") }
            let lines = text.components(separatedBy: .newlines)
            func value(_ key: String) -> String? {
                lines.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
            }
            if let expectHost, value("h") != expectHost {
                return TraceResult(ip: nil, country: nil, detail: "unexpected trace host [\(value("h") ?? "none")]")
            }
            guard let raw = value("ip") else { return TraceResult(ip: nil, country: nil, detail: "missing trace IP") }
            let country = value("loc").flatMap { AllowList.countryCode($0) }
            guard let ip = validIP(raw) else {
                guard raw.contains(":"), let v6 = validIPv6(raw) else { return TraceResult(ip: nil, country: nil, detail: "invalid trace IP") }
                return TraceResult(ip: nil, country: country, detail: "IPv6 \(v6)" + (country.map { " loc=" + $0 } ?? ""), ipv6: v6)
            }
            return TraceResult(ip: ip, country: country, detail: ip + (country.map { " loc=" + $0 } ?? ""))
        } catch {
            let code = (error as NSError).code
            return TraceResult(ip: nil, country: nil,
                               detail: code == NSURLErrorTimedOut ? "timeout" : "error domain=\((error as NSError).domain) code=\(code)")
        }
    }

    /// Ask the AI service itself which IPv4 it sees. Tries the service's hosts in order.
    static func serviceTrace(_ service: AIService, timeout: TimeInterval) async -> (host: String, result: TraceResult) {
        var failures: [String] = []
        for host in service.hosts {
            guard let url = URL(string: "https://" + host + "/cdn-cgi/trace?ks=" + UUID().uuidString) else { continue }
            let result = await trace(url: url, expectHost: host, timeout: timeout)
            if result.ip != nil || result.ipv6 != nil { return (host, result) }
            failures.append(host + ": " + result.detail)
        }
        return (service.hosts.first ?? "none",
                TraceResult(ip: nil, country: nil, detail: failures.isEmpty ? "no service endpoint" : failures.joined(separator: "; ")))
    }

    static func interfaceReport(useSOCKS: Bool) -> String {
        guard let script = Bundle.main.url(forResource: "Check-routes", withExtension: "command") else {
            return "Diagnostic script missing."
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = [script.path, "--app"] + (useSOCKS ? [] : ["--no-socks"])
        process.standardOutput = output
        process.standardError = output
        do { try process.run() } catch { return "error domain=\((error as NSError).domain) code=\((error as NSError).code)" }
        let bytes = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let report = String(decoding: bytes, as: UTF8.self)
        return process.terminationStatus == 0 ? report : report + "\nInterface diagnostics failed."
    }

    static func check(happ: Bool, timeout: TimeInterval = 8, site: IPCheckSite = .ipify, details: Bool = false) -> String {
        let process = Process()
        let pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        let proxyArguments = happ ? ["--noproxy", "", "--proxy", "socks5h://127.0.0.1:10808"] : ["--noproxy", "*"]
        process.arguments = ["--disable", "--ipv4", "--silent", "--proto", "=https", "--max-time", String(timeout),
                             "--connect-timeout", String(min(timeout, 4)), "--max-filesize", String(site.byteLimit), "--write-out", details ? "\n%{http_code} %{remote_ip} %{time_total}" : "\n%{http_code}"] +
            proxyArguments + [site.url.absoluteString]
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return "failed to launch curl" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return result(Data(), status: process.terminationStatus, site: site) }
        guard let split = data.lastIndex(of: 10) else { return "missing HTTP status" }
        let fields = String(decoding: data.suffix(from: split + 1), as: UTF8.self).split(separator: " ")
        guard let status = fields.first else { return "missing HTTP status" }
        let measurement = status == "200" ? result(Data(data.prefix(upTo: split)), status: 0, site: site) : "HTTP " + status
        guard details, fields.count == 3, let peer = validIP(String(fields[1])) else { return measurement }
        let route = Process()
        let output = Pipe()
        route.executableURL = URL(fileURLWithPath: "/sbin/route")
        route.arguments = ["-n", "get", peer]
        route.standardOutput = output
        route.standardError = FileHandle.nullDevice
        var interface = "unknown"
        if (try? route.run()) != nil {
            let bytes = output.fileHandleForReading.readDataToEndOfFile()
            route.waitUntilExit()
            let lines = String(decoding: bytes, as: UTF8.self).components(separatedBy: .newlines)
            for line in lines {
                let parts = line.split(whereSeparator: { $0.isWhitespace })
                if parts.count == 2 && parts[0] == "interface:" { interface = String(parts[1]); break }
            }
        }
        return "\(measurement) peer=\(peer) interface_to_peer=\(interface) elapsed_s=\(fields[2])"
    }
}

struct TraceResult: Sendable {
    let ip: String?
    let country: String?
    let detail: String
    /// The site was reached over IPv6 (often through a proxy): the address, with `country` from Cloudflare's loc=.
    var ipv6: String? = nil
}

/// Allowed exits: exact IPv4 addresses and/or two-letter country codes (ISO 3166-1 alpha-2), comma separated.
struct AllowList: Equatable, Sendable {
    let ips: [String]
    let countries: [String]

    var text: String { (ips + countries).joined(separator: ", ") }
    var isEmpty: Bool { ips.isEmpty && countries.isEmpty }

    static func parse(_ input: String) -> AllowList? {
        var ips: [String] = []
        var countries: [String] = []
        for raw in input.components(separatedBy: ",") {
            let part = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if let ip = IPDiagnostics.validIP(part) {
                if !ips.contains(ip) { ips.append(ip) }
            } else if let code = countryCode(part) {
                if !countries.contains(code) { countries.append(code) }
            } else { return nil }
        }
        return AllowList(ips: ips, countries: countries)
    }

    static func countryCode(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard value.unicodeScalars.count == 2,
              value.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else { return nil }
        return value
    }

    /// true: allowed; false: not allowed; nil: the decision needs the IP's country, which is unknown.
    func allows(ip: String, country: String?) -> Bool? {
        if ips.contains(ip) { return true }
        if countries.isEmpty { return false }
        guard let country else { return nil }
        return countries.contains(country)
    }

    func needsCountry(for ip: String) -> Bool { !ips.contains(ip) && !countries.isEmpty }

    /// IPv6 exit under this rule. The rule lists IPv4 addresses and countries, so an IPv6 exit passes by country:
    /// - countries in the rule: the IPv6 exit must be in one of them;
    /// - addresses only, through a proxy (Happ, v2ray and the like): the proxy server goes out over IPv6
    ///   itself, so its IPv6 exit must be in the same country as the IPv4 exit;
    /// - addresses only, without a proxy: a working IPv6 is not the tunnel's address — a leak.
    /// `nil`: a country is needed but unknown — not a pass either.
    func allowsIPv6(country: String?, viaProxy: Bool, exitCountry: String?) -> Bool? {
        if !countries.isEmpty {
            guard let country else { return nil }
            return countries.contains(country)
        }
        guard viaProxy else { return false }
        guard let country, let exitCountry else { return nil }
        return country == exitCountry
    }

    static func flag(_ code: String) -> String {
        String(String.UnicodeScalarView(code.unicodeScalars.compactMap { UnicodeScalar(127_397 + $0.value) }))
    }
}

/// macOS system proxy, as set by proxy-mode VPN clients (v2rayN, Hiddify, Clash, Happ in proxy mode).
struct SystemProxy: Equatable, Sendable {
    let enabled: Bool
    let summary: String

    static let off = SystemProxy(enabled: false, summary: "none")

    static func current() -> SystemProxy {
        guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else { return off }
        func on(_ key: String) -> Bool { (settings[key] as? NSNumber)?.boolValue ?? false }
        func endpoint(_ host: String, _ port: String) -> String {
            (settings[host] as? String ?? "?") + ":" + String((settings[port] as? NSNumber)?.intValue ?? 0)
        }
        var parts: [String] = []
        if on("SOCKSEnable") { parts.append("socks=" + endpoint("SOCKSProxy", "SOCKSPort")) }
        if on("HTTPSEnable") { parts.append("https=" + endpoint("HTTPSProxy", "HTTPSPort")) }
        if on("HTTPEnable") { parts.append("http=" + endpoint("HTTPProxy", "HTTPPort")) }
        if on("ProxyAutoConfigEnable") { parts.append("pac=" + (settings["ProxyAutoConfigURLString"] as? String ?? "?")) }
        return parts.isEmpty ? off : SystemProxy(enabled: true, summary: parts.joined(separator: " "))
    }
}

/// Country of an IPv4, cached on disk. Lookups go to api.country.is, then ipinfo.io as a fallback.
/// A new exit IP is looked up once; later checks use the cache.
@MainActor
final class GeoCountry {
    static let shared = GeoCountry()
    private static let key = "GeoCountryCache"
    private var cache: [String: String]
    private var pending: [String: Task<String?, Never>] = [:]

    init() {
        cache = UserDefaults.standard.dictionary(forKey: Self.key) as? [String: String] ?? [:]
    }

    func cached(_ ip: String) -> String? { cache[ip] }

    func remember(_ ip: String, _ country: String) {
        guard cache[ip] != country else { return }
        if cache.count > 500 { cache.removeAll() }
        cache[ip] = country
        UserDefaults.standard.set(cache, forKey: Self.key)
    }

    func country(for ip: String) async -> String? {
        if let known = cache[ip] { return known }
        if let running = pending[ip] { return await running.value }
        let lookup = Task.detached { await GeoCountry.fetch(ip) }
        pending[ip] = lookup
        let value = await lookup.value
        pending[ip] = nil
        if let value { remember(ip, value) }
        return value
    }

    nonisolated static func fetch(_ ip: String) async -> String? {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 4
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        if let url = URL(string: "https://api.country.is/" + ip),
           let reply = try? await session.data(from: url),
           let object = (try? JSONSerialization.jsonObject(with: reply.0)) as? [String: Any],
           let code = (object["country"] as? String).flatMap({ AllowList.countryCode($0) }) {
            return code
        }
        if let url = URL(string: "https://ipinfo.io/" + ip + "/country"),
           let reply = try? await session.data(from: url),
           let code = AllowList.countryCode(String(decoding: reply.0, as: UTF8.self)) {
            return code
        }
        return nil
    }
}

/// AI services whose own servers can tell which IP the user comes from.
/// Sites behind Cloudflare answer `/cdn-cgi/trace` with the client IP and country.
struct AIService: Sendable, Equatable {
    let name: String
    /// Lower-case fragments of the app name or bundle identifier.
    let match: [String]
    /// Hosts asked in order; empty when the service offers no such check.
    let hosts: [String]

    static let all: [AIService] = [
        AIService(name: "Claude", match: ["claude", "anthropic"], hosts: ["claude.ai", "api.anthropic.com"]),
        AIService(name: "Codex", match: ["codex"], hosts: ["chatgpt.com", "api.openai.com"]),
        AIService(name: "ChatGPT", match: ["chatgpt", "com.openai"], hosts: ["chatgpt.com", "api.openai.com"]),
        AIService(name: "Cursor", match: ["cursor", "com.todesktop"], hosts: ["cursor.com", "api2.cursor.sh"]),
        AIService(name: "Perplexity", match: ["perplexity"], hosts: ["www.perplexity.ai", "perplexity.ai"]),
        AIService(name: "Windsurf", match: ["windsurf", "codeium", "exafunction"], hosts: ["windsurf.com", "codeium.com"]),
        // Google and GitHub do not tell clients their IP; only the general checks apply.
        AIService(name: "Gemini", match: ["gemini"], hosts: []),
        AIService(name: "GitHub Copilot", match: ["copilot"], hosts: []),
    ]

    static func forApp(_ app: URL) -> AIService? {
        let name = app.deletingPathExtension().lastPathComponent.lowercased()
        let bundle = (Bundle(url: app)?.bundleIdentifier ?? "").lowercased()
        return all.first { service in service.match.contains { name.contains($0) || bundle.contains($0) } }
    }
}

// MARK: - Leak checks

/// IPv6 path: `reachable == false` means the Mac has no IPv6 route, so nothing can leave over IPv6.
struct IPv6Probe: Sendable, Equatable {
    let reachable: Bool?
    let ip: String?
    let country: String?
    let detail: String
}

/// Which DNS resolver answers this Mac's lookups. `viaTunnel` — a fake-ip or private resolver address,
/// i.e. the VPN client handles DNS itself.
struct DNSProbe: Sendable, Equatable {
    let resolver: String?
    let viaTunnel: Bool
    let detail: String
}

extension IPDiagnostics {
    static func validIPv6(_ input: String) -> String? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        var address = in6_addr()
        guard !value.isEmpty, !value.utf8.contains(0), inet_pton(AF_INET6, value, &address) == 1 else { return nil }
        return value
    }

    /// One IPv6 rule for the protection and the main screen (fail closed):
    /// no IPv6 route → `true`; IPv6 works → `allowsIPv6`; anything that cannot be confirmed → `nil`,
    /// which never counts as a pass.
    static func ipv6Verdict(_ probe: IPv6Probe, rules: AllowList?, viaProxy: Bool, exitCountry: String?) -> Bool? {
        if probe.reachable == false { return true }
        guard probe.ip != nil else { return nil }
        guard let rules, !rules.isEmpty else { return false }
        return rules.allowsIPv6(country: probe.country, viaProxy: viaProxy, exitCountry: exitCountry)
    }

    /// Requests an IPv6-only address. No route → IPv6 is closed; an answer → the IPv6 exit and its country.
    /// Goes the way the apps go: through the system proxy when there is one, otherwise direct.
    /// A timeout counts as closed: a VPN that drops IPv6 lets nothing out over it.
    static func ipv6Trace(timeout: TimeInterval, direct: Bool = false) async -> IPv6Probe {
        let closedCodes = [NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost, NSURLErrorNotConnectedToInternet,
                           NSURLErrorCannotFindHost, NSURLErrorTimedOut, NSURLErrorDNSLookupFailed]
        var failures: [String] = []
        // Cloudflare's IPv6 resolver address (trace with country), then an IPv6-only text service.
        for (address, isTrace) in [("https://[2606:4700:4700::1111]/cdn-cgi/trace", true), ("https://ipv6.icanhazip.com/", false)] {
            guard let url = URL(string: address) else { continue }
            let config = URLSessionConfiguration.ephemeral
            config.requestCachePolicy = .reloadIgnoringLocalCacheData
            config.timeoutIntervalForRequest = timeout
            config.timeoutIntervalForResource = timeout
            config.waitsForConnectivity = false
            if direct { config.connectionProxyDictionary = [:] }
            let session = URLSession(configuration: config)
            defer { session.invalidateAndCancel() }
            do {
                let (data, reply) = try await session.data(from: url)
                guard (reply as? HTTPURLResponse)?.statusCode == 200, data.count <= 4096 else {
                    failures.append(url.host ?? "?") ; continue
                }
                let text = String(decoding: data, as: UTF8.self)
                var raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
                var country: String?
                if isTrace {
                    let lines = text.components(separatedBy: .newlines)
                    raw = lines.first { $0.hasPrefix("ip=") }.map { String($0.dropFirst(3)) } ?? ""
                    country = lines.first { $0.hasPrefix("loc=") }.flatMap { AllowList.countryCode(String($0.dropFirst(4))) }
                }
                guard let ip = validIPv6(raw) else { failures.append("invalid answer"); continue }
                return IPv6Probe(reachable: true, ip: ip, country: country, detail: ip + (country.map { " loc=" + $0 } ?? ""))
            } catch {
                let code = (error as NSError).code
                if closedCodes.contains(code) {
                    return IPv6Probe(reachable: false, ip: nil, country: nil, detail: "no IPv6 route (code=\(code))")
                }
                failures.append("code=\(code)")
            }
        }
        return IPv6Probe(reachable: nil, ip: nil, country: nil, detail: "unknown: " + failures.joined(separator: "; "))
    }

    /// `whoami.akamai.net` resolves to the address of the resolver that asked Akamai, i.e. the DNS
    /// server this Mac really uses (after any VPN or ISP forwarding).
    static func dnsResolver() async -> DNSProbe {
        await Task.detached { () -> DNSProbe in
            var hints = addrinfo()
            hints.ai_family = AF_INET
            hints.ai_socktype = SOCK_STREAM
            var result: UnsafeMutablePointer<addrinfo>?
            let status = getaddrinfo("whoami.akamai.net", nil, &hints, &result)
            guard status == 0, let first = result, let socket = first.pointee.ai_addr else {
                return DNSProbe(resolver: nil, viaTunnel: false, detail: "lookup failed code=\(status)")
            }
            defer { freeaddrinfo(result) }
            var address = socket.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &address, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return DNSProbe(resolver: nil, viaTunnel: false, detail: "unreadable answer")
            }
            let ip = String(cString: buffer)
            let tunnel = isPrivateOrFake(ip)
            return DNSProbe(resolver: ip, viaTunnel: tunnel, detail: ip + (tunnel ? " (fake-ip/private: DNS handled by the VPN client)" : ""))
        }.value
    }

    /// Private, CGNAT, loopback and the 198.18.0.0/15 fake-ip range used by VPN clients.
    static func isPrivateOrFake(_ ip: String) -> Bool {
        let parts = ip.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _): return true
        case (172, 16...31), (192, 168), (198, 18...19), (100, 64...127): return true
        default: return false
        }
    }
}
