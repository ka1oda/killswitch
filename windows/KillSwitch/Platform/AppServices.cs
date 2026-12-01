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
    public string AllowList { get; set; } = "";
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

/// <summary>Windows system proxy (WinINet settings), as set by proxy-mode VPN clients.</summary>
static class SystemProxy
{
    public static (bool Enabled, string Summary) Current()
    {
        try
        {
            using var key = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Internet Settings");
            if (key == null) return (false, "none");
            var parts = new List<string>();
            if (key.GetValue("ProxyEnable") is int enabled && enabled != 0)
                parts.Add("server=" + (key.GetValue("ProxyServer") as string ?? "?"));
            if (key.GetValue("AutoConfigURL") is string pac && pac.Length > 0) parts.Add("pac=" + pac);
            return parts.Count == 0 ? (false, "none") : (true, string.Join(" ", parts));
        }
        catch { return (false, "none"); }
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
