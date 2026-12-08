using System.Windows;
using KillSwitch.Platform;
using KillSwitch.UI;
using Forms = System.Windows.Forms;

namespace KillSwitch;

public partial class App : Application
{
    const string InstanceName = "KillSwitch-ka1oda";
    Mutex? single;
    EventWaitHandle? showSignal;
    Forms.NotifyIcon? tray;
    MainWindow? window;
    public Settings Settings { get; private set; } = new();
    public ActivityLog Log { get; } = new();
    public Protection Protection { get; private set; } = null!;
    public static string Version => typeof(App).Assembly.GetName().Version?.ToString(3) ?? "0.0.0";
    public static string Title => "Kill Switch " + Version;
    bool quitting;

    protected override void OnStartup(StartupEventArgs e)
    {
        if (e.Args.Length > 0 && e.Args[0] == "--watchdog") { Shutdown(Watchdog.Run(e.Args)); return; }
        if (e.Args.Length > 0 && e.Args[0] == "--selftest") { Shutdown(SelfTest.Run()); return; }

        bool first;
        if (e.Args.Contains("--after-restart"))
        {
            // Restarted by Kill Switch itself (language change): wait for the old copy to exit.
            single = new Mutex(false, InstanceName);
            try { first = single.WaitOne(TimeSpan.FromSeconds(10)); } catch (AbandonedMutexException) { first = true; }
        }
        else single = new Mutex(true, InstanceName, out first);
        showSignal = new EventWaitHandle(false, EventResetMode.AutoReset, InstanceName + "-show");
        if (!first) { showSignal.Set(); Shutdown(); return; }
        new Thread(() => { while (showSignal.WaitOne()) Dispatcher.BeginInvoke(ShowWindow); }) { IsBackground = true }.Start();

        base.OnStartup(e);
        DispatcherUnhandledException += (_, args) => { Log.Record("crash " + args.Exception); Protection?.Stop("crash"); };
        AppDomain.CurrentDomain.UnhandledException += (_, args) => { try { Protection?.Stop("crash"); } catch { } };

        Settings = Settings.Load();
        L.Apply(Settings.Language);
        KillSwitch.Core.Trace.Proxy = SystemProxy.ForChecks;
        var recovered = Guard.Recover();
        Log.Record($"app_started version={Version} os=[{Environment.OSVersion.VersionString}] arch={System.Runtime.InteropServices.RuntimeInformation.OSArchitecture} recovered={recovered}");
        Protection = new Protection(Settings, Log);
        Protection.Changed += () => Dispatcher.BeginInvoke(UpdateTray);

        CreateTray();
        window = new MainWindow();
        var background = e.Args.Contains("--background");
        if (!background) window.Show();
        if (Settings.ProtectOnLaunch)
        {
            var error = Protection.Start();
            if (error != null) Log.Record("autostart_protection_failed " + error);
        }
        UpdateTray();
    }

    void CreateTray()
    {
        tray = new Forms.NotifyIcon { Text = "Kill Switch", Visible = true };
        try
        {
            using var stream = GetResourceStream(new Uri("pack://application:,,,/Assets/KillSwitch.ico"))!.Stream;
            tray.Icon = new System.Drawing.Icon(stream);
        }
        catch { tray.Icon = System.Drawing.SystemIcons.Shield; }
        tray.DoubleClick += (_, _) => ShowWindow();
        tray.ContextMenuStrip = new Forms.ContextMenuStrip();
        tray.ContextMenuStrip.Opening += (_, _) => BuildTrayMenu();
        BuildTrayMenu();
    }

    void BuildTrayMenu()
    {
        if (tray?.ContextMenuStrip is not { } menu) return;
        menu.Items.Clear();
        var names = Settings.Apps.Select(InstalledApps.DisplayName).ToList();
        menu.Items.Add(new Forms.ToolStripMenuItem(L.T("Приложения: ") + (names.Count == 0 ? L.T("не выбраны") : string.Join(", ", names))) { Enabled = false });
        var ip = Protection.LastObservation?.Ip;
        if (ip != null) menu.Items.Add(new Forms.ToolStripMenuItem("IP: " + ip + (Protection.LastObservation?.Country is { } c ? " · " + c : "")) { Enabled = false });
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add(Protection.Running ? L.T("Выключить защиту") : L.T("Включить защиту"), null, (_, _) => ToggleProtection());
        menu.Items.Add(L.T("Открыть ") + Title, null, (_, _) => ShowWindow());
        menu.Items.Add(L.T("Настройки…"), null, (_, _) => { ShowWindow(); window?.ShowPage(KillSwitch.MainWindow.Page.Settings); });
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add(L.T("Выйти"), null, (_, _) => Quit());
    }

    void UpdateTray()
    {
        if (tray == null) return;
        tray.Text = Protection.State switch
        {
            ProtectionState.On => L.T("Kill Switch: защита включена"),
            ProtectionState.Paused => L.T("Kill Switch: приложения на паузе"),
            ProtectionState.Checking => L.T("Kill Switch: проверяем соединение"),
            _ => L.T("Kill Switch: защита выключена"),
        };
    }

    public void ShowWindow()
    {
        window ??= new MainWindow();
        window.Show();
        if (window.WindowState == WindowState.Minimized) window.WindowState = WindowState.Normal;
        window.Activate();
    }

    public void ToggleProtection()
    {
        if (Protection.Running)
        {
            // No app selected: nothing to protect, no question. Otherwise always ask — a stray click must not
            // switch protection off.
            if (Settings.Apps.Count > 0 && !Confirm(L.T("Выключить защиту?"), L.T("Приложения из списка будут работать без проверки VPN."), L.T("Выключить"))) return;
            Protection.Stop("user");
        }
        else if (Protection.Start() is { } error)
        {
            ShowWindow();
            Dialog.Show(window, L.T("Защиту пока нельзя включить"), error, new[] { "OK" });
        }
    }

    public bool Confirm(string title, string message, string action) =>
        Dialog.Show(window, title, message, new[] { L.T("Отмена"), action }, primary: 1, danger: true).Button == 1;

    public void Quit(bool confirmed = false)
    {
        if (!confirmed && Protection.Running && Settings.Apps.Count > 0 && !Confirm(L.T("Выйти из Kill Switch?"),
                L.T("Защита выключится: приложения из списка будут работать без проверки VPN, пока Kill Switch снова не запустится."), L.T("Выйти")))
            return;
        quitting = true;
        Protection.Stop("quit");
        Log.Record("app_exiting");
        lock (Settings) Settings.Save();
        if (tray != null) { tray.Visible = false; tray.Dispose(); }
        Shutdown();
    }

    public bool IsQuitting => quitting;

    /// <summary>Start a fresh copy (after a language change) and quit this one.</summary>
    public void Restart()
    {
        try { System.Diagnostics.Process.Start(new System.Diagnostics.ProcessStartInfo(Environment.ProcessPath!, "--after-restart") { UseShellExecute = false }); }
        catch (Exception error) { Log.Record("restart_failed " + error.Message); return; }
        Quit(confirmed: true);
    }

    /// <summary>The window's ×: by default Kill Switch keeps protecting from the notification area.
    /// Asks what to do until the user ticks "don't ask again".</summary>
    public void WindowClosing()
    {
        if (Settings.CloseAction == "tray") { window?.Hide(); return; }
        var protecting = Protection.Running;
        var (button, remember) = Dialog.Show(window,
            L.T("Закрыть окно Kill Switch?"),
            protecting
                ? L.T("Защита включена. Если свернуть в трей, она продолжит работать. Если выйти — приложения из списка будут работать без проверки VPN.")
                : L.T("Kill Switch может работать в трее (рядом с часами) — так защиту можно включить одним нажатием."),
            new[] { L.T("Отмена"), L.T("Выйти"), L.T("Свернуть в трей") }, primary: 2,
            option: L.T("Всегда сворачивать в трей и больше не спрашивать"));
        if (button == 2)
        {
            if (remember) { Settings.CloseAction = "tray"; lock (Settings) Settings.Save(); }
            window?.Hide();
            tray?.ShowBalloonTip(3000, "Kill Switch", protecting ? L.T("Защита продолжает работать. Kill Switch — в трее рядом с часами.")
                                                                 : L.T("Kill Switch работает в трее рядом с часами."), Forms.ToolTipIcon.Info);
        }
        else if (button == 1) Quit(confirmed: true);
    }

    protected override void OnSessionEnding(SessionEndingCancelEventArgs e)
    {
        // Logout or shutdown: never block it, just resume everything.
        Protection?.Stop("session_ending");
        lock (Settings) Settings.Save();
        base.OnSessionEnding(e);
    }

    protected override void OnExit(ExitEventArgs e)
    {
        if (tray != null) { tray.Visible = false; tray.Dispose(); }
        single?.Dispose();
        base.OnExit(e);
    }
}
