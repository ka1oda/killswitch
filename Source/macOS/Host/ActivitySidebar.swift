import AppKit
import UniformTypeIdentifiers

/// Draw the icon and title as one centered group inside the selection capsule.
private final class TabCell: NSButtonCell {
    override func drawInterior(withFrame frame: NSRect, in view: NSView) {
        let font = self.font ?? .systemFont(ofSize: 13, weight: .medium)
        let text = NSAttributedString(string: title, attributes: [.font: font, .foregroundColor: NSColor.labelColor])
        let textSize = text.size()
        let iconSize: CGFloat = 19
        let gap: CGFloat = 6
        let x = floor(frame.midX - (iconSize + gap + textSize.width) / 2)
        image?.draw(in: NSRect(x: x, y: floor(frame.midY - iconSize / 2), width: iconSize,
                               height: iconSize), from: .zero, operation: .sourceOver,
                    fraction: isHighlighted ? 0.65 : 1, respectFlipped: true, hints: nil)
        text.draw(at: NSPoint(x: x + iconSize + gap, y: floor(frame.midY - textSize.height / 2)))
    }
}

@MainActor
final class ActivitySidebar: NSView {
    let gear = NSButton()
    let settingsScroll = NSScrollView()
    /// Page with every installed application and a switch for each.
    let appsScroll = NSScrollView()
    let apps = NSButton()
    /// Called when the applications page opens, to refresh the list.
    var onShowApps: () -> Void = {}
    private let logScroll = NSTextView.scrollableTextView()
    private let exportButton = NSButton()
    let journal = NSButton()
    let stats = NSButton()
    private let statsScroll = NSScrollView()
    /// Content of the statistics page, built when the page is opened.
    var statsPage: () -> NSView = { NSView() }
    private let heading = NSTextField(labelWithString: "")
    let dashboard = DashboardGrid(frame: .zero)
    /// The aurora wallpaper behind every page (the home page draws its own on top).
    private let backdrop = DashboardGrid(frame: .zero)
    /// Glass card behind the log text.
    private let logCard = GlassPanel()
    let home = NSButton()
    private let marker = GlassPanel()
    private weak var selectedTab: NSButton?
    private var slideTimer: Timer?
    private static let key = "ActivityHistoryEnglish"
    /// Day the current journal belongs to; at the first event of a new day the journal starts over.
    private static let dayKey = "ActivityHistoryDay"
    private var dayObserver: NSObjectProtocol?
    private var entries: [String]
    private static let limit = 300
    /// Plain-text copy of the log, readable without the app (Console.app, Finder, Terminal).
    static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/KillSwitch/KillSwitch.log")
    /// Current settings and state, put at the top of a copied log.
    var summary: () -> String = { "" }
    private let clock: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        formatter.timeZone = .current
        return formatter
    }()

    override init(frame frameRect: NSRect) {
        entries = Array((UserDefaults.standard.stringArray(forKey: Self.key) ?? []).suffix(Self.limit))
        super.init(frame: frameRect)
        rollDayIfNeeded()
        // Midnight while the app runs.
        dayObserver = NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.rollDayIfNeeded() }
        }
        wantsLayer = true
        layer?.backgroundColor = SwitchFace.background.cgColor
        for button in [home, apps, gear, journal, stats] { button.cell = TabCell(textCell: "") }
        journal.target = self
        journal.action = #selector(showJournal)
        gear.target = self
        gear.action = #selector(showSettings)
        configure(gear, title: L("Настройки"), symbol: "gearshape")
        exportButton.target = self
        exportButton.action = #selector(exportLog)
        configure(exportButton, title: L("Экспортировать логи…"), symbol: "square.and.arrow.up")
        exportButton.imagePosition = .imageLeading
        configure(journal, title: L("Журнал"), symbol: "waveform.path.ecg.rectangle")
        journal.image = Self.consoleIcon()
        journal.imagePosition = .imageOnly
        configure(home, title: L("Защита"), symbol: "shield")
        configure(stats, title: L("Статистика"), symbol: "chart.bar")
        configure(apps, title: L("Приложения"), symbol: "square.grid.2x2")
        apps.target = self
        apps.action = #selector(showApps)
        stats.target = self
        stats.action = #selector(showStats)
        home.target = self
        home.action = #selector(showHome)
        heading.font = .systemFont(ofSize: 18, weight: .semibold)
        let background = GlassPanel()
        let rail = NSStackView(views: [home, apps, gear, journal, stats])
        rail.spacing = 8
        let divider = NSBox()
        divider.boxType = .separator
        for button in [home, apps, gear, journal, stats] {
            button.imagePosition = .imageLeading
            button.isBordered = false
            button.wantsLayer = true
            button.layer?.cornerRadius = 8
            button.font = .systemFont(ofSize: 13, weight: .medium)
            button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 19, weight: .medium)
            if let glyph = button.image {
                button.image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { rect in
                    glyph.draw(in: rect)
                    SwitchFace.mint.setFill()
                    rect.fill(using: .sourceAtop)
                    return true
                }
            }
            let titleWidth = (button.title as NSString).size(withAttributes: [.font: button.font!]).width
            button.widthAnchor.constraint(equalToConstant: ceil(titleWidth) + 45).isActive = true
            button.heightAnchor.constraint(equalToConstant: 32).isActive = true
        }
        for item in [backdrop, dashboard, background, marker, rail, divider, heading, exportButton, logCard, logScroll, settingsScroll, statsScroll, appsScroll] as [NSView] {
            item.translatesAutoresizingMaskIntoConstraints = false
            addSubview(item)
        }
        marker.translatesAutoresizingMaskIntoConstraints = true
        NSLayoutConstraint.activate([
            background.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            background.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            background.topAnchor.constraint(equalTo: topAnchor, constant: 4),
            background.heightAnchor.constraint(equalToConstant: 46),
            rail.widthAnchor.constraint(lessThanOrEqualTo: background.widthAnchor, constant: -10),
            rail.centerXAnchor.constraint(equalTo: background.centerXAnchor),
            rail.centerYAnchor.constraint(equalTo: background.centerYAnchor),

            divider.topAnchor.constraint(equalTo: background.bottomAnchor, constant: 6),
            divider.leadingAnchor.constraint(equalTo: leadingAnchor),
            divider.trailingAnchor.constraint(equalTo: trailingAnchor),
            dashboard.leadingAnchor.constraint(equalTo: leadingAnchor),
            dashboard.trailingAnchor.constraint(equalTo: trailingAnchor),
            dashboard.topAnchor.constraint(equalTo: divider.bottomAnchor),
            dashboard.bottomAnchor.constraint(equalTo: bottomAnchor),
            backdrop.leadingAnchor.constraint(equalTo: leadingAnchor),
            backdrop.trailingAnchor.constraint(equalTo: trailingAnchor),
            backdrop.topAnchor.constraint(equalTo: divider.bottomAnchor),
            backdrop.bottomAnchor.constraint(equalTo: bottomAnchor),
            heading.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 22),
            heading.topAnchor.constraint(equalTo: divider.bottomAnchor, constant: 12),
            exportButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -18),
            exportButton.centerYAnchor.constraint(equalTo: heading.centerYAnchor)
        ])
        for scroll in [logScroll, settingsScroll, statsScroll, appsScroll] {
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.drawsBackground = false
            NSLayoutConstraint.activate([
                scroll.topAnchor.constraint(equalTo: heading.bottomAnchor, constant: 10),
                scroll.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
                scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
                scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
            ])
        }
        NSLayoutConstraint.activate([
            logCard.topAnchor.constraint(equalTo: logScroll.topAnchor, constant: -2),
            logCard.bottomAnchor.constraint(equalTo: logScroll.bottomAnchor, constant: 2),
            logCard.leadingAnchor.constraint(equalTo: logScroll.leadingAnchor, constant: -2),
            logCard.trailingAnchor.constraint(equalTo: logScroll.trailingAnchor, constant: 2),
        ])
        if let text = logScroll.documentView as? NSTextView {
            text.isEditable = false
            text.drawsBackground = false
            text.textContainerInset = NSSize(width: 12, height: 10)
            text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
        }
        render()
        showHome()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    private func configure(_ button: NSButton, title: String, symbol: String) {
        button.title = title
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            button.image = image
            button.imagePosition = .imageOnly
        }
        button.bezelStyle = .rounded
        button.toolTip = title
        button.setAccessibilityLabel(title)
    }

    private static func consoleIcon() -> NSImage {
        let image = NSImage(size: NSSize(width: 28, height: 25), flipped: false) { _ in
            NSColor.black.setStroke()
            let frame = NSBezierPath(roundedRect: NSRect(x: 1.5, y: 1.5, width: 25, height: 22), xRadius: 5, yRadius: 5)
            frame.lineWidth = 1.8
            frame.stroke()
            let trace = NSBezierPath()
            trace.move(to: NSPoint(x: 5, y: 10))
            for point in [NSPoint(x: 9, y: 10), NSPoint(x: 12, y: 15), NSPoint(x: 16, y: 8),
                          NSPoint(x: 19, y: 13), NSPoint(x: 23, y: 13)] { trace.line(to: point) }
            trace.lineWidth = 1.8
            trace.lineJoinStyle = .round
            trace.stroke()
            return true
        }
        image.isTemplate = true
        return image
    }

    private static func today() -> String {
        let format = DateFormatter()
        format.dateFormat = "yyyy-MM-dd"
        format.timeZone = .current
        return format.string(from: Date())
    }

    /// Daily cleanup: the in-app journal and the log file start empty each day.
    /// Yesterday's file is kept as KillSwitch-previous-day.log (one day back, for diagnostics).
    private func rollDayIfNeeded() {
        let day = Self.today()
        let stored = UserDefaults.standard.string(forKey: Self.dayKey)
        guard stored != day else { return }
        UserDefaults.standard.set(day, forKey: Self.dayKey)
        guard stored != nil else { return }
        let files = FileManager.default
        let folder = Self.logURL.deletingLastPathComponent()
        let previous = folder.appendingPathComponent("KillSwitch-previous-day.log")
        try? files.removeItem(at: previous)
        try? files.moveItem(at: Self.logURL, to: previous)
        try? files.removeItem(at: Self.logURL.appendingPathExtension("1"))
        entries = []
        UserDefaults.standard.set(entries, forKey: Self.key)
        let line = clock.string(from: Date()) + "  log_rotated day=\(day) previous_day_file=[\(previous.path)]"
        entries.append(line)
        Self.appendToFile(line)
        UserDefaults.standard.set(entries, forKey: Self.key)
        render()
    }

    func record(_ message: String) {
        rollDayIfNeeded()
        let line = clock.string(from: Date()) + "  " + message
        entries.append(line)
        Self.appendToFile(line)
        entries = Array(entries.suffix(Self.limit))
        UserDefaults.standard.set(entries, forKey: Self.key)
        render()
    }

    private static func appendToFile(_ line: String) {
        let url = logURL
        let files = FileManager.default
        try? files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Keep at most two files of about 2 MB each.
        let attributes = try? files.attributesOfItem(atPath: url.path)
        if let size = attributes?[.size] as? Int, size > 2_000_000 {
            let previous = url.appendingPathExtension("1")
            try? files.removeItem(at: previous)
            try? files.moveItem(at: url, to: previous)
        }
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: url)
        }
    }

    private func render() {
        guard let text = logScroll.documentView as? NSTextView else { return }
        text.string = entries.reversed().joined(separator: "\n\n")
    }

    private enum Page { case home, settings, journal, stats, apps }

    private func show(_ page: Page) {
        dashboard.isHidden = page != .home
        settingsScroll.isHidden = page != .settings
        logScroll.isHidden = page != .journal
        logCard.isHidden = page != .journal
        statsScroll.isHidden = page != .stats
        appsScroll.isHidden = page != .apps
        if page == .apps { onShowApps() }
        if page == .stats { showStatsContent() }
        exportButton.isHidden = page != .journal
        heading.isHidden = page == .home
        switch page {
        case .journal: heading.stringValue = L("Журнал")
        case .stats: heading.stringValue = L("Статистика")
        case .apps: heading.stringValue = L("Приложения")
        default: heading.stringValue = L("Настройки")
        }
        let active: NSButton
        switch page {
        case .home: active = home
        case .settings: active = gear
        case .journal: active = journal
        case .stats: active = stats
        case .apps: active = apps
        }
        moveMarker(to: active)
        for button in [home, apps, gear, journal, stats] {
            let selected = button === active
            button.setAccessibilityValue(selected ? 1 : 0)
        }
    }

    /// Builds the statistics cards fresh each time the page opens.
    private func showStatsContent() {
        let document = FlippedDocument()
        let content = statsPage()
        content.translatesAutoresizingMaskIntoConstraints = false
        document.addSubview(content)
        document.translatesAutoresizingMaskIntoConstraints = false
        statsScroll.documentView = document
        let clip = statsScroll.contentView
        NSLayoutConstraint.activate([
            document.leadingAnchor.constraint(equalTo: clip.leadingAnchor),
            document.trailingAnchor.constraint(equalTo: clip.trailingAnchor),
            document.topAnchor.constraint(equalTo: clip.topAnchor),
            document.widthAnchor.constraint(equalTo: clip.widthAnchor),
            content.leadingAnchor.constraint(equalTo: document.leadingAnchor),
            content.trailingAnchor.constraint(equalTo: document.trailingAnchor),
            content.topAnchor.constraint(equalTo: document.topAnchor),
            content.bottomAnchor.constraint(equalTo: document.bottomAnchor),
        ])
    }

    @objc func showHome() { show(.home) }
    @objc func showSettings() { show(.settings) }
    @objc private func showJournal() { show(.journal) }
    @objc func showStats() { show(.stats) }
    @objc func showApps() { show(.apps) }

    override func layout() {
        super.layout()
        if slideTimer == nil, let tab = selectedTab {
            marker.frame = tab.convert(tab.bounds, to: self)
        }
    }

    private func moveMarker(to tab: NSButton) {
        guard selectedTab !== tab else { return }
        layoutSubtreeIfNeeded()
        slideTimer?.invalidate()
        slideTimer = nil
        let from = marker.frame
        let animate = selectedTab != nil && window != nil && from.width > 0 &&
            !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        selectedTab = tab
        guard animate else {
            marker.frame = tab.convert(tab.bounds, to: self)
            return
        }
        let start = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self, weak tab] timer in
            MainActor.assumeIsolated {
                guard let self, let tab else { timer.invalidate(); return }
                let t = min(1, (CACurrentMediaTime() - start) / 0.32)
                let blend = t * t * (3 - 2 * t)
                let end = tab.convert(tab.bounds, to: self)
                self.marker.frame = NSRect(x: from.minX + (end.minX-from.minX)*blend, y: end.minY,
                                           width: from.width + (end.width-from.width)*blend, height: end.height)
                if t >= 1 { timer.invalidate(); self.slideTimer = nil }
            }
        }
        slideTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    static func journalJSON(logURL: URL, fallback: [String], summary: String) throws -> Data {
        var events: [[String: String]] = []
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        func append(_ line: String) {
            if let split = line.range(of: "  "),
               formatter.date(from: String(line[..<split.lowerBound])) != nil {
                events.append(["timestamp": String(line[..<split.lowerBound]),
                               "message": String(line[split.upperBound...])])
            } else if !events.isEmpty {
                events[events.count - 1]["message", default: ""] += "\n" + line
            } else {
                events.append(["message": line])
            }
        }
        for file in [logURL.appendingPathExtension("1"), logURL] where FileManager.default.fileExists(atPath: file.path) {
            let contents = try String(contentsOf: file, encoding: .utf8)
            var lines = contents.components(separatedBy: "\n")
            if lines.last == "" { lines.removeLast() }
            for line in lines { append(line) }
        }
        if events.isEmpty { fallback.forEach(append) }
        return try JSONSerialization.data(withJSONObject: [
            "exportedAt": formatter.string(from: Date()), "summary": summary, "events": events
        ], options: [.prettyPrinted, .sortedKeys])
    }

    @objc private func exportLog() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "KillSwitch-log.json"
        panel.beginSheetModal(for: window) { [weak self] response in
            guard let self, response == .OK, let destination = panel.url else { return }
            do {
                let data = try Self.journalJSON(logURL: Self.logURL, fallback: self.entries, summary: self.summary())
                try data.write(to: destination, options: .atomic)
            } catch {
                NSAlert(error: error).beginSheetModal(for: window)
            }
        }
    }
}

final class SettingsDocument: NSView {
    override var isFlipped: Bool { true }
}

/// Scroll content laid out from the top.
final class FlippedDocument: NSView {
    override var isFlipped: Bool { true }
}
