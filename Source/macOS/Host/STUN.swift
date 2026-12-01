import Foundation
import Network

enum STUN {
    static let host = "stun.l.google.com"
    static let port: UInt16 = 19302
    static var endpoint: String { "\(host):\(port)" }
    private static let cookie: [UInt8] = [0x21, 0x12, 0xa4, 0x42]

    static func bindingRequest() -> [UInt8] {
        [0, 1, 0, 0] + cookie + (0..<12).map { _ in UInt8.random(in: .min ... .max) }
    }

    static func mappedIPv4(_ bytes: [UInt8], request: [UInt8]) -> String? {
        guard request.count == 20, bytes.count >= 20, bytes[0] == 1, bytes[1] == 1,
              bytes[4..<20] == request[4..<20] else { return nil }
        func word(_ offset: Int) -> Int { Int(bytes[offset]) << 8 | Int(bytes[offset + 1]) }
        let size = word(2)
        guard size % 4 == 0, size == bytes.count - 20 else { return nil }
        var offset = 20
        var ip: String?
        while offset < bytes.count {
            let tag = word(offset)
            let length = word(offset + 2)
            let value = offset + 4
            let end = value + ((length + 3) & ~3)
            guard end <= bytes.count else { return nil }
            if tag == 0x0020 {
                guard ip == nil, length == 8, bytes[value + 1] == 1 else { return nil }
                ip = cookie.indices.map { String(bytes[value + 4 + $0] ^ cookie[$0]) }.joined(separator: ".")
            }
            offset = end
        }
        return ip
    }

    @MainActor static func measure(timeout: TimeInterval = 2,
                                   server: NWEndpoint.Host = NWEndpoint.Host(STUN.host),
                                   port: NWEndpoint.Port = NWEndpoint.Port(rawValue: STUN.port)!) async -> String {
        let exchange = BindingExchange(server: server, port: port)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { continuation.resume(returning: "cancelled"); return }
                exchange.start(timeout: timeout, continuation: continuation)
            }
        } onCancel: {
            Task { @MainActor in exchange.finish("cancelled") }
        }
    }
}

/// All state changes, including timeout and cancellation, are serialized on the main queue.
/// Network.framework handles DNS and UDP asynchronously within the same deadline.
/// UDP has no delivery guarantee, so the same request (same transaction ID) is resent
/// every `resendInterval` until a reply arrives or the deadline passes.
private final class BindingExchange: @unchecked Sendable {
    static let resendInterval: TimeInterval = 0.3
    private let connection: NWConnection
    private let request = STUN.bindingRequest()
    private var reply: CheckedContinuation<String, Never>?
    private var deadline: DispatchWorkItem?
    private var sent = 0
    private var waitingReason = ""

    init(server: NWEndpoint.Host, port: NWEndpoint.Port) {
        let options = NWParameters.udp
        let ip = options.defaultProtocolStack.internetProtocol as! NWProtocolIP.Options
        ip.version = .v4
        connection = NWConnection(host: server, port: port, using: options)
    }

    func start(timeout: TimeInterval, continuation: CheckedContinuation<String, Never>) {
        reply = continuation
        let timer = DispatchWorkItem {
            let detail = self.sent == 0
                ? "no UDP path" + (self.waitingReason.isEmpty ? "" : ": " + self.waitingReason)
                : "sent \(self.sent) requests, no reply"
            self.finish("STUN timeout (\(detail))")
        }
        deadline = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout, execute: timer)
        connection.stateUpdateHandler = { state in
            switch state {
            case .ready:
                self.receive()
                self.transmit()
            case .waiting(let error): self.waitingReason = "\(error)"
            case .failed(let error): self.finish("UDP connection failed: \(error)")
            case .cancelled: self.finish("cancelled")
            default: break
            }
        }
        connection.start(queue: .main)
    }

    private func transmit() {
        guard reply != nil else { return }
        sent += 1
        connection.send(content: Data(request), completion: .contentProcessed { error in
            if let error { self.finish("UDP send error: \(error)") }
        })
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.resendInterval) { [weak self] in self?.transmit() }
    }

    private func receive() {
        connection.receiveMessage { data, _, _, error in
            guard self.reply != nil else { return }
            if let error { self.finish("UDP receive error: \(error)"); return }
            guard let data, let ip = STUN.mappedIPv4(Array(data), request: self.request) else {
                // A stray or malformed datagram: keep listening until the deadline.
                self.receive()
                return
            }
            self.finish(ip)
        }
    }

    func finish(_ value: String) {
        guard let continuation = reply else { return }
        reply = nil
        deadline?.cancel()
        deadline = nil
        connection.stateUpdateHandler = nil
        connection.cancel()
        continuation.resume(returning: value)
    }
}
