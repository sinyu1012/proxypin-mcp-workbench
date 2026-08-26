import Foundation
import Darwin

final class SystemProxyHelperService: NSObject, SystemProxyHelperProtocol {
    func perform(
        _ operation: String,
        arguments: NSDictionary,
        withReply reply: @escaping (NSDictionary) -> Void
    ) {
        guard geteuid() == 0 else {
            reply(SystemProxyHelperReply.failure(SystemProxyTransactionError(
                message: "ProxyPin system proxy helper is not running as root",
                code: "SYSTEM_PROXY_HELPER_NOT_PRIVILEGED"
            )))
            return
        }
        guard let values = arguments as? [String: Any] else {
            reply(SystemProxyHelperReply.failure(SystemProxyTransactionError(
                message: "Invalid system proxy helper arguments",
                code: "SYSTEM_PROXY_INVALID_ARGUMENTS"
            )))
            return
        }

        do {
            try SystemProxyTransaction.perform(
                operation: operation,
                arguments: values,
                authorization: nil
            )
            reply(SystemProxyHelperReply.success())
        } catch let error as SystemProxyTransactionError {
            reply(SystemProxyHelperReply.failure(error))
        } catch {
            reply(SystemProxyHelperReply.failure(SystemProxyTransactionError(
                message: error.localizedDescription,
                mayHaveChanged: true
            )))
        }
    }
}

final class SystemProxyHelperListenerDelegate: NSObject, NSXPCListenerDelegate {
    private let service = SystemProxyHelperService()

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard let appRequirement = SystemProxySigningRequirement.peer(
            identifier: SystemProxyHelperConstants.appBundleIdentifier
        ) else {
            return false
        }

        connection.setCodeSigningRequirement(appRequirement)
        connection.exportedInterface = NSXPCInterface(with: SystemProxyHelperProtocol.self)
        connection.exportedObject = service
        connection.activate()
        return true
    }
}

let delegate = SystemProxyHelperListenerDelegate()
let listener = NSXPCListener(machServiceName: SystemProxyHelperConstants.machServiceName)
listener.delegate = delegate
listener.resume()
RunLoop.current.run()
