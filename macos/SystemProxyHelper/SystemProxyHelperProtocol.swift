import Foundation
import Security

enum SystemProxyHelperConstants {
    static let daemonPlistName = "com.proxy.pin.system-proxy-helper.plist"
    static let machServiceName = "com.proxy.pin.system-proxy-helper"
    static let appBundleIdentifier = "com.proxy.pin"
    static let helperBundleIdentifier = "com.proxy.pin.system-proxy-helper"
}

@objc protocol SystemProxyHelperProtocol {
    func perform(
        _ operation: String,
        arguments: NSDictionary,
        withReply reply: @escaping (NSDictionary) -> Void
    )
}

enum SystemProxyHelperOperation {
    static let takeOwnership = "takeOwnership"
    static let restoreOwnedEndpoints = "restoreOwnedEndpoints"
}

enum SystemProxyHelperReply {
    static func success() -> NSDictionary {
        ["ok": true]
    }

    static func failure(_ error: SystemProxyTransactionError) -> NSDictionary {
        [
            "ok": false,
            "code": error.code,
            "message": error.message,
            "mayHaveChanged": error.mayHaveChanged,
        ]
    }
}

enum SystemProxySigningRequirement {
    static func peer(identifier: String) -> String? {
        guard let teamIdentifier = ownTeamIdentifier(),
              isSafeRequirementValue(identifier),
              isSafeRequirementValue(teamIdentifier) else {
            return nil
        }
        return "identifier \"\(identifier)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    }

    private static func ownTeamIdentifier() -> String? {
        var currentCode: SecCode?
        guard SecCodeCopySelf([], &currentCode) == errSecSuccess,
              let currentCode else {
            return nil
        }

        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(currentCode, [], &staticCode) == errSecSuccess,
              let staticCode else {
            return nil
        }

        var signingInformation: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &signingInformation
        ) == errSecSuccess,
        let values = signingInformation as? [CFString: Any],
        let teamIdentifier = values[kSecCodeInfoTeamIdentifier] as? String,
        !teamIdentifier.isEmpty else {
            return nil
        }
        return teamIdentifier
    }

    private static func isSafeRequirementValue(_ value: String) -> Bool {
        value.range(of: #"^[A-Za-z0-9.-]+$"#, options: .regularExpression) != nil
    }
}
