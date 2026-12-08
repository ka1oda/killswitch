using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Net.NetworkInformation;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using KillSwitch.Core;
using KillSwitch.Platform;
using Microsoft.Win32;
using Trace = KillSwitch.Core.Trace;

namespace KillSwitch;

public sealed class AppItem : INotifyPropertyChanged
{
    bool selected;
    public required string Name { get; init; }
    public required string Executable { get; init; }
    public ImageSource? Icon => Icons.For(Executable);
    public bool IsSelected
    {
        get => selected;
        set { if (selected == value) return; selected = value; PropertyChanged?.Invoke(this, new(nameof(IsSelected))); Toggled?.Invoke(this); }
    }
    public event PropertyChangedEventHandler? PropertyChanged;
    public static event Action<AppItem>? Toggled;
}

public partial class MainWindow : Window
{
    public enum Page { Protection, Apps, Settings, Log }

    static App App => (App)Application.Current;
    static Settings Settings => App.Settings;
    static Protection Protection => App.Protection;

    readonly ObservableCollection<AppItem> apps = new();
    readonly ObservableCollection<string> logLines = new();
    Observation? idleObservation;
    readonly System.Windows.Threading.DispatcherTimer idleTimer = new() { Interval = TimeSpan.FromSeconds(60) };
    bool refreshing;
    bool hintShown;
    static readonly Color Mint = (Color)ColorConverter.ConvertFromString("#A1F5BF");
    static readonly Color Red = (Color)ColorConverter.ConvertFromString("#FF6E6E");
    static readonly Color Amber = (Color)ColorConverter.ConvertFromString("#FFB545");

    public MainWindow()
    {
        InitializeComponent();
        Title = App.Title;
        VersionText.Text = App.Version;
        AppsList.ItemsSource = apps;
        LogList.ItemsSource = logLines;
        foreach (var line in App.Log.Lines) logLines.Add(line);
        App.Log.Added += line => Dispatcher.BeginInvoke(() =>
        {
            logLines.Add(line);
            if (logLines.Count > 300) logLines.RemoveAt(0);
            if (PageLog.Visibility == Visibility.Visible) LogList.ScrollIntoView(line);
        });
        Protection.Changed += () => Dispatcher.BeginInvoke(Render);
        AppItem.Toggled += OnAppToggled;
        NetworkChange.NetworkAddressChanged += (_, _) => Dispatcher.BeginInvoke(() => { if (!Protection.Running) RefreshIdle(); });
        idleTimer.Tick += (_, _) => { if (!Protection.Running) RefreshIdle(); };
        idleTimer.Start();

        var spin = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(2.5)) { RepeatBehavior = RepeatBehavior.Forever };
        PowerSpinner.RenderTransform.BeginAnimation(RotateTransform.AngleProperty, spin);

        RenderSettings();
        Render();
        RefreshIdle();
        _ = LoadAppsAsync();
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        // Closing the window keeps Kill Switch running in the notification area.
        if (!App.IsQuitting)
        {
            e.Cancel = true;
            Hide();
            lock (Settings) Settings.Save();
            if (!hintShown)
            {
                hintShown = true;
                App.Log.Record("window_hidden_to_tray");
            }
        }
        base.OnClosing(e);
    }

    // MARK: navigation

    public void ShowPage(Page page)
    {
        (page switch { Page.Apps => NavApps, Page.Settings => NavSettings, Page.Log => NavLog, _ => NavProtection }).IsChecked = true;
    }

    void Nav_Checked(object sender, RoutedEventArgs e)
    {
        if (PageProtection == null) return;
        PageProtection.Visibility = sender == NavProtection ? Visibility.Visible : Visibility.Collapsed;
        PageApps.Visibility = sender == NavApps ? Visibility.Visible : Visibility.Collapsed;
        PageSettings.Visibility = sender == NavSettings ? Visibility.Visible : Visibility.Collapsed;
        PageLog.Visibility = sender == NavLog ? Visibility.Visible : Visibility.Collapsed;
        if (sender == NavLog) { RenderStats(); if (logLines.Count > 0) LogList.ScrollIntoView(logLines[^1]); }
    }

    // MARK: protection page

    void Power_Click(object sender, RoutedEventArgs e) => App.ToggleProtection();

    void Render()
    {
        var (color, title, detail, spinning) = Protection.State switch
        {
            ProtectionState.On => (Mint, "Защита включена", "VPN подключён, IP соответствует правилам. Приложения работают.", false),
            ProtectionState.Paused => (Amber, "Приложения на паузе", Explain(Protection.LastVerdict?.Reason), false),
            ProtectionState.Checking => (Amber, "Проверяем соединение", "Приложения на паузе до первой успешной проверки.", true),
            _ => (Red, "Защита выключена", "Нажмите на кнопку, чтобы включить защиту.", false),
        };
        var brush = new SolidColorBrush(color);
        PowerRing.Stroke = brush;
        PowerGlyph.Foreground = brush;
        ((DropShadowEffect)PowerGlow.Effect).Color = color;
        PowerSpinner.Visibility = spinning ? Visibility.Visible : Visibility.Collapsed;
        PowerRing.Opacity = spinning ? 0.25 : 1;
        StatusTitle.Text = title;
        StatusDetail.Text = detail;

        ProtectedIcons.Children.Clear();
        foreach (var exe in Settings.Apps)
        {
            var image = new Image { Source = Icons.For(exe), Width = 28, Height = 28, Margin = new Thickness(0, 0, 10, 0), Cursor = System.Windows.Input.Cursors.Hand, ToolTip = InstalledApps.DisplayName(exe) };
            image.MouseLeftButtonUp += (_, _) => ShowPage(Page.Apps);
            ProtectedIcons.Children.Add(image);
        }
        if (Settings.Apps.Count == 0)
        {
            var link = new Button { Content = "Выбрать приложения…", Padding = new Thickness(12, 5, 12, 5) };
            link.Click += (_, _) => ShowPage(Page.Apps);
            ProtectedIcons.Children.Add(link);
        }

        RenderIp(Protection.Running ? Protection.LastObservation : idleObservation);
        RenderServices();
        RefreshButton.IsEnabled = !Protection.Running && !refreshing;
        RenderSettings();
    }

    static string Explain(string? reason) => reason switch
    {
        "vpn_process_unavailable" => "VPN-клиент не запущен. Приложения продолжат работу, когда он запустится и проверка пройдёт.",
        "network_unavailable" => "Нет сети. Ждём восстановления соединения.",
        "ipv4_mismatch" or "country_mismatch" => "IP или страна не соответствуют правилам. Ждём, пока VPN вернётся.",
        "service_ip_mismatch" => "Сервис видит адрес вне правил: трафик идёт мимо VPN.",
        "invalid_allowlist" => "Правила не заданы. Укажите разрешённые IP или страны в настройках.",
        "probe_pending" or "initializing" => "Проверяем соединение…",
        _ => "Ждём успешной проверки соединения.",
    };

    void RenderIp(Observation? o)
    {
        if (o?.Ip == null) { IpText.Text = "—"; IpDetail.Text = refreshing ? "Определяем…" : "Не удалось определить"; return; }
        IpText.Text = o.Ip + (o.Country != null ? "  " + AllowList.Flag(o.Country) + " " + o.Country : "");
        var parts = new List<string>();
        if (o.StunIp != null) parts.Add($"STUN · {o.StunMillis} мс");
        if (o.ProxyMode) parts.Add("HTTPS через системный прокси");
        else if (o.Trace?.Ip != null && o.Trace.Ip != o.StunIp) parts.Add("HTTPS видит " + o.Trace.Ip + (o.Trace.Country != null ? " " + o.Trace.Country : ""));
        IpDetail.Text = string.Join(" · ", parts);
    }

    void RenderServices()
    {
        ServiceRows.Children.Clear();
        List<ServiceObservation> seen;
        lock (Protection.Services) seen = Protection.Services.Values.ToList();
        var general = Protection.Running ? Protection.LastObservation : idleObservation;
        var rules = AllowList.Parse(Settings.AllowList);
        var shown = new HashSet<string>();
        foreach (var exe in Settings.Apps)
        {
            var service = AIService.ForApp(exe);
            string name, value, badge; Color color;
            if (service == null || service.Hosts.Length == 0)
            {
                // No own IP check (VS Code, a terminal, Gemini…): covered by the general checks.
                name = InstalledApps.DisplayName(exe);
                value = general?.Ip ?? "—";
                var ok = Protection.Running && general?.Ip != null && rules?.Allows(general.Ip, general.Country) == true;
                (badge, color) = !Protection.Running ? ("общая проверка", Amber) : ok ? ("✓ общая проверка", Mint) : ("? общая проверка", Amber);
            }
            else
            {
                name = service.Name;
                var s = seen.FirstOrDefault(x => x.Name == service.Name);
                value = s?.Result.Ip ?? s?.Result.IPv6 ?? "—";
                (badge, color) = s == null ? ("ожидание", Amber) : s.Verdict == true ? ("✓ через VPN", Mint) : s.Verdict == false ? ("✗ мимо VPN", Red) : ("нет ответа", Amber);
            }
            if (!shown.Add(name)) continue;
            var row = new DockPanel { Margin = new Thickness(0, 3, 0, 3) };
            var tag = new TextBlock { Text = badge, Foreground = new SolidColorBrush(color) };
            DockPanel.SetDock(tag, Dock.Right);
            row.Children.Add(tag);
            var icon = new Image { Source = Icons.For(exe), Width = 18, Height = 18, Margin = new Thickness(0, 0, 8, 0) };
            DockPanel.SetDock(icon, Dock.Left);
            row.Children.Add(icon);
            row.Children.Add(new TextBlock { Text = name, Width = 110, TextTrimming = TextTrimming.CharacterEllipsis });
            row.Children.Add(new TextBlock { Text = value, Foreground = (Brush)FindResource("Secondary") });
            ServiceRows.Children.Add(row);
        }
        ServiceEmpty.Visibility = shown.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
    }

    void Refresh_Click(object sender, RoutedEventArgs e) => RefreshIdle();

    async void RefreshIdle()
    {
        if (refreshing || Protection.Running) return;
        refreshing = true;
        Render();
        var proxy = SystemProxy.Current();
        var timeout = TimeSpan.FromSeconds(3);
        var stunTask = proxy.Enabled ? Task.FromResult<(string?, string, int)>((null, "skipped", 0)) : Stun.MeasureAsync(timeout, CancellationToken.None);
        var traceTask = Trace.FetchAsync(timeout, CancellationToken.None);
        await Task.WhenAll(stunTask, traceTask);
        var (stunIp, _, millis) = stunTask.Result;
        var traced = traceTask.Result;
        if (traced.Ip != null && traced.Country != null) Protection.Geo.Remember(traced.Ip, traced.Country);
        var ip = stunIp ?? traced.Ip;
        string? country = ip == null ? null : Protection.Geo.Cached(ip) ?? await Protection.Geo.CountryAsync(ip, CancellationToken.None);
        idleObservation = new Observation(stunIp, stunIp != null ? Protection.Geo.Cached(stunIp) : null, millis, traced, ip, country,
                                          stunIp != null ? "stun" : "https", proxy.Enabled);
        App.Log.Record($"ip_measurement stun=[{stunIp ?? "none"}] https=[{traced.Detail}] proxy={(proxy.Enabled ? proxy.Summary : "none")}");
        refreshing = false;
        Render();
    }

    // MARK: apps page

    async Task LoadAppsAsync()
    {
        var installed = await Task.Run(InstalledApps.Load);
        var selected = new HashSet<string>(Settings.Apps, StringComparer.OrdinalIgnoreCase);
        apps.Clear();
        // Selected apps that are not in the Start menu come first.
        foreach (var exe in Settings.Apps.Where(e => !installed.Any(a => string.Equals(a.Executable, e, StringComparison.OrdinalIgnoreCase))))
            apps.Add(new AppItem { Name = InstalledApps.DisplayName(exe), Executable = exe, IsSelected = true });
        foreach (var app in installed.OrderByDescending(a => selected.Contains(a.Executable)))
            apps.Add(new AppItem { Name = app.Name, Executable = app.Executable, IsSelected = selected.Contains(app.Executable) });
        AppsLoading.Visibility = Visibility.Collapsed;
        ApplySearch();
    }

    void OnAppToggled(AppItem item)
    {
        if (AppsLoading.Visibility == Visibility.Visible && !apps.Contains(item)) return;
        var list = Settings.Apps;
        var exists = list.Any(e => string.Equals(e, item.Executable, StringComparison.OrdinalIgnoreCase));
        if (item.IsSelected && !exists) list.Add(item.Executable);
        else if (!item.IsSelected && exists)
        {
            if (Protection.Running && !App.Confirm("Убрать приложение из защиты?", item.Name + " продолжит работу без проверки VPN.", "Убрать"))
            {
                Dispatcher.BeginInvoke(() => item.IsSelected = true);
                return;
            }
            list.RemoveAll(e => string.Equals(e, item.Executable, StringComparison.OrdinalIgnoreCase));
        }
        else return;
        App.Log.Record($"target_selected apps=[{string.Join("; ", list.Select(Path.GetFileName))}]");
        lock (Settings) Settings.Save();
        Protection.Restart("apps_changed");
        Render();
    }

    void Search_TextChanged(object sender, TextChangedEventArgs e) => ApplySearch();

    void ApplySearch()
    {
        var query = SearchBox.Text.Trim();
        var view = System.Windows.Data.CollectionViewSource.GetDefaultView(apps);
        view.Filter = query.Length == 0 ? null : o => o is AppItem a && (a.Name.Contains(query, StringComparison.CurrentCultureIgnoreCase) || a.Executable.Contains(query, StringComparison.OrdinalIgnoreCase));
    }

    void OtherApp_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog { Filter = "Программы (*.exe)|*.exe", Title = "Выберите приложение" };
        if (dialog.ShowDialog(this) != true) return;
        var exe = Path.GetFullPath(dialog.FileName);
        if (string.Equals(exe, Environment.ProcessPath, StringComparison.OrdinalIgnoreCase)) return;
        var existing = apps.FirstOrDefault(a => string.Equals(a.Executable, exe, StringComparison.OrdinalIgnoreCase));
        if (existing != null) { existing.IsSelected = true; return; }
        var item = new AppItem { Name = InstalledApps.DisplayName(exe), Executable = exe };
        apps.Insert(0, item);
        item.IsSelected = true;
    }

    // MARK: settings page

    void RenderSettings()
    {
        var vpn = Settings.Vpn;
        NoVpnBox.IsChecked = Settings.NoVpn;
        ChooseVpnButton.IsEnabled = !Settings.NoVpn;
        if (Settings.NoVpn)
        {
            VpnIcon.Source = null;
            VpnName.Text = "VPN-приложение не используется";
            VpnDetail.Text = "Решает только проверка IP: подходит для SOCKS5/HTTP-прокси и VPN на роутере.";
        }
        else if (!string.IsNullOrEmpty(vpn))
        {
            VpnIcon.Source = Icons.For(vpn);
            var running = Protection.VpnRunning;
            VpnName.Text = "VPN: " + InstalledApps.DisplayName(vpn) + (running ? "  ✓ запущен" : "  ✗ не запущен");
            VpnDetail.Text = vpn;
        }
        if (!AllowBox.IsKeyboardFocusWithin) AllowBox.Text = Settings.AllowList;
        if (!ProxyBox.IsKeyboardFocusWithin) ProxyBox.Text = Settings.CheckProxy;
        var o = Protection.Running ? Protection.LastObservation : idleObservation;
        AllowIpButton.IsEnabled = o?.Ip != null;
        AllowIpButton.Content = o?.Ip != null ? "Разрешить " + o.Ip : "Разрешить IP";
        AllowCountryButton.IsEnabled = o?.Country != null;
        AllowCountryButton.Content = o?.Country != null ? $"Разрешить страну {AllowList.Flag(o.Country)} {o.Country}" : "Разрешить страну";
        ProtectOnLaunchBox.IsChecked = Settings.ProtectOnLaunch;
        try { AutostartBox.IsChecked = Autostart.Enabled; } catch { }
    }

    void ChooseVpn_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Filter = "Программы (*.exe)|*.exe", Title = "Выберите VPN-клиент",
            InitialDirectory = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles),
        };
        if (dialog.ShowDialog(this) != true) return;
        Settings.Vpn = Path.GetFullPath(dialog.FileName);
        if (Settings.Apps.Any(a => string.Equals(a, Settings.Vpn, StringComparison.OrdinalIgnoreCase)))
            Settings.Apps.RemoveAll(a => string.Equals(a, Settings.Vpn, StringComparison.OrdinalIgnoreCase));
        App.Log.Record("setting_changed vpn=[" + Settings.Vpn + "]");
        lock (Settings) Settings.Save();
        Protection.Restart("vpn_changed");
        Render();
    }

    void SaveAllow_Click(object sender, RoutedEventArgs e) => SaveAllow(AllowBox.Text);

    void NoVpn_Click(object sender, RoutedEventArgs e)
    {
        Settings.NoVpn = NoVpnBox.IsChecked == true;
        App.Log.Record("setting_changed no_vpn_app=" + Settings.NoVpn);
        lock (Settings) Settings.Save();
        Protection.Restart("vpn_mode_changed");
        Render();
    }

    void SaveAllow(string text)
    {
        var parsed = AllowList.Parse(text);
        if (parsed == null)
        {
            AllowHint.Text = "Не получилось разобрать список. Пример: 203.0.113.10, NL, DE.";
            AllowHint.Foreground = new SolidColorBrush(Red);
            return;
        }
        if (parsed.Text == Settings.AllowList) { AllowBox.Text = parsed.Text; AllowHint.Text = "Без изменений."; AllowHint.Foreground = (Brush)FindResource("Secondary"); return; }
        AllowHint.Text = "Сохранено.";
        AllowHint.Foreground = (Brush)FindResource("Secondary");
        Settings.AllowList = parsed.Text;
        AllowBox.Text = parsed.Text;
        App.Log.Record("allowlist_changed allow=[" + parsed.Text + "]");
        lock (Settings) Settings.Save();
        Protection.Restart("allowlist_changed");
        Render();
    }

    void SaveProxy_Click(object sender, RoutedEventArgs e)
    {
        var text = ProxyBox.Text.Trim();
        var parsed = ProxyRoute.Manual(text);
        if (text.Length > 0 && parsed == null)
        {
            ProxyHint.Text = "Не получилось разобрать адрес. Пример: socks5://127.0.0.1:10808 или http://127.0.0.1:10809.";
            ProxyHint.Foreground = new SolidColorBrush(Red);
            return;
        }
        var value = parsed?.ToString().TrimEnd('/') ?? "";
        ProxyHint.Foreground = (Brush)FindResource("Secondary");
        if (value == Settings.CheckProxy) { ProxyBox.Text = value; ProxyHint.Text = "Без изменений."; return; }
        Settings.CheckProxy = value;
        SystemProxy.Manual = value;
        ProxyBox.Text = value;
        ProxyHint.Text = value.Length == 0 ? "Сохранено: системный прокси определяется автоматически." : "Сохранено: проверки идут через " + value + ".";
        App.Log.Record("setting_changed check_proxy=[" + (value.Length == 0 ? "auto" : value) + "] effective=[" + SystemProxy.Current().Summary + "]");
        lock (Settings) Settings.Save();
        Protection.Restart("proxy_changed");
        RefreshIdle();
        Render();
    }

    void AllowIp_Click(object sender, RoutedEventArgs e)
    {
        var ip = (Protection.Running ? Protection.LastObservation : idleObservation)?.Ip;
        if (ip != null) SaveAllow((AllowList.Parse(Settings.AllowList) ?? AllowList.Parse("")!).Adding(ip).Text);
    }

    void AllowCountry_Click(object sender, RoutedEventArgs e)
    {
        var country = (Protection.Running ? Protection.LastObservation : idleObservation)?.Country;
        if (country != null) SaveAllow((AllowList.Parse(Settings.AllowList) ?? AllowList.Parse("")!).Adding(country).Text);
    }

    void ProtectOnLaunch_Click(object sender, RoutedEventArgs e)
    {
        Settings.ProtectOnLaunch = ProtectOnLaunchBox.IsChecked == true;
        App.Log.Record("setting_changed protect_on_launch=" + Settings.ProtectOnLaunch);
        lock (Settings) Settings.Save();
    }

    void Autostart_Click(object sender, RoutedEventArgs e)
    {
        try { Autostart.Enabled = AutostartBox.IsChecked == true; App.Log.Record("setting_changed autostart=" + Autostart.Enabled); }
        catch (Exception error) { App.Log.Record("autostart_failed " + error.Message); }
        RenderSettings();
    }

    void Recover_Click(object sender, RoutedEventArgs e)
    {
        var count = Protection.RecoverNow();
        App.Log.Record("manual_recover resumed=" + count);
        MessageBox.Show(this, count == 0 ? "Приложений на паузе не найдено." : $"Снято с паузы процессов: {count}.", "Kill Switch");
    }

    void OpenData_Click(object sender, RoutedEventArgs e)
    {
        Directory.CreateDirectory(AppPaths.Data);
        Process.Start(new ProcessStartInfo(AppPaths.Data) { UseShellExecute = true });
    }

    // MARK: log page

    void RenderStats()
    {
        List<PauseRecord> pauses;
        lock (Settings) pauses = Settings.Pauses.ToList();
        var today = pauses.Where(p => p.Started.Date == DateTime.Today).ToList();
        var week = pauses.Where(p => p.Started >= DateTime.Today.AddDays(-6)).ToList();
        string Sum(List<PauseRecord> list) => list.Count == 0 ? "нет пауз" : $"{list.Count} пауз, всего {TimeSpan.FromSeconds(list.Sum(p => p.Seconds)):hh\\:mm\\:ss}";
        StatsText.Text = $"Сегодня: {Sum(today)}. За 7 дней: {Sum(week)}. Журнал хранится в {App.Log.FilePath}.";
    }

    void CopyLog_Click(object sender, RoutedEventArgs e)
    {
        var summary = $"=== summary ===\n{App.Title} {Environment.OSVersion.VersionString}\nstate={Protection.State} apps=[{string.Join("; ", Settings.Apps)}]\nvpn=[{Settings.Vpn}] allow=[{Settings.AllowList}] proxy=[{SystemProxy.Current().Summary}]\n=== log ===\n";
        Clipboard.SetText(summary + string.Join("\n", App.Log.Lines));
    }

    void OpenLog_Click(object sender, RoutedEventArgs e)
    {
        if (File.Exists(App.Log.FilePath)) Process.Start(new ProcessStartInfo(App.Log.FilePath) { UseShellExecute = true });
    }
}
