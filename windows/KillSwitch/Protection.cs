using System.Diagnostics;
using System.Net.NetworkInformation;
using KillSwitch.Core;
using KillSwitch.Platform;
using KillSwitch.UI;

namespace KillSwitch;

public enum ProtectionState { Off, Checking, Paused, On }

/// <summary>Ties the checks (ConnectionWatch) to the process guard. A positive check grants a 6-second
/// permit; without a fresh permit the selected apps are paused.</summary>
public sealed class Protection : IDisposable
{
    static readonly TimeSpan Lease = TimeSpan.FromSeconds(6);

    readonly Settings settings;
    readonly ActivityLog log;
    readonly Guard guard = new();
    public GeoCountry Geo { get; }
    readonly object gate = new();
    ConnectionWatch? watch;
    CancellationTokenSource? stop;
    Timer? ticker;
    Process? watchdog;
    DateTime? leaseUntil;
    (bool? Allow, string Reason)? lastLogged;
    DateTime? pauseStarted;
    (int Pid, long Created)? vpnInstance;

    public ProtectionState State { get; private set; } = ProtectionState.Off;
    public Verdict? LastVerdict { get; private set; }
    public Observation? LastObservation { get; private set; }
    public Dictionary<string, ServiceObservation> Services { get; } = new();
    public (IPv6Probe Probe, bool? Verdict)? IPv6 { get; private set; }
    string pauseReason = "";
    public bool Running => stop != null;
    public bool VpnRunning => IsVpnRunning();
    public event Action? Changed;

    public Protection(Settings settings, ActivityLog log)
    {
        this.settings = settings;
        this.log = log;
        Geo = new GeoCountry(settings.Countries);
        Geo.Changed += () => { lock (settings) settings.Countries = Geo.Snapshot(); };
        guard.Log += log.Record;
        NetworkChange.NetworkAddressChanged += (_, _) => OnNetworkChanged();
        NetworkChange.NetworkAvailabilityChanged += (_, _) => OnNetworkChanged();
    }

    void OnNetworkChanged()
    {
        log.Record($"network_changed available={NetworkInterface.GetIsNetworkAvailable()}");
        watch?.NetworkChanged();
    }

    /// <summary>Returns an error message for the user, or null when protection started.</summary>
    public string? Start()
    {
        if (Running) return null;
        if (settings.Apps.Count == 0) return L.T("Выберите хотя бы одно приложение на вкладке «Приложения».");
        if (!settings.NoVpn && (string.IsNullOrEmpty(settings.Vpn) || !File.Exists(settings.Vpn)))
            return L.T("Выберите VPN-клиент в настройках или отметьте «Без VPN-приложения».");
        var rules = AllowList.Parse(settings.AllowList);
        if (rules == null || rules.IsEmpty) return L.T("Укажите разрешённые IP-адреса или страны в настройках.");

        guard.Configure(settings.Apps, settings.NoVpn ? null : settings.Vpn);
        watchdog = Watchdog.Launch();
        guard.WatchdogPid = watchdog?.Id;
        var services = settings.Apps.Select(AIService.ForApp).OfType<AIService>().ToList();
        var env = new WatchEnvironment
        {
            VpnRunning = settings.NoVpn ? () => true : IsVpnRunning,
            NetworkUp = NetworkInterface.GetIsNetworkAvailable,
            Proxy = SystemProxy.Current,
        };
        watch = new ConnectionWatch(env, settings.AllowList, Geo, services);
        watch.VerdictChanged += OnVerdict;
        watch.Observed += o => { LastObservation = o; Changed?.Invoke(); };
        watch.ServiceObserved += s => { lock (Services) Services[s.Name] = s; Changed?.Invoke(); };
        watch.Event += log.Record;
        watch.IPv6Observed += (probe, verdict) => { IPv6 = (probe, verdict); Changed?.Invoke(); };
        lock (Services) Services.Clear();
        stop = new CancellationTokenSource();
        var token = stop.Token;
        var running = watch;
        _ = Task.Run(() => running.RunAsync(token));
        ticker = new Timer(_ => Tick(), null, 0, 250);
        log.Record($"protection_started apps=[{string.Join("; ", settings.Apps.Select(Path.GetFileName))}] vpn=[{(settings.NoVpn ? "none (ip checks only)" : Path.GetFileName(settings.Vpn))}] allow=[{rules.Text}] services=[{string.Join(",", services.Select(s => s.Name))}] watchdog={watchdog?.Id.ToString() ?? "none"}");
        State = ProtectionState.Checking;
        Changed?.Invoke();
        return null;
    }

    public void Stop(string reason)
    {
        if (!Running) return;
        stop?.Cancel();
        stop = null;
        ticker?.Dispose();
        ticker = null;
        lock (gate)
        {
            leaseUntil = null;
            guard.Release();
            EndPause();
        }
        try { watchdog?.Kill(); } catch { }
        watchdog = null;
        watch = null;
        lastLogged = null;
        LastVerdict = null;
        IPv6 = null;
        State = ProtectionState.Off;
        log.Record("protection_stopped reason=" + reason);
        Changed?.Invoke();
    }

    /// <summary>Apps or rules changed while protected: start again with the new configuration.</summary>
    public void Restart(string reason)
    {
        if (!Running) return;
        log.Record("protection_restart reason=" + reason);
        Stop("restart");
        Start();
    }

    void OnVerdict(Verdict verdict)
    {
        lock (gate)
        {
            if (verdict.Allow == true) leaseUntil = DateTime.UtcNow + Lease;
            else if (verdict.Allow == false) leaseUntil = null;
            LastVerdict = verdict;
        }
        if (lastLogged != (verdict.Allow, verdict.Reason))
        {
            lastLogged = (verdict.Allow, verdict.Reason);
            var decision = verdict.Allow == true ? "allow" : verdict.Allow == false ? "hold" : "no_answer";
            log.Record($"reason={verdict.Reason} decision={decision} {verdict.Detail}".TrimEnd());
        }
        Tick();
    }

    void Tick()
    {
        if (!Running) return;
        ProtectionState next;
        lock (gate)
        {
            var permitted = leaseUntil is { } until && DateTime.UtcNow < until;
            if (permitted)
            {
                guard.Release();
                EndPause();
                next = ProtectionState.On;
            }
            else
            {
                guard.Hold();
                if (pauseStarted == null) { pauseStarted = DateTime.UtcNow; pauseReason = LastVerdict?.Reason ?? "initializing"; }
                next = LastVerdict is { Allow: false } v && v.Reason != "initializing" ? ProtectionState.Paused : ProtectionState.Checking;
            }
        }
        if (next != State) { State = next; Changed?.Invoke(); }
    }

    void EndPause()
    {
        if (pauseStarted is not { } started) return;
        pauseStarted = null;
        var seconds = (DateTime.UtcNow - started).TotalSeconds;
        var reason = pauseReason.Length > 0 ? pauseReason : "stop";
        lock (settings)
        {
            settings.Pauses.Add(new PauseRecord(started.ToLocalTime(), Math.Round(seconds, 1), reason));
            if (settings.Pauses.Count > 2000) settings.Pauses.RemoveRange(0, settings.Pauses.Count - 2000);
        }
        log.Record($"pause_ended duration_ms={(int)(seconds * 1000)} paused_by=[reason={reason}]");
    }

    bool IsVpnRunning()
    {
        var vpn = settings.Vpn;
        if (string.IsNullOrEmpty(vpn)) return false;
        var target = AppTarget.For(vpn);
        bool IsVpn(string? path) => path != null && (string.Equals(path, vpn, StringComparison.OrdinalIgnoreCase)
            || (target.Package != null && target.Package.IsMatch(path) && string.Equals(Path.GetFileName(path), Path.GetFileName(vpn), StringComparison.OrdinalIgnoreCase)));
        if (vpnInstance is { } known)
        {
            var (path, created) = Native.Describe((uint)known.Pid);
            if (created == known.Created && IsVpn(path)) return true;
            vpnInstance = null;
        }
        var match = Native.Snapshot().FirstOrDefault(p => IsVpn(p.Path));
        if (match == null) return false;
        vpnInstance = (match.Pid, match.Created);
        return true;
    }

    public static int RecoverNow() => Guard.Recover();

    /// <summary>At least one process of a selected app is running (so turning protection off changes something now).</summary>
    public bool ProtectedAppRunning()
    {
        var targets = settings.Apps.Select(AppTarget.For).ToList();
        if (targets.Count == 0) return false;
        return Native.Snapshot().Any(p => p.Path != null && targets.Any(t => t.Matches(p.Path)));
    }

    public void Dispose() => Stop("exit");
}
