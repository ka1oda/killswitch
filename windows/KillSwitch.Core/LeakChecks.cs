using System.Net;
using System.Net.Sockets;

namespace KillSwitch.Core;

/// <summary>Reachable: false — no IPv6 route at all (fine); true — IPv6 works (Ip/Country say where it exits);
/// null — could not tell.</summary>
public sealed record IPv6Probe(bool? Reachable, string? Ip, string? Country, string Detail);

/// <summary>Resolver: the DNS server that really answers for this PC; ViaTunnel: a private or fake-ip address,
/// i.e. DNS is handled by the VPN client.</summary>
public sealed record DnsProbe(string? Resolver, bool ViaTunnel, string Detail);

public static class LeakChecks
{
    static readonly Uri[] IPv6Targets =
    {
        new("https://[2606:4700:4700::1111]/cdn-cgi/trace"),
        new("https://ipv6.icanhazip.com/"),
    };

    /// <summary>Goes the way the apps go: through the proxy when there is one (Happ, v2ray in proxy mode),
    /// otherwise direct. A timeout counts as closed: a VPN that drops IPv6 lets nothing out over it.</summary>
    public static async Task<IPv6Probe> IPv6Async(TimeSpan timeout, CancellationToken token)
    {
        var failures = new List<string>();
        foreach (var url in IPv6Targets)
        {
            var (text, closed, error) = await Trace.GetTextAsync(url, timeout, token);
            if (closed || error == "timeout") return new IPv6Probe(false, null, null, "no IPv6 route (" + error + ")");
            if (text == null) { failures.Add(url.Host + ": " + error); continue; }
            var probe = ParseIPv6(text, url.AbsolutePath.Contains("trace"));
            if (probe != null) return probe;
            failures.Add(url.Host + ": invalid answer");
        }
        return new IPv6Probe(null, null, null, "unknown: " + string.Join("; ", failures));
    }

    public static IPv6Probe? ParseIPv6(string text, bool isTrace)
    {
        var raw = text.Trim();
        string? country = null;
        if (isTrace)
        {
            var lines = text.Split('\n').Select(l => l.Trim()).ToArray();
            raw = lines.FirstOrDefault(l => l.StartsWith("ip="))?[3..] ?? "";
            country = AllowList.CountryCode(lines.FirstOrDefault(l => l.StartsWith("loc="))?[4..]);
        }
        if (!IPAddress.TryParse(raw, out var address) || address.AddressFamily != AddressFamily.InterNetworkV6) return null;
        var ip = address.ToString();
        return new IPv6Probe(true, ip, country, ip + (country != null ? " loc=" + country : ""));
    }

    /// <summary>One IPv6 rule for the protection and the main screen (fail closed): no IPv6 route — true;
    /// IPv6 works — <see cref="AllowsIPv6"/>; anything that cannot be confirmed — null, which never counts as a pass.</summary>
    public static bool? IPv6Verdict(IPv6Probe probe, AllowList? rules, bool viaProxy, string? exitCountry)
    {
        if (probe.Reachable == false) return true;
        if (probe.Ip == null) return null;
        if (rules == null || rules.IsEmpty) return false;
        return AllowsIPv6(rules, probe.Country, viaProxy, exitCountry);
    }

    /// <summary>The rule lists IPv4 addresses and countries, so an IPv6 exit passes by country:
    /// countries in the rule — the IPv6 exit must be in one of them; addresses only, through a proxy (Happ,
    /// v2ray) — the proxy server goes out over IPv6 itself, so its IPv6 exit must be in the IPv4 exit's
    /// country; addresses only, without a proxy — a working IPv6 is not the tunnel's address, a leak.
    /// Null: a country is needed but unknown — not a pass either.</summary>
    public static bool? AllowsIPv6(AllowList rules, string? country, bool viaProxy, string? exitCountry)
    {
        if (rules.Countries.Count > 0) return country == null ? null : rules.Countries.Contains(country);
        if (!viaProxy) return false;
        if (country == null || exitCountry == null) return null;
        return country == exitCountry;
    }

    /// <summary>whoami.akamai.net resolves to the address of the resolver that asked Akamai: the DNS server
    /// this PC really uses, after any VPN or ISP forwarding.</summary>
    public static async Task<DnsProbe> DnsAsync(TimeSpan timeout, CancellationToken token)
    {
        try
        {
            using var deadline = CancellationTokenSource.CreateLinkedTokenSource(token);
            deadline.CancelAfter(timeout);
            var addresses = await Dns.GetHostAddressesAsync("whoami.akamai.net", AddressFamily.InterNetwork, deadline.Token);
            var ip = addresses.FirstOrDefault()?.ToString();
            if (ip == null) return new DnsProbe(null, false, "no answer");
            var tunnel = IsPrivateOrFake(ip);
            return new DnsProbe(ip, tunnel, ip + (tunnel ? " (fake-ip/private: DNS handled by the VPN client)" : ""));
        }
        catch (Exception error) when (error is OperationCanceledException or SocketException)
        {
            return new DnsProbe(null, false, "lookup failed " + error.GetType().Name);
        }
    }

    /// <summary>Private, CGNAT, loopback and the 198.18.0.0/15 fake-ip range used by VPN clients.</summary>
    public static bool IsPrivateOrFake(string ip)
    {
        var parts = ip.Split('.').Select(p => int.TryParse(p, out var n) ? n : -1).ToArray();
        if (parts.Length != 4) return false;
        return parts[0] switch
        {
            10 or 127 => true,
            172 => parts[1] is >= 16 and <= 31,
            192 => parts[1] == 168,
            198 => parts[1] is 18 or 19,
            100 => parts[1] is >= 64 and <= 127,
            _ => false,
        };
    }
}
