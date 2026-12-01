import Foundation
import Security

struct SigningIdentity: Equatable {
    let team: String
    let identifier: String

    init?(code: SecStaticCode) {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let values = info as? [String: Any],
              let team = values[kSecCodeInfoTeamIdentifier as String] as? String,
              let identifier = values[kSecCodeInfoIdentifier as String] as? String,
              !team.isEmpty, !identifier.isEmpty else { return nil }
        self.team = team
        self.identifier = identifier
    }

    static func read(at url: URL) -> Self? {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        return Self(code: code)
    }

    static func read(token: Data) -> Self? {
        var guest: SecCode?
        let attributes = [kSecGuestAttributeAudit as String: token] as CFDictionary
        guard SecCodeCopyGuestWithAttributes(nil, attributes, [], &guest) == errSecSuccess,
              let guest else { return nil }
        var code: SecStaticCode?
        guard SecCodeCopyStaticCode(guest, [], &code) == errSecSuccess, let code else { return nil }
        return Self(code: code)
    }
}

struct AppScope {
    let team: String
    let identifiers: Set<String>

    init?(app: URL) {
        guard let main = SigningIdentity.read(at: app) else { return nil }
        let contents = app.appendingPathComponent("Contents")
        guard let files = FileManager.default.enumerator(at: contents, includingPropertiesForKeys: nil) else { return nil }
        var ids = Set([main.identifier])
        for case let url as URL in files where ["app", "xpc", "appex"].contains(url.pathExtension) {
            if let child = SigningIdentity.read(at: url), child.team == main.team {
                ids.insert(child.identifier)
            }
        }
        team = main.team
        identifiers = ids
    }

    init?(configuration: [String: Any]?) {
        guard let team = configuration?["team"] as? String, !team.isEmpty,
              let ids = configuration?["identifiers"] as? [String], !ids.isEmpty,
              ids.allSatisfy({ !$0.isEmpty }) else { return nil }
        self.team = team
        identifiers = Set(ids)
    }

    var configuration: [String: Any] { ["team": team, "identifiers": identifiers.sorted()] }

    func blocks(appToken: Data?, processToken: Data?,
                resolve: (Data) -> SigningIdentity? = SigningIdentity.read(token:)) -> Bool {
        if let token = appToken, contains(resolve(token)) { return true }
        if let token = processToken, token != appToken { return contains(resolve(token)) }
        return false
    }

    func contains(_ identity: SigningIdentity?) -> Bool {
        guard let identity else { return false }
        return identity.team == team && identifiers.contains(identity.identifier)
    }
}
