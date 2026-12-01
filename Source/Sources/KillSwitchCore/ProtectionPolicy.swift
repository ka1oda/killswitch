import Foundation

/// Status presented by the control plane. `protected` is deliberately not
/// inferred from a generic IP endpoint response.
public enum ProtectionState: Equatable, Sendable {
    case checking
    case protected
    case violation(String)
    case paused
    case restoring
    case error(String)
}

/// The origin of a route observation. Generic probes remain diagnostics and
/// cannot certify a selected application's route.
public enum EvidenceSource: Equatable, Sendable {
    case genericProbe
    case protectedApplicationRoute(bundleID: String)
}

public struct RouteEvidence: Equatable, Sendable {
    public let source: EvidenceSource
    public let ipAddress: String?
    public let observedAt: Date

    public init(source: EvidenceSource, ipAddress: String?, observedAt: Date = .now) {
        self.source = source
        self.ipAddress = ipAddress
        self.observedAt = observedAt
    }
}

public enum PolicyDecision: Equatable, Sendable {
    case allow
    case block(String)
}

/// First implementation step: exact IPv4 allow-list only. No country lookup,
/// CIDR matching, trusted-network exception, or automatic learning is present.
public struct ProtectionPolicy: Sendable {
    public let protectedBundleID: String
    public let allowedIPv4Addresses: Set<String>
    public let maximumEvidenceAge: TimeInterval

    public init(
        protectedBundleID: String,
        allowedIPv4Addresses: Set<String>,
        maximumEvidenceAge: TimeInterval = 10
    ) {
        self.protectedBundleID = protectedBundleID
        self.allowedIPv4Addresses = allowedIPv4Addresses
        self.maximumEvidenceAge = maximumEvidenceAge
    }

    public func evaluate(_ evidence: RouteEvidence, now: Date = .now) -> PolicyDecision {
        guard case let .protectedApplicationRoute(bundleID) = evidence.source,
              bundleID == protectedBundleID else {
            return .block("Route is not verified for the protected application")
        }

        guard now.timeIntervalSince(evidence.observedAt) >= 0,
              now.timeIntervalSince(evidence.observedAt) <= maximumEvidenceAge else {
            return .block("Route evidence is stale or from the future")
        }

        guard let ipAddress = evidence.ipAddress,
              isValidIPv4(ipAddress),
              allowedIPv4Addresses.contains(ipAddress) else {
            return .block("IP is missing, invalid, or not allowed")
        }

        return .allow
    }

    private func isValidIPv4(_ value: String) -> Bool {
        let octets = value.split(separator: ".", omittingEmptySubsequences: false)
        guard octets.count == 4 else { return false }
        return octets.allSatisfy { octet in
            guard !octet.isEmpty,
                  octet.allSatisfy(\.isNumber),
                  let number = UInt8(octet),
                  String(number) == octet else { return false }
            return true
        }
    }
}
