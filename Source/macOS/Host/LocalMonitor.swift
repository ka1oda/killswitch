import AppKit
import Network

@MainActor
final class LocalMonitor {
    var record: (String) -> Void = { _ in }
    var changed: () -> Void = {}
    var onObserved: (_ stun: String?, _ stunCountry: String?, _ trace: TraceResult?) -> Void = { _, _, _ in }
    var onService: (_ name: String, _ host: String, _ result: TraceResult) -> Void = { _, _, _ in }
    var onIPv6: (_ probe: IPv6Probe, _ verdict: Bool?) -> Void = { _, _ in }
    private(set) var worker: Process?
    private(set) var recoveryResult = ""
    private(set) var recovering = false
    /// The guard died and its processes were recovered: the controller may turn protection back on.
    var onRecoveredAfterFailure: (() -> Void)?
    private(set) var armed = false
    private(set) var stopping = false
    private(set) var message = "Локальная защита выключена."
    private var control: FileHandle?
    private var watch: ConnectionWatch?
    private var paths: NWPathMonitor?
    private var sleeping: NSObjectProtocol?
    private var waking: NSObjectProtocol?
    private var lastReport = ""
    private var lastState: UInt8?
    private var appName = ""
    private var lastGuardError = ""
    private var pausedSince: ContinuousClock.Instant?
    private var pauseCause = ""
    /// Short state for the copied-log summary.
    var stateSummary: String {
        if worker == nil { return recovering ? "off (recovery running)" : "off" }
        switch lastState {
        case 71: return "on, permit_active"
        case 80: return "on, processes_paused"
        default: return "on, waiting_for_permit"
        }
    }
    var lastDecision: String { lastReport }
    private var helperURL: URL {
        Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/KillSwitchGuard")
    }

    func start(apps: [URL], vpn: VPNProcess, ip: String, useSOCKS: Bool) {
        guard worker == nil, !recovering, !apps.isEmpty else { return }
        appName = apps.map { $0.deletingPathExtension().lastPathComponent }.joined(separator: ",")
        let process = Process()
        let commands = Pipe()
        let reports = Pipe()
        let errors = Pipe()
        process.executableURL = helperURL
        process.arguments = (vpn.executable.isEmpty ? [] : ["--vpn", vpn.executable]) + apps.map { $0.path }
        process.standardInput = commands
        process.standardOutput = reports
        process.standardError = errors
        process.terminationHandler = { [weak self] child in
            Task { @MainActor in
                // Let the stderr reader deliver the guard's last lines first.
                try? await Task.sleep(for: .milliseconds(150))
                self?.finished(child, detail: self?.lastGuardError ?? "")
            }
        }
        lastGuardError = ""
        let errorReader = errors.fileHandleForReading
        Task.detached { [weak self] in
            do {
                for try await line in errorReader.bytes.lines { await self?.guardLine(line) }
            } catch {}
        }
        do { try process.run() }
        catch {
            record("guard_launch_failed domain=\((error as NSError).domain) code=\((error as NSError).code) path=\(helperURL.path)")
            message = error.localizedDescription; changed(); return
        }
        record("guard_started pid=\(process.processIdentifier)")
        worker = process
        control = commands.fileHandleForWriting
        message = "Запускаем локальную защиту…"
        lastState = nil
        lastReport = ""
        changed()
        let reader = reports.fileHandleForReading
        Task.detached { [weak self] in
            while let data = try? reader.read(upToCount: 1), let byte = data.first {
                await self?.reported(byte, from: process)
            }
        }
        let observer = ConnectionWatch(vpn: vpn, ip: ip, useSOCKS: useSOCKS) { [weak self] decision, report in
            guard let self, self.worker === process, !self.stopping else { return }
            let updated = self.lastReport != report
            if updated {
                let tag = decision == true ? "allow" : (decision == false ? "hold" : "no_answer")
                self.record(report + " decision=" + tag)
            }
            self.lastReport = report
            if let allowed = decision { self.send(allowed ? 71 : 66) }
            if updated, let state = self.lastState, state != 71 { self.reported(state, from: process) }
        }
        observer.event = { [weak self] line in self?.record(line) }
        observer.observed = { [weak self] stun, country, trace in self?.onObserved(stun, country, trace) }
        observer.serviceObserved = { [weak self] name, host, result in self?.onService(name, host, result) }
        observer.ipv6Observed = { [weak self] probe, verdict in self?.onIPv6(probe, verdict) }
        var services: [AIService] = []
        for app in apps {
            let name = app.deletingPathExtension().lastPathComponent
            guard let service = AIService.forApp(app) else {
                record("service_check_unavailable app=\(name) (unknown service; general checks only)")
                continue
            }
            if service.hosts.isEmpty {
                record("service_check_unavailable app=\(name) service=\(service.name) (the service does not report the client IP; general checks only)")
            } else if !services.contains(service) {
                services.append(service)
                record("service_check_enabled app=\(name) service=\(service.name) hosts=[\(service.hosts.joined(separator: ","))] interval=15s")
            }
        }
        observer.services = services
        watch = observer
        observer.start()
        let monitor = NWPathMonitor()
        paths = monitor
        monitor.pathUpdateHandler = { [weak observer] path in
            Task { @MainActor in observer?.networkChanged(available: path.status == .satisfied) }
        }
        monitor.start(queue: .main)
        let notifications = NSWorkspace.shared.notificationCenter
        sleeping = notifications.addObserver(forName: NSWorkspace.willSleepNotification,
            object: nil, queue: .main) { [weak observer] _ in
                MainActor.assumeIsolated { observer?.networkChanged(available: false) }
            }
        waking = notifications.addObserver(forName: NSWorkspace.didWakeNotification,
            object: nil, queue: .main) { [weak observer] _ in
                MainActor.assumeIsolated { observer?.networkChanged(available: monitor.currentPath.status == .satisfied) }
            }
    }

    private func guardLine(_ line: String) {
        let text = String(line.prefix(1000))
        if text.hasPrefix("LocalGuard:") { lastGuardError = text }
        record("guard_event " + text)
    }

    private var currentReason: String {
        lastReport.split(separator: " ").first.map(String.init) ?? "reason=unknown"
    }

    private func endPause(cause: String) {
        guard let start = pausedSince else { return }
        let ms = start.duration(to: .now).components
        let total = ms.seconds * 1000 + ms.attoseconds / 1_000_000_000_000_000
        record("pause_ended duration_ms=\(total) paused_by=[\(pauseCause)] ended_by=\(cause)")
        PauseHistory.append(PauseRecord(end: Date(), ms: Int(total), cause: pauseCause, ended: cause, app: appName))
        pausedSince = nil
    }

    private func reported(_ byte: UInt8, from process: Process) {
        guard process === worker, !stopping else { return }
        if byte == 80 && pausedSince == nil {
            pausedSince = .now
            pauseCause = currentReason
        } else if byte == 71 {
            endPause(cause: "permit")
        }
        if lastState != byte {
            let state = byte == 71 ? "permit_active" : (byte == 80 ? "processes_paused" : "waiting_for_permit")
            record("guard_state=" + state + " app=" + appName + " pid=" + String(process.processIdentifier))
        }
        lastState = byte
        armed = true
        switch byte {
        case 71: message = "Контроль включён. VPN запущен, IP проверочного запроса разрешён."
        case 80: message = "Контроль включён. Процессы приложения на паузе."
        default: message = "Контроль включён. Ожидаем разрешённый IP. Новые процессы приложения будут приостановлены."
        }
        if byte != 71 && !lastReport.isEmpty { message += "\n" + lastReport.components(separatedBy: "\n")[0] }
        changed()
    }

    private func send(_ byte: UInt8) {
        do { try control?.write(contentsOf: Data([byte])) }
        catch { record("guard_control_write_failed code=\((error as NSError).code)"); stop() }
    }

    func stop() {
        guard worker != nil, !stopping else { return }
        endPause(cause: "protection_off")
        record("guard_stopping")
        stopping = true
        armed = false
        message = "Выключаем контроль и возобновляем процессы…"
        closeControl()
        changed()
    }

    private func closeControl() {
        paths?.cancel()
        paths = nil
        watch?.stop()
        watch = nil
        if let sleeping { NSWorkspace.shared.notificationCenter.removeObserver(sleeping) }
        sleeping = nil
        if let waking { NSWorkspace.shared.notificationCenter.removeObserver(waking) }
        waking = nil
        try? control?.close()
        control = nil
    }

    private func finished(_ process: Process, detail: String) {
        guard process === worker else { return }
        closeControl()
        endPause(cause: "guard_exited")
        worker = nil
        armed = false
        stopping = false
        record("guard_exited status=\(process.terminationStatus) detail=[\(detail)]")
        switch process.terminationStatus {
        case 0: message = "Локальная защита выключена."
        case 3: message = "Контроль уже запущен в другой копии Kill Switch."
        default: message = "Фоновый процесс завершился (код " + String(process.terminationStatus) + "). " + detail
        }
        changed()
        if process.terminationStatus != 0 && process.terminationStatus != 3 { recover(afterFailure: true) }
    }

    func recover(afterFailure: Bool = false, userRequested: Bool = false) {
        guard !recovering, worker == nil else { return }
        record("recovery_started manual=\(userRequested)")
        recovering = true
        if userRequested { recoveryResult = "Проверяем приостановленные процессы…" }
        changed()
        let recovery = Process()
        recovery.executableURL = helperURL
        recovery.arguments = ["--recover"]
        let report = Pipe()
        recovery.standardOutput = report
        recovery.terminationHandler = { [weak self] process in
            Task { @MainActor in
                guard let self else { return }
                self.recovering = false
                let bytes = report.fileHandleForReading.readDataToEndOfFile()
                let count = Int(String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
                let resumed = count.map(String.init) ?? "?"
                self.record("recovery_finished status=\(process.terminationStatus) resumed=\(resumed)")
                if userRequested {
                    if process.terminationStatus == 0, let count {
                        self.recoveryResult = count == 0 ? "Приостановленных Kill Switch процессов нет." : "Возобновлено процессов: " + String(count)
                    } else if process.terminationStatus == 3 {
                        self.recoveryResult = "Контроль работает в другой копии Kill Switch."
                    } else { self.recoveryResult = "Не удалось восстановить все процессы." }
                }
                if process.terminationStatus == 0 && afterFailure, let restart = self.onRecoveredAfterFailure {
                    self.changed()
                    restart()
                    return
                }
                if process.terminationStatus == 0 && !afterFailure {
                    self.message = "Локальная защита выключена."
                } else if process.terminationStatus == 0 {
                    self.message = "Ошибка локального контроля. Выполнено восстановление. Можно включить повторно."
                } else if process.terminationStatus == 3 {
                    self.message = "Контроль уже запущен в другой копии Kill Switch."
                } else if process.terminationStatus != 0 {
                    self.message = "Не удалось восстановить процессы. Повторите восстановление в настройках."
                }
                self.changed()
            }
        }
        do { try recovery.run() } catch { record("recovery_launch_failed code=\((error as NSError).code)"); recovering = false; message = error.localizedDescription; if userRequested { recoveryResult = message }; changed() }
    }
}

struct PauseRecord: Codable {
    let end: Date
    let ms: Int
    /// Decision reason that started the pause, e.g. "reason=stun_unavailable".
    let cause: String
    let ended: String
    let app: String
}

/// Pause history for the statistics page (last 2000 pauses).
enum PauseHistory {
    private static let key = "PauseHistory"

    static func load() -> [PauseRecord] {
        guard let data = UserDefaults.standard.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([PauseRecord].self, from: data)) ?? []
    }

    static func append(_ record: PauseRecord) {
        var all = load()
        all.append(record)
        if all.count > 2000 { all.removeFirst(all.count - 2000) }
        if let data = try? JSONEncoder().encode(all) { UserDefaults.standard.set(data, forKey: key) }
    }

    static func clear() { UserDefaults.standard.removeObject(forKey: key) }

    /// Plain-language group for a decision reason.
    static func group(_ cause: String) -> String {
        let reason = cause.hasPrefix("reason=") ? String(cause.dropFirst(7)) : cause
        switch reason {
        case "stun_unavailable", "probe_unavailable", "stale_probe": return "VPN не отвечал"
        case "probe_pending": return "Смена сети или VPN"
        case "network_unavailable": return "Нет сети / сон"
        case "vpn_process_unavailable": return "VPN закрыт"
        case "ipv4_mismatch", "country_mismatch", "https_ipv4_mismatch", "socks_ipv4_mismatch": return "Чужой IP или страна"
        case "service_ip_mismatch": return "Сервис видит чужой IP"
        case "ipv6_leak": return "Утечка через IPv6"
        case "country_unknown": return "Страна не определена"
        case "initializing": return "Включение защиты"
        default: return reason
        }
    }

    static func render() -> NSAttributedString {
        let records = load()
        let text = NSMutableAttributedString()
        let body = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let head = NSFont.systemFont(ofSize: 15, weight: .semibold)
        func line(_ value: String, _ font: NSFont? = nil, _ color: NSColor = .labelColor) {
            text.append(NSAttributedString(string: value + "\n", attributes: [.font: font ?? body, .foregroundColor: color]))
        }
        func seconds(_ ms: Int) -> String { String(format: "%.1f с", Double(ms) / 1000) }
        func summary(_ items: [PauseRecord]) -> String {
            guard !items.isEmpty else { return "пауз не было" }
            let total = items.reduce(0) { $0 + $1.ms }
            return "\(items.count) пауз · всего \(seconds(total)) · самая длинная \(seconds(items.map { $0.ms }.max() ?? 0))"
                + " · в среднем \(seconds(total / items.count))"
        }
        let calendar = Calendar.current
        let today = records.filter { calendar.isDateInToday($0.end) }
        let weekStart = calendar.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        let week = records.filter { $0.end >= weekStart }

        line("Сегодня", head)
        line(summary(today))
        line("")
        line("7 дней", head)
        line(summary(week))
        line("")
        line("Причины пауз за 7 дней", head)
        if week.isEmpty { line("—", body, .secondaryLabelColor) }
        var groups: [String: (count: Int, ms: Int)] = [:]
        for item in week {
            let name = group(item.cause)
            groups[name] = ((groups[name]?.count ?? 0) + 1, (groups[name]?.ms ?? 0) + item.ms)
        }
        for (name, value) in groups.sorted(by: { $0.value.ms > $1.value.ms }) {
            let padded = name.padding(toLength: max(name.count, 26), withPad: " ", startingAt: 0)
            line("\(padded) \(value.count) × · \(seconds(value.ms))")
        }
        line("")
        line("Последние паузы", head)
        if records.isEmpty { line("Пока пусто. Паузы появятся здесь, когда защита сработает.", body, .secondaryLabelColor) }
        let format = DateFormatter()
        format.dateFormat = "dd.MM HH:mm:ss"
        for item in records.suffix(30).reversed() {
            line("\(format.string(from: item.end))  \(seconds(item.ms).padding(toLength: 8, withPad: " ", startingAt: 0))  \(group(item.cause)) · \(item.app)")
        }
        if let first = records.first {
            line("")
            line("Всего в истории: \(records.count) пауз с \(format.string(from: first.end))", body, .secondaryLabelColor)
        }
        return text
    }
}
