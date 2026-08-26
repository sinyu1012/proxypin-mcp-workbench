//
//  AppLifecycleChannel.swift
//
//  Created by wanghongen on 2023/12/21.
//

import Foundation
import FlutterMacOS
import Security

class AppLifecycleChannel {
    static private var channel: FlutterMethodChannel?
    static private var terminationRequestID = 0

    static func registerChannel(flutterViewController: FlutterViewController) {
        channel = FlutterMethodChannel(
            name: "com.proxy/appLifecycle",
            binaryMessenger: flutterViewController.engine.binaryMessenger
        )
    }

    static func requestTermination(completion: @escaping (Bool) -> Void) {
        guard let channel else {
            // Fail closed while Flutter is still booting. A persisted proxy
            // lease may already make the system depend on ProxyPin's listener.
            completion(false)
            return
        }
        terminationRequestID += 1
        let requestID = terminationRequestID
        var completed = false
        let finish: (Bool) -> Void = { safeToTerminate in
            guard !completed else { return }
            completed = true
            if !safeToTerminate {
                // Dart deliberately keeps the listener/start lock alive after a
                // successful cleanup until AppKit either exits or explicitly
                // cancels this exact termination request.
                channel.invokeMethod(
                    "appTerminationCancelled",
                    arguments: ["requestId": requestID]
                )
            }
            completion(safeToTerminate)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            // Never leave AppKit stuck in terminateLater forever. Timeout also
            // fails closed so the listener stays alive for a later retry.
            finish(false)
        }
        channel.invokeMethod(
            "appDetached",
            arguments: ["requestId": requestID]
        ) { result in
            if result is FlutterError {
                finish(false)
                return
            }
            finish((result as? Bool) == true)
        }
    }
}

/// Routes atomic system-proxy transactions through a persistent privileged
/// helper on macOS 13+. Older systems retain the per-process AuthorizationRef
/// behavior so the existing macOS 10.15 deployment target remains supported.
final class SystemProxyChannel {
    private static var channel: FlutterMethodChannel?
    private static var authorization: AuthorizationRef?

    static func registerChannel(flutterViewController: FlutterViewController) {
        let methodChannel = FlutterMethodChannel(
            name: "com.proxy/systemProxy",
            binaryMessenger: flutterViewController.engine.binaryMessenger
        )
        methodChannel.setMethodCallHandler { call, result in
            guard let arguments = call.arguments as? [String: Any] else {
                result(FlutterError(
                    code: "INVALID_ARGUMENTS",
                    message: "Missing system proxy arguments",
                    details: nil
                ))
                return
            }
            perform(operation: call.method, arguments: arguments, result: result)
        }
        channel = methodChannel
    }

    private static func perform(
        operation: String,
        arguments: [String: Any],
        result: @escaping FlutterResult
    ) {
        guard operation == SystemProxyHelperOperation.takeOwnership ||
                operation == SystemProxyHelperOperation.restoreOwnedEndpoints else {
            result(FlutterMethodNotImplemented)
            return
        }

        if #available(macOS 13.0, *) {
            SystemProxyHelperClient.shared.perform(
                operation: operation,
                arguments: arguments
            ) { helperResult in
                switch helperResult {
                case .success:
                    result(nil)
                case let .failure(error):
                    result(flutterError(error))
                }
            }
            return
        }

        do {
            let authorization = try legacyAuthorization()
            try SystemProxyTransaction.perform(
                operation: operation,
                arguments: arguments,
                authorization: authorization
            )
            result(nil)
        } catch let error as SystemProxyTransactionError {
            result(flutterError(error))
        } catch {
            result(FlutterError(
                code: "SYSTEM_PROXY_TRANSACTION_FAILED",
                message: error.localizedDescription,
                details: ["mayHaveChanged": true]
            ))
        }
    }

    private static func legacyAuthorization() throws -> AuthorizationRef {
        if authorization == nil {
            var newAuthorization: AuthorizationRef?
            let status = AuthorizationCreate(nil, nil, [], &newAuthorization)
            guard status == errAuthorizationSuccess, let newAuthorization else {
                throw SystemProxyTransactionError(
                    message: "Unable to create a macOS network-settings authorization session (\(status))",
                    code: "SYSTEM_PROXY_AUTHORIZATION_FAILED"
                )
            }
            authorization = newAuthorization
        }
        guard let authorization else {
            throw SystemProxyTransactionError(
                message: "Unable to create a macOS network-settings authorization session",
                code: "SYSTEM_PROXY_AUTHORIZATION_FAILED"
            )
        }
        return authorization
    }

    private static func flutterError(_ error: SystemProxyTransactionError) -> FlutterError {
        FlutterError(
            code: error.code,
            message: error.message,
            details: ["mayHaveChanged": error.mayHaveChanged]
        )
    }
}
