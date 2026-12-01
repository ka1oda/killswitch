using System.Text.Json;

namespace KillSwitch.Platform;

/// <summary>A selected app: every process whose executable lives in the app folder,
/// or exactly this executable when the folder is too broad (Downloads, Program Files root…).</summary>
public sealed record AppTarget(string Executable, string? Folder)
{
    public static AppTarget For(string exe)
    {
        var full = Path.GetFullPath(exe);
        var dir = Path.GetDirectoryName(full);
        return new AppTarget(full, dir != null && !Guard.IsBroadFolder(dir) ? dir.TrimEnd('\\') + "\\" : null);
    }

    public bool Matches(string path) => Folder != null
        ? path.StartsWith(Folder, StringComparison.OrdinalIgnoreCase)
        : string.Equals(path, Executable, StringComparison.OrdinalIgnoreCase);
}

/// <summary>
/// Pauses the selected apps and everything they launched (extension hosts, terminals, CLIs),
/// never the VPN, Kill Switch itself or its parents. Every pause is journaled to disk so that
/// a crash never leaves apps frozen: the watchdog and the next launch resume them.
/// </summary>
public sealed class Guard
{
    static readonly HashSet<string> Critical = new(StringComparer.OrdinalIgnoreCase)
    {
        "explorer.exe", "dwm.exe", "csrss.exe", "winlogon.exe", "lsass.exe", "services.exe", "svchost.exe",
        "sihost.exe", "ctfmon.exe", "fontdrvhost.exe", "taskhostw.exe", "StartMenuExperienceHost.exe",
        "ShellExperienceHost.exe", "SearchHost.exe", "TextInputHost.exe", "smss.exe", "wininit.exe",
    };

    readonly object gate = new();
    readonly Dictionary<int, (long Created, string Name)> paused = new();
    List<AppTarget> targets = new();
    AppTarget? vpn;
    readonly string ownPath = Environment.ProcessPath ?? "";
    public int? WatchdogPid { get; set; }
    public event Action<string>? Log;

    public static string JournalPath => System.IO.Path.Combine(AppPaths.Data, "paused.json");

    public static bool IsBroadFolder(string dir)
    {
        var d = dir.TrimEnd('\\');
        if (d.Length <= 3) return true; // C:
        string[] broad =
        {
            Environment.GetFolderPath(Environment.SpecialFolder.Windows),
            Environment.GetFolderPath(Environment.SpecialFolder.System),
            Environment.GetFolderPath(Environment.SpecialFolder.SystemX86),
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
            Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86),
            Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs"),
            Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData),
            Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory),
            System.IO.Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads"),
            Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments),
        };
        return broad.Any(b => b.Length > 0 && string.Equals(d, b.TrimEnd('\\'), StringComparison.OrdinalIgnoreCase))
               || d.StartsWith(Environment.GetFolderPath(Environment.SpecialFolder.Windows), StringComparison.OrdinalIgnoreCase);
    }

    public void Configure(IEnumerable<string> apps, string? vpnExe)
    {
        lock (gate)
        {
            targets = apps.Select(AppTarget.For).ToList();
            vpn = string.IsNullOrEmpty(vpnExe) ? null : AppTarget.For(vpnExe);
        }
    }

    public int PausedCount { get { lock (gate) return paused.Count; } }

    /// <summary>Pause every matching process that is not paused yet (including newly started ones).</summary>
    public void Hold()
    {
        lock (gate)
        {
            if (targets.Count == 0) return;
            var all = Native.Snapshot();
            var byPid = all.ToDictionary(p => p.Pid);
            var children = all.GroupBy(p => p.ParentPid).ToDictionary(g => g.Key, g => g.ToList());

            // Never pause Kill Switch, its parents or its watchdog.
            var keep = new HashSet<int> { Environment.ProcessId };
            if (WatchdogPid is { } w) keep.Add(w);
            var cursor = byPid.GetValueOrDefault(Environment.ProcessId);
            for (var depth = 0; cursor != null && depth < 64; depth++)
            {
                if (!byPid.TryGetValue(cursor.ParentPid, out var parent) || parent.Created > cursor.Created) break;
                keep.Add(parent.Pid);
                cursor = parent;
            }
            // The VPN and its whole subtree keep running, even when a selected app started it.
            var vpnTree = Descendants(all.Where(p => p.Path != null && vpn?.Matches(p.Path) == true), children);

            var roots = all.Where(p => p.Path != null && targets.Any(t => t.Matches(p.Path!))).ToList();
            var wanted = Descendants(roots, children);
            var newly = new List<string>();
            var failures = new List<string>();
            foreach (var p in wanted.Values)
            {
                if (keep.Contains(p.Pid) || vpnTree.ContainsKey(p.Pid) || Critical.Contains(p.Name)) continue;
                if (p.Path != null && string.Equals(p.Path, ownPath, StringComparison.OrdinalIgnoreCase)) continue;
                if (paused.TryGetValue(p.Pid, out var known) && known.Created == p.Created) continue;
                if (Native.SetSuspended(p.Pid, p.Created, true, out var error))
                {
                    paused[p.Pid] = (p.Created, p.Name);
                    newly.Add($"{p.Name}:{p.Pid}" + (roots.Any(r => r.Pid == p.Pid) ? "" : "(child)"));
                }
                else failures.Add($"{p.Name}:{p.Pid} {error}");
            }
            if (newly.Count > 0) { SaveJournal(); Log?.Invoke($"guard paused count={newly.Count} processes=[{string.Join(" ", newly)}]"); }
            if (failures.Count > 0) Log?.Invoke($"guard pause_failed [{string.Join("; ", failures)}]");
        }
    }

    /// <summary>Resume everything Kill Switch has paused.</summary>
    public int Release()
    {
        lock (gate)
        {
            if (paused.Count == 0) return 0;
            var resumed = new List<string>();
            foreach (var (pid, info) in paused)
                if (Native.SetSuspended(pid, info.Created, false, out _)) resumed.Add($"{info.Name}:{pid}");
            paused.Clear();
            SaveJournal();
            Log?.Invoke($"guard resumed count={resumed.Count} processes=[{string.Join(" ", resumed)}]");
            return resumed.Count;
        }
    }

    static Dictionary<int, ProcessInfo> Descendants(IEnumerable<ProcessInfo> roots, Dictionary<int, List<ProcessInfo>> children)
    {
        var found = new Dictionary<int, ProcessInfo>();
        var queue = new Queue<ProcessInfo>(roots);
        while (queue.Count > 0)
        {
            var p = queue.Dequeue();
            if (!found.TryAdd(p.Pid, p)) continue;
            if (!children.TryGetValue(p.Pid, out var kids)) continue;
            // A reused parent PID is not a parent: the child must be younger.
            foreach (var kid in kids) if (kid.Created >= p.Created && kid.Pid != p.Pid) queue.Enqueue(kid);
        }
        return found;
    }

    void SaveJournal()
    {
        try
        {
            Directory.CreateDirectory(AppPaths.Data);
            var entries = paused.Select(p => new JournalEntry(p.Key, p.Value.Created, p.Value.Name)).ToList();
            var temp = JournalPath + ".tmp";
            File.WriteAllText(temp, JsonSerializer.Serialize(entries));
            File.Move(temp, JournalPath, overwrite: true);
        }
        catch (Exception error) { Log?.Invoke("journal_write_failed " + error.Message); }
    }

    public sealed record JournalEntry(int Pid, long Created, string Name);

    /// <summary>Resume processes left paused by a previous run (crash, forced quit). Returns how many.</summary>
    public static int Recover()
    {
        try
        {
            if (!File.Exists(JournalPath)) return 0;
            var entries = JsonSerializer.Deserialize<List<JournalEntry>>(File.ReadAllText(JournalPath)) ?? new();
            var count = entries.Count(e => Native.SetSuspended(e.Pid, e.Created, false, out _));
            File.Delete(JournalPath);
            return count;
        }
        catch { return 0; }
    }
}
