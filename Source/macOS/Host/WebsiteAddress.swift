import Foundation
import Network

/// Current IPv4 as observed by the STUN server over UDP.
@MainActor
final class WebsiteAddress {
    var updated: (String, String) -> Void = { _, _ in }
    private(set) var currentIP: String?
    private let monitor = NWPathMonitor()
    private var path: NWPath?
    private var request: Task<Void, Never>?
    private let probe: () async -> String

    init(probe: @escaping () async -> String = { await STUN.measure() }) {
        self.probe = probe
    }

    func start() {
        monitor.pathUpdateHandler = { [weak self] newPath in
            Task { @MainActor in
                guard let self, self.path != newPath else { return }
                self.path = newPath
                self.request?.cancel()
                self.request = nil
                self.refresh()
            }
        }
        monitor.start(queue: .main)
        // A VPN can change its egress without changing the local network path.
        Task { [weak self] in
            while self != nil {
                try? await Task.sleep(for: .seconds(60))
                if self?.path?.status == .satisfied { self?.refresh() }
            }
        }
    }

    func refresh() {
        guard request == nil else { return }
        currentIP = nil
        guard path?.status != .unsatisfied else {
            updated(L("Сеть недоступна"), "result=offline")
            return
        }
        updated(L("Проверяем…"), "request_started")
        request = Task {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = await probe()
            guard !Task.isCancelled else { return }
            let elapsed = (DispatchTime.now().uptimeNanoseconds - start) / 1_000_000
            request = nil
            currentIP = IPDiagnostics.validIP(result)
            if let ip = currentIP {
                updated("\(ip) · \(elapsed) " + L("мс"), "result=success ipv4=\(ip) elapsed_ms=\(elapsed)")
            } else {
                updated(L("Не удалось определить"), "result=unavailable error=[\(result)] elapsed_ms=\(elapsed)")
            }
        }
    }
}
