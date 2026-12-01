using System.Runtime.InteropServices;
using System.Text;

namespace KillSwitch.Platform;

public sealed record ProcessInfo(int Pid, int ParentPid, string Name, string? Path, long Created);

/// <summary>Win32 / NT calls for listing, pausing and resuming processes of the current user session.</summary>
static class Native
{
    const uint TH32CS_SNAPPROCESS = 0x00000002;
    public const uint PROCESS_QUERY_LIMITED_INFORMATION = 0x1000;
    public const uint PROCESS_SUSPEND_RESUME = 0x0800;
    public const uint SYNCHRONIZE = 0x00100000;
    static readonly IntPtr Invalid = new(-1);

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct PROCESSENTRY32W
    {
        public uint dwSize;
        public uint cntUsage;
        public uint th32ProcessID;
        public IntPtr th32DefaultHeapID;
        public uint th32ModuleID;
        public uint cntThreads;
        public uint th32ParentProcessID;
        public int pcPriClassBase;
        public uint dwFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szExeFile;
    }

    [DllImport("kernel32.dll", SetLastError = true)] static extern IntPtr CreateToolhelp32Snapshot(uint flags, uint pid);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool Process32FirstW(IntPtr snapshot, ref PROCESSENTRY32W entry);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool Process32NextW(IntPtr snapshot, ref PROCESSENTRY32W entry);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern IntPtr OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern bool CloseHandle(IntPtr handle);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] static extern bool QueryFullProcessImageNameW(IntPtr process, uint flags, StringBuilder name, ref uint size);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool GetProcessTimes(IntPtr process, out long creation, out long exit, out long kernel, out long user);
    [DllImport("kernel32.dll", SetLastError = true)] static extern bool ProcessIdToSessionId(uint pid, out uint session);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern uint WaitForSingleObject(IntPtr handle, uint millis);
    [DllImport("ntdll.dll")] static extern int NtSuspendProcess(IntPtr process);
    [DllImport("ntdll.dll")] static extern int NtResumeProcess(IntPtr process);

    static readonly uint OwnSession = ProcessIdToSessionId((uint)Environment.ProcessId, out var s) ? s : uint.MaxValue;

    /// <summary>All processes of this logon session whose image path can be read.</summary>
    public static List<ProcessInfo> Snapshot()
    {
        var list = new List<ProcessInfo>();
        var snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
        if (snapshot == Invalid || snapshot == IntPtr.Zero) return list;
        try
        {
            var entry = new PROCESSENTRY32W { dwSize = (uint)Marshal.SizeOf<PROCESSENTRY32W>() };
            if (!Process32FirstW(snapshot, ref entry)) return list;
            do
            {
                var pid = entry.th32ProcessID;
                if (pid == 0 || pid == 4) continue;
                if (!ProcessIdToSessionId(pid, out var session) || session != OwnSession) continue;
                var (path, created) = Describe(pid);
                if (created == 0) continue;
                list.Add(new ProcessInfo((int)pid, (int)entry.th32ParentProcessID, entry.szExeFile, path, created));
            } while (Process32NextW(snapshot, ref entry));
        }
        finally { CloseHandle(snapshot); }
        return list;
    }

    public static (string? Path, long Created) Describe(uint pid)
    {
        var handle = OpenProcess(PROCESS_QUERY_LIMITED_INFORMATION, false, pid);
        if (handle == IntPtr.Zero) return (null, 0);
        try
        {
            var builder = new StringBuilder(1024);
            var size = (uint)builder.Capacity;
            var path = QueryFullProcessImageNameW(handle, 0, builder, ref size) ? builder.ToString() : null;
            var created = GetProcessTimes(handle, out var c, out _, out _, out _) ? c : 0;
            return (path, created);
        }
        finally { CloseHandle(handle); }
    }

    /// <summary>Pauses (or resumes) every thread of the process, checking it is still the same instance.</summary>
    public static bool SetSuspended(int pid, long created, bool suspend, out string error)
    {
        error = "";
        var handle = OpenProcess(PROCESS_SUSPEND_RESUME | PROCESS_QUERY_LIMITED_INFORMATION, false, (uint)pid);
        if (handle == IntPtr.Zero) { error = "open_failed err=" + Marshal.GetLastWin32Error(); return false; }
        try
        {
            if (!GetProcessTimes(handle, out var c, out _, out _, out _) || c != created) { error = "instance_changed"; return false; }
            var status = suspend ? NtSuspendProcess(handle) : NtResumeProcess(handle);
            if (status != 0) { error = $"ntstatus=0x{status:X8}"; return false; }
            return true;
        }
        finally { CloseHandle(handle); }
    }
}
