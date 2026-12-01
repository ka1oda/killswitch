import Foundation

enum AppConnections {
    static func sample(app: URL) -> String {
        guard let prefix = executablePrefix(of: app) else {
            return "Selected application unavailable: " + app.path
        }
        let instances: [Instance]
        do {
            instances = try userPIDs().compactMap { Instance.inspect($0)?.instance }
                .filter { $0.executable.hasPrefix(prefix) || physicalPath($0.executable)?.hasPrefix(prefix) == true }
        } catch {
            return "Could not enumerate user processes."
        }
        guard !instances.isEmpty else {
            return "No running processes for selected application: " + app.path
        }

        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = ["-n", "-L", "3", "-s", "1", "-J", "interface,state"] +
            instances.flatMap { ["-p", String($0.pid)] }
        process.standardOutput = output
        process.standardError = output
        do { try process.run() } catch { return "nettop launch error domain=\((error as NSError).domain) code=\((error as NSError).code)" }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        guard process.terminationStatus == 0 else {
            return "nettop exited with code " + String(process.terminationStatus) + ": " + String(text.prefix(320))
        }
        // Discard rows for processes that ended or whose PID was reused during sampling.
        let stable = instances.filter { Instance.inspect($0.pid)?.instance == $0 }
        let byPID = Dictionary(uniqueKeysWithValues: stable.map { ($0.pid, $0.executable) })
        let rows = connections(in: text, processes: byPID)
        var report = ["Matched processes: " + String(instances.count) + " · " + app.lastPathComponent]
        if rows.isEmpty {
            report.append("No matching connections in three samples. Repeat while the application makes a network request.")
        } else {
            report += rows
        }
        report.append("Socket peers and local interfaces do not identify the public egress IP.")
        return report.joined(separator: "\n")
    }

    static func connections(in text: String, processes: [Int32: String]) -> [String] {
        var owner: String?
        var rows = Set<String>()
        for line in text.components(separatedBy: .newlines) {
            // nettop prefixes records with a timestamp, then a process or socket, then the selected columns.
            let fields = line.components(separatedBy: ",").map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines)
            }
            if let index = fields.firstIndex(where: { field in
                ["tcp4 ", "tcp6 ", "udp4 ", "udp6 "].contains { field.lowercased().hasPrefix($0) }
            }) {
                guard let owner else { continue }
                let interface = fields.indices.contains(index + 1) ? fields[index + 1] : ""
                let state = fields.indices.contains(index + 2) ? fields[index + 2] : ""
                let name = interface.isEmpty ? "unknown interface" : interface
                rows.insert(owner + " · " + fields[index] + " · " + name + (state.isEmpty ? "" : " · " + state))
            } else {
                owner = nil
                for field in fields {
                    guard let dot = field.lastIndex(of: "."), let pid = Int32(field[field.index(after: dot)...]),
                          let executable = processes[pid] else { continue }
                    owner = URL(fileURLWithPath: executable).lastPathComponent + " (" + String(pid) + ")"
                    break
                }
            }
        }
        return rows.sorted()
    }
}
