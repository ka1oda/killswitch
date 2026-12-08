import Darwin
import Foundation

/// One event line for the host log. stderr is unbuffered and read line by line by the host.
func report(_ line: String) { fputs(line + "\n", stderr) }

private func label(_ instance: Instance) -> String {
    "\(instance.pid):" + URL(fileURLWithPath: instance.executable).lastPathComponent
}

// Only this process sends signals. Closing the host pipe releases its stops.
final class Pauses {
    let journal: URL
    var held: Set<Instance>
    init(directory: URL) throws {
        journal = directory.appendingPathComponent("paused.json")
        if FileManager.default.fileExists(atPath: journal.path) {
            held = try JSONDecoder().decode(Set<Instance>.self, from: Data(contentsOf: journal))
        } else { held = [] }
    }

    func persist() throws {
        try JSONEncoder().encode(held).write(to: journal, options: .atomic)
    }

    /// Pauses every process of the selected apps and everything they started (extensions, their own
    /// binaries, terminals and the commands in them). Never pauses the VPN or Kill Switch itself.
    func pause(inside prefixes: [String], excluding excluded: [String] = []) throws {
        var stopped: [String] = []
        let pids = try userPIDs()
        var parent: [Int32: Int32] = [:]
        var infos: [Int32: (instance: Instance, stopped: Bool)] = [:]
        for pid in pids {
            if let up = parentPID(pid) { parent[pid] = up }
            if let info = Instance.inspect(pid) { infos[pid] = info }
        }
        // Kept running with everything below them: the VPN (even when a selected app such as
        // a terminal in VS Code started it), this helper and the Kill Switch window above it.
        var keep: Set<Int32> = []
        for (pid, info) in infos where excluded.contains(where: { info.instance.executable.hasPrefix($0) || info.instance.executable == $0 }) {
            keep.insert(pid)
        }
        var chain: Int32? = getpid()
        var steps = 0
        while let current = chain, current > 1, steps < 64 {
            keep.insert(current)
            chain = parent[current] ?? parentPID(current)
            steps += 1
        }
        var targets = Set(infos.filter { entry in
            !keep.contains(entry.key) && prefixes.contains { entry.value.instance.executable.hasPrefix($0) }
        }.keys)
        let roots = targets
        // Descendants: anything a process of a selected app started, at any depth.
        var grew = true
        while grew {
            grew = false
            for pid in pids where !targets.contains(pid) && !keep.contains(pid) && infos[pid] != nil {
                if let up = parent[pid], targets.contains(up) { targets.insert(pid); grew = true }
            }
        }
        for pid in targets.sorted() {
            guard let current = infos[pid], !current.stopped else { continue }
            let instance = current.instance
            // Record ownership before STOP so an interrupted worker can be recovered.
            if held.insert(instance).inserted { try persist() }
            guard let latest = Instance.inspect(pid), latest.instance == instance else { continue }
            if kill(pid, SIGSTOP) != 0 {
                let code = errno
                held.remove(instance)
                try persist()
                if code == ESRCH { continue }
                // One process macOS will not let us stop (e.g. a privileged helper) must not end protection.
                report("pause_failed pid=\(pid) errno=\(code) exe=[\(instance.executable)]")
                continue
            }
            stopped.append(label(instance) + (roots.contains(pid) ? "" : "(child)"))
        }
        if !stopped.isEmpty { report("paused count=\(stopped.count) processes=[\(stopped.joined(separator: " "))]") }
    }

    /// Resume attempts per process that could not be confirmed yet.
    private var attempts: [Instance: Int] = [:]

    /// Resumes everything held. Never throws for a single stubborn process: a process that has exited
    /// (or became a zombie, so its metadata can no longer be read) is simply forgotten, and one that
    /// refuses SIGCONT is retried a few times, then dropped with a log line. Before, either case ended
    /// the guard with "resume incomplete" and turned protection off.
    @discardableResult
    func release() throws -> Int {
        guard !held.isEmpty else { return 0 }
        var resumed = 0
        var names: [String] = []
        var pending = Set<Instance>()
        for item in held {
            if let current = Instance.inspect(item.pid) {
                guard current.instance == item else { continue } // PID reused: not ours any more
                if kill(item.pid, SIGCONT) == 0 {
                    if current.stopped { resumed += 1; names.append(label(item)) }
                } else if errno != ESRCH {
                    let code = errno
                    let tries = (attempts[item] ?? 0) + 1
                    attempts[item] = tries
                    if tries < 20 { pending.insert(item) }
                    if tries == 1 || tries == 20 {
                        report("resume_failed pid=\(item.pid) errno=\(code) attempt=\(tries) exe=[\(item.executable)]" + (tries == 20 ? " given_up" : ""))
                    }
                }
            } else if kill(item.pid, 0) == 0 {
                // Exists but unreadable (zombie, or exiting): wake it anyway — SIGCONT is harmless — and forget it.
                _ = kill(item.pid, SIGCONT)
                report("resume_unverified pid=\(item.pid) reason=metadata_unavailable")
            }
        }
        for item in held where !pending.contains(item) { attempts[item] = nil }
        held = pending
        try persist()
        if resumed > 0 { report("resumed count=\(resumed) processes=[\(names.joined(separator: " "))]") }
        return resumed
    }
}

/// All selected applications share one permit: they are paused and resumed together.
func supervise(_ pauses: Pauses, roots: [URL], excluded: [String] = []) throws {
    var prefixes: [String] = []
    for root in roots {
        guard let prefix = executablePrefix(of: root) else {
            throw GuardError(message: "application moved or unavailable: \(root.path)")
        }
        guard root.pathExtension == "app", Bundle(url: root)?.executableURL != nil,
              let own = Instance.inspect(getpid()), !own.instance.executable.hasPrefix(prefix) else {
            throw GuardError(message: "invalid target: \(root.path)")
        }
        prefixes.append(prefix)
    }
    var validUntil: ContinuousClock.Instant?
    var previous: UInt8 = 0
    var input = pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0)
    while true {
        let events = poll(&input, 1, 100)
        if events < 0 && errno == EINTR { continue }
        guard events >= 0 else { throw GuardError(message: "control pipe error") }
        if input.revents & Int16(POLLHUP | POLLERR | POLLNVAL) != 0 { return }
        if input.revents & Int16(POLLIN) != 0 {
            var buffer = [UInt8](repeating: 0, count: 128)
            let count = read(STDIN_FILENO, &buffer, 128)
            guard count > 0 else { return }
            // A permit expires if the UI stops producing fresh checks.
            validUntil = buffer.prefix(count).allSatisfy { $0 == 71 }
                ? ContinuousClock.now.advanced(by: .milliseconds(6000)) : nil
        }
        let permitted = validUntil.map { ContinuousClock.now < $0 } ?? false
        if permitted { try pauses.release() } else { try pauses.pause(inside: prefixes, excluding: excluded) }
        var state: UInt8 = permitted ? 71 : (pauses.held.isEmpty ? 87 : 80)
        if state != previous {
            guard write(STDOUT_FILENO, &state, 1) == 1 else { return }
            previous = state
        }
    }
}

func run() throws -> Int32 {
    var args = Array(CommandLine.arguments.dropFirst())
    // --vpn <executable>: never pause the VPN, even when a selected app started it.
    var excluded: [String] = []
    while let flag = args.firstIndex(of: "--vpn") {
        guard flag + 1 < args.count else { return 2 }
        excluded.append(bundlePrefix(ofExecutable: args[flag + 1]))
        args.removeSubrange(flag...(flag + 1))
    }
    guard !args.isEmpty else { return 2 }
    let recovering = args == ["--recover"]
    if !recovering && args.contains("--recover") { return 2 }
    let dir = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                          appropriateFor: nil, create: true)
        .appendingPathComponent("dev.killswitch.prototype/LocalGuard")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                           attributes: [.posixPermissions: 0o700])
    let fd = open(dir.appendingPathComponent("guard.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard fd >= 0 else { throw GuardError(message: "cannot open recovery lock") }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return 3 }
    let pauses = try Pauses(directory: dir)
    let recovered = try pauses.release()
    if recovering { print(recovered) }
    if !recovering {
        do { try supervise(pauses, roots: args.map { URL(fileURLWithPath: $0) }, excluded: excluded) }
        catch { try pauses.release(); throw error }
        try pauses.release()
    }
    return 0
}

signal(SIGPIPE, SIG_IGN)
do { exit(try run()) }
catch { fputs("LocalGuard: " + String(describing: error) + "\n", stderr); exit(1) }
