using System.Windows;
using KillSwitch.Platform;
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

        single = new Mutex(true, InstanceName, out var first);
        showSignal = new EventWaitHandle(false, EventResetMode.AutoReset, InstanceName + "-show");
        if (!first) { showSignal.Set(); Shutdown(); return; }
        new Thread(() => { while (showSignal.WaitOne()) Dispatcher.BeginInvoke(ShowWindow); }) { IsBackground = true }.Start();

        base.OnStartup(e);
        DispatcherUnhandledException += (_, args) => { Log.Record("crash " + args.Exception); Protection?.Stop("crash"); };
        AppDomain.CurrentDomain.UnhandledException += (_, args) => { try { Protection?.Stop("crash"); } catch { } };

        Settings = Settings.Load();
        SystemProxy.Manual = Settings.CheckProxy;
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
        menu.Items.Add(new Forms.ToolStripMenuItem("Приложения: " + (names.Count == 0 ? "не выбраны" : string.Join(", ", names))) { Enabled = false });
        var ip = Protection.LastObservation?.Ip;
        if (ip != null) menu.Items.Add(new Forms.ToolStripMenuItem("IP: " + ip + (Protection.LastObservation?.Country is { } c ? " · " + c : "")) { Enabled = false });
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add(Protection.Running ? "Выключить защиту" : "Включить защиту", null, (_, _) => ToggleProtection());
        menu.Items.Add("Открыть " + Title, null, (_, _) => ShowWindow());
        menu.Items.Add("Настройки…", null, (_, _) => { ShowWindow(); window?.ShowPage(KillSwitch.MainWindow.Page.Settings); });
        menu.Items.Add(new Forms.ToolStripSeparator());
        menu.Items.Add("Выйти", null, (_, _) => Quit());
    }

    void UpdateTray()
    {
        if (tray == null) return;
        tray.Text = Protection.State switch
        {
            ProtectionState.On => "Kill Switch: защита включена",
            ProtectionState.Paused => "Kill Switch: приложения на паузе",
            ProtectionState.Checking => "Kill Switch: проверяем соединение",
            _ => "Kill Switch: защита выключена",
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
            // Nothing to protect right now: no question, just turn it off.
            if (!Protection.ProtectedAppRunning()) { Log.Record("protection_off reason=user no_protected_app_running"); Protection.Stop("user"); return; }
            if (!Confirm("Выключить защиту?", "Приложения из списка будут работать без проверки VPN.", "Выключить")) return;
            Protection.Stop("user");
        }
        else if (Protection.Start() is { } error)
        {
            ShowWindow();
            MessageBox.Show(window!, error, "Kill Switch", MessageBoxButton.OK, MessageBoxImage.Information);
        }
    }

    public bool Confirm(string title, string message, string action)
    {
        var owner = window is { IsVisible: true } ? window : null;
        var text = title + "\n\n" + message;
        var answer = owner != null
            ? MessageBox.Show(owner, text, "Kill Switch", MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel)
            : MessageBox.Show(text, "Kill Switch", MessageBoxButton.OKCancel, MessageBoxImage.Question, MessageBoxResult.Cancel);
        return answer == MessageBoxResult.OK;
    }

    public void Quit()
    {
        if (Protection.Running && Protection.ProtectedAppRunning() && !Confirm("Выйти из Kill Switch?",
                "Защита выключится: приложения из списка будут работать без проверки VPN, пока Kill Switch снова не запустится.", "Выйти"))
            return;
        quitting = true;
        Protection.Stop("quit");
        Log.Record("app_exiting");
        lock (Settings) Settings.Save();
        if (tray != null) { tray.Visible = false; tray.Dispose(); }
        Shutdown();
    }

    public bool IsQuitting => quitting;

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
