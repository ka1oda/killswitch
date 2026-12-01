import Darwin
import Foundation

struct Instance: Codable, Hashable {
    let pid: Int32
    let seconds: UInt64
    let micros: UInt64
    let executable: String

    static func inspect(_ pid: Int32) -> (instance: Instance, stopped: Bool)? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout.size(ofValue: info))
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size,
              info.pbi_uid == getuid(), pid > 1 else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = path.count
        guard proc_pidpath(pid, &path, UInt32(count)) > 0 else { return nil }
        let instance = Instance(pid: pid, seconds: info.pbi_start_tvsec, micros: info.pbi_start_tvusec,
                                executable: String(cString: path))
        return (instance, info.pbi_status == UInt32(SSTOP))
    }
}

struct GuardError: Error { let message: String }

func userPIDs() throws -> [Int32] {
    let bytes = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), nil, 0)
    guard bytes > 0 else { throw GuardError(message: "process list unavailable") }
    var pids = [Int32](repeating: 0, count: Int(bytes) / 4 + 64)
    let capacity = Int32(pids.count * 4)
    let used = proc_listpids(UInt32(PROC_UID_ONLY), getuid(), &pids, capacity)
    guard used > 0, used < capacity else { throw GuardError(message: "incomplete process list") }
    return Array(pids.prefix(Int(used) / 4))
}


// proc_pidpath reports filesystem paths; Foundation can shorten /private/var to /var.
func physicalPath(_ path: String) -> String? {
    guard let buffer = realpath(path, nil) else { return nil }
    defer { free(buffer) }
    return String(cString: buffer)
}

func executablePrefix(of app: URL) -> String? {
    guard app.pathExtension == "app" else { return nil }
    return physicalPath(app.appendingPathComponent("Contents").path).map { $0 + "/" }
}

/// Parent process of `pid`, or nil when the process is gone or not ours.
func parentPID(_ pid: Int32) -> Int32? {
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout.size(ofValue: info))
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
    return Int32(bitPattern: info.pbi_ppid)
}

/// Executable folder prefix for a path inside an app bundle ("/A.app/Contents/"), or the path itself.
func bundlePrefix(ofExecutable path: String) -> String {
    if let range = path.range(of: ".app/Contents/") { return String(path[..<range.upperBound]) }
    return path
}
