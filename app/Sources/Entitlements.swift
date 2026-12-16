import Foundation

/// Code-signing entitlements: what a target declares, what this builder can resolve, and what only a signing
/// identity can supply.
///
/// Entitlements are not a file inside an app bundle. They are a plist that the signer passes to codesign, and
/// the signature carries them; iOS then compares them against the provisioning profile at install and at
/// launch. This toolchain has no codesign step, so it cannot make an entitlement true: what it can do is read
/// what the project declares, resolve the parts that are resolvable without a team, name the ones that need the
/// user's profile, and hand the signer a plist it can use.
enum Entitlements {
    struct Declared {
        var target: String
        var path: URL?
        /// The plist as declared, with build-setting references substituted where that is possible.
        var values: [String: Any] = [:]
        /// References this build cannot resolve without a signing team, e.g. $(AppIdentifierPrefix).
        var unresolved: [String] = []
        var notes: [String] = []
    }

    /// Entitlement keys that only a provisioning profile can authorise. Nothing a builder does makes one of
    /// these work: the profile has to include the capability, and the team in the signature has to own it.
    static let profileAuthorised: [String: String] = [
        "aps-environment": "push notifications",
        "com.apple.developer.applesignin": "Sign in with Apple",
        "com.apple.developer.associated-domains": "associated domains",
        "com.apple.developer.healthkit": "HealthKit",
        "com.apple.developer.homekit": "HomeKit",
        "com.apple.developer.icloud-container-identifiers": "iCloud containers",
        "com.apple.developer.icloud-services": "iCloud services",
        "com.apple.developer.in-app-payments": "Apple Pay",
        "com.apple.developer.networking.networkextension": "Network Extension",
        "com.apple.developer.nfc.readersession.formats": "NFC reading",
        "com.apple.developer.siri": "Siri",
        "com.apple.developer.usernotifications.communication": "communication notifications",
        "com.apple.developer.usernotifications.filtering": "notification filtering",
        "com.apple.developer.game-center": "Game Center",
        "com.apple.developer.carplay-audio": "CarPlay audio",
        "com.apple.security.application-groups": "app groups",
        "keychain-access-groups": "keychain sharing",
        "application-identifier": "the signing team",
        "com.apple.developer.team-identifier": "the signing team",
        "beta-reports-active": "TestFlight",
        "com.apple.developer.kernel.increased-memory-limit": "an increased memory limit (enable it on the App ID and regenerate the profile)",
    ]

    /// Build-setting references Xcode substitutes into an entitlements plist.
    static func substitute(_ value: String, bundleID: String) -> (String, [String]) {
        var out = value
        var unresolved: [String] = []
        // The bundle identifier is known to this build; the team prefix is not, and cannot be guessed.
        out = out.replacingOccurrences(of: "$(CFBundleIdentifier)", with: bundleID)
        out = out.replacingOccurrences(of: "$(PRODUCT_BUNDLE_IDENTIFIER)", with: bundleID)
        out = out.replacingOccurrences(of: "${CFBundleIdentifier}", with: bundleID)
        out = out.replacingOccurrences(of: "${PRODUCT_BUNDLE_IDENTIFIER}", with: bundleID)
        for token in ["$(AppIdentifierPrefix)", "$(TeamIdentifierPrefix)", "${AppIdentifierPrefix}", "${TeamIdentifierPrefix}", "$(DEVELOPMENT_TEAM)", "$(TeamIdentifier)"] {
            if out.contains(token) {
                unresolved.append(token)
                out = out.replacingOccurrences(of: token, with: "")
            }
        }
        return (out, unresolved)
    }

    static func substituteAll(_ values: [String: Any], bundleID: String) -> (values: [String: Any], unresolved: [String]) {
        var out: [String: Any] = [:]
        var unresolved: [String] = []
        for (k, v) in values {
            if let s = v as? String {
                let (nv, nu) = substitute(s, bundleID: bundleID)
                out[k] = nv
                for u in nu where !unresolved.contains(u) { unresolved.append(u) }
            } else if let a = v as? [String] {
                var na: [String] = []
                for s in a {
                    let (nv, nu) = substitute(s, bundleID: bundleID)
                    na.append(nv)
                    for u in nu where !unresolved.contains(u) { unresolved.append(u) }
                }
                out[k] = na
            } else {
                out[k] = v
            }
        }
        return (out, unresolved)
    }

    /// Reads a target's entitlements. A file that cannot be read is reported by name, never treated as empty:
    /// an app that silently ships without an entitlement it declares fails later, in a place that does not
    /// name the cause.
    static func read(_ path: URL?, target: String, bundleID: String) -> Declared {
        var d = Declared(target: target, path: path)
        guard let path else {
            d.notes.append("\(target): the project declares no CODE_SIGN_ENTITLEMENTS; nothing to apply")
            return d
        }
        guard let data = try? Data(contentsOf: path) else {
            d.notes.append("\(target): the entitlements file \(path.lastPathComponent) could not be read")
            return d
        }
        guard let any = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dict = any as? [String: Any] else {
            d.notes.append("\(target): the entitlements file \(path.lastPathComponent) is not a property list")
            return d
        }
        let (vals, unresolved) = substituteAll(dict, bundleID: bundleID)
        d.values = vals
        d.unresolved = unresolved
        if !unresolved.isEmpty {
            d.notes.append("\(target): \(unresolved.joined(separator: ", ")) need a signing team, which this build does not have; those parts are left empty in the plist it writes")
        }
        return d
    }

    /// Names every declared entitlement and whether a provisioning profile has to authorise it. This is the
    /// answer to "what does this app need from my signing identity", written where the build log can show it.
    static func report(_ d: Declared, log: (String) -> Void) {
        for n in d.notes { log("entitlements: " + n) }
        if d.values.isEmpty { return }
        let keys = d.values.keys.sorted()
        log("entitlements: \(d.target) declares \(keys.count) key(s): " + keys.joined(separator: ", "))
        var needProfile: [String] = []
        for k in keys {
            if let capability = profileAuthorised[k] { needProfile.append("\(k) (\(capability))") }
        }
        if needProfile.isEmpty {
            log("entitlements: \(d.target) declares nothing that needs a provisioning profile to authorise it")
        } else {
            log("entitlements: \(d.target) needs a provisioning profile that authorises: " + needProfile.joined(separator: ", "))
        }
        if d.values["get-task-allow"] != nil {
            log("entitlements: \(d.target) declares get-task-allow, which a distribution profile does not permit")
        }
    }

    /// The plist a signer would pass to codesign for this target. It is written beside the IPA because the IPA
    /// itself cannot carry it: entitlements live in the signature, and this toolchain does not create one.
    static func plist(_ d: Declared) throws -> Data? {
        guard !d.values.isEmpty else { return nil }
        return try PropertyListSerialization.data(fromPropertyList: d.values, format: .xml, options: 0)
    }
}
