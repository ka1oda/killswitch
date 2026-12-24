using KillSwitch.Core;
using Xunit;

public class AllowListTests
{
    [Fact]
    public void ParsesIpsAndCountries()
    {
        var list = AllowList.Parse(" 203.0.113.10, nl ,DE, 203.0.113.10");
        Assert.NotNull(list);
        Assert.Equal(new[] { "203.0.113.10" }, list!.Ips);
        Assert.Equal(new[] { "NL", "DE" }, list.Countries);
        Assert.Equal("203.0.113.10, NL, DE", list.Text);
    }

    [Theory]
    [InlineData("1.2.3")]
    [InlineData("256.1.1.1")]
    [InlineData("01.2.3.4")]
    [InlineData("NLD")]
    [InlineData("2001:db8::1")]
    public void RejectsInvalidEntries(string input) => Assert.Null(AllowList.Parse(input));

    [Fact]
    public void DecidesByIpThenCountry()
    {
        var list = AllowList.Parse("203.0.113.10, NL")!;
        Assert.True(list.Allows("203.0.113.10", null));
        Assert.True(list.Allows("198.51.100.1", "NL"));
        Assert.False(list.Allows("198.51.100.1", "RU"));
        Assert.Null(list.Allows("198.51.100.1", null));
        Assert.False(AllowList.Parse("203.0.113.10")!.Allows("198.51.100.1", null));
    }

    [Fact]
    public void AddingKeepsExistingEntries()
    {
        var list = AllowList.Parse("NL")!.Adding("203.0.113.10");
        Assert.Equal("203.0.113.10, NL", list.Text);
    }
}

public class StunTests
{
    [Fact]
    public void ReadsXorMappedAddress()
    {
        var request = Stun.BindingRequest();
        var reply = new byte[32];
        reply[0] = 1; reply[1] = 1; reply[3] = 12;
        Array.Copy(request, 4, reply, 4, 16);
        reply[20] = 0x00; reply[21] = 0x20; reply[23] = 8;
        reply[25] = 1;
        byte[] cookie = { 0x21, 0x12, 0xa4, 0x42 };
        byte[] ip = { 203, 0, 113, 10 };
        for (var i = 0; i < 4; i++) reply[28 + i] = (byte)(ip[i] ^ cookie[i]);
        Assert.Equal("203.0.113.10", Stun.MappedIPv4(reply, request));
    }

    [Fact]
    public void RejectsForeignTransaction()
    {
        var request = Stun.BindingRequest();
        var reply = new byte[20];
        reply[0] = 1; reply[1] = 1;
        Assert.Null(Stun.MappedIPv4(reply, request));
    }
}

public class TraceTests
{
    [Fact]
    public void ParsesCloudflareTrace()
    {
        var result = Trace.Parse("fl=1\nh=1.1.1.1\nip=203.0.113.10\nloc=NL\n", null);
        Assert.Equal("203.0.113.10", result.Ip);
        Assert.Equal("NL", result.Country);
    }

    [Fact]
    public void RejectsWrongHostAndHtml()
    {
        Assert.Null(Trace.Parse("h=portal.example\nip=203.0.113.10\n", "claude.ai").Ip);
        Assert.Null(Trace.Parse("<html>login</html>", null).Ip);
        var v6 = Trace.Parse("ip=2001:db8::1\nloc=NL\n", null);
        Assert.Null(v6.Ip);
        Assert.Equal("2001:db8::1", v6.IPv6);
        Assert.Equal("NL", v6.Country);
    }
}

public class DecisionTests
{
    static readonly AllowList Rules = AllowList.Parse("203.0.113.10, NL")!;

    [Fact]
    public void AllowsMatchingExit() =>
        Assert.Equal(((bool?)true, "allowed_ipv4"), ConnectionWatch.Decide(true, Rules, "203.0.113.10", null, false, false));

    [Fact]
    public void PausesOnCountryMismatch() =>
        Assert.Equal(((bool?)false, "country_mismatch"), ConnectionWatch.Decide(true, Rules, "198.51.100.1", "RU", false, false));

    [Fact]
    public void NoAnswerIsNotAPauseByItself() =>
        Assert.Equal(((bool?)null, "stun_unavailable"), ConnectionWatch.Decide(true, Rules, null, null, false, false));

    [Fact]
    public void StaleAnswerIsIgnored() =>
        Assert.Null(ConnectionWatch.Decide(false, Rules, "203.0.113.10", null, false, false).Allow);

    [Fact]
    public void ServiceMismatchOverridesAllow() =>
        Assert.Equal(((bool?)false, "service_ip_mismatch"), ConnectionWatch.Decide(true, Rules, "203.0.113.10", null, false, true));

    [Fact]
    public void EmptyRulesNeverAllow() =>
        Assert.Equal(((bool?)false, "invalid_allowlist"), ConnectionWatch.Decide(true, AllowList.Parse("")!, "203.0.113.10", null, false, false));

    [Fact]
    public async Task WatchPausesWhenVpnIsClosed()
    {
        var verdicts = new List<Verdict>();
        var env = new WatchEnvironment { VpnRunning = () => false, NetworkUp = () => true, Proxy = () => (false, "none"), Live = false };
        var watch = new ConnectionWatch(env, "NL", new GeoCountry(), Array.Empty<AIService>());
        watch.VerdictChanged += v => { lock (verdicts) verdicts.Add(v); };
        using var stop = new CancellationTokenSource(TimeSpan.FromMilliseconds(400));
        await watch.RunAsync(stop.Token);
        lock (verdicts) Assert.Contains(verdicts, v => v.Allow == false && v.Reason == "vpn_process_unavailable");
    }

    [Fact]
    public async Task WatchAllowsWithStubbedStun()
    {
        var verdicts = new List<Verdict>();
        var env = new WatchEnvironment
        {
            VpnRunning = () => true, NetworkUp = () => true, Proxy = () => (false, "none"), Live = false,
            StunProbe = _ => Task.FromResult<(string?, string, int)>(("203.0.113.10", "203.0.113.10", 5)),
        };
        var watch = new ConnectionWatch(env, "203.0.113.10", new GeoCountry(), Array.Empty<AIService>());
        watch.VerdictChanged += v => { lock (verdicts) verdicts.Add(v); };
        using var stop = new CancellationTokenSource(TimeSpan.FromMilliseconds(400));
        await watch.RunAsync(stop.Token);
        lock (verdicts) Assert.Contains(verdicts, v => v.Allow == true && v.Reason == "allowed_ipv4");
    }
}

public class ProxyRouteTests
{
    [Theory]
    [InlineData("127.0.0.1:10809", "http://127.0.0.1:10809/")]
    [InlineData("socks=127.0.0.1:10808", "socks5://127.0.0.1:10808/")]
    [InlineData("http=127.0.0.1:1;https=127.0.0.1:2;socks=127.0.0.1:3", "http://127.0.0.1:2/")]
    [InlineData("http=127.0.0.1:1;socks=127.0.0.1:3", "socks5://127.0.0.1:3/")]
    [InlineData("socks5://127.0.0.1:10808", "socks5://127.0.0.1:10808/")]
    public void PicksTheHttpsRoute(string server, string expected) =>
        Assert.Equal(expected, ProxyRoute.ForHttps(server)?.ToString());

    [Fact]
    public void HttpOnlyMeansDirectForHttps() => Assert.Null(ProxyRoute.ForHttps("http=127.0.0.1:1"));

    [Theory]
    [InlineData("127.0.0.1:10808", "socks5://127.0.0.1:10808/")]
    [InlineData("http://127.0.0.1:10809", "http://127.0.0.1:10809/")]
    [InlineData("", null)]
    [InlineData("ftp://x:1", null)]
    public void ParsesManualProxy(string input, string? expected) =>
        Assert.Equal(expected, ProxyRoute.Manual(input)?.ToString());
}

public class LeakCheckTests
{
    [Fact]
    public void ReadsIPv6Trace()
    {
        var probe = LeakChecks.ParseIPv6("fl=1\nip=2001:db8::1\nloc=NL\n", true);
        Assert.Equal("2001:db8::1", probe!.Ip);
        Assert.Equal("NL", probe.Country);
        Assert.Null(LeakChecks.ParseIPv6("ip=203.0.113.10\n", true));
    }

    [Fact]
    public void JudgesIPv6()
    {
        var closed = new IPv6Probe(false, null, null, "no route");
        var nl = new IPv6Probe(true, "2001:db8::1", "NL", "");
        var noCountry = new IPv6Probe(true, "2001:db8::1", null, "");
        var unknown = new IPv6Probe(null, null, null, "unknown");
        Assert.True(LeakChecks.IPv6Verdict(closed, AllowList.Parse("NL"), false, null));
        Assert.True(LeakChecks.IPv6Verdict(closed, AllowList.Parse("203.0.113.10"), false, null));
        Assert.True(LeakChecks.IPv6Verdict(nl, AllowList.Parse("NL"), false, null));
        Assert.False(LeakChecks.IPv6Verdict(nl, AllowList.Parse("DE"), false, null));
        // A rule of IPv4 addresses only lets no IPv6 through, whatever its country.
        Assert.False(LeakChecks.IPv6Verdict(nl, AllowList.Parse("203.0.113.10"), false, null));
        Assert.False(LeakChecks.IPv6Verdict(noCountry, AllowList.Parse("203.0.113.10"), false, null));
        Assert.False(LeakChecks.IPv6Verdict(nl, null, false, null));
        // Not confirmed: never a pass.
        Assert.Null(LeakChecks.IPv6Verdict(noCountry, AllowList.Parse("NL"), false, null));
        Assert.Null(LeakChecks.IPv6Verdict(unknown, AllowList.Parse("NL"), false, null));
    }

    [Fact]
    public void IPv6PausesOrHoldsThePermit()
    {
        var leak = ConnectionWatch.ApplyIPv6(true, "allowed_ipv4", false);
        Assert.False(leak.Allow);
        Assert.Equal("ipv6_leak", leak.Reason);
        var unverified = ConnectionWatch.ApplyIPv6(true, "allowed_ipv4", null);
        Assert.Null(unverified.Allow);
        Assert.Equal("ipv6_unverified", unverified.Reason);
        var fine = ConnectionWatch.ApplyIPv6(true, "allowed_ipv4", true);
        Assert.True(fine.Allow);
        Assert.Equal("allowed_ipv4", fine.Reason);
        var mismatch = ConnectionWatch.ApplyIPv6(false, "ipv4_mismatch", null);
        Assert.False(mismatch.Allow);
        Assert.Equal("ipv4_mismatch", mismatch.Reason);
        Assert.False(LeakChecks.AllowsIPv6(AllowList.Parse("203.0.113.10")!, "NL", false, null));
        // Through a proxy (Happ): the proxy server's own IPv6 passes in the IPv4 exit's country.
        Assert.True(LeakChecks.AllowsIPv6(AllowList.Parse("203.0.113.10")!, "NL", true, "NL"));
        Assert.False(LeakChecks.AllowsIPv6(AllowList.Parse("203.0.113.10")!, "RU", true, "NL"));
        Assert.Null(LeakChecks.AllowsIPv6(AllowList.Parse("203.0.113.10")!, "NL", true, null));
        Assert.True(LeakChecks.IPv6Verdict(new IPv6Probe(true, "2001:db8::1", "NL", ""), AllowList.Parse("203.0.113.10"), true, "NL"));
        Assert.Null(LeakChecks.AllowsIPv6(AllowList.Parse("NL")!, null, false, null));
    }

    [Theory]
    [InlineData("198.18.0.1", true)]
    [InlineData("10.0.0.1", true)]
    [InlineData("172.20.1.1", true)]
    [InlineData("100.64.0.1", true)]
    [InlineData("172.70.141.72", false)]
    [InlineData("8.8.8.8", false)]
    public void RecognisesTunnelDns(string ip, bool expected) => Assert.Equal(expected, LeakChecks.IsPrivateOrFake(ip));

    [Fact]
    public async Task IPv6LeakPauses()
    {
        var verdicts = new List<Verdict>();
        var env = new WatchEnvironment
        {
            VpnRunning = () => true, NetworkUp = () => true, Proxy = () => (false, "none"), Live = true,
            StunProbe = _ => Task.FromResult<(string?, string, int)>(("203.0.113.10", "203.0.113.10", 5)),
            IPv6 = _ => Task.FromResult(new IPv6Probe(true, "2001:db8::1", "RU", "2001:db8::1 loc=RU")),
        };
        var watch = new ConnectionWatch(env, "203.0.113.10, NL", new GeoCountry(new() { ["203.0.113.10"] = "NL" }), Array.Empty<AIService>());
        watch.VerdictChanged += v => { lock (verdicts) verdicts.Add(v); };
        using var stop = new CancellationTokenSource(TimeSpan.FromMilliseconds(2500));
        await watch.RunAsync(stop.Token);
        lock (verdicts) Assert.Contains(verdicts, v => v.Allow == false && v.Reason == "ipv6_leak");
    }
}
