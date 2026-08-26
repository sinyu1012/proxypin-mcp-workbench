import Foundation
import Security
import SystemConfiguration

struct SystemProxyTransactionError: LocalizedError {
    let message: String
    let code: String
    let mayHaveChanged: Bool

    init(
        message: String,
        code: String = "SYSTEM_PROXY_TRANSACTION_FAILED",
        mayHaveChanged: Bool = false
    ) {
        self.message = message
        self.code = code
        self.mayHaveChanged = mayHaveChanged
    }

    var errorDescription: String? { message }
}

enum SystemProxyTransaction {
    private struct ProxyEndpoint {
        let host: String
        let port: Int
    }

    private static let httpEnableKey = kSCPropNetProxiesHTTPEnable as String
    private static let httpHostKey = kSCPropNetProxiesHTTPProxy as String
    private static let httpPortKey = kSCPropNetProxiesHTTPPort as String
    private static let httpsEnableKey = kSCPropNetProxiesHTTPSEnable as String
    private static let httpsHostKey = kSCPropNetProxiesHTTPSProxy as String
    private static let httpsPortKey = kSCPropNetProxiesHTTPSPort as String

    static func perform(
        operation: String,
        arguments: [String: Any],
        authorization: AuthorizationRef?
    ) throws {
        switch operation {
        case SystemProxyHelperOperation.takeOwnership:
            try takeOwnership(arguments, authorization: authorization)
        case SystemProxyHelperOperation.restoreOwnedEndpoints:
            try restoreOwnedEndpoints(arguments, authorization: authorization)
        default:
            throw SystemProxyTransactionError(
                message: "Unsupported system proxy helper operation: \(operation)",
                code: "SYSTEM_PROXY_INVALID_OPERATION"
            )
        }
    }

    private static func takeOwnership(
        _ arguments: [String: Any],
        authorization: AuthorizationRef?
    ) throws {
        let serviceName = try requiredString(arguments, key: "networkService")
        let ownerHost = try requiredString(arguments, key: "ownerHost")
        let ownerPort = try requiredPort(arguments, key: "ownerPort")
        guard let expected = arguments["expected"] as? [String: Any] else {
            throw SystemProxyTransactionError(message: "Missing expected system proxy snapshot")
        }

        try withLockedProxyConfiguration(serviceName: serviceName, authorization: authorization) {
            preferences, proxyProtocol, configuration in
            guard try mutableEndpointsMatch(configuration, expected: expected) else {
                throw SystemProxyTransactionError(
                    message: "macOS HTTP/HTTPS proxy changed before the atomic takeover",
                    code: "SYSTEM_PROXY_ENDPOINTS_CHANGED"
                )
            }

            var updated = configuration
            setEndpoint(
                &updated,
                endpoint: ProxyEndpoint(host: ownerHost, port: ownerPort),
                enableKey: httpEnableKey,
                hostKey: httpHostKey,
                portKey: httpPortKey
            )
            setEndpoint(
                &updated,
                endpoint: ProxyEndpoint(host: ownerHost, port: ownerPort),
                enableKey: httpsEnableKey,
                hostKey: httpsHostKey,
                portKey: httpsPortKey
            )
            try commit(updated, preferences: preferences, protocol: proxyProtocol)
        }
    }

    private static func restoreOwnedEndpoints(
        _ arguments: [String: Any],
        authorization: AuthorizationRef?
    ) throws {
        let serviceName = try requiredString(arguments, key: "networkService")
        let owner = ProxyEndpoint(
            host: try requiredString(arguments, key: "ownerHost"),
            port: try requiredPort(arguments, key: "ownerPort")
        )
        guard let backup = arguments["backup"] as? [String: Any] else {
            throw SystemProxyTransactionError(message: "Missing system proxy recovery snapshot")
        }
        let backupHTTP = try endpoint(from: backup["http"])
        let backupHTTPS = try endpoint(from: backup["https"])

        try withLockedProxyConfiguration(serviceName: serviceName, authorization: authorization) {
            preferences, proxyProtocol, configuration in
            var updated = configuration
            var changed = false
            if endpointMatches(
                configuration,
                expected: owner,
                enableKey: httpEnableKey,
                hostKey: httpHostKey,
                portKey: httpPortKey
            ) {
                setEndpoint(
                    &updated,
                    endpoint: backupHTTP,
                    enableKey: httpEnableKey,
                    hostKey: httpHostKey,
                    portKey: httpPortKey
                )
                changed = true
            }
            if endpointMatches(
                configuration,
                expected: owner,
                enableKey: httpsEnableKey,
                hostKey: httpsHostKey,
                portKey: httpsPortKey
            ) {
                setEndpoint(
                    &updated,
                    endpoint: backupHTTPS,
                    enableKey: httpsEnableKey,
                    hostKey: httpsHostKey,
                    portKey: httpsPortKey
                )
                changed = true
            }

            // First-hop never changes ExceptionsList. Leaving it untouched is
            // essential: a newer Surge configuration must remain authoritative.
            if changed {
                try commit(updated, preferences: preferences, protocol: proxyProtocol)
            }
        }
    }

    private static func withLockedProxyConfiguration(
        serviceName: String,
        authorization: AuthorizationRef?,
        action: (SCPreferences, SCNetworkProtocol, [String: Any]) throws -> Void
    ) throws {
        let preferences: SCPreferences?
        if let authorization {
            preferences = SCPreferencesCreateWithAuthorization(
                nil,
                "ProxyPin" as CFString,
                nil,
                authorization
            )
        } else {
            preferences = SCPreferencesCreate(nil, "ProxyPin System Proxy Helper" as CFString, nil)
        }
        guard let preferences else {
            throw SystemProxyTransactionError(
                message: "Unable to open macOS network preferences",
                code: "SYSTEM_PROXY_AUTHORIZATION_FAILED"
            )
        }
        guard SCPreferencesLock(preferences, false) else {
            let status = SCError()
            let description = String(cString: SCErrorString(status))
            let code: String
            switch status {
            case Int32(kSCStatusAccessError):
                code = "SYSTEM_PROXY_AUTHORIZATION_DENIED"
            case Int32(kSCStatusPrefsBusy):
                code = "SYSTEM_PROXY_BUSY"
            default:
                code = "SYSTEM_PROXY_LOCK_FAILED"
            }
            throw SystemProxyTransactionError(
                message: "Unable to lock macOS network preferences: \(description) (\(status))",
                code: code
            )
        }
        defer { SCPreferencesUnlock(preferences) }

        SCPreferencesSynchronize(preferences)
        guard let services = SCNetworkServiceCopyAll(preferences) as? [SCNetworkService] else {
            throw SystemProxyTransactionError(message: "Unable to list macOS network services")
        }
        let matches = services.filter { service in
            guard let name = SCNetworkServiceGetName(service) else { return false }
            return (name as String) == serviceName
        }
        guard matches.count == 1, let service = matches.first else {
            throw SystemProxyTransactionError(
                message: "The macOS network service is missing or ambiguous: \(serviceName)"
            )
        }
        guard let proxyProtocol = SCNetworkServiceCopyProtocol(service, kSCNetworkProtocolTypeProxies) else {
            throw SystemProxyTransactionError(
                message: "The macOS network service has no proxy protocol: \(serviceName)"
            )
        }
        let configuration = (SCNetworkProtocolGetConfiguration(proxyProtocol) as NSDictionary? as? [String: Any]) ?? [:]
        try action(preferences, proxyProtocol, configuration)
    }

    private static func commit(
        _ configuration: [String: Any],
        preferences: SCPreferences,
        protocol proxyProtocol: SCNetworkProtocol
    ) throws {
        guard SCNetworkProtocolSetConfiguration(proxyProtocol, configuration as CFDictionary) else {
            throw SystemProxyTransactionError(message: "Unable to stage the macOS proxy transaction")
        }
        guard SCPreferencesCommitChanges(preferences) else {
            throw SystemProxyTransactionError(
                message: "macOS denied the atomic proxy transaction",
                mayHaveChanged: true
            )
        }
        guard SCPreferencesApplyChanges(preferences) else {
            throw SystemProxyTransactionError(
                message: "macOS saved but could not apply the proxy transaction",
                mayHaveChanged: true
            )
        }
    }

    /// Compare only the HTTP/HTTPS fields this transaction mutates.
    ///
    /// Surge may refresh PAC metadata or its bypass list while authorization
    /// is pending. Those fields are preserved from the locked configuration.
    private static func mutableEndpointsMatch(
        _ configuration: [String: Any],
        expected: [String: Any]
    ) throws -> Bool {
        let expectedHTTP = try endpoint(from: expected["http"])
        let expectedHTTPS = try endpoint(from: expected["https"])
        return endpointMatches(
            configuration,
            expected: expectedHTTP,
            enableKey: httpEnableKey,
            hostKey: httpHostKey,
            portKey: httpPortKey
        ) && endpointMatches(
            configuration,
            expected: expectedHTTPS,
            enableKey: httpsEnableKey,
            hostKey: httpsHostKey,
            portKey: httpsPortKey
        )
    }

    private static func endpointMatches(
        _ configuration: [String: Any],
        expected: ProxyEndpoint?,
        enableKey: String,
        hostKey: String,
        portKey: String
    ) -> Bool {
        let enabled = integer(configuration[enableKey]) != 0
        guard let expected else { return !enabled }
        guard enabled,
              let host = configuration[hostKey] as? String,
              let port = integer(configuration[portKey]) else {
            return false
        }
        return normalizedHost(host) == normalizedHost(expected.host) && port == expected.port
    }

    private static func setEndpoint(
        _ configuration: inout [String: Any],
        endpoint: ProxyEndpoint?,
        enableKey: String,
        hostKey: String,
        portKey: String
    ) {
        guard let endpoint else {
            configuration[enableKey] = 0
            return
        }
        configuration[enableKey] = 1
        configuration[hostKey] = endpoint.host
        configuration[portKey] = endpoint.port
    }

    private static func endpoint(from value: Any?) throws -> ProxyEndpoint? {
        // Flutter's standard codec represents a nested Dart null as NSNull.
        guard let value, !(value is NSNull) else { return nil }
        guard let map = value as? [String: Any],
              let host = map["host"] as? String,
              !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let port = integer(map["port"]),
              (1...65535).contains(port) else {
            throw SystemProxyTransactionError(message: "Invalid endpoint in the system proxy snapshot")
        }
        return ProxyEndpoint(host: host, port: port)
    }

    private static func requiredString(_ arguments: [String: Any], key: String) throws -> String {
        guard let value = arguments[key] as? String,
              !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw SystemProxyTransactionError(message: "Missing \(key)")
        }
        return value
    }

    private static func requiredPort(_ arguments: [String: Any], key: String) throws -> Int {
        guard let value = integer(arguments[key]), (1...65535).contains(value) else {
            throw SystemProxyTransactionError(message: "Invalid \(key)")
        }
        return value
    }

    private static func integer(_ value: Any?) -> Int? {
        if let number = value as? NSNumber { return number.intValue }
        if let value = value as? Int { return value }
        return nil
    }

    private static func normalizedHost(_ value: String) -> String {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "localhost", "::1", "[::1]", "0.0.0.0":
            return "127.0.0.1"
        default:
            return value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
    }
}
