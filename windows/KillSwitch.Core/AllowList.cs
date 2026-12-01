using System.Net;
using System.Net.Sockets;

namespace KillSwitch.Core;

/// <summary>Allowed exits: exact IPv4 addresses and/or two-letter country codes, comma separated.</summary>
public sealed record AllowList(IReadOnlyList<string> Ips, IReadOnlyList<string> Countries)
{
    public string Text => string.Join(", ", Ips.Concat(Countries));
    public bool IsEmpty => Ips.Count == 0 && Countries.Count == 0;

    public static AllowList? Parse(string? input)
    {
        var ips = new List<string>();
        var countries = new List<string>();
        foreach (var raw in (input ?? "").Split(','))
        {
            var part = raw.Trim();
            if (part.Length == 0) continue;
            if (Net.ValidIPv4(part) is { } ip) { if (!ips.Contains(ip)) ips.Add(ip); }
            else if (CountryCode(part) is { } code) { if (!countries.Contains(code)) countries.Add(code); }
            else return null;
        }
        return new AllowList(ips, countries);
    }

    public static string? CountryCode(string? input)
    {
        var value = (input ?? "").Trim().ToUpperInvariant();
        return value.Length == 2 && value.All(c => c >= 'A' && c <= 'Z') ? value : null;
    }

    /// <summary>true: allowed; false: not allowed; null: the decision needs the IP's country, which is unknown.</summary>
    public bool? Allows(string ip, string? country)
    {
        if (Ips.Contains(ip)) return true;
        if (Countries.Count == 0) return false;
        if (country is null) return null;
        return Countries.Contains(country);
    }

    public bool NeedsCountry(string ip) => !Ips.Contains(ip) && Countries.Count > 0;

    public AllowList Adding(string entry)
    {
        var merged = Parse(Text.Length == 0 ? entry : Text + ", " + entry);
        return merged ?? this;
    }

    /// <summary>Regional indicator symbols for a country code (shown as a flag where the font supports it).</summary>
    public static string Flag(string code) =>
        string.Concat(code.Select(c => char.ConvertFromUtf32(127_397 + c)));
}

public static class Net
{
    public static string? ValidIPv4(string? input)
    {
        var value = (input ?? "").Trim();
        var parts = value.Split('.');
        if (parts.Length != 4) return null;
        foreach (var p in parts)
        {
            if (p.Length is 0 or > 3 || !p.All(char.IsAsciiDigit)) return null;
            if (int.Parse(p) > 255) return null;
            if (p.Length > 1 && p[0] == '0') return null;
        }
        return IPAddress.TryParse(value, out var address) && address.AddressFamily == AddressFamily.InterNetwork
            ? address.ToString() : null;
    }
}
