using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace KillSwitch.Platform;

public sealed record InstalledApp(string Name, string Executable)
{
    public ImageSource? Icon => Icons.For(Executable);
}

/// <summary>Apps from the Start menu (all users and the current user): shortcuts resolved to their .exe.</summary>
static class InstalledApps
{
    static readonly string[] Noise = { "uninstall", "unins0", "setup", "update.exe", "readme", "help", "license", "crashpad" };

    public static List<InstalledApp> Load()
    {
        var folders = new[]
        {
            Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms),
            Environment.GetFolderPath(Environment.SpecialFolder.Programs),
        };
        var found = new Dictionary<string, InstalledApp>(StringComparer.OrdinalIgnoreCase);
        var thread = new Thread(() =>
        {
            dynamic? shell = null;
            try { shell = Activator.CreateInstance(Type.GetTypeFromProgID("WScript.Shell")!); } catch { }
            if (shell == null) return;
            foreach (var folder in folders.Where(Directory.Exists))
            {
                IEnumerable<string> links;
                try { links = Directory.EnumerateFiles(folder, "*.lnk", SearchOption.AllDirectories); } catch { continue; }
                foreach (var link in links)
                {
                    try
                    {
                        string target = shell.CreateShortcut(link).TargetPath;
                        if (string.IsNullOrEmpty(target) || !target.EndsWith(".exe", StringComparison.OrdinalIgnoreCase) || !File.Exists(target)) continue;
                        var lower = (Path.GetFileName(target) + " " + Path.GetFileNameWithoutExtension(link)).ToLowerInvariant();
                        if (Noise.Any(n => lower.Contains(n))) continue;
                        if (target.StartsWith(Environment.GetFolderPath(Environment.SpecialFolder.Windows), StringComparison.OrdinalIgnoreCase)) continue;
                        var name = Path.GetFileNameWithoutExtension(link);
                        if (!found.ContainsKey(target)) found[target] = new InstalledApp(name, target);
                    }
                    catch { }
                }
            }
        });
        thread.SetApartmentState(ApartmentState.STA);
        thread.IsBackground = true;
        thread.Start();
        thread.Join(TimeSpan.FromSeconds(20));
        return found.Values.OrderBy(a => a.Name, StringComparer.CurrentCultureIgnoreCase).ToList();
    }

    public static string DisplayName(string exe)
    {
        try
        {
            var info = System.Diagnostics.FileVersionInfo.GetVersionInfo(exe);
            if (!string.IsNullOrWhiteSpace(info.FileDescription)) return info.FileDescription!.Trim();
            if (!string.IsNullOrWhiteSpace(info.ProductName)) return info.ProductName!.Trim();
        }
        catch { }
        return Path.GetFileNameWithoutExtension(exe);
    }
}

static class Icons
{
    static readonly Dictionary<string, ImageSource?> cache = new(StringComparer.OrdinalIgnoreCase);

    public static ImageSource? For(string exe)
    {
        lock (cache)
        {
            if (cache.TryGetValue(exe, out var known)) return known;
            ImageSource? image = null;
            try
            {
                using var icon = System.Drawing.Icon.ExtractAssociatedIcon(exe);
                if (icon != null)
                {
                    var source = Imaging.CreateBitmapSourceFromHIcon(icon.Handle, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
                    source.Freeze();
                    image = source;
                }
            }
            catch { }
            cache[exe] = image;
            return image;
        }
    }
}
