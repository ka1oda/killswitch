import Foundation
#if canImport(KillSwitchCore)
import KillSwitchCore
#endif

struct PolicyCase {
    let name: String
    let evidence: RouteEvidence
    let expected: PolicyDecision

    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let app = "com.anthropic.claudefordesktop"
    static let ip = "80.75.215.99"
    static let policy = ProtectionPolicy(protectedBundleID: app, allowedIPv4Addresses: [ip], maximumEvidenceAge: 10)

    static var all: [Self] {
        let attributed = EvidenceSource.protectedApplicationRoute(bundleID: app)
        let badIP = PolicyDecision.block("IP is missing, invalid, or not allowed")
        let badRoute = PolicyDecision.block("Route is not verified for the protected application")
        let badTime = PolicyDecision.block("Route evidence is stale or from the future")
        func example(_ name: String, _ result: PolicyDecision, source: EvidenceSource = attributed,
                     address: String? = ip, age: TimeInterval = 0) -> Self {
            Self(name: name, evidence: RouteEvidence(source: source, ipAddress: address,
                 observedAt: now.addingTimeInterval(-age)), expected: result)
        }
        return [
            example("exact IPv4", .allow),
            example("generic probe", badRoute, source: .genericProbe),
            example("different app", badRoute, source: .protectedApplicationRoute(bundleID: "other.app")),
            example("different egress", badIP, address: "31.10.101.124"),
            example("missing egress", badIP, address: nil),
            example("leading zero", badIP, address: "080.75.215.99"),
            example("octet overflow", badIP, address: "80.75.215.999"),
            example("missing octet", badIP, address: "80.75.215"),
            example("IPv6", badIP, address: "::1"),
            example("freshness boundary", .allow, age: 10),
            example("expired", badTime, age: 11),
            example("future timestamp", badTime, age: -1)
        ]
    }
}
