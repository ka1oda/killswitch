import Darwin
import Foundation

/// The test server can return an address, drop a datagram, or leave a probe unanswered.
private func probeSocket(_ fd: Int32, stun: Bool) -> String {
    let request = stun ? STUN.bindingRequest() : [1]
    guard request.withUnsafeBytes({ write(fd, $0.baseAddress, $0.count) }) == request.count else { return "send failed" }
    var polling = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
    guard poll(&polling, 1, Int32((IPDiagnostics.monitorTimeout * 1000).rounded())) == 1 else { return "timeout" }
    var bytes = [UInt8](repeating: 0, count: 64)
    let count = read(fd, &bytes, bytes.count)
    guard count > 0 else { return "closed" }
    if stun {
        return STUN.mappedIPv4(Array(bytes.prefix(count)), request: request) ?? "invalid STUN response"
    }
    return String(decoding: bytes.prefix(count), as: UTF8.self)
}

@main
enum ConnectionDriver {
    @MainActor static func main() async {
        func trace(_ body: String) -> String {
            IPDiagnostics.result(Data(body.utf8), status: 0, site: .claude)
        }
        precondition(trace("h=claude.ai\nip=80.75.215.99\nloc=GE\n") == "80.75.215.99")
        for bad in ["80.75.215.99", "h=other\nip=80.75.215.99", "h=claude.ai\nip=::1",
                    "h=claude.ai\nip=80.75.215.99\nip=31.10.101.124", "<html>challenge</html>"] {
            precondition(IPDiagnostics.validIP(trace(bad)) == nil)
        }
        let args = CommandLine.arguments
        guard let vpn = VPNProcess(app: URL(fileURLWithPath: args[1])) else { fatalError("invalid fixture") }
        let direct = Int32(args[3])!
        let socks = Int32(args[4])!
        let watch = ConnectionWatch(vpn: vpn, ip: args[2], useSOCKS: true, probe: { viaSOCKS in
            await Task.detached { probeSocket(viaSOCKS ? socks : direct, stun: !viaSOCKS) }.value
        }, verdict: { decision, _ in
            guard let allowed = decision else { return }
            var value: UInt8 = allowed ? 71 : 66
            _ = write(STDOUT_FILENO, &value, 1)
        })
        watch.start()
        watch.networkChanged(available: true)
        let input = Task.detached {
            var value: UInt8 = 0
            while read(STDIN_FILENO, &value, 1) == 1 {
                await watch.networkChanged(available: value == 78)
            }
        }
        await input.value
        watch.stop()
    }
}
