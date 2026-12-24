using System.Diagnostics;

namespace KillSwitch.Core;

/// <summary>One protection decision. Allow: true renews the permit, false pauses at once,
/// null means "no fresh answer" — the permit is not renewed and expires on its own.</summary>
public sealed record Verdict(bool? Allow, string Reason, string Detail);

/// <summary>A fresh check, for the main screen.</summary>
public sealed record Observation(string? StunIp, string? StunCountry, int StunMillis, TraceResult? Trace,
                                 string? Ip, string? Country, string Source, bool ProxyMode);

public sealed record ServiceObservation(string Name, string Host, TraceResult Result, bool? Verdict);

public sealed class WatchEnvironment
{
    public required Func<bool> VpnRunning { get; init; }
    public required Func<bool> NetworkUp { get; init; }
    /// <summary>System proxy: enabled flag and a short summary for the log.</summary>
    public required Func<(bool Enabled, string Summary)> Proxy { get; init; }
    public Func<CancellationToken, Task<(string? Ip, string Detail, int Millis)>> StunProbe { get; init; } =
        token => Stun.MeasureAsync(ConnectionWatch.ProbeTimeout, token);
    public Func<CancellationToken, Task<TraceResult>> TraceProbe { get; init; } =
        token => Trace.FetchAsync(ConnectionWatch.ProbeTimeout, token);
    public bool Live { get; init; } = true;
    public Func<CancellationToken, Task<IPv6Probe>> IPv6 { get; init; } =
        token => LeakChecks.IPv6Async(TimeSpan.FromSeconds(4), token);
}

/// <summary>
/// Route detection is automatic on every check:
/// - direct / TUN VPN (no system proxy): STUN over UDP is the main check; while STUN gets no answer,
///   an HTTPS trace over the same route stands in.
/// - proxy-mode VPN (Windows system proxy set): UDP bypasses the proxy, so STUN would see the home IP.
///   The HTTPS trace through the system proxy is the only check — the same path the apps take.
/// </summary>
public sealed class ConnectionWatch
{
    public static readonly TimeSpan ProbeTimeout = TimeSpan.FromSeconds(2.5);
    public static readonly TimeSpan Freshness = TimeSpan.FromSeconds(3);

    readonly WatchEnvironment env;
    readonly AllowList? rules;
    readonly GeoCountry geo;
    readonly AIService[] services;
    readonly object gate = new();
    readonly Dictionary<string, ServiceState> serviceStates = new();
    CancellationTokenSource? wake;
    bool stunFailing;
    bool? proxyMode;

    sealed class ServiceState
    {
        public bool? Verdict;
        public string Seen = "";
        public DateTime? CheckedAt;
        public bool Running;
    }

    public event Action<Verdict>? VerdictChanged;
    public event Action<Observation>? Observed;
    public event Action<ServiceObservation>? ServiceObserved;
    public event Action<string>? Event;
    public event Action<IPv6Probe, bool?>? IPv6Observed;

    /// <summary>Null until a check confirms IPv6 (also right after a network change): the permit is not renewed.</summary>
    bool? ipv6Verdict;
    string ipv6Seen = "";
    DateTime? ipv6CheckedAt;
    bool ipv6Running;
    /// <summary>Bumped on every network change, so an IPv6 answer about the old route is thrown away.</summary>
    int ipv6Generation;
    /// <summary>The IPv4 exit and its country: in proxy mode with a rule of addresses only, the IPv6 exit is compared with it.</summary>
    string? exitIPv4, exitCountry;

    public ConnectionWatch(WatchEnvironment env, string allowList, GeoCountry geo, IEnumerable<AIService> services)
    {
        this.env = env;
        rules = AllowList.Parse(allowList);
        this.geo = geo;
        this.services = services.Where(s => s.Hosts.Length > 0).DistinctBy(s => s.Name).ToArray();
    }

    /// <summary>Network changed: skip the current pause and check again at once.</summary>
    public void Wake()
    {
        lock (gate)
        {
            // Old answers from services describe the previous route: ask them again at once.
            foreach (var state in serviceStates.Values) { state.Verdict = null; state.CheckedAt = null; }
            // That is exactly when IPv6 can start going past the tunnel: the old answer no longer counts.
            ipv6CheckedAt = null;
            ipv6Verdict = null;
            ipv6Seen = "not checked yet";
            ipv6Running = false;
            ipv6Generation++;
            exitIPv4 = null; exitCountry = null;
            wake?.Cancel();
        }
    }

    /// <summary>The route has just changed (VPN connected or dropped): pause until a fresh check passes,
    /// so nothing slips out while the new route is being checked.</summary>
    public void NetworkChanged()
    {
        VerdictChanged?.Invoke(new Verdict(false, "probe_pending", "network_changed"));
        Wake();
    }

    public async Task RunAsync(CancellationToken stop)
    {
        VerdictChanged?.Invoke(new Verdict(false, "initializing", ""));
        while (!stop.IsCancellationRequested)
        {
            CancellationTokenSource sleeper;
            lock (gate) { wake?.Dispose(); wake = CancellationTokenSource.CreateLinkedTokenSource(stop); sleeper = wake; }
            var pause = await CheckOnceAsync(stop);
            try { await Task.Delay(pause, sleeper.Token); } catch (OperationCanceledException) { }
        }
    }

    async Task<int> CheckOnceAsync(CancellationToken stop)
    {
        if (!env.NetworkUp()) { VerdictChanged?.Invoke(new Verdict(false, "network_unavailable", "")); return 500; }
        if (!env.VpnRunning()) { VerdictChanged?.Invoke(new Verdict(false, "vpn_process_unavailable", "")); return 300; }

        CheckServicesIfDue(stop);
        CheckIPv6IfDue(stop);
        var started = Stopwatch.StartNew();
        (bool Enabled, string Summary) proxy = env.Live ? env.Proxy() : (false, "none");
        if (env.Live && proxy.Enabled != proxyMode)
        {
            proxyMode = proxy.Enabled;
            Event?.Invoke(proxy.Enabled ? "route_mode=proxy " + proxy.Summary + " checks=https_via_proxy stun=skipped"
                                        : "route_mode=direct checks=stun+https_fallback");
        }
        var useStun = !proxy.Enabled;
        var useTrace = proxy.Enabled || stunFailing;
        Task<(string? Ip, string Detail, int Millis)> stunTask = useStun ? env.StunProbe(stop) : Task.FromResult<(string? Ip, string Detail, int Millis)>((null, "skipped", 0));
        var traceTask = useTrace ? env.TraceProbe(stop) : Task.FromResult<TraceResult>(null!);
        await Task.WhenAll(stunTask, traceTask);
        if (stop.IsCancellationRequested) return 0;
        var stunResult = stunTask.Result;
        var traced = useTrace ? traceTask.Result : null;
        if (!env.VpnRunning()) { VerdictChanged?.Invoke(new Verdict(false, "vpn_process_unavailable", "")); return 300; }

        var fresh = started.Elapsed <= Freshness;
        var stun = Net.ValidIPv4(stunResult.Ip);
        if (useStun && env.Live)
        {
            var wasFailing = stunFailing;
            stunFailing = stun == null;
            if (wasFailing != stunFailing)
                Event?.Invoke(stunFailing ? $"probe_mode=https_fallback cause=stun_no_answer stun_udp=[{stunResult.Detail}]"
                                          : "probe_mode=stun cause=stun_answering_again");
        }
        if (traced?.Ip != null && traced.Country != null) geo.Remember(traced.Ip, traced.Country);

        string? observed; string? country = null; string source;
        if (stun != null) { observed = stun; source = "stun"; country = geo.Cached(stun); }
        else if (traced?.Ip != null) { observed = traced.Ip; source = proxy.Enabled ? "https_proxy" : "https_direct"; country = traced.Country; }
        else { observed = null; source = "none"; }

        if (fresh && observed != null && country == null && rules?.NeedsCountry(observed) == true)
        {
            country = await geo.CountryAsync(observed, stop);
            if (stop.IsCancellationRequested) return 0;
        }
        if (fresh && observed != null)
            lock (gate)
            {
                if (observed != exitIPv4) { exitIPv4 = observed; exitCountry = null; }
                exitCountry = country ?? geo.Cached(observed) ?? exitCountry;
            }
        if (fresh)
            Observed?.Invoke(new Observation(stun, stun != null ? country ?? geo.Cached(stun) : null, stunResult.Millis,
                                             traced, observed, country ?? (observed != null ? geo.Cached(observed) : null), source, proxy.Enabled));

        string[] mismatched;
        lock (gate) mismatched = serviceStates.Values.Where(s => s.Verdict == false).Select(s => s.Seen).OrderBy(s => s).ToArray();
        var (allow, reason) = Decide(fresh, rules, observed, country, useTrace, mismatched.Length > 0);
        bool? ipv6;
        string ipv6Text;
        lock (gate) { ipv6 = env.Live ? ipv6Verdict : true; ipv6Text = ipv6Seen; } // tests with injected probes skip IPv6
        (allow, reason) = ApplyIPv6(allow, reason, ipv6);
        var detail = $"source={source} ip={observed ?? "none"} country={country ?? "?"}"
                     + (useStun ? $" stun=[{stunResult.Detail}]" : "")
                     + (traced != null ? $" https=[{traced.Detail}]" : "")
                     + (mismatched.Length > 0 ? $" service=[{string.Join("; ", mismatched)}]" : "")
                     + (ipv6 != true ? $" ipv6=[{ipv6Text}]" : "");
        VerdictChanged?.Invoke(new Verdict(allow, reason, detail));
        // While allowed, one check per second is enough: the permit lives 6 s.
        return allow == true ? 1000 : allow == null ? 80 : 500;
    }

    /// <summary>IPv6 going past the VPN pauses at once; IPv6 not confirmed yet (first check, network change,
    /// country unknown) keeps the permit from being renewed.</summary>
    public static (bool? Allow, string Reason) ApplyIPv6(bool? allow, string reason, bool? ipv6Verdict)
    {
        if (ipv6Verdict == false && allow != false) return (false, "ipv6_leak");
        if (ipv6Verdict == null && allow == true) return (null, "ipv6_unverified");
        return (allow, reason);
    }

    public static (bool? Allow, string Reason) Decide(bool fresh, AllowList? rules, string? observed, string? country,
                                                       bool usedTrace, bool serviceMismatch)
    {
        (bool? Allow, string Reason) result;
        if (!fresh) result = (null, "stale_probe");
        else if (rules == null || rules.IsEmpty) result = (false, "invalid_allowlist");
        else if (observed == null) result = (null, usedTrace ? "probe_unavailable" : "stun_unavailable");
        else result = rules.Allows(observed, country) switch
        {
            true => (true, rules.Ips.Contains(observed) ? "allowed_ipv4" : "allowed_country"),
            false => (false, rules.Countries.Count == 0 ? "ipv4_mismatch" : "country_mismatch"),
            null => (null, "country_unknown"),
        };
        // The service itself sees an address outside the rule: pause even if the general checks pass.
        if (serviceMismatch && result.Allow != false) result = (false, "service_ip_mismatch");
        return result;
    }

    void CheckIPv6IfDue(CancellationToken stop)
    {
        if (!env.Live) return;
        int generation;
        lock (gate)
        {
            var interval = ipv6Verdict == true ? TimeSpan.FromSeconds(10) : TimeSpan.FromSeconds(3);
            if (ipv6Running || (ipv6CheckedAt is { } at && DateTime.UtcNow - at < interval)) return;
            ipv6Running = true;
            generation = ipv6Generation;
        }
        var viaProxy = env.Proxy().Enabled;
        _ = Task.Run(async () =>
        {
            try
            {
                var probe = await env.IPv6(stop);
                if (stop.IsCancellationRequested) return;
                var byExit = viaProxy && rules is { Countries.Count: 0 };
                if (probe.Ip != null && probe.Country == null && (rules is { Countries.Count: > 0 } || byExit))
                    probe = probe with { Country = await geo.CountryAsync(probe.Ip, stop) };
                var exit = probe.Ip != null && byExit ? await ExitCountryAsync(stop) : null;
                var verdict = LeakChecks.IPv6Verdict(probe, rules, viaProxy, exit);
                var seen = probe.Detail + (probe.Country != null && !probe.Detail.Contains("loc=") ? " country=" + probe.Country : "");
                bool changed;
                lock (gate)
                {
                    if (generation != ipv6Generation) return; // the network changed meanwhile
                    changed = verdict != ipv6Verdict || (verdict != true && seen != ipv6Seen);
                    ipv6Verdict = verdict; ipv6Seen = seen; ipv6CheckedAt = DateTime.UtcNow;
                }
                if (changed)
                {
                    var label = verdict == true ? (probe.Reachable == false ? "closed" : "allowed_country") : verdict == false ? "leak" : "unverified";
                    Event?.Invoke($"ipv6_check route={(viaProxy ? "proxy" : "direct")} result=[{seen}] exit_country={exit ?? "?"} verdict={label}");
                }
                IPv6Observed?.Invoke(probe, verdict);
            }
            finally { lock (gate) if (generation == ipv6Generation) ipv6Running = false; }
        });
    }

    /// <summary>Country of the current IPv4 exit, looked up when the main check did not need it.</summary>
    async Task<string?> ExitCountryAsync(CancellationToken stop)
    {
        string? ip, known;
        lock (gate) { ip = exitIPv4; known = exitCountry; }
        if (known != null || ip == null) return known;
        var found = await geo.CountryAsync(ip, stop);
        lock (gate) if (exitIPv4 == ip) exitCountry ??= found;
        return found;
    }

    void CheckServicesIfDue(CancellationToken stop)
    {
        if (!env.Live || rules == null) return;
        foreach (var service in services)
        {
            ServiceState state;
            lock (gate)
            {
                if (!serviceStates.TryGetValue(service.Name, out var existing)) serviceStates[service.Name] = existing = new ServiceState();
                state = existing;
                var interval = state.Verdict == false ? TimeSpan.FromSeconds(3) : TimeSpan.FromSeconds(15);
                if (state.Running || (state.CheckedAt is { } at && DateTime.UtcNow - at < interval)) continue;
                state.Running = true;
            }
            _ = Task.Run(async () =>
            {
                try
                {
                    var (host, result) = await service.CheckAsync(TimeSpan.FromSeconds(4), stop);
                    if (stop.IsCancellationRequested) return;
                    bool? verdict = null;
                    var country = result.Country;
                    if (result.Ip != null)
                    {
                        if (country == null && rules.NeedsCountry(result.Ip)) country = await geo.CountryAsync(result.Ip, stop);
                        verdict = rules.Allows(result.Ip, country);
                    }
                    else if (result.IPv6 != null)
                    {
                        // The service sees the app over IPv6 (a proxy server that goes out over IPv6): the IPv6 rule
                        // decides; a country that cannot be found is a mismatch — the service did answer.
                        var viaProxy = env.Proxy().Enabled;
                        var byExit = viaProxy && rules.Countries.Count == 0;
                        if (country == null && (rules.Countries.Count > 0 || byExit)) country = await geo.CountryAsync(result.IPv6, stop);
                        var exit = byExit ? await ExitCountryAsync(stop) : null;
                        verdict = LeakChecks.AllowsIPv6(rules, country, viaProxy, exit) ?? false;
                    }
                    var seen = $"{service.Name} {host} {result.Detail}";
                    bool changed;
                    lock (gate)
                    {
                        changed = state.Verdict != verdict || (verdict == false && state.Seen != seen);
                        state.Verdict = verdict; state.Seen = seen; state.CheckedAt = DateTime.UtcNow;
                    }
                    if (changed)
                        Event?.Invoke($"service_check service={service.Name} host={host} result=[{result.Detail}] verdict={(verdict == true ? "ok" : verdict == false ? "mismatch" : "unknown")}");
                    ServiceObserved?.Invoke(new ServiceObservation(service.Name, host, result, verdict));
                }
                finally { lock (gate) state.Running = false; }
            });
        }
    }
}
