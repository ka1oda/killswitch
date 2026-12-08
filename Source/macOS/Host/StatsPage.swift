import AppKit

/// Statistics page in the same glass style as the main screen (and the Windows version):
/// today / last 7 days, pause causes and the latest pauses as rows.
@MainActor
enum StatsPage {
    static func build() -> NSView {
        let records = PauseHistory.load()
        let calendar = Calendar.current
        let today = records.filter { calendar.isDateInToday($0.end) }
        let weekStart = calendar.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let week = records.filter { $0.end >= weekStart }

        let hint = NSTextField(wrappingLabelWithString: L("Сколько раз и почему приложения ставились на паузу. История хранится только на этом Mac."))
        hint.textColor = .secondaryLabelColor

        let summaries = NSStackView(views: [card(L("Сегодня"), [summary(today)]), card(L("За 7 дней"), [summary(week)])])
        summaries.distribution = .fillEqually
        summaries.alignment = .top
        summaries.spacing = 12

        var causeRows: [NSView] = []
        var groups: [String: (count: Int, ms: Int)] = [:]
        for item in week {
            let name = PauseHistory.group(item.cause)
            groups[name] = ((groups[name]?.count ?? 0) + 1, (groups[name]?.ms ?? 0) + item.ms)
        }
        for (name, value) in groups.sorted(by: { $0.value.count > $1.value.count }) {
            let share = week.isEmpty ? 0 : Int((Double(value.count) * 100 / Double(week.count)).rounded())
            causeRows.append(row("exclamationmark.triangle", name, "\(value.count) × · " + duration(value.ms), "\(share)%", .systemOrange))
        }
        if week.isEmpty { causeRows.append(note(L("Пауз за неделю не было."))) }

        let format = DateFormatter()
        format.dateFormat = "dd.MM HH:mm:ss"
        var recentRows: [NSView] = []
        for item in records.suffix(30).reversed() {
            let color: NSColor = item.ms > 10_000 ? .systemRed : item.ms > 2_000 ? .systemOrange : SwitchFace.mint
            recentRows.append(row("clock", format.string(from: item.end), PauseHistory.group(item.cause) + " · " + item.app,
                                  duration(item.ms), color))
        }
        if records.isEmpty { recentRows.append(note(L("Пока пусто."))) }

        let stack = NSStackView(views: [hint, summaries, card(L("Причины пауз за 7 дней"), causeRows), card(L("Последние паузы"), recentRows)])
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 12
        stack.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 16, right: 8)
        // Every block spans the full width (left aligned), like the Windows version.
        for view in stack.arrangedSubviews {
            view.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -16).isActive = true
        }
        hint.alignment = .left
        return stack
    }

    static func duration(_ ms: Int) -> String {
        if ms < 1000 { return "\(ms) " + L("мс") }
        if ms < 60_000 { return String(format: "%.1f ", Double(ms) / 1000) + L("с") }
        let seconds = ms / 1000
        return seconds >= 3600 ? String(format: "%d:%02d:%02d", seconds / 3600, seconds / 60 % 60, seconds % 60)
                               : String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private static func summary(_ items: [PauseRecord]) -> NSView {
        guard !items.isEmpty else { return note(L("Пауз не было.")) }
        let total = items.reduce(0) { $0 + $1.ms }
        let lines = [
            (L("Пауз:"), "\(items.count)"),
            (L("Всего:"), duration(total)),
            (L("Самая долгая:"), duration(items.map(\.ms).max() ?? 0)),
            (L("В среднем:"), duration(total / items.count)),
        ]
        let views = lines.map { name, value -> NSView in
            let label = NSTextField(labelWithString: name)
            label.textColor = .secondaryLabelColor
            label.font = .systemFont(ofSize: 14)
            let number = NSTextField(labelWithString: value)
            number.font = .monospacedDigitSystemFont(ofSize: 14, weight: .semibold)
            let line = NSStackView(views: [label, NSView(), number])
            return line
        }
        let stack = NSStackView(views: views)
        stack.orientation = .vertical
        stack.alignment = .width
        stack.spacing = 6
        return stack
    }

    private static func note(_ text: String) -> NSView {
        let label = NSTextField(wrappingLabelWithString: text)
        label.textColor = .secondaryLabelColor
        return label
    }

    /// A glass card with a title and content rows.
    private static func card(_ title: String, _ content: [NSView]) -> NSView {
        let panel = GlassPanel()
        let heading = NSTextField(labelWithString: title)
        heading.font = .systemFont(ofSize: 13, weight: .semibold)
        heading.alignment = .left
        let body = NSStackView(views: [heading] + content)
        body.orientation = .vertical
        body.alignment = .width
        body.spacing = 7
        body.translatesAutoresizingMaskIntoConstraints = false
        panel.addSubview(body)
        NSLayoutConstraint.activate([
            body.leadingAnchor.constraint(equalTo: panel.leadingAnchor, constant: 14),
            body.trailingAnchor.constraint(equalTo: panel.trailingAnchor, constant: -14),
            body.topAnchor.constraint(equalTo: panel.topAnchor, constant: 11),
            body.bottomAnchor.constraint(equalTo: panel.bottomAnchor, constant: -13),
        ])
        return panel
    }

    /// One line in the style of «Какой IP видят приложения»: icon, name, value, coloured badge.
    private static func row(_ symbol: String, _ name: String, _ value: String, _ status: String, _ color: NSColor) -> NSView {
        let icon = NSImageView()
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .semibold))
        icon.contentTintColor = SwitchFace.mint
        icon.widthAnchor.constraint(equalToConstant: 22).isActive = true
        let label = NSTextField(labelWithString: name)
        label.font = .monospacedDigitSystemFont(ofSize: 13, weight: .semibold)
        label.lineBreakMode = .byTruncatingTail
        label.widthAnchor.constraint(equalToConstant: 170).isActive = true
        let detail = NSTextField(labelWithString: value)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingTail
        detail.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let badge = NSTextField(labelWithString: status)
        badge.textColor = color
        badge.alignment = .center
        badge.wantsLayer = true
        badge.layer?.cornerRadius = 5
        badge.layer?.backgroundColor = color.withAlphaComponent(0.13).cgColor
        badge.widthAnchor.constraint(greaterThanOrEqualToConstant: badge.intrinsicContentSize.width + 14).isActive = true
        let line = NSStackView(views: [icon, label, detail, NSView(), badge])
        line.edgeInsets = NSEdgeInsets(top: 0, left: 8, bottom: 0, right: 8)
        line.wantsLayer = true
        line.layer?.cornerRadius = 8
        line.layer?.backgroundColor = NSColor.white.withAlphaComponent(0.034).cgColor
        line.layer?.borderColor = NSColor.white.withAlphaComponent(0.16).cgColor
        line.layer?.borderWidth = 0.65
        line.heightAnchor.constraint(equalToConstant: 28).isActive = true
        return line
    }
}
