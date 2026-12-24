import Darwin
import Foundation

/// Match the VPN's main executable. A surviving proxy helper cannot stand in for a closed GUI app.
struct VPNProcess {
    struct Instance: Equatable {
        let pid: Int32
        let seconds: UInt64
        let micros: UInt64
    }
    let executable: String
    private var cached: Instance?

    init?(app: URL) {
        guard let path = Bundle(url: app)?.executableURL?.path, let canonical = realpath(path, nil) else { return nil }
        executable = String(cString: canonical)
        free(canonical)
    }

    private init(none: Void) { executable = "" }

    /// No VPN app to watch (a SOCKS/HTTP proxy or a router VPN): only the IP checks decide.
    static let none = VPNProcess(none: ())
    var isNone: Bool { executable.isEmpty }

    private func instance(_ pid: Int32) -> Instance? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), info.pbi_status != UInt32(SZOMB),
              info.pbi_status != UInt32(SSTOP) else { return nil }
        return Instance(pid: pid, seconds: info.pbi_start_tvsec, micros: info.pbi_start_tvusec)
    }

    mutating func current() -> Instance? {
        if executable.isEmpty { return Instance(pid: 0, seconds: 0, micros: 0) }
        if let cached, instance(cached.pid) == cached { return cached }
        cached = nil
        let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
        guard bytes > 0 else { return nil }
        var pids = [Int32](repeating: 0, count: Int(bytes) / 4 + 64)
        let capacity = Int32(pids.count * 4)
        let used = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, capacity)
        guard used > 0 else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = UInt32(path.count)
        for pid in pids.prefix(Int(used) / 4) {
            guard proc_pidpath(pid, &path, length) > 0, String(cString: path) == executable,
                  let candidate = instance(pid) else { continue }
            cached = candidate
            break
        }
        return cached
    }
}

/// Decision for the guard: `true` renews the permit, `false` pauses at once,
/// `nil` means "no fresh answer" — the permit is not renewed and expires on its own (6 s).
///
/// Route detection is automatic on every check:
/// - direct / TUN VPN (no system proxy): STUN over UDP is the main check; while STUN gets no answer,
///   an HTTPS trace over the same route stands in.
/// - proxy-mode VPN (macOS system proxy set): UDP bypasses the proxy, so STUN would see the home IP.
///   The HTTPS trace through the system proxy is the only check — the same path the apps take.
@MainActor
final class ConnectionWatch {
    private var vpn: VPNProcess
    private let ip: String
    private let rules: AllowList?
    private let useSOCKS: Bool
    private let probe: @Sendable (Bool) async -> String
    private let trace: @Sendable () async -> TraceResult
    /// Real network checks (false only in tests that inject `probe`).
    private let live: Bool
    private let verdict: (Bool?, String) -> Void
    /// Separate one-off events for the log (not decisions).
    var event: (String) -> Void = { _ in }
    /// AI services of the protected apps. Their own servers are asked which IP they see (every 15 s,
    /// every 3 s while one sees a wrong address). This catches VPN routing rules that send a service
    /// past the tunnel while the general checks still go through it.
    var services: [AIService] = []
    /// Every fresh check, for the main screen: STUN IPv4 and its country, HTTPS trace when it ran.
    var observed: (_ stun: String?, _ stunCountry: String?, _ trace: TraceResult?) -> Void = { _, _, _ in }
    /// IPv6 leak check: every 10 s while IPv6 is fine, every 3 s otherwise, and at once after a network
    /// or VPN change. Result and verdict (nil — not confirmed).
    var ipv6Observed: (_ probe: IPv6Probe, _ verdict: Bool?) -> Void = { _, _ in }
    /// `nil` until a check confirms IPv6 (also right after a network change): the permit is not renewed.
    private var ipv6Verdict: Bool?
    private var ipv6CheckedAt: ContinuousClock.Instant?
    private var ipv6Task: Task<Void, Never>?
    private var ipv6Seen = ""
    /// The IPv4 exit and its country: in proxy mode with a rule of addresses only, the IPv6 exit is compared with it.
    private var exitIPv4: String?
    private var exitCountry: String?
    /// Every service check: what the AI service itself sees.
    var serviceObserved: (_ name: String, _ host: String, _ result: TraceResult) -> Void = { _, _, _ in }
    private struct ServiceState {
        var verdict: Bool?
        var seen = ""
        var checkedAt: ContinuousClock.Instant?
        var task: Task<Void, Never>?
    }
    private var serviceStates: [String: ServiceState] = [:]
    /// Services whose own servers currently see an address outside the rule.
    private var serviceMismatch: [String] {
        serviceStates.values.filter { $0.verdict == false }.map { $0.seen }.sorted()
    }
    private var instance: VPNProcess.Instance?
    private var networkUp = false
    private var stunFailing = false
    private var proxyMode: Bool?
    private var polling: Task<Void, Never>?
    private var checks: Task<Void, Never>?

    init(vpn: VPNProcess, ip: String, useSOCKS: Bool,
         probe: (@Sendable (Bool) async -> String)? = nil, verdict: @escaping (Bool?, String) -> Void) {
        self.vpn = vpn
        self.ip = ip
        self.rules = AllowList.parse(ip)
        self.useSOCKS = useSOCKS
        self.live = probe == nil
        self.probe = probe ?? { happ in
            if happ {
                return await Task.detached { IPDiagnostics.check(happ: true, timeout: IPDiagnostics.monitorTimeout) }.value
            }
            return await STUN.measure(timeout: IPDiagnostics.monitorTimeout)
        }
        self.trace = { await IPDiagnostics.trace(timeout: IPDiagnostics.monitorTimeout) }
        self.verdict = verdict
    }

    func start() {
        verdict(false, ConnectionWatch.describe("initializing", allowed: ip))
        polling = Task {
            while !Task.isCancelled {
                let current = vpn.current()
                if current != instance {
                    instance = current
                    recheck()
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
        }
    }

    func networkChanged(available: Bool) {
        guard polling != nil else { return }
        networkUp = available
        instance = vpn.current()
        recheck()
    }

    private func recheck() {
        checks?.cancel()
        checks = nil
        // The network or the VPN changed: that is exactly when IPv6 can start going past the tunnel.
        // The old IPv6 answer no longer counts; check again at once.
        ipv6Task?.cancel()
        ipv6Task = nil
        ipv6CheckedAt = nil
        ipv6Verdict = nil
        ipv6Seen = "not checked yet"
        exitIPv4 = nil
        exitCountry = nil
        guard networkUp else { verdict(false, ConnectionWatch.describe("network_unavailable", allowed: ip)); return }
        guard let selected = instance else { verdict(false, ConnectionWatch.describe("vpn_process_unavailable", allowed: ip, vpnPath: vpn.executable)); return }
        verdict(false, ConnectionWatch.describe("probe_pending", allowed: ip, pid: selected.pid))
        checks = Task {
            while !Task.isCancelled {
                checkServiceIfDue()
                checkIPv6IfDue()
                let started = ContinuousClock.now
                let proxy = live ? SystemProxy.current() : SystemProxy.off
                if live && proxy.enabled != proxyMode {
                    proxyMode = proxy.enabled
                    event(proxy.enabled ? "route_mode=proxy " + proxy.summary + " checks=https_via_proxy stun=skipped"
                                        : "route_mode=direct checks=stun+https_fallback")
                }
                let useStun = !proxy.enabled
                let useTrace = live && (proxy.enabled || stunFailing)
                async let directIP: String? = useStun ? probe(false) : nil
                async let socksIP: String? = useSOCKS ? probe(true) : nil
                async let traced: TraceResult? = useTrace ? trace() : nil
                let results = await (directIP, socksIP, traced)
                guard !Task.isCancelled else { return }
                guard vpn.current() == selected else {
                    instance = vpn.current()
                    recheck()
                    return
                }
                let fresh = started.duration(to: .now) <= .milliseconds(3000)
                let stun = results.0.flatMap { IPDiagnostics.validIP($0) }
                if live && useStun {
                    let wasFailing = stunFailing
                    stunFailing = stun == nil
                    if wasFailing != stunFailing {
                        event(stunFailing ? "probe_mode=https_fallback cause=stun_no_answer stun_udp=[\(results.0 ?? "")]"
                                          : "probe_mode=stun cause=stun_answering_again")
                    }
                }
                if let tracedIP = results.2?.ip, let tracedCountry = results.2?.country {
                    GeoCountry.shared.remember(tracedIP, tracedCountry)
                }
                // STUN is the main check in direct mode; the HTTPS trace stands in when STUN gave no answer
                // and is the only check in proxy mode.
                let observed: String?
                var country: String?
                let source: String
                if let stun {
                    observed = stun; source = "stun"; country = GeoCountry.shared.cached(stun)
                } else if let tracedIP = results.2?.ip {
                    observed = tracedIP; source = proxy.enabled ? "https_proxy" : "https_direct"; country = results.2?.country
                } else {
                    observed = nil; source = "none"
                }
                if fresh, let observed, country == nil, rules?.needsCountry(for: observed) == true {
                    country = await GeoCountry.shared.country(for: observed)
                    guard !Task.isCancelled else { return }
                }
                if fresh {
                    self.observed(stun, stun.flatMap { country ?? GeoCountry.shared.cached($0) }, results.2)
                }
                if fresh, let observed {
                    if observed != exitIPv4 { exitIPv4 = observed; exitCountry = nil }
                    if let known = country ?? GeoCountry.shared.cached(observed) { exitCountry = known }
                }
                let socksOK = results.1.map { IPDiagnostics.validIP($0) != nil } ?? true
                var decision: Bool?
                var reason: String
                if !fresh { decision = nil; reason = "stale_probe" }
                else if rules == nil || rules?.isEmpty == true { decision = false; reason = "invalid_allowlist" }
                else if observed == nil { decision = nil; reason = useTrace ? "probe_unavailable" : "stun_unavailable" }
                else if !socksOK { decision = nil; reason = "socks_unavailable" }
                else {
                    let list = rules!
                    let address = observed!
                    switch list.allows(ip: address, country: country) {
                    case .some(true):
                        if let socks = results.1, list.allows(ip: socks, country: nil) != true {
                            decision = false; reason = "socks_ipv4_mismatch"
                        } else {
                            decision = true; reason = list.ips.contains(address) ? "allowed_ipv4" : "allowed_country"
                        }
                    case .some(false):
                        decision = false; reason = list.countries.isEmpty ? "ipv4_mismatch" : "country_mismatch"
                    case .none:
                        decision = nil; reason = "country_unknown"
                    }
                }
                // The service itself sees an address outside the rule: pause even if the general checks pass.
                let mismatched = serviceMismatch
                if !mismatched.isEmpty && decision != false {
                    decision = false
                    reason = "service_ip_mismatch"
                }
                // IPv6 goes past the VPN: apps would reach the internet over it.
                if ipv6Verdict == false && decision != false {
                    decision = false
                    reason = "ipv6_leak"
                } else if live && ipv6Verdict == nil && decision == true {
                    // IPv6 not confirmed yet (first check, network change, country unknown): don't renew the permit.
                    decision = nil
                    reason = "ipv6_unverified"
                }
                verdict(decision, ConnectionWatch.describe(reason, allowed: ip, pid: selected.pid, source: source,
                                                           country: country, stun: useStun ? results.0 : nil,
                                                           https: results.2?.detail, socks: results.1,
                                                           service: mismatched.isEmpty ? nil : mismatched.joined(separator: "; "),
                                                           ipv6: ipv6Verdict != true ? ipv6Seen : nil))
                // Leave room for the next probes inside the guard lease (6 s; about two missed checks are tolerated).
                // While allowed, one check per second is enough: the permit lives 6 s, and the clear
                // signals (VPN closed, network lost) are caught at once by separate watchers.
                let pause = decision == true ? 1000 : (decision == nil ? 80 : 500)
                try? await Task.sleep(for: .milliseconds(pause))
            }
        }
    }

    func stop() {
        polling?.cancel()
        checks?.cancel()
        for state in serviceStates.values { state.task?.cancel() }
        ipv6Task?.cancel()
        ipv6Task = nil
        polling = nil
        checks = nil
        serviceStates = [:]
    }

    private func checkIPv6IfDue() {
        guard live, ipv6Task == nil else { return }
        let interval: Duration = ipv6Verdict == true ? .seconds(10) : .seconds(3)
        if let last = ipv6CheckedAt, last.duration(to: .now) < interval { return }
        ipv6Task = Task { await self.checkIPv6() }
    }

    private func checkIPv6() async {
        let viaProxy = SystemProxy.current().enabled
        let probe = await IPDiagnostics.ipv6Trace(timeout: 4, direct: !viaProxy)
        guard !Task.isCancelled else { return }
        var country = probe.country
        let byExit = viaProxy && rules?.countries.isEmpty == true
        if let ip = probe.ip, country == nil, rules?.countries.isEmpty == false || byExit {
            country = await GeoCountry.shared.country(for: ip)
        }
        if probe.ip != nil, byExit { await lookUpExitCountry() }
        guard !Task.isCancelled else { return }
        let checked = IPv6Probe(reachable: probe.reachable, ip: probe.ip, country: country, detail: probe.detail)
        let seenVerdict = IPDiagnostics.ipv6Verdict(checked, rules: rules, viaProxy: viaProxy, exitCountry: exitCountry)
        let seen = probe.detail + (country.map { " country=" + $0 } ?? "")
        if seenVerdict != ipv6Verdict || (seenVerdict != true && seen != ipv6Seen) {
            let label = seenVerdict == true ? (probe.reachable == false ? "closed" : "allowed_country") : (seenVerdict == false ? "leak" : "unverified")
            event("ipv6_check route=\(viaProxy ? "proxy" : "direct") result=[\(seen)] exit_country=\(exitCountry ?? "?") verdict=\(label)")
        }
        ipv6Verdict = seenVerdict
        ipv6Seen = seen
        ipv6CheckedAt = .now
        ipv6Task = nil
        ipv6Observed(checked, seenVerdict)
    }

    /// Country of the current IPv4 exit, looked up when the main check did not need it.
    private func lookUpExitCountry() async {
        guard exitCountry == nil, let ipv4 = exitIPv4 else { return }
        let found = await GeoCountry.shared.country(for: ipv4)
        if exitIPv4 == ipv4, exitCountry == nil { exitCountry = found }
    }

    private func checkServiceIfDue() {
        guard live, let rules, !rules.isEmpty else { return }
        for service in services where !service.hosts.isEmpty {
            let state = serviceStates[service.name] ?? ServiceState()
            guard state.task == nil else { continue }
            let interval: Duration = state.verdict == false ? .seconds(3) : .seconds(15)
            if let last = state.checkedAt, last.duration(to: .now) < interval { continue }
            var running = state
            running.task = Task { await self.checkService(service, rules: rules) }
            serviceStates[service.name] = running
        }
    }

    private func checkService(_ service: AIService, rules: AllowList) async {
        let found = await IPDiagnostics.serviceTrace(service, timeout: 5)
        guard !Task.isCancelled else { return }
        var country = found.result.country
        if let ip = found.result.ip, country == nil, rules.needsCountry(for: ip) {
            country = await GeoCountry.shared.country(for: ip)
        } else if found.result.ip == nil, let v6 = found.result.ipv6 {
            if country == nil, !rules.countries.isEmpty || proxyMode == true { country = await GeoCountry.shared.country(for: v6) }
            if proxyMode == true, rules.countries.isEmpty { await lookUpExitCountry() }
        }
        guard !Task.isCancelled, var state = serviceStates[service.name] else { return }
        if let ip = found.result.ip, let country { GeoCountry.shared.remember(ip, country) }
        // No answer from the service is not a reason to pause: only a wrong address is.
        var seenVerdict = found.result.ip.flatMap { rules.allows(ip: $0, country: country) }
        // The service sees the app over IPv6 (a proxy server that goes out over IPv6): the IPv6 rule decides;
        // a country that cannot be found is a mismatch — the service did answer.
        if found.result.ip == nil, found.result.ipv6 != nil {
            seenVerdict = rules.allowsIPv6(country: country, viaProxy: proxyMode == true, exitCountry: exitCountry) ?? false
        }
        let seen = "\(service.name) \(found.host) [\(found.result.detail)]"
        serviceObserved(service.name, found.host,
                        TraceResult(ip: found.result.ip, country: country, detail: found.result.detail, ipv6: found.result.ipv6))
        let label = seenVerdict == true ? "ok" : (seenVerdict == false ? "mismatch" : "unavailable")
        if seenVerdict != state.verdict || (seenVerdict != nil && seen != state.seen) {
            event("service_check service=\(service.name) host=\(found.host) result=[\(found.result.detail)] verdict=\(label)")
        }
        state.verdict = seenVerdict
        state.seen = seen
        state.checkedAt = .now
        state.task = nil
        serviceStates[service.name] = state
    }

    /// Stable machine fields. Timing is left out so the log records a line only when something changed.
    static func describe(_ reason: String, allowed: String, pid: Int32? = nil, vpnPath: String? = nil,
                         source: String? = nil, country: String? = nil,
                         stun: String? = nil, https: String? = nil, socks: String? = nil,
                         service: String? = nil, ipv6: String? = nil) -> String {
        var fields = "reason=\(reason)"
        if let pid, pid != 0 { fields += " vpn_pid=\(pid)" }
        if let vpnPath { fields += " vpn_executable=[\(vpnPath)]" }
        if let source { fields += " source=\(source)" }
        if let country { fields += " country=\(country)" }
        if let stun { fields += " stun_udp=[\(stun)]" }
        if let https { fields += " https_trace=[\(https)]" }
        if let socks { fields += " socks5=[\(socks)]" }
        if let service { fields += " service_sees=[\(service)]" }
        if let ipv6 { fields += " ipv6=[\(ipv6)]" }
        fields += " allowed=[\(allowed)]"
        return fields
    }
}
