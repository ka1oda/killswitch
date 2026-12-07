namespace KillSwitch.Core;

/// <summary>Which proxy an HTTPS request takes, from a Windows (WinINet) ProxyServer value or a manual entry.</summary>
public static class ProxyRoute
{
    /// <summary>
    /// WinINet formats: "host:port" (all protocols), "http=h:p;https=h:p;socks=h:p", or a URL with a scheme.
    /// HTTPS requests use the https= entry, otherwise the socks= entry; with only http= they go direct.
    /// </summary>
    public static Uri? ForHttps(string? proxyServer)
    {
        var value = (proxyServer ?? "").Trim();
        if (value.Length == 0) return null;
        var entries = value.Split(';', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
        string? https = null, socks = null, any = null;
        foreach (var entry in entries)
        {
            var eq = entry.IndexOf('=');
            if (eq < 0) { any ??= entry; continue; }
            var key = entry[..eq].Trim().ToLowerInvariant();
            var target = entry[(eq + 1)..].Trim();
            if (key == "https") https ??= target;
            else if (key == "socks") socks ??= target;
        }
        if (https != null) return ToUri(https, "http");
        if (socks != null) return ToUri(socks, "socks5");
        if (any != null) return ToUri(any, "http");
        return null;
    }

    /// <summary>A manual proxy: "socks5://127.0.0.1:10808", "http://127.0.0.1:10809" or just "127.0.0.1:10808" (SOCKS5).</summary>
    public static Uri? Manual(string? input)
    {
        var value = (input ?? "").Trim();
        return value.Length == 0 ? null : ToUri(value, "socks5");
    }

    static Uri? ToUri(string target, string defaultScheme)
    {
        var text = target.Contains("://") ? target : defaultScheme + "://" + target;
        if (!Uri.TryCreate(text, UriKind.Absolute, out var uri)) return null;
        var scheme = uri.Scheme.ToLowerInvariant();
        if (scheme is not ("http" or "socks4" or "socks4a" or "socks5")) return null;
        if (uri.Port <= 0 || string.IsNullOrEmpty(uri.Host)) return null;
        return new Uri($"{scheme}://{uri.Host}:{uri.Port}");
    }
}
