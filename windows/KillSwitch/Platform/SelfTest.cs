using System.Diagnostics;

namespace KillSwitch.Platform;

/// <summary>`KillSwitch.exe --selftest`: pauses and resumes a throwaway process tree and checks that every
/// thread was really suspended and resumed. Used by CI; writes its report to %LOCALAPPDATA%\KillSwitch\selftest.txt.</summary>
static class SelfTest
{
    public static int Run()
    {
        var report = new List<string>();
        var ok = true;
        void Check(bool condition, string what) { report.Add((condition ? "PASS " : "FAIL ") + what); ok &= condition; }
        var store = AppTarget.For(@"C:\Program Files\WindowsApps\Claude_4.16336.0.0_x64__pzs8sxrjxfjjc\app\claude.exe");
        Check(store.Matches(@"C:\Program Files\WindowsApps\Claude_4.20000.0.0_x64__pzs8sxrjxfjjc\app\claude.exe"), "Store app matches after an update");
        Check(!store.Matches(@"C:\Program Files\WindowsApps\ClaudeX_1.0.0.0_x64__pzs8sxrjxfjjc\app\claude.exe"), "Store app does not match another package");
        var folder = Path.Combine(Path.GetTempPath(), "KillSwitchSelfTest");
        Process? child = null;
        try
        {
            Directory.CreateDirectory(folder);
            var cmd = Path.Combine(folder, "cmd.exe");
            File.Copy(Path.Combine(Environment.SystemDirectory, "cmd.exe"), cmd, overwrite: true);
            child = Process.Start(new ProcessStartInfo(cmd, "/c ping -n 60 127.0.0.1 >nul") { UseShellExecute = false, CreateNoWindow = true })!;
            Thread.Sleep(1500);
            var pingPid = Native.Snapshot().FirstOrDefault(p => p.ParentPid == child.Id && p.Name.Equals("PING.EXE", StringComparison.OrdinalIgnoreCase))?.Pid;
            Check(pingPid != null, "child process (ping) found");

            var guard = new Guard();
            guard.Log += line => report.Add("  log: " + line);
            guard.Configure(new[] { cmd }, null);
            guard.Hold();
            Thread.Sleep(300);
            Check(Suspended(child.Id), "target paused");
            if (pingPid is { } p1) Check(Suspended(p1), "child of target paused");
            Check(File.Exists(Guard.JournalPath), "pause journal written");
            Check(!Suspended(Environment.ProcessId), "Kill Switch itself not paused");

            guard.Release();
            Thread.Sleep(300);
            Check(!Suspended(child.Id), "target resumed");
            if (pingPid is { } p2) Check(!Suspended(p2), "child resumed");

            guard.Hold();
            Thread.Sleep(200);
            Check(Guard.Recover() > 0 && !Suspended(child.Id), "recovery from journal resumes processes");
        }
        catch (Exception error) { Check(false, "exception " + error); }
        finally
        {
            try { child?.Kill(entireProcessTree: true); } catch { }
        }
        report.Add(ok ? "SELFTEST OK" : "SELFTEST FAILED");
        Directory.CreateDirectory(AppPaths.Data);
        File.WriteAllLines(Path.Combine(AppPaths.Data, "selftest.txt"), report);
        return ok ? 0 : 1;
    }

    static bool Suspended(int pid)
    {
        try
        {
            using var process = Process.GetProcessById(pid);
            process.Refresh();
            var threads = process.Threads.Cast<ProcessThread>().ToList();
            return threads.Count > 0 && threads.All(t => t.ThreadState == System.Diagnostics.ThreadState.Wait && t.WaitReason == ThreadWaitReason.Suspended);
        }
        catch { return false; }
    }
}
