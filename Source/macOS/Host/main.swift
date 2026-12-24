import AppKit
import Network
import NetworkExtension
import ServiceManagement
import SystemExtensions
import UniformTypeIdentifiers

@MainActor
final class Controller: NSObject, NSTextFieldDelegate, NSApplicationDelegate, @preconcurrency OSSystemExtensionRequestDelegate {
    let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 844, height: 545),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
    let selection = NSTextField(wrappingLabelWithString: L("Приложение не выбрано"))
    let status = NSTextField(wrappingLabelWithString: "")
    private let reportWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 660, height: 460),
        styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
    private let reportScroll = NSTextView.scrollableTextView()
    private lazy var tray = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let trayStatus = NSMenuItem()
    private let traySelection = NSMenuItem()
    private let trayAddress = NSMenuItem()
    private let trayChoose = NSMenuItem(title: L("Выбрать приложения…"), action: #selector(showAppsPage), keyEquivalent: "")
    private lazy var onIcon = makeIndicator(position: .on)
    private lazy var offIcon = makeIndicator(position: .off)
    private lazy var checkingIcon = makeIndicator(position: .checking)

    private let local = LocalMonitor()
    private let localStatus = NSTextField(wrappingLabelWithString: "")
    private let trayToggle = NSMenuItem()
    private var recoveryButton: NSButton!
    private var toggle: RockerButton!
    private let sidebar = ActivitySidebar(frame: .zero)
    private let website = WebsiteAddress()
    private let websiteLabel = NSTextField(labelWithString: L("Проверяем IPv4…"))
    private var blockerCode = ""
    private var startBlocker = ""
    private let actionLabel = NSTextField(labelWithString: "")
    private let vpnCaption = NSTextField(labelWithString: "")
    private let serviceRows = NSStackView()
    /// Leak checks card: VPN process, IPv6, DNS.
    private let leakRows = NSStackView()
    private var ipv6State: (probe: IPv6Probe, verdict: Bool?)?
    private var dnsState: (probe: DNSProbe, country: String?)?
    private var leakRunning = false
    private var lastLeakLog = ""
    private var renderedChips: [String] = []
    private var vpnRunningCache: (at: Date, running: Bool)?
    private let vpnIcon = NSImageView()
    private var loginButton: NSButton!
    private var quitConfirmed = false
    private var restartPending = false
    private let flagLabel = NSTextField(labelWithString: "")
    private let countryLabel = NSTextField(labelWithString: "")
    private let actionButton = NSButton()
    private var serviceHeight: NSLayoutConstraint?
    private var renderedRows: [String] = []
    private let recoveryText = NSTextField(wrappingLabelWithString: "")
    private var keys: Any?
    private var lastMeasurement = ""
    private let pathLog = NWPathMonitor()
    private var lastPath = ""
    private var lastAllowlist = ""
    /// Protected applications. They share one rule and are paused and resumed together.
    private var selectedURLs: [URL] = []
    private var selectedURL: URL? { selectedURLs.first }
    private let appsListStack = NSStackView()
    private let appSearch = NSSearchField()
    private let appsHint = NSTextField(wrappingLabelWithString: "")
    private var appSwitches: [NSSwitch] = []
    private let vpnLabel = NSTextField(labelWithString: L("VPN не выбран"))
    private var vpnURL: URL?
    private let ipField = NSTextField(string: "")
    private let ruleHint = NSTextField(wrappingLabelWithString: "")
    private var vpnButton: NSButton!
    private let useCurrent = NSButton()
    private let useCountry = NSButton()
    private var stunText = L("Проверяем…")
    private var stunTime = ""
    private var stunCountry: String?
    private var traceResult: TraceResult?
    private var traceRunning = false
    private var serviceResults: [(name: String, host: String, result: TraceResult)] = []
    private var lastServiceLog: [String: String] = [:]
    /// While protection runs, the main screen shows its live checks instead of the once-a-minute measurement.
    private var liveStunIP: String?
    private var liveTime = ""
    private var wasProtecting = false
    private var currentStunIP: String? { local.worker != nil ? (liveStunIP ?? website.currentIP) : website.currentIP }
    private var lastTraceLog = ""
    private var socksButton: NSButton!
    private var launchButton: NSButton!
    private var noVPNButton: NSButton!
    /// Work without a VPN app (SOCKS/HTTP proxy, router VPN): only the IP checks decide.
    private var noVPN: Bool { noVPNButton?.state == .on }
    private var autoRestarts: [Date] = []
    private let languagePopup = NSPopUpButton(frame: .zero, pullsDown: false)
    var compare: NSButton!
    var choose: NSButton!
    var enable: NSButton!
    var remove: NSButton!
    let manager = NEFilterManager.shared()
    var scope: AppScope?
    var selectedName = ""
    var configurationName: String?
    var busy = false
    var loaded = false
    var request: OSSystemExtensionRequest?
    var removing = false
    var extensionID: String { Bundle.main.bundleIdentifier! + ".filter" }
    var provisioned: Bool {
        FileManager.default.fileExists(atPath: Bundle.main.bundleURL.appendingPathComponent("Contents/embedded.provisionprofile").path)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        // Set the Dock icon directly: a copied ad hoc app can have a stale LaunchServices icon cache.
        if let icon = Bundle.main.image(forResource: "Switch") { NSApp.applicationIconImage = icon }
        window.title = Self.appTitle
        window.contentMinSize = NSSize(width: 620, height: 545)
        window.setFrameAutosaveName("KillSwitchMainWindow")
        for panel in [window, reportWindow] {
            panel.appearance = NSAppearance(named: .darkAqua)
            panel.backgroundColor = SwitchFace.background
            panel.titlebarAppearsTransparent = true
            panel.isReleasedWhenClosed = false
        }
        reportWindow.title = L("Сетевые интерфейсы и маршруты")
        reportWindow.contentView = reportScroll
        if let text = reportScroll.documentView as? NSTextView {
            text.isEditable = false
            text.isSelectable = true
            text.textContainerInset = NSSize(width: 12, height: 12)
            text.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        }
        reportWindow.center()
        let detail = NSTextField(wrappingLabelWithString: L("Kill Switch приостанавливает процессы выбранного приложения при потере VPN. Сетевые пакеты могут пройти до паузы."))
        detail.textColor = .secondaryLabelColor
        let defaults = UserDefaults.standard
        ipField.stringValue = defaults.string(forKey: "AllowedExitIPv4List")
            ?? defaults.string(forKey: "AllowedExitIPv4") ?? ""
        ipField.placeholderString = "203.0.113.10, NL, DE"
        ipField.setAccessibilityLabel(L("Разрешённые IPv4 и коды стран через запятую"))
        ipField.toolTip = L("IPv4-адреса и/или двухбуквенные коды стран через запятую, например: 203.0.113.10, NL, DE")
        ipField.delegate = self
        ipField.widthAnchor.constraint(equalToConstant: 260).isActive = true
        useCurrent.target = self
        useCurrent.action = #selector(allowMeasuredIP)
        useCurrent.bezelStyle = .rounded
        useCountry.target = self
        useCountry.action = #selector(allowMeasuredCountry)
        useCountry.bezelStyle = .rounded
        let allowRow = NSStackView(views: [useCurrent, useCountry])
        vpnButton = NSButton(title: L("Выбрать VPN…"), target: self, action: #selector(selectVPN))
        noVPNButton = NSButton(checkboxWithTitle: L("Без VPN-приложения: проверять только IP (SOCKS5/HTTP-прокси, VPN на роутере)"),
                               target: self, action: #selector(saveNoVPN))
        noVPNButton.state = defaults.bool(forKey: "NoVPNApp") ? .on : .off
        if let path = defaults.string(forKey: "VPNApplicationPath") {
            vpnURL = URL(fileURLWithPath: path)
        } else {
            vpnURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.happ.www")
        }
        socksButton = NSButton(checkboxWithTitle: L("Дополнительно сверять HTTPS-IP через SOCKS5 (127.0.0.1:10808)"),
                               target: self, action: #selector(saveRouteMode))
        // SOCKS5 check removed from the UI: with a TUN VPN apps do not use the SOCKS port,
        // so it checked a path the protected app never takes. Old saved "on" is ignored.
        defaults.removeObject(forKey: "CheckHappSOCKS")
        socksButton.state = .off
        launchButton = NSButton(checkboxWithTitle: L("Включать защиту при запуске Kill Switch"),
                                target: self, action: #selector(saveLaunchMode))
        launchButton.isHidden = provisioned
        launchButton.state = defaults.bool(forKey: "ArmOnLaunch") ? .on : .off
        loginButton = NSButton(checkboxWithTitle: L("Запускать Kill Switch при входе в macOS"),
                               target: self, action: #selector(toggleLoginItem))
        loginButton.state = SMAppService.mainApp.status == .enabled ? .on : .off
        let launchRow = NSStackView(views: [launchButton, loginButton])
        launchRow.spacing = 18
        languagePopup.addItems(withTitles: [L("Как в системе"), "Русский", "English"])
        let savedLanguage = defaults.string(forKey: Lang.key) ?? "auto"
        languagePopup.selectItem(at: savedLanguage == "ru" ? 1 : savedLanguage == "en" ? 2 : 0)
        languagePopup.target = self
        languagePopup.action = #selector(selectLanguage)
        let languageRow = NSStackView(views: [NSTextField(labelWithString: L("Язык интерфейса:")), languagePopup])
        languageRow.spacing = 8
        vpnIcon.widthAnchor.constraint(equalToConstant: 20).isActive = true
        vpnIcon.heightAnchor.constraint(equalToConstant: 20).isActive = true
        vpnLabel.font = .systemFont(ofSize: 13, weight: .semibold)
        let vpnRow = NSStackView(views: [vpnIcon, vpnLabel])
        vpnRow.spacing = 8
        vpnRow.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 12)
        GlassPanel.styleRow(vpnRow)
        vpnRow.heightAnchor.constraint(equalToConstant: 30).isActive = true
        toggle = RockerButton(title: "", target: self, action: #selector(toggleLocal))
        toggle.wantsLayer = true
        toggle.isBordered = false
        toggle.imagePosition = .imageOnly
        toggle.imageScaling = .scaleProportionallyUpOrDown
        toggle.focusRingType = .exterior
        local.record = { [weak self] event in self?.sidebar.record(event) }
        local.changed = { [weak self] in self?.refresh() }
        local.onRecoveredAfterFailure = { [weak self] in self?.restartAfterFailure() }
        local.onObserved = { [weak self] stun, country, trace in self?.liveObserved(stun: stun, country: country, trace: trace) }
        local.onService = { [weak self] name, host, result in self?.liveService(name: name, host: host, result: result) }
        local.onIPv6 = { [weak self] probe, verdict in self?.liveIPv6(probe, verdict) }
        choose = NSButton(title: L("Выбрать приложения…"), target: self, action: #selector(showAppsPage))
        enable = NSButton(title: L("Включить системный фильтр"), target: self, action: #selector(activate))
        remove = NSButton(title: L("Удалить фильтр"), target: self, action: #selector(uninstall))
        let row = NSStackView(views: [enable, remove])
        compare = NSButton(title: L("Проверить IP и интерфейсы…"), target: self, action: #selector(compareRoutes))
        let recover = NSButton(title: L("Восстановить процессы"), target: self, action: #selector(recoverLocal))
        recoveryButton = recover
        let vpnControls = NSStackView(views: [vpnButton, noVPNButton])
        vpnControls.spacing = 14
        // Settings are grouped into the same glass cards as the statistics page.
        let appsCard = GlassPanel.card(L("Приложения"), [selection, choose], alignment: .leading, spacing: 10)
        let vpnCard = GlassPanel.card("VPN", [vpnRow, vpnControls], alignment: .leading, spacing: 10)
        let ruleCard = GlassPanel.card(L("Разрешённые IPv4 и страны (например: 203.0.113.10, NL)"),
                                       [ipField, allowRow, ruleHint], alignment: .leading, spacing: 10)
        let startCard = GlassPanel.card(L("Запуск и язык"), [launchRow, languageRow], alignment: .leading, spacing: 10)
        var tools: [NSView] = []
        if provisioned { tools += [row, status] }
        tools += [NSStackView(views: [compare, recover]), recoveryText]
        let toolsCard = GlassPanel.card(L("Диагностика"), tools, alignment: .leading, spacing: 10)
        appsCard.fitToWidth(selection)
        ruleCard.fitToWidth(ruleHint)
        toolsCard.fitToWidth(recoveryText)
        if provisioned { toolsCard.fitToWidth(status) }
        let stack = NSStackView(views: [detail, appsCard, vpnCard, ruleCard, startCard, toolsCard])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = SettingsDocument()
        view.translatesAutoresizingMaskIntoConstraints = false
        let clip = sidebar.settingsScroll.contentView
        sidebar.settingsScroll.documentView = view
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            view.widthAnchor.constraint(equalTo: clip.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12)])
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        ruleHint.textColor = .secondaryLabelColor
        buildDashboard()
        buildAppsPage()
        installShortcuts()
        installStatusMenu()
        window.isReleasedWhenClosed = false
        window.center()
        sidebar.summary = { [weak self] in self?.summary() ?? "" }
        sidebar.statsPage = { StatsPage.build() }
        if UserDefaults.standard.bool(forKey: "SessionOpen") {
            sidebar.record("previous_session_ended_unexpectedly (no app_exiting: crash, force quit or power loss)")
        }
        UserDefaults.standard.set(true, forKey: "SessionOpen")
        sidebar.record("app_started " + Self.environment() + " log_file=[" + ActivitySidebar.logURL.path + "]")
        lastAllowlist = ipField.stringValue
        sidebar.record("settings allowed=[\(ipField.stringValue)] vpn=[\(vpnURL?.path ?? "none")] arm_on_launch=\(launchButton.state == .on)")
        installSystemLogging()
        for warning in Self.launchWarnings() { sidebar.record(warning) }
        website.updated = { [weak self] value, event in
            guard let self else { return }
            // While protection runs, the screen follows its live checks; this minute timer only logs.
            if self.local.worker == nil {
                self.stunTime = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
                self.stunText = value
                self.stunCountry = self.website.currentIP.flatMap { GeoCountry.shared.cached($0) }
                self.updateAddressLabel()
            }
            guard event != "request_started" else { return }
            self.refreshTrace()
            self.refreshLeakChecks()
            if self.local.worker == nil, let ip = self.website.currentIP, self.stunCountry == nil {
                Task { @MainActor [weak self] in
                    let country = await GeoCountry.shared.country(for: ip)
                    guard let self, self.currentStunIP == ip else { return }
                    self.stunCountry = country
                    self.updateAddressLabel()
                    self.refresh()
                    if let country { self.sidebar.record("geo ip=\(ip) country=\(country)") }
                }
            }
            // Log only changes: a repeated identical measurement every minute would push real events out of the log.
            let key = event.components(separatedBy: " elapsed_ms=")[0]
            guard key != self.lastMeasurement else { return }
            self.lastMeasurement = key
            self.sidebar.record("stun_measurement source=\(STUN.endpoint) " + event)
        }
        website.start()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        if let paths = UserDefaults.standard.stringArray(forKey: "SelectedApplicationPaths"), !paths.isEmpty {
            for path in paths { select(URL(fileURLWithPath: path)) }
        } else if let path = UserDefaults.standard.string(forKey: "SelectedApplicationPath") {
            select(URL(fileURLWithPath: path))
        } else if let claude = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") {
            select(claude)
        }
        refresh()
        if !provisioned && launchButton.state == .on {
            if startBlocker.isEmpty { toggleLocal() }
            else { sidebar.record("auto_arm_skipped reason=" + blockerCode) }
        }
        if local.worker == nil { local.recover() }
        if provisioned {
            reload()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    // Right-click on the Dock icon: works even when the menu bar icon is hidden (notch, full menu bar).
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let toggleItem = menu.addItem(withTitle: local.worker == nil ? L("Включить защиту") : L("Выключить защиту"),
                                      action: #selector(toggleLocal), keyEquivalent: "")
        toggleItem.target = self
        toggleItem.isEnabled = !local.stopping
        menu.addItem(withTitle: L("Открыть ") + Self.appTitle, action: #selector(showDashboard), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("Настройки…"), action: #selector(showSettings), keyEquivalent: "").target = self
        menu.addItem(withTitle: L("Показать значок в строке меню"), action: #selector(restoreMenuIcon), keyEquivalent: "").target = self
        return menu
    }

    private static var architecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }

    static func environment() -> String {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = (info["CFBundleShortVersionString"] as? String ?? "?") + "(" + (info["CFBundleVersion"] as? String ?? "?") + ")"
        return "version=\(version) macos=[\(ProcessInfo.processInfo.operatingSystemVersionString)] arch=\(architecture) path=[\(Bundle.main.bundlePath)]"
    }

    /// Conditions that commonly break a copied app on another Mac.
    static func launchWarnings() -> [String] {
        var result: [String] = []
        let path = Bundle.main.bundlePath
        if path.contains("/AppTranslocation/") {
            result.append("warning=app_translocated")
        }
        if getxattr(path, "com.apple.quarantine", nil, 0, 0, 0) >= 0 {
            result.append("warning=quarantine_attribute_present")
        }
        let helper = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/KillSwitchGuard").path
        if !FileManager.default.isExecutableFile(atPath: helper) {
            result.append("warning=guard_helper_missing path=[\(helper)]")
        }
        return result
    }

    private func trayDiagnostics() -> String {
        guard let button = tray.button else { return "menu_bar_button=missing" }
        guard let window = button.window else { return "menu_bar_button=present window=none visible=\(tray.isVisible)" }
        let onScreen = NSScreen.screens.contains { $0.frame.intersects(window.frame) }
        let shown = window.occlusionState.contains(.visible)
        return "menu_bar_button=present visible=\(tray.isVisible) on_screen=\(onScreen) occlusion_visible=\(shown) x=\(Int(window.frame.minX)) image=\(button.image != nil)"
    }

    private func checkTray() {
        let details = trayDiagnostics()
        let shown = details.contains("on_screen=true") && details.contains("occlusion_visible=true")
        sidebar.record("menu_bar_check result=" + (shown ? "visible" : "hidden") + " " + details)
    }

    private func summary() -> String {
        let defaults = UserDefaults.standard
        var lines = ["app: " + Self.environment()]
        lines.append("targets: " + (selectedURLs.isEmpty ? "none" : selectedURLs.map { $0.path }.joined(separator: ", ")))
        let vpnRunning = vpnURL.flatMap { VPNProcess(app: $0) }.map { (process: VPNProcess) -> Bool in
            var probe = process
            return probe.current() != nil
        }
        lines.append("vpn: " + (vpnURL?.path ?? "none") + " process=" + (vpnRunning == true ? "running" : vpnRunning == false ? "not_running" : "unknown"))
        lines.append("allowed: [" + ipField.stringValue + "]")
        lines.append("stun: " + (currentStunIP.map { $0 + " country=" + (stunCountry ?? "?") } ?? "unavailable"))
        lines.append("https_trace: " + (traceResult?.detail ?? "not measured"))
        lines.append("system_proxy: " + SystemProxy.current().summary)
        lines.append("ipv6: " + (ipv6State.map { $0.probe.detail + " verdict=" + ($0.verdict.map { $0 ? "ok" : "leak" } ?? "unknown") } ?? "not measured"))
        lines.append("dns: " + (dnsState.map { $0.probe.detail + " country=" + ($0.country ?? "?") } ?? "not measured"))
        for seen in serviceResults {
            lines.append("service_check: " + seen.name + " " + seen.host + " [" + seen.result.detail + "]")
        }
        lines.append("arm_on_launch=" + (defaults.bool(forKey: "ArmOnLaunch") ? "on" : "off"))
        lines.append("protection: " + local.stateSummary)
        if !local.lastDecision.isEmpty { lines.append("last_decision: " + local.lastDecision) }
        if !blockerCode.isEmpty { lines.append("arm_blocker: " + blockerCode) }
        lines.append("menu_bar: " + trayDiagnostics())
        lines.append("log_file: " + ActivitySidebar.logURL.path)
        lines.append(contentsOf: Self.launchWarnings())
        return lines.joined(separator: "\n")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showWindow()
        return true
    }

    @objc private func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    func applicationWillTerminate(_ notification: Notification) {
        sidebar.record("app_exiting")
        local.stop()
        UserDefaults.standard.set(false, forKey: "SessionOpen")
    }

    /// Sleep/wake and network path changes, logged whether or not protection is on.
    private func installSystemLogging() {
        let center = NSWorkspace.shared.notificationCenter
        _ = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sidebar.record("system_will_sleep") }
        }
        _ = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sidebar.record("system_did_wake") }
        }
        pathLog.pathUpdateHandler = { [weak self] path in
            let text = Controller.describe(path)
            Task { @MainActor in self?.logPath(text) }
        }
        pathLog.start(queue: .main)
    }

    private func logPath(_ text: String) {
        guard text != lastPath else { return }
        lastPath = text
        sidebar.record("network_path " + text)
    }

    nonisolated static func describe(_ path: Network.NWPath) -> String {
        let status: String
        switch path.status {
        case .satisfied: status = "satisfied"
        case .unsatisfied: status = "unsatisfied"
        case .requiresConnection: status = "requires_connection"
        @unknown default: status = "unknown"
        }
        let interfaces = path.availableInterfaces.map { $0.name }.joined(separator: ",")
        return "status=\(status) interfaces=[\(interfaces)] ipv4=\(path.supportsIPv4) ipv6=\(path.supportsIPv6) dns=\(path.supportsDNS) expensive=\(path.isExpensive) constrained=\(path.isConstrained)"
    }

    @objc private func recoverLocal() { local.recover(userRequested: true) }

    @objc private func showSettings() {
        showWindow()
        sidebar.showSettings()
    }

    @objc private func restoreMenuIcon() {
        tray.isVisible = true
        refresh()
        // The status item window is placed asynchronously; check where it ended up a moment later.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            self?.checkTray()
        }
    }

    private func installShortcuts() {
        let bar = NSMenu()
        let appMenu = NSMenu()
        let root = bar.addItem(withTitle: "Kill Switch", action: nil, keyEquivalent: "")
        root.submenu = appMenu
        appMenu.addItem(withTitle: L("Настройки…"), action: #selector(showSettings), keyEquivalent: ",").target = self
        appMenu.addItem(withTitle: L("Выйти из Kill Switch"), action: #selector(quitApp), keyEquivalent: "q").target = self
        let edit = NSMenu(title: L("Правка"))
        let editItem = bar.addItem(withTitle: L("Правка"), action: nil, keyEquivalent: "")
        editItem.submenu = edit
        for (name, action, key) in [(L("Вырезать"), "cut:", "x"), (L("Скопировать"), "copy:", "c"),
                                    (L("Вставить"), "paste:", "v"), (L("Выбрать всё"), "selectAll:", "a")] {
            edit.addItem(withTitle: name, action: Selector(action), keyEquivalent: key)
        }
        NSApp.mainMenu = bar
        // Keep the keyboard shortcuts available with a non-Latin keyboard layout.
        keys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let mods = event.modifierFlags.intersection([.command, .option, .shift, .control])
            guard mods == .command, let self else { return event }
            if event.charactersIgnoringModifiers?.lowercased() == "q" || event.keyCode == 12 {
                self.quitApp()
                return nil
            }
            if event.charactersIgnoringModifiers == "," { self.showSettings(); return nil }
            return event
        }
    }

    private func buildDashboard() {
        window.contentView = sidebar
        let content = sidebar.dashboard
        let refreshIP = NSButton(title: L("Обновить IP"), target: self, action: #selector(refreshWebsite))
        let addressInfo = NSStackView(views: [websiteLabel, countryLabel])
        addressInfo.orientation = .vertical
        addressInfo.alignment = .leading
        addressInfo.spacing = 1
        countryLabel.font = .systemFont(ofSize: 12)
        countryLabel.textColor = .secondaryLabelColor
        flagLabel.font = .systemFont(ofSize: 32)
        let addressRow = NSStackView(views: [flagLabel, addressInfo, NSView(), refreshIP])
        addressRow.edgeInsets = NSEdgeInsets(top: 0, left: 10, bottom: 0, right: 8)
        refreshIP.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: nil)
        refreshIP.imagePosition = .imageLeading
        if #available(macOS 26.0, *) {
            refreshIP.bezelStyle = .glass
        }
        addressRow.heightAnchor.constraint(equalToConstant: 45).isActive = true
        websiteLabel.font = .monospacedDigitSystemFont(ofSize: 18, weight: .semibold)
        websiteLabel.lineBreakMode = .byTruncatingTail
        refreshIP.setContentCompressionResistancePriority(.required, for: .horizontal)
        func card(_ title: String, _ body: NSView) -> NSView {
            let panel = GlassPanel()
            let label = NSTextField(labelWithString: title)
            label.heightAnchor.constraint(equalToConstant: 18).isActive = true
            label.font = .systemFont(ofSize: 13, weight: .semibold)
            if body !== serviceRows && body !== leakRows {
                body.wantsLayer = true
                body.layer?.cornerRadius = 9
                body.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.025).cgColor
                body.layer?.borderWidth = 0.6
                body.layer?.borderColor = NSColor.white.withAlphaComponent(0.13).cgColor
            }
            for view in [label, body] {
                panel.addSubview(view)
                view.translatesAutoresizingMaskIntoConstraints = false
            }
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 16),
                label.topAnchor.constraint(equalTo: panel.topAnchor, constant: 10),
                body.leadingAnchor.constraint(equalTo: label.leadingAnchor),
                body.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -16),
                body.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
                body.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -12)])
            return panel
        }
        serviceRows.orientation = .vertical
        serviceRows.alignment = .width
        serviceRows.spacing = 6
        let external = card(L("Внешний IPv4"), addressRow)
        let services = card(L("Какой IP видят приложения"), serviceRows)
        leakRows.orientation = .vertical
        leakRows.alignment = .width
        leakRows.spacing = 6
        leakRows.setHuggingPriority(.defaultLow, for: .vertical)
        let leaks = card(L("Проверки утечек"), leakRows)
        actionLabel.font = .systemFont(ofSize: 23, weight: .semibold)
        vpnCaption.textColor = .secondaryLabelColor
        localStatus.textColor = .secondaryLabelColor
        localStatus.maximumNumberOfLines = 3
        actionButton.target = self
        actionButton.action = #selector(toggleLocal)
        actionButton.bezelStyle = .rounded
        if #available(macOS 26.0, *) { actionButton.bezelStyle = .glass }
        for button in [actionButton, refreshIP] {
            button.contentTintColor = .white
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
            button.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.10).cgColor
            button.layer?.borderWidth = 0.7
            button.layer?.borderColor = NSColor.white.withAlphaComponent(0.32).cgColor
        }
        let summary = NSStackView(views: [actionLabel, vpnCaption, localStatus, actionButton])
        summary.orientation = .vertical
        summary.alignment = .leading
        summary.spacing = 7
        for view in [summary, toggle!, external, services, leaks] {
            content.addSubview(view)
            view.translatesAutoresizingMaskIntoConstraints = false
        }
        let hero = NSLayoutGuide()
        content.addLayoutGuide(hero)
        NSLayoutConstraint.activate([
            hero.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            hero.bottomAnchor.constraint(equalTo: external.topAnchor),
            summary.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            summary.centerYAnchor.constraint(equalTo: hero.centerYAnchor, constant: -16),
            summary.trailingAnchor.constraint(equalTo: toggle.leadingAnchor, constant: -16),
            localStatus.widthAnchor.constraint(equalTo: summary.widthAnchor),
            toggle.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -58),
            toggle.centerYAnchor.constraint(equalTo: summary.centerYAnchor),
            toggle.widthAnchor.constraint(equalTo: content.widthAnchor, multiplier: 0.35),
            toggle.heightAnchor.constraint(equalTo: hero.heightAnchor, multiplier: 0.84),
            external.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            external.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            external.bottomAnchor.constraint(equalTo: services.topAnchor, constant: -10),
            services.leadingAnchor.constraint(equalTo: external.leadingAnchor),
            services.trailingAnchor.constraint(equalTo: content.centerXAnchor, constant: -5),
            services.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -16),
            leaks.leadingAnchor.constraint(equalTo: content.centerXAnchor, constant: 5),
            leaks.trailingAnchor.constraint(equalTo: external.trailingAnchor),
            leaks.topAnchor.constraint(equalTo: services.topAnchor),
            leaks.bottomAnchor.constraint(equalTo: services.bottomAnchor)])
    }

    // MARK: Leak checks (IPv6, DNS)

    /// Runs with each display refresh (once a minute, on network change, «Обновить IP»).
    /// While protection runs, IPv6 comes from its own checks (`liveIPv6`); DNS is checked here.
    private func refreshLeakChecks() {
        guard !leakRunning else { return }
        leakRunning = true
        let protecting = local.worker != nil
        Task { @MainActor [weak self] in
            async let dnsProbe = IPDiagnostics.dnsResolver()
            var ipv6: IPv6Probe?
            if !protecting { ipv6 = await IPDiagnostics.ipv6Trace(timeout: 5, direct: !SystemProxy.current().enabled) }
            let dns = await dnsProbe
            var dnsCountry: String?
            if let resolver = dns.resolver, !dns.viaTunnel { dnsCountry = await GeoCountry.shared.country(for: resolver) }
            var ipv6Country = ipv6?.country
            if let ip = ipv6?.ip, ipv6Country == nil { ipv6Country = await GeoCountry.shared.country(for: ip) }
            guard let self else { return }
            self.leakRunning = false
            self.dnsState = (dns, dnsCountry)
            if let ipv6, self.local.worker == nil {
                let probe = IPv6Probe(reachable: ipv6.reachable, ip: ipv6.ip, country: ipv6Country, detail: ipv6.detail)
                self.ipv6State = (probe, self.ipv6Verdict(probe))
            }
            self.displayLeakChips()
            let line = "leak_checks ipv6=[\(self.ipv6State?.probe.detail ?? "-")] dns=[\(dns.detail) country=\(dnsCountry ?? "?")]"
            if line != self.lastLeakLog {
                self.lastLeakLog = line
                self.sidebar.record(line)
            }
        }
    }

    /// Same rule as the protection (`IPDiagnostics.ipv6Verdict`).
    private func ipv6Verdict(_ probe: IPv6Probe) -> Bool? {
        IPDiagnostics.ipv6Verdict(probe, rules: AllowList.parse(ipField.stringValue),
                                  viaProxy: SystemProxy.current().enabled, exitCountry: measuredCountry)
    }

    private func liveIPv6(_ probe: IPv6Probe, _ verdict: Bool?) {
        guard local.worker != nil else { return }
        ipv6State = (probe, verdict)
        displayLeakChips()
    }

    /// Leak checks as rows in the same style as «Какой IP видят сервисы»: icon, name, value, status badge.
    private func displayLeakChips() {
        typealias Line = (icon: NSImage?, name: String, value: String, status: String, color: NSColor)
        var lines: [Line] = []
        func symbol(_ name: String) -> NSImage? {
            guard let glyph = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 14, weight: .semibold)) else { return nil }
            let tinted = NSImage(size: NSSize(width: 19, height: 19), flipped: false) { rect in
                glyph.draw(in: rect.insetBy(dx: 1, dy: 1))
                SwitchFace.mint.setFill()
                rect.fill(using: .sourceAtop)
                return true
            }
            return tinted
        }
        func place(_ country: String?) -> String { country.map { AllowList.flag($0) + " " + $0 } ?? "" }

        // VPN
        if noVPN {
            lines.append((symbol("lock.shield"), "VPN", L("приложение"), L("—  Не используется"), .secondaryLabelColor))
        } else if let vpnURL {
            // Scanning all processes is not free: reuse the answer for 2 s.
            if vpnRunningCache.map({ Date().timeIntervalSince($0.at) > 2 }) ?? true {
                var process = VPNProcess(app: vpnURL)
                vpnRunningCache = (Date(), process?.current() != nil)
            }
            let running = vpnRunningCache?.running == true
            lines.append((Self.icon(vpnURL, size: 19), vpnURL.deletingPathExtension().lastPathComponent, "VPN",
                          running ? L("✓  Включён") : L("✗  Не запущен"), running ? SwitchFace.mint : .systemRed))
        } else {
            lines.append((symbol("lock.shield"), "VPN", "—", L("?  Не выбран"), .secondaryLabelColor))
        }
        // IPv6
        let ipv6Icon = symbol("network")
        switch ipv6State {
        case nil:
            lines.append((ipv6Icon, "IPv6", "—", L("…  Проверка"), .secondaryLabelColor))
        case let state?:
            let value = state.probe.reachable == false ? L("нет маршрута") : (state.probe.ip ?? state.probe.country ?? "—")
            if state.probe.reachable == false { lines.append((ipv6Icon, "IPv6", value, L("✓  Закрыт"), SwitchFace.mint)) }
            else if state.verdict == true { lines.append((ipv6Icon, "IPv6", value, L("✓  Через VPN"), SwitchFace.mint)) }
            else if state.verdict == false, AllowList.parse(ipField.stringValue)?.countries.isEmpty != false,
                    !SystemProxy.current().enabled {
                // Rule of IPv4 addresses only, no proxy: any working IPv6 pauses the apps.
                lines.append((ipv6Icon, "IPv6", value, L("✗  Открыт"), .systemRed))
            }
            else if state.verdict == false { lines.append((ipv6Icon, "IPv6", value, L("✗  Мимо VPN"), .systemRed)) }
            else { lines.append((ipv6Icon, "IPv6", value, L("?  Неизвестно"), .secondaryLabelColor)) }
        }
        // DNS
        let dnsIcon = symbol("server.rack")
        let exit = measuredCountry
        if SystemProxy.current().enabled {
            lines.append((dnsIcon, "DNS", L("прокси"), L("✓  Через прокси"), SwitchFace.mint))
        } else if let state = dnsState {
            let value = state.probe.viaTunnel ? L("VPN-клиент") : place(state.country)
            if state.probe.viaTunnel { lines.append((dnsIcon, "DNS", value, L("✓  Через VPN"), SwitchFace.mint)) }
            else if state.probe.resolver == nil { lines.append((dnsIcon, "DNS", "—", L("?  Неизвестно"), .secondaryLabelColor)) }
            else if let country = state.country, let exit, country == exit { lines.append((dnsIcon, "DNS", value, L("✓  Та же страна"), SwitchFace.mint)) }
            else if state.country != nil, exit != nil { lines.append((dnsIcon, "DNS", value, L("⚠  Другая страна"), .systemOrange)) }
            else { lines.append((dnsIcon, "DNS", value, L("?  Неизвестно"), .secondaryLabelColor)) }
        } else {
            lines.append((dnsIcon, "DNS", "—", L("…  Проверка"), .secondaryLabelColor))
        }

        let signature = lines.map { [$0.name, $0.value, $0.status].joined(separator: "|") }
        guard signature != renderedChips || leakRows.arrangedSubviews.isEmpty else { return }
        renderedChips = signature
        leakRows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for line in lines {
            let icon = NSImageView()
            icon.image = line.icon
            icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
            let label = NSTextField(labelWithString: line.name)
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            label.lineBreakMode = .byTruncatingTail
            label.widthAnchor.constraint(equalToConstant: 84).isActive = true
            let value = NSTextField(labelWithString: line.value)
            value.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            value.lineBreakMode = .byTruncatingMiddle
            value.toolTip = line.value
            value.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            value.textColor = .secondaryLabelColor
            let badge = NSTextField(labelWithString: line.status)
            badge.textColor = line.color
            badge.alignment = .center
            badge.wantsLayer = true
            badge.layer?.cornerRadius = 5
            badge.layer?.backgroundColor = line.color.withAlphaComponent(0.13).cgColor
            badge.widthAnchor.constraint(greaterThanOrEqualToConstant: badge.intrinsicContentSize.width + 14).isActive = true
            let row = NSStackView(views: [icon, label, value, NSView(), badge])
            row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
            row.wantsLayer = true
            row.layer?.cornerRadius = 8
            row.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.034).cgColor
            row.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            row.layer?.borderWidth = 0.65
            row.heightAnchor.constraint(equalToConstant: 28).isActive = true
            leakRows.addArrangedSubview(row)
        }
        leakRows.toolTip = L("Открытый IPv6 ставит приложения на паузу: он должен быть закрыт или выходить в разрешённой стране. DNS в другой стране — предупреждение.")
    }

    private func displayServiceRows(rule: AllowList?) {
        var lines: [(String, String, String, NSColor)] = []
        var icons: [String: URL] = [:]
        for url in selectedURLs {
            guard let service = AIService.forApp(url), !service.hosts.isEmpty else {
                // No own IP check (VS Code, a terminal, Gemini…): it is protected by the general checks.
                let name = url.deletingPathExtension().lastPathComponent
                guard !lines.contains(where: { $0.0 == name }) else { continue }
                icons[name] = url
                let ip = measuredIP ?? "—"
                if local.worker == nil {
                    lines.append((name, ip, L("Общая проверка"), .secondaryLabelColor))
                } else if let measured = measuredIP, rule?.allows(ip: measured, country: measuredCountry) == true {
                    lines.append((name, ip, L("✓  Общая проверка"), SwitchFace.mint))
                } else {
                    lines.append((name, ip, L("?  Общая проверка"), .secondaryLabelColor))
                }
                continue
            }
            guard !lines.contains(where: { $0.0 == service.name }) else { continue }
            icons[service.name] = url
            guard let seen = serviceResults.first(where: { $0.name == service.name }) else {
                lines.append((service.name, "—", L("Ожидание"), .secondaryLabelColor))
                continue
            }
            guard let ip = seen.result.ip else {
                if let v6 = seen.result.ipv6 {
                    // Reached over IPv6: the same rule as the protection — only an allowed country passes;
                    // a rule of IPv4 addresses only or an unknown country pauses the apps.
                    let country = seen.result.country ?? GeoCountry.shared.cached(v6)
                    let ok = rule?.allowsIPv6(country: country, viaProxy: SystemProxy.current().enabled,
                                              exitCountry: measuredCountry) ?? false
                    lines.append((service.name, country ?? v6, ok ? L("✓  Разрешён") : L("✗  Чужой IP"),
                                  ok ? SwitchFace.mint : .systemRed))
                    continue
                }
                lines.append((service.name, "—", L("?  Нет ответа"), .secondaryLabelColor))
                continue
            }
            let allowed = rule?.allows(ip: ip, country: seen.result.country ?? GeoCountry.shared.cached(ip))
            switch allowed {
            case true?: lines.append((service.name, ip, L("✓  Разрешён"), SwitchFace.mint))
            case false?: lines.append((service.name, ip, L("✗  Чужой IP"), .systemRed))
            case nil: lines.append((service.name, ip, rule == nil ? L("Без правила") : L("?  Страна неизвестна"), .secondaryLabelColor))
            }
        }
        let signature = lines.map { [$0.0, $0.1, $0.2].joined(separator: "|") }
        guard signature != renderedRows || serviceRows.arrangedSubviews.isEmpty else { return }
        renderedRows = signature
        serviceHeight?.isActive = false
        // At least three rows high, so the leak checks card next to it fits its three lines.
        let count = max(3, lines.count)
        serviceHeight = serviceRows.heightAnchor.constraint(equalToConstant: CGFloat(count * 28 + (count - 1) * 6))
        serviceHeight?.isActive = true
        serviceRows.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if lines.isEmpty {
            let empty = NSTextField(labelWithString: L("Выберите приложения для защиты."))
            empty.textColor = .secondaryLabelColor
            empty.heightAnchor.constraint(equalToConstant: 28).isActive = true
            serviceRows.addArrangedSubview(empty)
        }
        for (name, ip, status, color) in lines {
            let label = NSTextField(labelWithString: name)
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            label.widthAnchor.constraint(equalToConstant: 84).isActive = true
            let address = NSTextField(labelWithString: ip)
            address.font = .monospacedDigitSystemFont(ofSize: 14, weight: .medium)
            address.lineBreakMode = .byTruncatingMiddle
            address.toolTip = ip
            address.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let badge = NSTextField(labelWithString: status)
            badge.textColor = color
            badge.alignment = .center
            badge.wantsLayer = true
            badge.layer?.cornerRadius = 5
            badge.layer?.backgroundColor = color.withAlphaComponent(0.13).cgColor
            badge.widthAnchor.constraint(greaterThanOrEqualToConstant: badge.intrinsicContentSize.width + 14).isActive = true
            let icon = NSImageView()
            if let app = icons[name] { icon.image = Self.icon(app, size: 19) }
            icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
            let row = NSStackView(views: [icon, label, address, NSView(), badge])
            row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
            row.wantsLayer = true
            row.layer?.cornerRadius = 8
            row.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.034).cgColor
            row.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
            row.layer?.borderWidth = 0.65
            row.heightAnchor.constraint(equalToConstant: 28).isActive = true
            serviceRows.addArrangedSubview(row)
        }
    }

    @objc private func refreshWebsite() { website.refresh() }

    private static func place(_ ip: String, _ country: String?) -> String {
        ip + (country.map { " " + AllowList.flag($0) + " " + $0 } ?? "")
    }

    /// Main screen line: what STUN (UDP) sees and what an HTTPS request (the apps' path) sees, with countries.
    private func updateAddressLabel() {
        var parts: [String] = []
        let proxy = SystemProxy.current()
        if proxy.enabled {
            parts.append("IPv4: " + (traceResult?.ip.map { Self.place($0, traceResult?.country) } ?? (traceRunning ? "…" : L("нет ответа"))) + L(" (через прокси)"))
        } else {
            parts.append("IPv4: " + (currentStunIP.map { Self.place($0, stunCountry) } ?? stunText))
            // A different HTTPS exit is worth seeing (VPN routes UDP and TCP differently); the same one is not.
            if let trace = traceResult, let ip = trace.ip, ip != currentStunIP {
                parts.append("HTTPS: " + Self.place(ip, trace.country))
            }
        }
        let country = proxy.enabled ? traceResult?.country : stunCountry
        let externalIP = proxy.enabled ? traceResult?.ip : currentStunIP
        websiteLabel.stringValue = externalIP ?? String(parts[0].dropFirst(6))
        flagLabel.stringValue = country.map(AllowList.flag) ?? ""
        flagLabel.isHidden = country == nil
        var details = country.map { [Locale(identifier: "ru").localizedString(forRegionCode: $0) ?? $0, $0] } ?? []
        if proxy.enabled { details.append(L("Через прокси")) }
        details.append(contentsOf: parts.dropFirst())
        countryLabel.stringValue = details.joined(separator: " · ")
        trayAddress.title = parts.joined(separator: " · ")
        refreshTrayTooltip()
        var tip = ["STUN (UDP): " + (currentStunIP.map { Self.place($0, stunCountry) } ?? stunText),
                   "HTTPS (" + IPDiagnostics.traceURL.host! + "): " + (traceResult?.detail ?? "—"),
                   L("Системный прокси: ") + proxy.summary]
        for seen in serviceResults { tip.append(seen.name + " (" + seen.host + L(") видит: ") + seen.result.detail) }
        if local.worker != nil {
            tip.append(L("Обновляется защитой в реальном времени") + (liveTime.isEmpty ? "" : L(", последнее изменение: ") + liveTime))
        } else if !stunTime.isEmpty {
            tip.append(L("Проверено: ") + stunTime + L(" (обновляется раз в минуту, при смене сети и по кнопке)"))
        }
        websiteLabel.toolTip = tip.joined(separator: "\n")
        refresh()
    }


    /// Live data from the protection checks (2–3 per second). The screen is redrawn only on a change.
    private func liveObserved(stun: String?, country: String?, trace: TraceResult?) {
        guard local.worker != nil else { return }
        var changed = false
        if let stun, stun != liveStunIP {
            liveStunIP = stun
            stunCountry = country ?? GeoCountry.shared.cached(stun)
            changed = true
            if stunCountry == nil {
                Task { @MainActor [weak self] in
                    let found = await GeoCountry.shared.country(for: stun)
                    guard let self, self.liveStunIP == stun, let found else { return }
                    self.stunCountry = found
                    self.updateAddressLabel()
                }
            }
        } else if let stun, stun == liveStunIP, let country, country != stunCountry {
            stunCountry = country
            changed = true
        }
        if let trace, trace.ip != nil, trace.ip != traceResult?.ip || trace.country != traceResult?.country {
            traceResult = trace
            changed = true
        }
        if changed {
            liveTime = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            updateAddressLabel()
        }
    }

    private func liveService(name: String, host: String, result: TraceResult) {
        guard local.worker != nil else { return }
        let entry = (name: name, host: host, result: result)
        if let index = serviceResults.firstIndex(where: { $0.name == name }) {
            let old = serviceResults[index].result
            guard old.ip != result.ip || old.country != result.country || old.detail != result.detail else { return }
            serviceResults[index] = entry
        } else {
            serviceResults.append(entry)
        }
        updateAddressLabel()
    }

    private func refreshTrace() {
        guard !traceRunning, local.worker == nil else { return }
        traceRunning = true
        updateAddressLabel()
        Task { @MainActor [weak self] in
            let result = await IPDiagnostics.trace(timeout: 6)
            guard let self else { return }
            self.traceRunning = false
            self.traceResult = result
            if let ip = result.ip, let country = result.country { GeoCountry.shared.remember(ip, country) }
            self.updateAddressLabel()
            self.refresh()
            let line = "https_measurement source=\(IPDiagnostics.traceURL.host!) proxy=[\(SystemProxy.current().summary)] result=[\(result.detail)]"
            if line != self.lastTraceLog {
                self.lastTraceLog = line
                self.sidebar.record(line)
            }
            // What the protected AI services themselves see.
            var seenList: [(name: String, host: String, result: TraceResult)] = []
            var asked: [String] = []
            for url in self.selectedURLs {
                guard let service = AIService.forApp(url), !service.hosts.isEmpty, !asked.contains(service.name) else { continue }
                asked.append(service.name)
                let found = await IPDiagnostics.serviceTrace(service, timeout: 6)
                if let ip = found.result.ip, let country = found.result.country { GeoCountry.shared.remember(ip, country) }
                seenList.append((name: service.name, host: found.host, result: found.result))
                let serviceLine = "service_measurement service=\(service.name) host=\(found.host) result=[\(found.result.detail)]"
                if serviceLine != self.lastServiceLog[service.name] {
                    self.lastServiceLog[service.name] = serviceLine
                    self.sidebar.record(serviceLine)
                }
            }
            self.serviceResults = seenList
            self.updateAddressLabel()
        }
    }

    /// IPv4 of the current exit: STUN in direct mode, the HTTPS trace in proxy mode or when STUN is silent.
    private var measuredIP: String? {
        if SystemProxy.current().enabled { return traceResult?.ip }
        return currentStunIP ?? traceResult?.ip
    }

    /// Country of the current exit: STUN's IP in direct mode, the HTTPS trace in proxy mode or when STUN is silent.
    private var measuredCountry: String? {
        if SystemProxy.current().enabled || currentStunIP == nil { return traceResult?.country }
        return stunCountry ?? (traceResult?.ip == currentStunIP ? traceResult?.country : nil)
    }

    @objc private func allowMeasuredCountry() {
        guard useCountry.isEnabled, let country = measuredCountry else { return }
        let rules = AllowList.parse(ipField.stringValue) ?? AllowList(ips: [], countries: [])
        guard !rules.countries.contains(country) else { return }
        ipField.stringValue = AllowList(ips: rules.ips, countries: rules.countries + [country]).text
        UserDefaults.standard.set(ipField.stringValue, forKey: "AllowedExitIPv4List")
        sidebar.record("allowlist_added country=" + country)
        lastAllowlist = ipField.stringValue
        refresh()
    }

    @objc private func showDashboard() {
        sidebar.showHome()
        showWindow()
    }

    @objc private func toggleLocal() {
        if local.worker != nil {
            // Ask only when a protected app is actually running: then a stray click would leave it unprotected.
            // With none of them open there is nothing to lose — no question.
            guard protectedAppRunning else {
                sidebar.record("protection_off reason=user no_protected_app_running")
                local.stop()
                return
            }
            confirm(title: L("Выключить защиту?"),
                    message: L("Приложения из списка перестанут ставиться на паузу, если VPN оборвётся или IP сменится."),
                    action: L("Выключить")) { [weak self] in
                self?.sidebar.record("protection_off_confirmed")
                self?.local.stop()
            }
            return
        }
        startProtection()
    }

    /// Restarts protection with the current list of apps (after an app was added or removed while it ran).
    private func restartProtection(reason: String) {
        guard local.worker != nil else { return }
        sidebar.record("protection_restart reason=\(reason)")
        restartPending = true
        local.stop()
    }

    /// At least one selected app has a running process (so turning protection off changes something now).
    private var protectedAppRunning: Bool {
        let bundles = Set(selectedURLs.compactMap { Bundle(url: $0)?.bundleIdentifier })
        let paths = selectedURLs.map { $0.resolvingSymlinksInPath().path + "/" }
        return NSWorkspace.shared.runningApplications.contains { app in
            if let id = app.bundleIdentifier, bundles.contains(id) { return true }
            guard let url = app.bundleURL?.resolvingSymlinksInPath().path else { return false }
            return paths.contains { (url + "/").hasPrefix($0) }
        }
    }

    private var appsEditable: Bool {
        !busy && configurationName == nil && !local.stopping && !local.recovering
    }

    private static var appTitle: String {
        "Kill Switch " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "")
    }

    private func confirm(title: String, message: String, action: String, _ done: @escaping () -> Void) {
        showWindow()
        ConfirmSheet.present(on: window, title: title, message: message, confirm: action) { ok in
            if ok { done() }
        }
    }

    // Quit: Cmd+Q, menu bar icon, Dock. Asks only while protection runs; never blocks logout or shutdown.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if quitConfirmed || local.worker == nil || !protectedAppRunning || Self.systemIsQuitting() { return .terminateNow }
        if ConfirmSheet.isShowing { return .terminateCancel }
        showWindow()
        var confirmed = false
        // Modal: returns once the user has answered.
        ConfirmSheet.present(on: window, title: L("Выйти из Kill Switch?"),
                             message: L("Защита выключится: приложения из списка будут работать без проверки VPN, пока Kill Switch снова не запустится."),
                             confirm: L("Выйти")) { ok in confirmed = ok }
        quitConfirmed = confirmed
        if confirmed { sidebar.record("quit_confirmed") }
        return confirmed ? .terminateNow : .terminateCancel
    }

    /// Logout, restart and shutdown send the quit event with a reason ('why?').
    private static func systemIsQuitting() -> Bool {
        NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: 0x7768793F) != nil
    }

    @objc private func toggleLoginItem() {
        let service = SMAppService.mainApp
        do {
            if loginButton.state == .on { try service.register() } else { try service.unregister() }
        } catch {
            sidebar.record("login_item_failed error=[\(error.localizedDescription)]")
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        let state: String
        switch service.status {
        case .enabled: state = "enabled"
        case .requiresApproval: state = "requires_approval"
        case .notRegistered: state = "not_registered"
        case .notFound: state = "not_found"
        @unknown default: state = "unknown"
        }
        loginButton.state = service.status == .enabled ? .on : .off
        sidebar.record("setting_changed login_item=\(state)")
    }

    private func startProtection() {
        refresh()
        guard startBlocker.isEmpty, !selectedURLs.isEmpty,
              let ip = AllowList.parse(ipField.stringValue).map({ $0.text }), !ip.isEmpty,
              let vpn = noVPN ? VPNProcess.none : vpnURL.flatMap({ VPNProcess(app: $0) }) else {
            let why = startBlocker.isEmpty ? L("Не удалось открыть исполняемый файл VPN. Выберите VPN заново.") : startBlocker
            sidebar.record("arm_rejected reason=" + (blockerCode.isEmpty ? "vpn_executable_unavailable" : blockerCode))
            localStatus.stringValue = why
            showSettings()
            return
        }
        ipField.stringValue = ip
        UserDefaults.standard.set(ip, forKey: "AllowedExitIPv4List")
        sidebar.record("arm_requested apps=[\(selectedURLs.map { $0.path }.joined(separator: ", "))] vpn=[\(noVPN ? "none (ip checks only)" : vpnURL?.path ?? "none")] stun_udp=\(STUN.endpoint) allowed=[\(ip)] system_proxy=[\(SystemProxy.current().summary)]")
        local.start(apps: selectedURLs, vpn: vpn, ip: ip, useSOCKS: false)
    }

    @objc private func quitApp() { NSApp.terminate(nil) }

    private func installStatusMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        trayStatus.isEnabled = false
        traySelection.isEnabled = false
        trayAddress.isEnabled = false
        trayAddress.title = L("IP · проверяем…")
        trayChoose.target = self
        menu.addItem(traySelection)
        menu.addItem(trayAddress)
        trayToggle.action = #selector(toggleLocal)
        trayToggle.target = self
        menu.addItem(trayToggle)
        menu.addItem(trayChoose)
        menu.addItem(.separator())
        menu.addItem(withTitle: L("Открыть ") + Self.appTitle, action: #selector(showDashboard), keyEquivalent: "").target = self
        let settings = menu.addItem(withTitle: L("Настройки…"), action: #selector(showSettings), keyEquivalent: ",")
        settings.target = self
        let quit = menu.addItem(withTitle: L("Выйти из Kill Switch"), action: #selector(quitApp), keyEquivalent: "q")
        quit.target = self
        tray.autosaveName = "KillSwitchMenu"
        tray.menu = menu
        tray.button?.image = offIcon
        tray.button?.imagePosition = .imageOnly
        if tray.button?.image == nil { tray.button?.title = "KS" }
        restoreMenuIcon()
    }

    private func makeIndicator(position: SwitchPosition) -> NSImage {
        let icon = NSImage(size: NSSize(width: 20, height: 22), flipped: false) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            context.saveGState()
            context.translateBy(x: rect.minX, y: rect.minY)
            context.scaleBy(x: rect.width, y: rect.height)
            drawSwitch(in: context, color: CGColor(gray: 0, alpha: 1), position: position)
            context.restoreGState()
            return true
        }
        icon.isTemplate = true
        icon.accessibilityDescription = "kill switch"
        return icon
    }

    func refresh() {
        let protecting = local.worker != nil
        if protecting != wasProtecting {
            wasProtecting = protecting
            if protecting {
                liveTime = ""
            } else {
                // Back to the once-a-minute measurement.
                liveStunIP = nil
                website.refresh()
                refreshTrace()
            }
        }
        choose.isEnabled = !busy && configurationName == nil && local.worker == nil
        enable.isEnabled = provisioned && loaded && !busy && configurationName == nil && scope != nil && local.worker == nil
        remove.isEnabled = provisioned && loaded && !busy
        trayChoose.isEnabled = choose.isEnabled
        let enabled = provisioned && loaded && configurationName != nil && manager.isEnabled
        trayStatus.title = busy ? L("Проверяем конфигурацию…") : enabled ? L("Фильтр включён · маршрут не проверен") :
            provisioned && !loaded ? L("Состояние фильтра неизвестно") : L("Фильтр выключен")
        traySelection.title = configurationName ?? (selectedName.isEmpty ? L("Приложения не выбраны") : L("Приложения: ") + selectedName)
        tray.button?.image = busy || (provisioned && !loaded) ? checkingIcon : enabled ? onIcon : offIcon
        ipField.isEnabled = choose.isEnabled
        vpnButton.isEnabled = choose.isEnabled
        useCurrent.title = measuredIP.map { L("Разрешить ") + $0 } ?? L("Разрешить текущий IP")
        let rules = AllowList.parse(ipField.stringValue)
        let fieldEmpty = ipField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        useCurrent.isEnabled = choose.isEnabled && measuredIP.map { rules?.ips.contains($0) != true } == true
            && (rules != nil || fieldEmpty)
        let country = measuredCountry
        useCountry.title = country.map { L("Разрешить страну ") + AllowList.flag($0) + " " + $0 } ?? L("Разрешить страну")
        useCountry.isEnabled = choose.isEnabled && country.map { rules?.countries.contains($0) != true } == true
            && (rules != nil || fieldEmpty)
        socksButton.isEnabled = choose.isEnabled
        vpnButton.title = L("Выбрать VPN…")
        vpnLabel.stringValue = noVPN ? L("VPN-приложение не используется: решает только проверка IP")
            : vpnURL.map { "VPN: " + $0.deletingPathExtension().lastPathComponent } ?? L("VPN не выбран")
        vpnIcon.image = noVPN ? nil : vpnURL.map { Self.icon($0, size: 20) }
        vpnButton.isEnabled = vpnButton.isEnabled && !noVPN
        noVPNButton.isEnabled = choose.isEnabled
        for item in appSwitches { item.isEnabled = appsEditable }
        trayChoose.isEnabled = appsEditable
        appsHint.stringValue = local.worker == nil
            ? L("Включите приложения, которые Kill Switch будет ставить на паузу без VPN.")
            : ""
        appsHint.isHidden = appsHint.stringValue.isEmpty
        if restartPending && local.worker == nil && !local.stopping && !local.recovering {
            restartPending = false
            startProtection()
        }
        var blocker = (hint: "", code: "")
        if ipField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            blocker = (L("Подключите VPN и нажмите «Разрешить» рядом с его IP или страной в настройках."), "empty_allowlist")
        } else if rules == nil { blocker = (L("Введите IPv4 или коды стран (например NL) через запятую."), "invalid_allowlist") }
        else if !noVPN && vpnURL.flatMap({ Bundle(url: $0)?.executableURL }) == nil { blocker = (L("Выберите установленное VPN-приложение или отметьте «Без VPN-приложения»."), "vpn_missing") }
        else if !noVPN, let vpnURL, selectedURLs.contains(where: { $0.resolvingSymlinksInPath() == vpnURL.resolvingSymlinksInPath() }) {
            blocker = (L("Выберите разные приложения для VPN и защиты."), "vpn_equals_target")
        }
        if blocker.hint.isEmpty && selectedURLs.isEmpty { blocker = (L("Добавьте защищаемое приложение."), "target_missing") }
        if blocker.hint.isEmpty, let missing = selectedURLs.first(where: { url in
            Bundle(url: url)?.executableURL.map({ FileManager.default.isExecutableFile(atPath: $0.path) }) != true }) {
            blocker = ("«" + missing.deletingPathExtension().lastPathComponent + L("» перемещено или удалено. Уберите его и добавьте заново."),
                       "target_executable_missing")
        }
        if blocker.hint.isEmpty && local.recovering { blocker = (L("Идёт восстановление процессов. Дождитесь окончания."), "recovery_in_progress") }
        if blocker.hint.isEmpty && busy { blocker = (L("Идёт настройка системного фильтра."), "filter_busy") }
        if blocker.hint.isEmpty && configurationName != nil { blocker = (L("Уже настроен системный фильтр."), "filter_configured") }
        let hint = blocker.hint
        blockerCode = blocker.code
        startBlocker = hint
        ruleHint.stringValue = hint
        ruleHint.isHidden = hint.isEmpty
        let command = local.worker == nil ? L("Включить защиту") : L("Выключить защиту")
        toggle.isEnabled = !local.stopping
        trayToggle.title = command
        trayToggle.isEnabled = toggle.isEnabled
        recoveryButton.isEnabled = local.worker == nil && !local.recovering
        localStatus.stringValue = local.message
        if local.worker != nil {
            trayStatus.title = local.message.components(separatedBy: "\n")[0]
            tray.button?.image = local.armed ? onIcon : checkingIcon
        } else if !provisioned { trayStatus.title = L("Локальная защита выключена") }
        let paused = local.stateSummary == "on, processes_paused"
        toggle.display(local.armed ? .on : (local.worker != nil ? .checking : .off), paused: paused)
        toggle.setAccessibilityLabel(command)
        toggle.toolTip = command
        actionLabel.stringValue = paused ? L("Приложения на паузе") : local.armed ? L("Защита включена") :
            local.worker != nil ? L("Проверяем соединение") : L("Защита выключена")
        let tint: NSColor = paused ? .systemOrange : local.armed ? SwitchFace.mint : .secondaryLabelColor
        actionLabel.textColor = tint
        actionButton.title = command
        actionButton.isEnabled = toggle.isEnabled
        vpnCaption.stringValue = vpnLabel.stringValue
        vpnCaption.toolTip = rules?.text
        if !hint.isEmpty && local.worker == nil { localStatus.stringValue = hint }
        displayServiceRows(rule: rules)
        displayLeakChips()
        recoveryText.stringValue = local.recoveryResult
        recoveryText.isHidden = local.recoveryResult.isEmpty
        refreshTrayTooltip()
    }

    /// Menu bar icon tooltip: status plus the current exit IP and country.
    private func refreshTrayTooltip() {
        let label = "Kill Switch · " + trayStatus.title + "\n" + trayAddress.title
        tray.button?.toolTip = label
        tray.button?.setAccessibilityLabel(label)
    }

    func reload() {
        busy = true
        refresh()
        manager.loadFromPreferences { error in DispatchQueue.main.async {
            self.busy = false
            self.loaded = error == nil
            let config = self.manager.providerConfiguration
            self.configurationName = config == nil ? nil : self.manager.localizedDescription ?? "Kill Switch"
            if let error { self.status.stringValue = error.localizedDescription }
            else if let name = self.configurationName {
                self.status.stringValue = L("Конфигурация «") + name + "» " + (self.manager.isEnabled ? L("включена.") : L("отключена."))
                self.selection.stringValue = name
            } else { self.status.stringValue = L("Фильтр отключён.") }
            self.refresh()
        }}
    }

    @objc func compareRoutes() {
        guard let text = reportScroll.documentView as? NSTextView else { return }
        compare.isEnabled = false
        reportWindow.makeKeyAndOrderFront(nil)
        let site = IPCheckSite.ipify
        let observedApp = selectedURL
        text.string = L("Наблюдаем за соединениями. Выполните сетевое действие в выбранной программе…")
        let viaSOCKS = socksButton.state == .on
        Task { @MainActor in
            async let stun = STUN.measure()
            let sockets = Task.detached {
                observedApp.map { AppConnections.sample(app: $0) } ?? "No protected application selected."
            }
            let inspection = Task.detached { IPDiagnostics.interfaceReport(useSOCKS: viaSOCKS) }
            let direct = Task.detached { IPDiagnostics.check(happ: false, site: site, details: true) }
            let proxied = Task.detached { viaSOCKS ? IPDiagnostics.check(happ: true, site: site, details: true) : "disabled" }
            let checkClaude = observedApp.flatMap { Bundle(url: $0)?.bundleIdentifier } == "com.anthropic.claudefordesktop"
            let claudeDirect = Task.detached { checkClaude ? IPDiagnostics.check(happ: false, site: .claude) : "" }
            let claudeSOCKS = Task.detached { checkClaude && viaSOCKS ? IPDiagnostics.check(happ: true, site: .claude) : "disabled" }
            async let system = IPDiagnostics.systemProbe(site: site)
            let measurements = "STUN UDP4 " + STUN.endpoint + ": " + (await stun) + "\nHTTPS comparison host=" + site.rawValue + "\nsystem: " + (await system)
                + "\ndirect: " + (await direct.value) + "\nsocks5: " + (await proxied.value)
            var report = "App sockets · " + (observedApp?.lastPathComponent ?? "none") + "\n" + (await sockets.value)
                + "\n\n" + (await inspection.value) + "\n" + measurements
            if checkClaude {
                report += "\nClaude trace direct: " + (await claudeDirect.value) + "\nClaude trace socks5: " + (await claudeSOCKS.value)
            }
            text.string = report
            sidebar.record("diagnostics_completed\n" + report)
            text.scrollRangeToVisible(NSRange(location: 0, length: 0))
            compare.isEnabled = true
        }
    }

    func controlTextDidChange(_ notification: Notification) {
        UserDefaults.standard.set(ipField.stringValue, forKey: "AllowedExitIPv4List")
        refresh()
    }

    func controlTextDidEndEditing(_ notification: Notification) {
        if let ip = AllowList.parse(ipField.stringValue)?.text {
            ipField.stringValue = ip
            UserDefaults.standard.set(ip, forKey: "AllowedExitIPv4List")
        }
        if ipField.stringValue != lastAllowlist {
            sidebar.record("setting_changed allowed=[\(ipField.stringValue)] previous=[\(lastAllowlist)]")
            lastAllowlist = ipField.stringValue
        }
        refresh()
    }

    @objc private func allowMeasuredIP() {
        guard useCurrent.isEnabled, let ip = measuredIP else { return }
        let rules = AllowList.parse(ipField.stringValue) ?? AllowList(ips: [], countries: [])
        guard !rules.ips.contains(ip) else { return }
        ipField.stringValue = AllowList(ips: rules.ips + [ip], countries: rules.countries).text
        UserDefaults.standard.set(ipField.stringValue, forKey: "AllowedExitIPv4List")
        sidebar.record("allowlist_added address=" + ip)
        lastAllowlist = ipField.stringValue
        refresh()
    }

    @objc private func selectLanguage() {
        let value = ["auto", "ru", "en"][max(0, languagePopup.indexOfSelectedItem)]
        guard value != (UserDefaults.standard.string(forKey: Lang.key) ?? "auto") else { return }
        UserDefaults.standard.set(value, forKey: Lang.key)
        sidebar.record("setting_changed language=\(value)")
        confirm(title: L("Перезапустить Kill Switch?"), message: L("Язык сменится после перезапуска."), action: L("Перезапустить")) { [weak self] in
            self?.relaunch()
        }
    }

    /// Quit and open again (protection, if on, resumes the apps on quit and starts again if "turn on at launch" is set).
    private func relaunch() {
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "sleep 1; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? reopen.run()
        quitConfirmed = true
        NSApp.terminate(nil)
    }

    @objc private func saveNoVPN() {
        UserDefaults.standard.set(noVPN, forKey: "NoVPNApp")
        sidebar.record("setting_changed no_vpn_app=\(noVPN)")
        vpnRunningCache = nil
        restartProtection(reason: "vpn_mode_changed")
        refresh()
    }

    /// The background guard died (it should not, but a crash must not leave protection off unnoticed).
    /// Its processes were already resumed; turn protection back on, at most 3 times in 10 minutes.
    private func restartAfterFailure() {
        autoRestarts = autoRestarts.filter { Date().timeIntervalSince($0) < 600 }
        guard autoRestarts.count < 3 else {
            sidebar.record("protection_auto_restart skipped=too_many_failures")
            localStatus.stringValue = L("Фоновый процесс защиты несколько раз завершился с ошибкой. Включите защиту вручную и пришлите журнал.")
            return
        }
        autoRestarts.append(Date())
        sidebar.record("protection_auto_restart attempt=\(autoRestarts.count)")
        startProtection()
    }

    @objc private func saveLaunchMode() {
        UserDefaults.standard.set(launchButton.state == .on, forKey: "ArmOnLaunch")
        sidebar.record("setting_changed arm_on_launch=\(launchButton.state == .on)")
    }

    @objc private func saveRouteMode() {
        UserDefaults.standard.set(socksButton.state == .on, forKey: "CheckHappSOCKS")
    }

    @objc private func selectVPN() {
        guard vpnButton.isEnabled, let url = pickApplication() else { return }
        vpnURL = url
        UserDefaults.standard.set(url.path, forKey: "VPNApplicationPath")
        sidebar.record("setting_changed vpn=[\(url.path)]")
        refresh()
    }

    @objc func selectApp() {
        if appsEditable, let url = pickApplication() {
            select(url)
            rebuildAppsList()
            restartProtection(reason: "app_added")
        }
    }

    private func pickApplication() -> URL? {
        NSApp.activate(ignoringOtherApps: true)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        return panel.runModal() == .OK ? panel.url : nil
    }

    // MARK: Applications page

    @objc private func showAppsPage() {
        showWindow()
        sidebar.showApps()
    }

    private func isSelected(_ path: String) -> Bool {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return selectedURLs.contains { $0.path == resolved }
    }

    private static func icon(_ url: URL, size: CGFloat) -> NSImage {
        let image = NSWorkspace.shared.icon(forFile: url.path)
        image.size = NSSize(width: size, height: size)
        return image
    }

    /// Installed applications: /Applications (one level of subfolders) and ~/Applications.
    /// System apps and Kill Switch itself are left out: they cannot be paused.
    private static func installedApps() -> [URL] {
        let files = FileManager.default
        let roots = [URL(fileURLWithPath: "/Applications"),
                     files.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        var found: [String: URL] = [:]
        func scan(_ folder: URL, depth: Int) {
            guard let items = try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                             options: [.skipsHiddenFiles]) else { return }
            for item in items {
                if item.pathExtension == "app" {
                    let resolved = item.resolvingSymlinksInPath()
                    guard Bundle(url: resolved)?.executableURL != nil,
                          Bundle(url: resolved)?.bundleIdentifier != Bundle.main.bundleIdentifier else { continue }
                    found[resolved.path] = resolved
                } else if depth > 0 {
                    var isFolder: ObjCBool = false
                    if files.fileExists(atPath: item.path, isDirectory: &isFolder), isFolder.boolValue {
                        scan(item, depth: depth - 1)
                    }
                }
            }
        }
        for root in roots { scan(root, depth: 1) }
        return found.values.sorted {
            $0.deletingPathExtension().lastPathComponent.localizedCaseInsensitiveCompare($1.deletingPathExtension().lastPathComponent) == .orderedAscending
        }
    }

    private func buildAppsPage() {
        appSearch.placeholderString = L("Поиск приложения")
        appSearch.target = self
        appSearch.action = #selector(appSearchChanged)
        appSearch.sendsSearchStringImmediately = true
        appSearch.widthAnchor.constraint(equalToConstant: 240).isActive = true
        let other = NSButton(title: L("Другое приложение…"), target: self, action: #selector(selectApp))
        let searchRow = NSStackView(views: [appSearch, other])
        appsHint.textColor = .secondaryLabelColor
        appsListStack.orientation = .vertical
        appsListStack.alignment = .leading
        appsListStack.spacing = 12
        let stack = NSStackView(views: [appsHint, searchRow, appsListStack])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        let view = SettingsDocument()
        view.translatesAutoresizingMaskIntoConstraints = false
        let clip = sidebar.appsScroll.contentView
        sidebar.appsScroll.documentView = view
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            view.widthAnchor.constraint(equalTo: clip.widthAnchor),
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -10),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 6),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -12),
            appsHint.widthAnchor.constraint(equalTo: stack.widthAnchor),
            appsListStack.widthAnchor.constraint(equalTo: stack.widthAnchor)])
        sidebar.onShowApps = { [weak self] in self?.rebuildAppsList() }
    }

    @objc private func appSearchChanged() { rebuildAppsList() }

    /// Two sections: AI apps first, then everything else; selected apps outside the folders are kept too.
    private func rebuildAppsList() {
        for view in appsListStack.arrangedSubviews {
            appsListStack.removeArrangedSubview(view)
            view.removeFromSuperview()
        }
        appSwitches = []
        var all = Self.installedApps()
        for url in selectedURLs where !all.contains(where: { $0.path == url.path }) { all.append(url) }
        let query = appSearch.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let shown = query.isEmpty ? all : all.filter { $0.deletingPathExtension().lastPathComponent.lowercased().contains(query) }
        let ai = shown.filter { AIService.forApp($0) != nil }
        let other = shown.filter { AIService.forApp($0) == nil }
        // Each section is a glass card with translucent rows, as on the statistics page.
        func section(_ title: String, _ items: [URL]) {
            guard !items.isEmpty else { return }
            let card = GlassPanel.card(title, items.map { appRow($0) }, spacing: 6)
            appsListStack.addArrangedSubview(card)
            card.widthAnchor.constraint(equalTo: appsListStack.widthAnchor).isActive = true
        }
        section(L("ИИ"), ai)
        section(L("Все приложения"), other)
        if shown.isEmpty {
            appsListStack.addArrangedSubview(NSTextField(labelWithString: query.isEmpty ? L("Приложения не найдены.") : L("Ничего не найдено.")))
        }
        refresh()
    }

    private func appRow(_ url: URL) -> NSView {
        let icon = NSImageView(image: Self.icon(url, size: 24))
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 24).isActive = true
        var title = url.deletingPathExtension().lastPathComponent
        if let service = AIService.forApp(url), service.hosts.isEmpty { title += L("  (без проверки сервиса)") }
        let name = NSTextField(labelWithString: title)
        name.lineBreakMode = .byTruncatingTail
        let switcher = NSSwitch()
        switcher.identifier = NSUserInterfaceItemIdentifier(url.path)
        switcher.state = isSelected(url.path) ? .on : .off
        switcher.isEnabled = choose.isEnabled
        switcher.target = self
        switcher.action = #selector(appSwitchChanged(_:))
        appSwitches.append(switcher)
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 10
        row.addView(icon, in: .leading)
        row.addView(name, in: .leading)
        row.addView(switcher, in: .trailing)
        row.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        GlassPanel.styleRow(row)
        row.translatesAutoresizingMaskIntoConstraints = false
        row.heightAnchor.constraint(equalToConstant: 36).isActive = true
        return row
    }

    @objc private func appSwitchChanged(_ sender: NSSwitch) {
        guard let path = sender.identifier?.rawValue else { return }
        guard appsEditable else {
            sender.state = isSelected(path) ? .on : .off
            return
        }
        if sender.state == .on {
            select(URL(fileURLWithPath: path))
            restartProtection(reason: "app_added")
            return
        }
        let remove = { [weak self] in
            guard let self else { return }
            let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
            self.selectedURLs.removeAll { $0.path == resolved }
            self.sidebar.record("target_removed app=[\(path)]")
            self.appsChanged()
            self.restartProtection(reason: "app_removed")
        }
        guard local.worker != nil else { remove(); return }
        // Removing an app while protection runs lowers protection: ask first.
        sender.state = .on
        let name = URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        confirm(title: L("Убрать «%@» из защиты?").replacingOccurrences(of: "%@", with: name),
                message: L("Защита включена. После этого «%@» перестанет ставиться на паузу без VPN.").replacingOccurrences(of: "%@", with: name),
                action: L("Убрать"), remove)
    }

    /// Adds an application to the protected list.
    func select(_ url: URL) {
        let app = Bundle(url: url)
        let resolved = url.resolvingSymlinksInPath()
        let canMonitor = app?.executableURL != nil && app?.bundleIdentifier != Bundle.main.bundleIdentifier
            && !resolved.path.hasPrefix("/System/Library/")
        sidebar.record("target_selected app=[\(url.path)] monitorable=\(canMonitor)")
        guard canMonitor else {
            selection.stringValue = "«" + url.deletingPathExtension().lastPathComponent + L("» нельзя защищать. Выберите другое приложение.")
            refresh()
            return
        }
        if !selectedURLs.contains(where: { $0.path == resolved.path }) { selectedURLs.append(resolved) }
        appsChanged()
    }

    @objc private func removeApp(_ sender: NSButton) {
        guard choose.isEnabled, selectedURLs.indices.contains(sender.tag) else { return }
        let removed = selectedURLs.remove(at: sender.tag)
        sidebar.record("target_removed app=[\(removed.path)]")
        appsChanged()
    }

    private func appsChanged() {
        UserDefaults.standard.set(selectedURLs.map { $0.path }, forKey: "SelectedApplicationPaths")
        UserDefaults.standard.set(selectedURL?.path, forKey: "SelectedApplicationPath")
        scope = selectedURL.flatMap { AppScope(app: $0) }
        selectedName = selectedURLs.map { $0.deletingPathExtension().lastPathComponent }.joined(separator: ", ")
        selection.stringValue = selectedURLs.isEmpty ? L("Приложения не выбраны") : L("Защищаемые приложения: ") + selectedName
        for item in appSwitches {
            guard let path = item.identifier?.rawValue else { continue }
            item.state = isSelected(path) ? .on : .off
        }
        serviceResults = []
        updateAddressLabel()
        refresh()
    }

    @objc func activate() {
        guard !busy, loaded, scope != nil, configurationName == nil else { return }
        removing = false
        submit(.activationRequest(forExtensionWithIdentifier: extensionID, queue: .main))
    }

    @objc func uninstall() {
        guard !busy, loaded else { return }
        removing = true
        if configurationName == nil { deactivateExtension(); return }
        guard manager.providerConfiguration?.filterDataProviderBundleIdentifier == extensionID else {
            status.stringValue = L("Конфигурация принадлежит другому фильтру.")
            return
        }
        busy = true
        refresh()
        manager.removeFromPreferences { error in DispatchQueue.main.async {
            if let error { self.fail(error); return }
            self.configurationName = nil
            self.selection.stringValue = self.selectedName
            self.deactivateExtension()
        }}
    }

    func deactivateExtension() {
        submit(.deactivationRequest(forExtensionWithIdentifier: extensionID, queue: .main))
    }

    func submit(_ operation: OSSystemExtensionRequest) {
        busy = true
        refresh()
        request = operation
        operation.delegate = self
        status.stringValue = L("Ожидаем ответ macOS…")
        OSSystemExtensionManager.shared.submitRequest(operation)
    }

    func request(_ request: OSSystemExtensionRequest, actionForReplacingExtension existing: OSSystemExtensionProperties,
                 withExtension ext: OSSystemExtensionProperties) -> OSSystemExtensionRequest.ReplacementAction { .replace }
    func requestNeedsUserApproval(_ request: OSSystemExtensionRequest) {
        status.stringValue = L("Подтвердите запрос macOS в системных настройках.")
    }
    func request(_ request: OSSystemExtensionRequest, didFailWithError error: Error) { fail(error) }
    func request(_ request: OSSystemExtensionRequest, didFinishWithResult result: OSSystemExtensionRequest.Result) {
        self.request = nil
        guard result == .completed else {
            busy = false
            loaded = false
            status.stringValue = L("macOS запрашивает перезапуск. Затем снова откройте приложение.")
            refresh()
            return
        }
        if removing { reload(); return }
        guard let scope else { return }
        let config = NEFilterProviderConfiguration()
        config.filterSockets = true
        config.filterDataProviderBundleIdentifier = extensionID
        config.vendorConfiguration = scope.configuration
        manager.providerConfiguration = config
        manager.localizedDescription = "Kill Switch · " + selectedName
        manager.isEnabled = true
        manager.saveToPreferences { error in DispatchQueue.main.async {
            if let error { self.fail(error); return }
            self.reload()
        }}
    }
    func fail(_ error: Error) {
        request = nil
        busy = false
        sidebar.record("system_filter_failed domain=\((error as NSError).domain) code=\((error as NSError).code)")
        status.stringValue = error.localizedDescription
        refresh()
    }
}

if CommandLine.arguments.dropFirst() == ["--diagnose"] {
    Task {
        print("STUN UDP4 " + STUN.endpoint + ": " + (await STUN.measure()))
        print("HTTPS direct: " + IPDiagnostics.check(happ: false))
        print("HTTPS SOCKS5: " + IPDiagnostics.check(happ: true))
        exit(0)
    }
    dispatchMain()
}

if CommandLine.arguments.count == 3 && CommandLine.arguments[1] == "--observe-app" {
    print(AppConnections.sample(app: URL(fileURLWithPath: CommandLine.arguments[2])))
    exit(0)
}

signal(SIGPIPE, SIG_IGN)
MainActor.assumeIsolated {
    NSApplication.shared.setActivationPolicy(.regular)
    let controller = Controller()
    NSApplication.shared.delegate = controller
    withExtendedLifetime(controller) { NSApplication.shared.run() }
}
