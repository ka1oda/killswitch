import Foundation
import NetworkExtension

@main
enum FilterChecks {
    static func main() {
        guard CommandLine.arguments.count == 2 else { fatalError("Pass the installed Claude.app path") }
        let app = URL(fileURLWithPath: CommandLine.arguments[1])
        guard let scope = AppScope(app: app), let restored = AppScope(configuration: scope.configuration) else {
            fatalError("Could not read the installed application signature")
        }
        precondition(restored.team == scope.team && restored.identifiers == scope.identifiers)
        precondition(scope.contains(SigningIdentity.read(at: app)))
        let helpers = app.appendingPathComponent("Contents/Frameworks")
        let urls = try! FileManager.default.contentsOfDirectory(at: helpers, includingPropertiesForKeys: nil)
        let electronHelpers = urls.filter { $0.pathExtension == "app" && $0.lastPathComponent.hasPrefix("Claude Helper") }
        precondition(!electronHelpers.isEmpty)
        for helper in electronHelpers { precondition(scope.contains(SigningIdentity.read(at: helper))) }
        let finder = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        precondition(!scope.contains(SigningIdentity.read(at: finder)))
        precondition(!scope.contains(nil))
        let selected = SigningIdentity.read(at: app)!
        let match = Data([1])
        let unknown = Data([2])
        func resolve(_ token: Data) -> SigningIdentity? { token == match ? selected : nil }
        precondition(scope.blocks(appToken: match, processToken: unknown, resolve: resolve))
        precondition(scope.blocks(appToken: unknown, processToken: match, resolve: resolve))
        precondition(scope.blocks(appToken: nil, processToken: match, resolve: resolve))
        precondition(!scope.blocks(appToken: nil, processToken: nil, resolve: resolve))
        precondition(!scope.blocks(appToken: unknown, processToken: unknown, resolve: resolve))
        let differentTeam = AppScope(configuration: ["team": "other", "identifiers": [selected.identifier]])!
        precondition(!differentTeam.contains(selected))
        precondition(AppScope(configuration: nil) == nil)
        precondition(AppScope(configuration: ["team": scope.team, "identifiers": [""]]) == nil)
        precondition(NSClassFromString("KillSwitchDataProvider") == DataProvider.self)
        precondition(IPDiagnostics.result(Data("80.75.215.99\n".utf8), status: 0) == "80.75.215.99")
        precondition(IPDiagnostics.allowsLocalRun(expected: "80.75.215.99", direct: "80.75.215.99", socks: "80.75.215.99"))
        precondition(IPDiagnostics.allowsLocalRun(expected: "192.0.2.18", direct: "192.0.2.18", socks: nil))
        precondition(!IPDiagnostics.allowsLocalRun(expected: "192.0.2.18", direct: "80.75.215.99", socks: nil))
        precondition(!IPDiagnostics.allowsLocalRun(expected: "", direct: "", socks: nil))
        precondition(IPDiagnostics.validIP(" 192.0.2.18 ") == "192.0.2.18")
        let pair = "192.0.2.1, 192.0.2.2"
        precondition(IPDiagnostics.allowedIPs("192.0.2.1, 192.0.2.1") == ["192.0.2.1"])
        precondition(IPDiagnostics.allowsLocalRun(expected: pair, direct: "192.0.2.2", socks: "192.0.2.1"))
        precondition(!IPDiagnostics.allowsLocalRun(expected: pair, direct: "192.0.2.2", socks: "timeout (curl 28)"))
        for badRule in [",192.0.2.1", "192.0.2.1,", "192.0.2.1,invalid"] {
            precondition(!IPDiagnostics.allowsLocalRun(expected: badRule, direct: "192.0.2.1", socks: nil))
        }
        for invalid in ["31.10.101.124", "", "connection failed (curl 7)"] {
            precondition(!IPDiagnostics.allowsLocalRun(expected: "80.75.215.99", direct: invalid, socks: "80.75.215.99"))
            precondition(!IPDiagnostics.allowsLocalRun(expected: "80.75.215.99", direct: "80.75.215.99", socks: invalid))
        }
        for invalid in ["not an IP", "80.75.215.999", "::1", "80.75.215.99\u{0}extra"] {
            precondition(IPDiagnostics.result(Data(invalid.utf8), status: 0) == "invalid IPv4 response")
        }
        precondition(IPDiagnostics.result(Data(), status: 28) == "timeout (curl 28)")
        print("OK: Claude and \(electronHelpers.count) installed Electron helpers, scope round trip, exclusions, provider class and IPv4 diagnostics")
    }
}
