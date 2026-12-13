using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;

namespace KillSwitch.Core;

/// <summary>Ip is the IPv4 exit; when the site was reached over IPv6, Ip is null and IPv6 holds the address
/// (Country is still filled from Cloudflare's loc=).</summary>
public sealed record TraceResult(string? Ip, string? Country, string Detail, string? IPv6 = null);

/// <summary>Cloudflare's /cdn-cgi/trace: the client IP and its country in one reply.
/// Requests go through the Windows system proxy when one is set — the same path the apps take.</summary>
public static class Trace
{
    public static readonly Uri Default = new("https://1.1.1.1/cdn-cgi/trace");

    /// <summary>The proxy the apps use, as detected by the app (system proxy or a manual SOCKS/HTTP proxy).
    /// Null: let .NET read the Windows proxy settings itself (or go direct).</summary>
    public static Func<Uri?>? Proxy { get; set; }

    static HttpClient NewClient(TimeSpan timeout, bool direct = false)
    {
        var handler = new HttpClientHandler { UseProxy = !direct, AllowAutoRedirect = false, UseCookies = false };
        if (!direct && Proxy?.Invoke() is { } proxy) handler.Proxy = new WebProxy(proxy);
        var client = new HttpClient(handler, disposeHandler: true) { Timeout = timeout };
        client.DefaultRequestHeaders.CacheControl = new CacheControlHeaderValue { NoCache = true, NoStore = true };
        client.DefaultRequestHeaders.UserAgent.ParseAdd("KillSwitch/" + (typeof(Trace).Assembly.GetName().Version?.ToString(3) ?? "0"));
        return client;
    }

    public static Task<TraceResult> FetchAsync(TimeSpan timeout, CancellationToken token) =>
        FetchAsync(Default, null, timeout, token);

    /// <summary>With <paramref name="expectHost"/> the reply must come from that site (<c>h=</c> line),
    /// so a captive portal or a challenge page is never read as an address.</summary>
    public static async Task<TraceResult> FetchAsync(Uri url, string? expectHost, TimeSpan timeout, CancellationToken token)
    {
        try
        {
            using var client = NewClient(timeout);
            using var reply = await client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, token);
            if (reply.StatusCode != HttpStatusCode.OK) return new(null, null, "HTTP " + (int)reply.StatusCode);
            var bytes = await reply.Content.ReadAsByteArrayAsync(token);
            if (bytes.Length > 4096) return new(null, null, "response too large");
            return Parse(Encoding.UTF8.GetString(bytes), expectHost);
        }
        catch (TaskCanceledException) when (!token.IsCancellationRequested) { return new(null, null, "timeout"); }
        catch (OperationCanceledException) { return new(null, null, "cancelled"); }
        catch (HttpRequestException error) { return new(null, null, "error " + (error.HttpRequestError.ToString()) + " " + (error.InnerException?.Message ?? error.Message)); }
        catch (Exception error) { return new(null, null, "error " + error.GetType().Name); }
    }

    /// <summary>Plain GET for the leak checks. Closed: the address family has no route at all.
    /// <paramref name="direct"/>: past the system proxy, the way programs that ignore the proxy go.</summary>
    public static async Task<(string? Text, bool Closed, string Error)> GetTextAsync(Uri url, TimeSpan timeout, CancellationToken token,
                                                                                    bool direct = false)
    {
        try
        {
            using var client = NewClient(timeout, direct);
            using var reply = await client.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, token);
            if (reply.StatusCode != HttpStatusCode.OK) return (null, false, "HTTP " + (int)reply.StatusCode);
            var bytes = await reply.Content.ReadAsByteArrayAsync(token);
            return bytes.Length > 4096 ? (null, false, "response too large") : (Encoding.UTF8.GetString(bytes), false, "");
        }
        catch (TaskCanceledException) when (!token.IsCancellationRequested) { return (null, false, "timeout"); }
        catch (HttpRequestException error) when (error.InnerException is System.Net.Sockets.SocketException socket &&
            socket.SocketErrorCode is System.Net.Sockets.SocketError.NetworkUnreachable or System.Net.Sockets.SocketError.HostUnreachable
                or System.Net.Sockets.SocketError.AddressFamilyNotSupported or System.Net.Sockets.SocketError.HostNotFound
                or System.Net.Sockets.SocketError.NoData)
        { return (null, true, socket.SocketErrorCode.ToString()); }
        catch (OperationCanceledException) { return (null, false, "cancelled"); }
        catch (Exception error) { return (null, false, error.GetType().Name + " " + error.Message); }
    }

    public static TraceResult Parse(string text, string? expectHost)
    {
        if (text.TrimStart().StartsWith('<')) return new(null, null, "HTML instead of trace");
        var lines = text.Split('\n').Select(l => l.TrimEnd('\r')).ToArray();
        string? Value(string key) => lines.FirstOrDefault(l => l.StartsWith(key + "="))?[(key.Length + 1)..];
        if (expectHost != null && Value("h") != expectHost) return new(null, null, $"unexpected trace host [{Value("h") ?? "none"}]");
        var raw = Value("ip");
        if (raw == null) return new(null, null, "missing trace IP");
        var ip = Net.ValidIPv4(raw);
        var country = AllowList.CountryCode(Value("loc"));
        if (ip == null)
            return raw.Contains(':') && IPAddress.TryParse(raw, out _)
                ? new(null, country, "IPv6 " + raw + (country != null ? " loc=" + country : ""), raw)
                : new(null, null, "invalid trace IP");
        return new(ip, country, ip + (country != null ? " loc=" + country : ""));
    }
}

/// <summary>Country of an IPv4, cached. Lookups go to api.country.is, then ipinfo.io as a fallback.</summary>
public sealed class GeoCountry
{
    readonly Dictionary<string, string> cache;
    readonly object gate = new();
    public event Action? Changed;

    public GeoCountry(Dictionary<string, string>? saved = null) => cache = new(saved ?? new());

    public Dictionary<string, string> Snapshot() { lock (gate) return new(cache); }

    public string? Cached(string ip) { lock (gate) return cache.TryGetValue(ip, out var c) ? c : null; }

    public void Remember(string ip, string country)
    {
        lock (gate)
        {
            if (cache.TryGetValue(ip, out var old) && old == country) return;
            cache[ip] = country;
            if (cache.Count > 500) cache.Remove(cache.Keys.First());
        }
        Changed?.Invoke();
    }

    public async Task<string?> CountryAsync(string ip, CancellationToken token)
    {
        if (Cached(ip) is { } known) return known;
        var value = await FetchAsync(ip, token);
        if (value != null) Remember(ip, value);
        return value;
    }

    static async Task<string?> FetchAsync(string ip, CancellationToken token)
    {
        try
        {
            using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(4) };
            try
            {
                var json = await client.GetStringAsync("https://api.country.is/" + ip, token);
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("country", out var c) && AllowList.CountryCode(c.GetString()) is { } code) return code;
            }
            catch (Exception) when (!token.IsCancellationRequested) { }
            var text = await client.GetStringAsync("https://ipinfo.io/" + ip + "/country", token);
            return AllowList.CountryCode(text);
        }
        catch { return null; }
    }
}

/// <summary>AI services whose own servers tell which IP they see (sites behind Cloudflare answer /cdn-cgi/trace).</summary>
public sealed record AIService(string Name, string[] Match, string[] Hosts)
{
    public static readonly AIService[] All =
    {
        new("Claude", new[] { "claude", "anthropic" }, new[] { "claude.ai", "api.anthropic.com" }),
        new("Codex", new[] { "codex" }, new[] { "chatgpt.com", "api.openai.com" }),
        new("ChatGPT", new[] { "chatgpt", "openai" }, new[] { "chatgpt.com", "api.openai.com" }),
        new("Cursor", new[] { "cursor" }, new[] { "cursor.com", "api2.cursor.sh" }),
        new("Perplexity", new[] { "perplexity" }, new[] { "www.perplexity.ai", "perplexity.ai" }),
        new("Windsurf", new[] { "windsurf", "codeium", "exafunction" }, new[] { "windsurf.com", "codeium.com" }),
        // Google and GitHub do not tell clients their IP; only the general checks apply.
        new("Gemini", new[] { "gemini" }, Array.Empty<string>()),
        new("GitHub Copilot", new[] { "copilot" }, Array.Empty<string>()),
    };

    /// <summary>Matches by the executable path (folder and file name), e.g. ...\Programs\cursor\Cursor.exe.</summary>
    public static AIService? ForApp(string exePath)
    {
        var name = Path.GetFileNameWithoutExtension(exePath).ToLowerInvariant();
        var folder = (Path.GetFileName(Path.GetDirectoryName(exePath)) ?? "").ToLowerInvariant();
        return All.FirstOrDefault(s => s.Match.Any(m => name.Contains(m) || folder.Contains(m)));
    }

    public async Task<(string Host, TraceResult Result)> CheckAsync(TimeSpan timeout, CancellationToken token)
    {
        var failures = new List<string>();
        foreach (var host in Hosts)
        {
            var result = await Trace.FetchAsync(new Uri($"https://{host}/cdn-cgi/trace?ks={Guid.NewGuid():N}"), host, timeout, token);
            if (result.Ip != null || result.IPv6 != null) return (host, result);
            failures.Add(host + ": " + result.Detail);
        }
        return (Hosts.FirstOrDefault() ?? "none", new TraceResult(null, null, failures.Count == 0 ? "no service endpoint" : string.Join("; ", failures)));
    }
}
