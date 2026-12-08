using System.Diagnostics;
using System.Text.Json;
using Microsoft.Win32;

namespace KillSwitch.Platform;

static class AppPaths
{
    public static string Data => Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "KillSwitch");
    public static string Logs => Path.Combine(Data, "Logs");
    public static string Settings => Path.Combine(Data, "settings.json");
}

public sealed class Settings
{
    public List<string> Apps { get; set; } = new();
    public string? Vpn { get; set; }
    /// <summary>No VPN app to watch (SOCKS/HTTP proxy, router VPN): only the IP checks decide.</summary>
    public bool NoVpn { get; set; }
    public string AllowList { get; set; } = "";
    /// <summary>Interface language: "auto" (system), "ru" or "en".</summary>
    public string Language { get; set; } = "auto";
    /// <summary>Closing the window: "ask", or "tray" once the user ticked "don't ask again".</summary>
    public string CloseAction { get; set; } = "ask";
    public bool ProtectOnLaunch { get; set; }
    public Dictionary<string, string> Countries { get; set; } = new();
    public List<PauseRecord> Pauses { get; set; } = new();

    public static Settings Load()
    {
        try { return JsonSerializer.Deserialize<Settings>(File.ReadAllText(AppPaths.Settings)) ?? new(); }
        catch { return new(); }
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(AppPaths.Data);
            var temp = AppPaths.Settings + ".tmp";
            File.WriteAllText(temp, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
            File.Move(temp, AppPaths.Settings, overwrite: true);
        }
        catch { }
    }
}

public sealed record PauseRecord(DateTime Started, double Seconds, string Reason);

/// <summary>The proxy the apps use: a manual entry from Settings (e.g. a SOCKS5 port of the VPN client), or
/// the Windows system proxy (WinINet settings), as set by proxy-mode VPN clients.</summary>
static class SystemProxy
{
    /// <summary>Manual proxy from Settings, e.g. "socks5://127.0.0.1:10808". Empty: detect automatically.</summary>
    public static string Manual { get; set; } = "";

    public static (bool Enabled, string Summary) Current()
    {
        var (enabled, summary, _) = Read();
        return (enabled, summary);
    }

    /// <summary>The proxy for the HTTPS checks; null when there is none or Windows should resolve it (PAC).</summary>
    public static Uri? ForChecks() => Read().Route;

    static (bool Enabled, string Summary, Uri? Route) Read()
    {
        if (KillSwitch.Core.ProxyRoute.Manual(Manual) is { } manual) return (true, "manual=" + manual, manual);
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Internet Settings");
            if (key == null) return (false, "none", null);
            var parts = new List<string>();
            Uri? route = null;
            var pac = key.GetValue("AutoConfigURL") as string;
            if (key.GetValue("ProxyEnable") is int on && on != 0)
            {
                var server = key.GetValue("ProxyServer") as string ?? "";
                route = KillSwitch.Core.ProxyRoute.ForHttps(server);
                parts.Add("server=" + server + (route != null ? " via=" + route : " via=direct_for_https"));
            }
            if (!string.IsNullOrEmpty(pac)) parts.Add("pac=" + pac);
            var enabled = route != null || !string.IsNullOrEmpty(pac);
            return (enabled, parts.Count == 0 ? "none" : string.Join(" ", parts), route);
        }
        catch { return (false, "none", null); }
    }
}

static class Autostart
{
    const string Key = @"Software\Microsoft\Windows\CurrentVersion\Run";
    const string Name = "KillSwitch";
    static string Command => $"\"{Environment.ProcessPath}\" --background";

    public static bool Enabled
    {
        get
        {
            using var key = Registry.CurrentUser.OpenSubKey(Key);
            return key?.GetValue(Name) is string value && value.Equals(Command, StringComparison.OrdinalIgnoreCase);
        }
        set
        {
            using var key = Registry.CurrentUser.CreateSubKey(Key);
            if (value) key.SetValue(Name, Command); else key.DeleteValue(Name, false);
        }
    }
}

/// <summary>A tiny copy of Kill Switch that waits for the main process to exit and, if it crashed or was
/// killed, resumes every process it had paused (from the journal on disk).</summary>
static class Watchdog
{
    public static Process? Launch()
    {
        try
        {
            var info = new ProcessStartInfo(Environment.ProcessPath!, $"--watchdog {Environment.ProcessId}")
            { UseShellExecute = false, CreateNoWindow = true };
            return Process.Start(info);
        }
        catch { return null; }
    }

    public static int Run(string[] args)
    {
        if (args.Length < 2 || !int.TryParse(args[1], out var pid)) return 2;
        var handle = Native.OpenProcess(Native.SYNCHRONIZE, false, (uint)pid);
        if (handle != IntPtr.Zero)
        {
            Native.WaitForSingleObject(handle, 0xFFFFFFFF);
            Native.CloseHandle(handle);
        }
        Guard.Recover();
        return 0;
    }
}

/// <summary>Plain-text log: last 300 events in memory, file in %LOCALAPPDATA%\KillSwitch\Logs.
/// A new day starts a new file; the previous day's file is kept.</summary>
public sealed class ActivityLog
{
    readonly object gate = new();
    readonly List<string> lines = new();
    DateTime day = DateTime.Today;
    public event Action<string>? Added;
    public string FilePath => Path.Combine(AppPaths.Logs, "KillSwitch.log");

    public IReadOnlyList<string> Lines { get { lock (gate) return lines.ToList(); } }

    public void Record(string text)
    {
        var line = DateTime.Now.ToString("HH:mm:ss.fff") + " " + text;
        lock (gate)
        {
            RollDayIfNeeded();
            lines.Add(line);
            if (lines.Count > 300) lines.RemoveAt(0);
            try
            {
                Directory.CreateDirectory(AppPaths.Logs);
                File.AppendAllText(FilePath, line + Environment.NewLine);
                if (new FileInfo(FilePath).Length > 2_000_000) Rotate("KillSwitch-old.log");
            }
            catch { }
        }
        Added?.Invoke(line);
    }

    void RollDayIfNeeded()
    {
        if (DateTime.Today == day) return;
        day = DateTime.Today;
        lines.Clear();
        Rotate("KillSwitch-previous-day.log");
    }

    void Rotate(string name)
    {
        try { if (File.Exists(FilePath)) File.Move(FilePath, Path.Combine(AppPaths.Logs, name), overwrite: true); } catch { }
    }
}
