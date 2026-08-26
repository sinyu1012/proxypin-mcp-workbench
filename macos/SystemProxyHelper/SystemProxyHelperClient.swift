import Foundation
import ServiceManagement

@available(macOS 13.0, *)
final class SystemProxyHelperClient {
    static let shared = SystemProxyHelperClient()

    private init() {}

    func perform(
        operation: String,
        arguments: [String: Any],
        completion: @escaping (Result<Void, SystemProxyTransactionError>) -> Void
    ) {
        do {
            try ensureServiceEnabled()
            try send(operation: operation, arguments: arguments, completion: completion)
        } catch let error as SystemProxyTransactionError {
            completion(.failure(error))
        } catch {
            completion(.failure(SystemProxyTransactionError(
                message: error.localizedDescription,
                code: "SYSTEM_PROXY_HELPER_REGISTRATION_FAILED"
            )))
        }
    }

    private func ensureServiceEnabled() throws {
        let service = SMAppService.daemon(plistName: SystemProxyHelperConstants.daemonPlistName)

        if service.status == .notRegistered || service.status == .notFound {
            do {
                try service.register()
            } catch {
                if service.status != .enabled && service.status != .requiresApproval {
                    throw SystemProxyTransactionError(
                        message: "无法注册 ProxyPin 系统代理服务：\(error.localizedDescription)",
                        code: "SYSTEM_PROXY_HELPER_REGISTRATION_FAILED"
                    )
                }
            }
        }

        switch service.status {
        case .enabled:
            return
        case .requiresApproval:
            SMAppService.openSystemSettingsLoginItems()
            throw SystemProxyTransactionError(
                message: "请在“系统设置 → 通用 → 登录项与扩展 → 允许在后台”中启用 ProxyPin，然后重新启动抓包",
                code: "SYSTEM_PROXY_HELPER_APPROVAL_REQUIRED"
            )
        case .notRegistered:
            throw SystemProxyTransactionError(
                message: "ProxyPin 系统代理服务尚未注册，请重新启动应用后再试",
                code: "SYSTEM_PROXY_HELPER_NOT_REGISTERED"
            )
        case .notFound:
            throw SystemProxyTransactionError(
                message: "安装包缺少 ProxyPin 系统代理服务，请重新安装完整版本",
                code: "SYSTEM_PROXY_HELPER_NOT_FOUND"
            )
        @unknown default:
            throw SystemProxyTransactionError(
                message: "ProxyPin 系统代理服务处于未知状态",
                code: "SYSTEM_PROXY_HELPER_UNKNOWN_STATUS"
            )
        }
    }

    private func send(
        operation: String,
        arguments: [String: Any],
        completion: @escaping (Result<Void, SystemProxyTransactionError>) -> Void
    ) throws {
        guard let helperRequirement = SystemProxySigningRequirement.peer(
            identifier: SystemProxyHelperConstants.helperBundleIdentifier
        ) else {
            throw SystemProxyTransactionError(
                message: "当前 ProxyPin 未使用可信开发者证书签名，无法安全连接系统代理服务",
                code: "SYSTEM_PROXY_HELPER_UNTRUSTED_BUILD"
            )
        }

        let connection = NSXPCConnection(
            machServiceName: SystemProxyHelperConstants.machServiceName,
            options: .privileged
        )
        connection.remoteObjectInterface = NSXPCInterface(with: SystemProxyHelperProtocol.self)
        connection.setCodeSigningRequirement(helperRequirement)
        connection.activate()

        let completionLock = NSLock()
        var completed = false
        let finish: (Result<Void, SystemProxyTransactionError>) -> Void = { result in
            completionLock.lock()
            guard !completed else {
                completionLock.unlock()
                return
            }
            completed = true
            completionLock.unlock()
            connection.invalidate()
            DispatchQueue.main.async {
                completion(result)
            }
        }

        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            finish(.failure(SystemProxyTransactionError(
                message: "ProxyPin 系统代理服务响应超时",
                code: "SYSTEM_PROXY_HELPER_TIMEOUT",
                mayHaveChanged: true
            )))
        }

        let proxy = connection.remoteObjectProxyWithErrorHandler { error in
            finish(.failure(SystemProxyTransactionError(
                message: "无法连接 ProxyPin 系统代理服务：\(error.localizedDescription)",
                code: "SYSTEM_PROXY_HELPER_CONNECTION_FAILED",
                mayHaveChanged: true
            )))
        }
        guard let helper = proxy as? SystemProxyHelperProtocol else {
            finish(.failure(SystemProxyTransactionError(
                message: "ProxyPin 系统代理服务接口不可用",
                code: "SYSTEM_PROXY_HELPER_CONNECTION_FAILED"
            )))
            return
        }

        helper.perform(operation, arguments: arguments as NSDictionary) { response in
            if response["ok"] as? Bool == true {
                finish(.success(()))
                return
            }
            finish(.failure(SystemProxyTransactionError(
                message: response["message"] as? String ?? "ProxyPin 系统代理服务执行失败",
                code: response["code"] as? String ?? "SYSTEM_PROXY_TRANSACTION_FAILED",
                mayHaveChanged: response["mayHaveChanged"] as? Bool ?? true
            )))
        }
    }
}
