using System.Collections.ObjectModel;
using System.ComponentModel;
using System.Diagnostics;
using System.Net.NetworkInformation;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using KillSwitch.Core;
using KillSwitch.Platform;
using KillSwitch.UI;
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
    public enum Page { Protection, Apps, Settings, Log, Stats }

    static App App => (App)Application.Current;
    static Settings Settings => App.Settings;
    static Protection Protection => App.Protection;

    readonly ObservableCollection<AppItem> apps = new();
    readonly ObservableCollection<string> logLines = new();
    Observation? idleObservation;
    readonly System.Windows.Threading.DispatcherTimer idleTimer = new() { Interval = TimeSpan.FromSeconds(60) };
    bool refreshing;
    bool leakRunning;
    (DnsProbe Probe, string? Country)? dnsState;
    (IPv6Probe Probe, bool? Verdict)? idleIPv6;
    readonly System.Windows.Threading.DispatcherTimer leakTimer = new() { Interval = TimeSpan.FromSeconds(60) };
    static readonly Color Mint = (Color)ColorConverter.ConvertFromString("#A1F5BF");
    static readonly Color Red = (Color)ColorConverter.ConvertFromString("#FF6E6E");
    static readonly Color Amber = (Color)ColorConverter.ConvertFromString("#FFB545");

    public MainWindow()
    {
        InitializeComponent();
        Title = App.Title;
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

        Loaded += (_, _) => MoveTabHighlight(NavProtection, animate: false);
        leakTimer.Tick += (_, _) => RefreshLeaks();
        leakTimer.Start();

        RenderSettings();
        Render();
        RefreshIdle();
        _ = LoadAppsAsync();
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        // The ×: ask (or, once chosen, hide to the notification area). Quitting goes through App.Quit.
        if (!App.IsQuitting)
        {
            e.Cancel = true;
            lock (Settings) Settings.Save();
            Dispatcher.BeginInvoke(App.WindowClosing);
        }
        base.OnClosing(e);
    }

    // MARK: navigation

    public void ShowPage(Page page)
    {
        (page switch { Page.Apps => NavApps, Page.Settings => NavSettings, Page.Log => NavLog, Page.Stats => NavStats, _ => NavProtection }).IsChecked = true;
    }

    void Nav_Checked(object sender, RoutedEventArgs e)
    {
        if (PageProtection == null) return;
        PageProtection.Visibility = sender == NavProtection ? Visibility.Visible : Visibility.Collapsed;
        PageApps.Visibility = sender == NavApps ? Visibility.Visible : Visibility.Collapsed;
        PageSettings.Visibility = sender == NavSettings ? Visibility.Visible : Visibility.Collapsed;
        PageLog.Visibility = sender == NavLog ? Visibility.Visible : Visibility.Collapsed;
        PageStats.Visibility = sender == NavStats ? Visibility.Visible : Visibility.Collapsed;
        if (sender == NavLog) { LogHint.Text = L.T("Журнал хранится в ") + App.Log.FilePath + "."; if (logLines.Count > 0) LogList.ScrollIntoView(logLines[^1]); }
        if (sender == NavStats) RenderStats();
        if (sender is RadioButton tab) MoveTabHighlight(tab, animate: true);
    }

    /// <summary>The capsule behind the selected tab slides to it, as on macOS.</summary>
    void MoveTabHighlight(RadioButton tab, bool animate)
    {
        if (!tab.IsLoaded || Tabs == null) return;
        var x = tab.TranslatePoint(new Point(0, 0), Tabs).X;
        var duration = TimeSpan.FromMilliseconds(animate ? 380 : 0);
        var ease = new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = 0.25 };
        TabHighlight.BeginAnimation(MarginProperty, new ThicknessAnimation(new Thickness(x, 0, 0, 0), duration) { EasingFunction = ease });
        TabHighlight.BeginAnimation(WidthProperty, new DoubleAnimation(tab.ActualWidth, duration) { EasingFunction = ease });
    }

    // MARK: protection page

    void Power_Click(object sender, RoutedEventArgs e) => App.ToggleProtection();

    void Power_MouseDown(object sender, System.Windows.Input.MouseButtonEventArgs e)
    {
        Power.Pressed = true;
        Power.InvalidateVisual();
        Power.CaptureMouse();
    }

    void Power_MouseUp(object sender, System.Windows.Input.MouseButtonEventArgs e)
    {
        var inside = Power.IsMouseOver;
        Power.Pressed = false;
        Power.ReleaseMouseCapture();
        Power.InvalidateVisual();
        if (inside) App.ToggleProtection();
    }

    void Render()
    {
        var (color, title, detail, turn) = Protection.State switch
        {
            ProtectionState.On => (Mint, L.T("Защита включена"), L.T("Контроль включён. VPN запущен, IP соответствует правилам."), 5.0),
            ProtectionState.Paused => (Amber, L.T("Приложения на паузе"), Explain(Protection.LastVerdict?.Reason), 2.5),
            ProtectionState.Checking => (Amber, L.T("Проверяем соединение"), L.T("Приложения на паузе до первой успешной проверки."), 2.5),
            _ => (Red, L.T("Защита выключена"), L.T("Нажмите на переключатель, чтобы включить защиту."), 8.0),
        };
        Power.Show(color, turn);
        StatusTitle.Text = title;
        StatusTitle.Foreground = Protection.State == ProtectionState.On ? new SolidColorBrush(Mint)
            : Protection.State == ProtectionState.Paused ? new SolidColorBrush(Amber) : Brushes.White;
        StatusDetail.Text = detail;
        VpnLine.Text = Settings.NoVpn ? L.T("VPN-приложение не используется: решает проверка IP")
            : string.IsNullOrEmpty(Settings.Vpn) ? L.T("VPN не выбран") : "VPN: " + InstalledApps.DisplayName(Settings.Vpn);
        PowerTextButton.Content = Protection.Running ? L.T("Выключить защиту") : L.T("Включить защиту");

        ProtectedIcons.Children.Clear();
        foreach (var exe in Settings.Apps)
        {
            var image = new Image { Source = Icons.For(exe), Width = 28, Height = 28, Margin = new Thickness(0, 0, 10, 0), Cursor = System.Windows.Input.Cursors.Hand, ToolTip = InstalledApps.DisplayName(exe) };
            image.MouseLeftButtonUp += (_, _) => ShowPage(Page.Apps);
            ProtectedIcons.Children.Add(image);
        }
        if (Settings.Apps.Count == 0)
        {
            var link = new Button { Content = L.T("Выбрать приложения…"), Padding = new Thickness(12, 5, 12, 5) };
            link.Click += (_, _) => ShowPage(Page.Apps);
            ProtectedIcons.Children.Add(link);
        }

        RenderIp(Protection.Running ? Protection.LastObservation : idleObservation);
        RenderServices();
        RenderLeaks();
        RefreshButton.IsEnabled = !Protection.Running && !refreshing;
        RenderSettings();
    }

    static string Explain(string? reason) => reason switch
    {
        "vpn_process_unavailable" => L.T("VPN-клиент не запущен. Приложения продолжат работу, когда он запустится и проверка пройдёт."),
        "network_unavailable" => L.T("Нет сети. Ждём восстановления соединения."),
        "ipv4_mismatch" or "country_mismatch" => L.T("IP или страна не соответствуют правилам. Ждём, пока VPN вернётся."),
        "service_ip_mismatch" => L.T("Сервис видит адрес вне правил: трафик идёт мимо VPN."),
        "ipv6_leak" => L.T("IPv6 идёт мимо VPN. Отключите IPv6 или включите его поддержку в VPN-клиенте."),
        "ipv6_unverified" => L.T("Проверяем IPv6…"),
        "invalid_allowlist" => L.T("Правила не заданы. Укажите разрешённые IP или страны в настройках."),
        "probe_pending" or "initializing" => L.T("Проверяем соединение…"),
        _ => L.T("Ждём успешной проверки соединения."),
    };

    void RenderIp(Observation? o)
    {
        if (o?.Ip == null)
        {
            IpText.Text = "—"; IpFlag.Source = null; IpCountry.Text = "";
            IpDetail.Text = refreshing ? L.T("Определяем…") : L.T("Не удалось определить");
            return;
        }
        IpText.Text = o.Ip;
        IpFlag.Source = o.Country != null ? Flags.For(o.Country) : null;
        IpCountry.Text = o.Country ?? "";
        var parts = new List<string>();
        if (o.StunIp != null) parts.Add($"STUN · {o.StunMillis} {L.T("мс")}");
        if (o.ProxyMode) parts.Add(L.T("HTTPS через системный прокси"));
        else if (o.Trace?.Ip != null && o.Trace.Ip != o.StunIp) parts.Add(L.T("HTTPS видит ") + o.Trace.Ip + (o.Trace.Country != null ? " " + o.Trace.Country : ""));
        IpDetail.Text = string.Join(" · ", parts);
    }

    /// <summary>One line in the style of the macOS cards: icon, name, value, coloured badge.</summary>
    Border Row(ImageSource? icon, string? glyph, string name, string value, string badge, Color color)
    {
        var dock = new DockPanel();
        var pill = new Border
        {
            CornerRadius = new CornerRadius(5), Padding = new Thickness(8, 1, 8, 2), VerticalAlignment = VerticalAlignment.Center,
            Background = new SolidColorBrush(Color.FromArgb(0x24, color.R, color.G, color.B)),
            Child = new TextBlock { Text = badge, Foreground = new SolidColorBrush(color), FontSize = 12 },
        };
        DockPanel.SetDock(pill, Dock.Right);
        dock.Children.Add(pill);
        FrameworkElement mark = icon != null
            ? new Image { Source = icon, Width = 18, Height = 18 }
            : new TextBlock { Text = glyph ?? "", FontFamily = (FontFamily)FindResource("IconFont"), FontSize = 15, Foreground = new SolidColorBrush(Mint) };
        mark.Margin = new Thickness(0, 0, 9, 0);
        mark.VerticalAlignment = VerticalAlignment.Center;
        DockPanel.SetDock(mark, Dock.Left);
        dock.Children.Add(mark);
        var label = new TextBlock { Text = name, Width = 96, FontWeight = FontWeights.SemiBold, TextTrimming = TextTrimming.CharacterEllipsis, VerticalAlignment = VerticalAlignment.Center, ToolTip = name };
        DockPanel.SetDock(label, Dock.Left);
        dock.Children.Add(label);
        if (value.Length == 2 && Flags.For(value) is { } flag)
        {
            var image = new Image { Source = flag, Height = 13, Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center };
            RenderOptions.SetBitmapScalingMode(image, BitmapScalingMode.HighQuality);
            DockPanel.SetDock(image, Dock.Left);
            dock.Children.Add(image);
        }
        dock.Children.Add(new TextBlock { Text = value, Foreground = (Brush)FindResource("Secondary"), VerticalAlignment = VerticalAlignment.Center, TextTrimming = TextTrimming.CharacterEllipsis });
        return new Border { Style = (Style)FindResource("RowBox"), Child = dock };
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
                (badge, color) = !Protection.Running ? (L.T("Общая проверка"), Amber) : ok ? (L.T("✓  Общая проверка"), Mint) : (L.T("?  Общая проверка"), Amber);
            }
            else
            {
                name = service.Name;
                var s = seen.FirstOrDefault(x => x.Name == service.Name);
                value = s?.Result.Ip ?? s?.Result.IPv6 ?? "—";
                (badge, color) = s == null ? (L.T("Ожидание"), Amber) : s.Verdict == true ? (L.T("✓  Разрешён"), Mint) : s.Verdict == false ? (L.T("✗  Чужой IP"), Red) : (L.T("?  Нет ответа"), Amber);
            }
            if (!shown.Add(name)) continue;
            ServiceRows.Children.Add(Row(Icons.For(exe), null, name, value, badge, color));
        }
        ServiceEmpty.Visibility = Visibility.Collapsed;
        if (shown.Count == 0)
            ServiceRows.Children.Add(new TextBlock { Text = L.T("Выберите приложения для защиты."), Foreground = (Brush)FindResource("Secondary"), Margin = new Thickness(2, 4, 0, 0) });
    }

    void RenderLeaks()
    {
        LeakRows.Children.Clear();
        // VPN
        if (Settings.NoVpn) LeakRows.Children.Add(Row(null, "\uE72E", "VPN", L.T("приложение"), L.T("—  Не используется"), Amber));
        else if (string.IsNullOrEmpty(Settings.Vpn)) LeakRows.Children.Add(Row(null, "\uE72E", "VPN", "—", L.T("?  Не выбран"), Amber));
        else
        {
            var running = Protection.VpnRunning;
            LeakRows.Children.Add(Row(Icons.For(Settings.Vpn), null, InstalledApps.DisplayName(Settings.Vpn), "VPN",
                                      running ? L.T("✓  Включён") : L.T("✗  Не запущен"), running ? Mint : Red));
        }
        // IPv6
        var v6 = Protection.Running ? Protection.IPv6 : idleIPv6;
        if (v6 is not { } state) LeakRows.Children.Add(Row(null, "\uE968", "IPv6", "—", L.T("…  Проверка"), Amber));
        else
        {
            var value = state.Probe.Reachable == false ? L.T("нет маршрута") : state.Probe.Country ?? state.Probe.Ip ?? "—";
            var (badge, color) = state.Probe.Reachable == false ? (L.T("✓  Закрыт"), Mint)
                : state.Verdict == true ? (L.T("✓  Через VPN"), Mint)
                // Rule of IPv4 addresses only: any working IPv6 pauses the apps.
                : state.Verdict == false && AllowList.Parse(Settings.AllowList) is not { Countries.Count: > 0 }
                  && !SystemProxy.Current().Enabled ? (L.T("✗  Открыт"), Red)
                : state.Verdict == false ? (L.T("✗  Мимо VPN"), Red) : (L.T("?  Неизвестно"), Amber);
            LeakRows.Children.Add(Row(null, "\uE968", "IPv6", value, badge, color));
        }
        // DNS
        var exit = (Protection.Running ? Protection.LastObservation : idleObservation)?.Country;
        if (SystemProxy.Current().Enabled) LeakRows.Children.Add(Row(null, "\uE774", "DNS", L.T("прокси"), L.T("✓  Через прокси"), Mint));
        else if (dnsState is not { } dns) LeakRows.Children.Add(Row(null, "\uE774", "DNS", "—", L.T("…  Проверка"), Amber));
        else if (dns.Probe.ViaTunnel) LeakRows.Children.Add(Row(null, "\uE774", "DNS", L.T("VPN-клиент"), L.T("✓  Через VPN"), Mint));
        else if (dns.Probe.Resolver == null) LeakRows.Children.Add(Row(null, "\uE774", "DNS", "—", L.T("?  Неизвестно"), Amber));
        else if (dns.Country != null && exit != null && dns.Country == exit) LeakRows.Children.Add(Row(null, "\uE774", "DNS", dns.Country, L.T("✓  Та же страна"), Mint));
        else if (dns.Country != null && exit != null) LeakRows.Children.Add(Row(null, "\uE774", "DNS", dns.Country, L.T("⚠  Другая страна"), Amber));
        else LeakRows.Children.Add(Row(null, "\uE774", "DNS", dns.Country ?? "—", L.T("?  Неизвестно"), Amber));
    }

    /// <summary>DNS always from here; IPv6 from here only while protection is off (then the protection checks it).</summary>
    async void RefreshLeaks()
    {
        if (leakRunning) return;
        leakRunning = true;
        var protecting = Protection.Running;
        var dnsTask = LeakChecks.DnsAsync(TimeSpan.FromSeconds(4), CancellationToken.None);
        var v6Task = protecting ? Task.FromResult<IPv6Probe?>(null) : LeakChecks.IPv6Async(TimeSpan.FromSeconds(4), CancellationToken.None)!;
        await Task.WhenAll(dnsTask, v6Task);
        var dns = dnsTask.Result;
        string? dnsCountry = dns.Resolver != null && !dns.ViaTunnel ? await Protection.Geo.CountryAsync(dns.Resolver, CancellationToken.None) : null;
        dnsState = (dns, dnsCountry);
        if (v6Task.Result is { } probe)
        {
            if (probe.Ip != null && probe.Country == null)
                probe = probe with { Country = await Protection.Geo.CountryAsync(probe.Ip, CancellationToken.None) };
            idleIPv6 = (probe, LeakChecks.IPv6Verdict(probe, AllowList.Parse(Settings.AllowList),
                                                      SystemProxy.Current().Enabled, idleObservation?.Country));
        }
        var line = $"leak_checks ipv6=[{(protecting ? Protection.IPv6?.Probe.Detail : idleIPv6?.Probe.Detail) ?? "-"}] dns=[{dns.Detail} country={dnsCountry ?? "?"}]";
        if (line != lastLeakLog) { lastLeakLog = line; App.Log.Record(line); }
        leakRunning = false;
        RenderLeaks();
    }
    string lastLeakLog = "";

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
        RefreshLeaks();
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
            if (Protection.Running && !App.Confirm(L.T("Убрать приложение из защиты?"), item.Name + L.T(" продолжит работу без проверки VPN."), L.T("Убрать")))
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
        var dialog = new OpenFileDialog { Filter = L.T("Программы (*.exe)|*.exe"), Title = L.T("Выберите приложение") };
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
            VpnName.Text = L.T("VPN-приложение не используется");
            VpnDetail.Text = L.T("Решает только проверка IP: подходит для SOCKS5/HTTP-прокси и VPN на роутере.");
        }
        else if (!string.IsNullOrEmpty(vpn))
        {
            VpnIcon.Source = Icons.For(vpn);
            var running = Protection.VpnRunning;
            VpnName.Text = "VPN: " + InstalledApps.DisplayName(vpn) + (running ? L.T("  ✓ запущен") : L.T("  ✗ не запущен"));
            VpnDetail.Text = vpn;
        }
        if (!AllowBox.IsKeyboardFocusWithin) AllowBox.Text = Settings.AllowList;
        if (LanguageBox.SelectedItem == null)
            LanguageBox.SelectedItem = LanguageBox.Items.Cast<ComboBoxItem>().FirstOrDefault(i => (string)i.Tag == Settings.Language) ?? LanguageBox.Items[0];
        var o = Protection.Running ? Protection.LastObservation : idleObservation;
        AllowIpButton.IsEnabled = o?.Ip != null;
        AllowIpButton.Content = o?.Ip != null ? L.T("Разрешить ") + o.Ip : L.T("Разрешить IP");
        AllowCountryButton.IsEnabled = o?.Country != null;
        AllowCountryButton.Content = o?.Country != null ? L.T("Разрешить страну ") + o.Country : L.T("Разрешить страну");
        ProtectOnLaunchBox.IsChecked = Settings.ProtectOnLaunch;
        try { AutostartBox.IsChecked = Autostart.Enabled; } catch { }
    }

    void ChooseVpn_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Filter = L.T("Программы (*.exe)|*.exe"), Title = L.T("Выберите VPN-клиент"),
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
            AllowHint.Text = L.T("Не получилось разобрать список. Пример: 203.0.113.10, NL, DE.");
            AllowHint.Foreground = new SolidColorBrush(Red);
            return;
        }
        if (parsed.Text == Settings.AllowList) { AllowBox.Text = parsed.Text; AllowHint.Text = L.T("Без изменений."); AllowHint.Foreground = (Brush)FindResource("Secondary"); return; }
        AllowHint.Text = L.T("Сохранено.");
        AllowHint.Foreground = (Brush)FindResource("Secondary");
        Settings.AllowList = parsed.Text;
        AllowBox.Text = parsed.Text;
        App.Log.Record("allowlist_changed allow=[" + parsed.Text + "]");
        lock (Settings) Settings.Save();
        Protection.Restart("allowlist_changed");
        Render();
    }

    void Language_Changed(object sender, SelectionChangedEventArgs e)
    {
        if (LanguageBox.SelectedItem is not ComboBoxItem item || !IsLoaded) return;
        var value = (string)item.Tag;
        if (value == Settings.Language) return;
        Settings.Language = value;
        App.Log.Record("setting_changed language=" + value);
        lock (Settings) Settings.Save();
        if (Dialog.Show(this, L.T("Перезапустить Kill Switch?"), L.T("Язык сменится после перезапуска."),
                        new[] { L.T("Позже"), L.T("Перезапустить") }, primary: 1).Button == 1)
            App.Restart();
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
        Dialog.Show(this, L.T("Восстановление"), count == 0 ? L.T("Приложений на паузе не найдено.") : L.T("Снято с паузы процессов:") + $" {count}.", new[] { "OK" });
    }

    void OpenData_Click(object sender, RoutedEventArgs e)
    {
        Directory.CreateDirectory(AppPaths.Data);
        Process.Start(new ProcessStartInfo(AppPaths.Data) { UseShellExecute = true });
    }

    // MARK: log page

    static string Reason(string reason) => reason switch
    {
        "vpn_process_unavailable" => L.T("VPN закрыт"),
        "network_unavailable" => L.T("Нет сети"),
        "ipv4_mismatch" or "country_mismatch" => L.T("Чужой IP или страна"),
        "service_ip_mismatch" => L.T("Сервис видит чужой IP"),
        "ipv6_leak" => L.T("Утечка IPv6"),
        "ipv6_unverified" => L.T("IPv6 не проверен"),
        "probe_pending" => L.T("Смена сети, перепроверка"),
        "initializing" => L.T("Включение защиты"),
        "allowed_ipv4" or "allowed_country" => L.T("Проверка не успела"),
        "stun_unavailable" or "probe_unavailable" or "stale_probe" => L.T("Проверка не ответила"),
        "country_unknown" => L.T("Страна неизвестна"),
        _ => reason,
    };

    static string Duration(double seconds) =>
        seconds < 1 ? $"{seconds * 1000:0} {L.T("мс")}" : seconds < 60 ? $"{seconds:0.#} {L.T("с")}" : TimeSpan.FromSeconds(seconds).ToString(seconds >= 3600 ? @"h\:mm\:ss" : @"m\:ss");

    void RenderStats()
    {
        List<PauseRecord> pauses;
        lock (Settings) pauses = Settings.Pauses.ToList();
        var today = pauses.Where(p => p.Started.Date == DateTime.Today).ToList();
        var week = pauses.Where(p => p.Started >= DateTime.Today.AddDays(-6)).ToList();
        string Summary(List<PauseRecord> list) => list.Count == 0 ? L.T("Пауз не было.")
            : $"{L.T("Пауз:")} {list.Count}\n{L.T("Всего:")} {Duration(list.Sum(p => p.Seconds))}\n{L.T("Самая долгая:")} {Duration(list.Max(p => p.Seconds))}\n{L.T("В среднем:")} {Duration(list.Average(p => p.Seconds))}";
        StatsToday.Text = Summary(today);
        StatsWeek.Text = Summary(week);

        StatsCauses.Children.Clear();
        foreach (var group in week.GroupBy(p => Reason(p.Reason)).OrderByDescending(g => g.Count()))
            StatsCauses.Children.Add(Row(null, "\uE7BA", group.Key, $"{group.Count()} × · {Duration(group.Sum(p => p.Seconds))}", $"{100.0 * group.Count() / week.Count:0}%", Amber));
        if (week.Count == 0) StatsCauses.Children.Add(new TextBlock { Text = L.T("Пауз за неделю не было."), Foreground = (Brush)FindResource("Secondary") });

        StatsRecent.Children.Clear();
        foreach (var p in pauses.AsEnumerable().Reverse().Take(30))
            StatsRecent.Children.Add(Row(null, "\uE823", p.Started.ToString("dd.MM HH:mm:ss"), Reason(p.Reason), Duration(p.Seconds), p.Seconds > 10 ? Red : p.Seconds > 2 ? Amber : Mint));
        if (pauses.Count == 0) StatsRecent.Children.Add(new TextBlock { Text = L.T("Пока пусто."), Foreground = (Brush)FindResource("Secondary") });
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
