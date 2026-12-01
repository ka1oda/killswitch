import NetworkExtension

@objc(KillSwitchDataProvider)
final class DataProvider: NEFilterDataProvider {
    private var scope: AppScope?

    override func startFilter(completionHandler: @escaping (Error?) -> Void) {
        guard let selected = AppScope(configuration: filterConfiguration.vendorConfiguration) else {
            completionHandler(NSError(domain: "KillSwitch.Filter", code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Missing application scope"]))
            return
        }
        scope = selected
        // The default action only covers non-loopback traffic. Local proxies need explicit rules.
        let localRules = [("127.0.0.1", 8), ("::1", 128)].map { host, prefix in
            let rule = NENetworkRule(destinationNetwork: NWHostEndpoint(hostname: host, port: "0"),
                                     prefix: prefix, protocol: .any)
            return NEFilterRule(networkRule: rule, action: .filterData)
        }
        apply(NEFilterSettings(rules: localRules, defaultAction: .filterData),
              completionHandler: completionHandler)
    }

    override func handleNewFlow(_ flow: NEFilterFlow) -> NEFilterNewFlowVerdict {
        // In this deny-only experiment an identified target never gets an allow verdict.
        // Leave unclassified traffic alone to avoid taking unrelated applications offline.
        guard let scope else { return .allow() }
        return scope.blocks(appToken: flow.sourceAppAuditToken, processToken: flow.sourceProcessAuditToken)
            ? .drop() : .allow()
    }
}
