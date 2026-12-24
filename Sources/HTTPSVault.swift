import CryptoKit
import Foundation
import Security

private struct HTTPSFailure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Access is confined to the bundled helper so all reads and writes have the same
// Keychain ACL identity. Do not use the internet-password records used by Git.
enum HTTPSVault {
    private static func query(_ ref: HTTPSCredential) throws -> [String: Any] {
        guard !ref.host.isEmpty, !ref.username.isEmpty,
              !ref.host.contains("\0"), !ref.username.contains("\0") else {
            throw HTTPSFailure("托管凭据缺少有效的主机或用户名。")
        }
        let context = [ref.id.uuidString, ref.accountID.uuidString, ref.host, ref.username].joined(separator: "\0")
        let account = SHA256.hash(data: Data(context.utf8)).map { String(format: "%02x", $0) }.joined()
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "dev.gitpick.mac.https.v1",
                kSecAttrAccount as String: account]
    }

    static func put(_ token: String, for ref: HTTPSCredential) throws {
        guard HTTPSCredential.validToken(token) else { throw HTTPSFailure("请填写有效的 HTTPS 访问令牌。") }
        var item = try query(ref)
        item[kSecAttrLabel as String] = "GitPick HTTPS · " + String(ref.id.uuidString.prefix(8))
        item[kSecValueData as String] = Data(token.utf8)
        // A replacement gets a fresh reference. Never update an existing item.
        #if GITPICK_VAULT_TESTS
        let status = VaultFixture.add(item)
        #else
        let status = SecItemAdd(item as CFDictionary, nil)
        #endif
        if status == errSecDuplicateItem { throw HTTPSFailure("此托管凭据已存在，请重新保存账号。") }
        guard status == errSecSuccess else { throw HTTPSFailure("无法将令牌写入钥匙串。请确认登录钥匙串已解锁。") }
    }

    static func get(_ ref: HTTPSCredential) throws -> String {
        let read = Read()
        DispatchQueue.global(qos: .userInitiated).async {
            read.result = Result { try lookup(ref) }
            read.finished.signal()
        }
        // The login keychain can still display a system ACL prompt. Never keep
        // an IDE's noninteractive Git process waiting indefinitely.
        guard read.finished.wait(timeout: .now() + 8) == .success, let result = read.result else {
            throw HTTPSFailure("读取钥匙串超时，请解锁钥匙串并检查 GitPick 的访问权限。")
        }
        return try result.get()
    }

    private final class Read: @unchecked Sendable {
        let finished = DispatchSemaphore(value: 0)
        var result: Result<String, Error>?
    }

    private static func lookup(_ ref: HTTPSCredential) throws -> String {
        var match = try query(ref)
        match[kSecMatchLimit as String] = kSecMatchLimitOne
        match[kSecReturnData as String] = true
        #if GITPICK_VAULT_TESTS
        let (status, result) = VaultFixture.copy(match)
        #else
        var result: CFTypeRef?
        let status = SecItemCopyMatching(match as CFDictionary, &result)
        #endif
        if status == errSecItemNotFound { throw HTTPSFailure("未找到此账号的托管令牌，请编辑账号重新授权。") }
        guard status == errSecSuccess, let data = result as? Data,
              let token = String(data: data, encoding: .utf8), HTTPSCredential.validToken(token) else {
            throw HTTPSFailure("无法读取此账号的托管令牌。请检查钥匙串权限或重新授权。")
        }
        return token
    }

    static func remove(_ ref: HTTPSCredential) throws {
        let match = try query(ref)
        #if GITPICK_VAULT_TESTS
        let status = VaultFixture.delete(match)
        #else
        let status = SecItemDelete(match as CFDictionary)
        #endif
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw HTTPSFailure("无法移除此账号的托管令牌，请检查钥匙串权限。")
        }
    }
}

// Only fixed hosted APIs may receive a token. Never infer an API from an
// arbitrary Git remote and never retry with the token in a query string.
enum HTTPSIdentity {
    enum Provider: String {
        case github = "github.com", gitlab = "gitlab.com", gitee = "gitee.com"

        var url: URL {
            switch self {
            case .github: return URL(string: "https://api.github.com/user")!
            case .gitlab: return URL(string: "https://gitlab.com/api/v4/user")!
            case .gitee: return URL(string: "https://gitee.com/api/v5/user")!
            }
        }

        func request(_ token: String) -> URLRequest {
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)
            request.setValue("GitPick", forHTTPHeaderField: "User-Agent")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.httpShouldHandleCookies = false
            switch self {
            case .github: request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            case .gitlab: request.setValue(token, forHTTPHeaderField: "PRIVATE-TOKEN")
            case .gitee: request.setValue("token " + token, forHTTPHeaderField: "Authorization")
            }
            return request
        }
    }

    static func supports(_ host: String) -> Bool { Provider(rawValue: host) != nil }

    static func verify(_ token: String, for ref: HTTPSCredential) throws -> String? {
        guard HTTPSCredential.validToken(token) else { throw HTTPSFailure("令牌无效，请检查长度和空白字符。") }
        guard let provider = Provider(rawValue: ref.host) else { return nil }
        let request = provider.request(token)
        let reply = try Reply().fetch(request)
        guard let response = reply.response, response.url == request.url else {
            throw HTTPSFailure("无法核验令牌，请检查网络、证书或代理设置。")
        }
        switch response.statusCode {
        case 200: break
        case 401: throw HTTPSFailure("平台拒绝了访问令牌，请检查令牌是否过期或已撤销。")
        case 403: throw HTTPSFailure("无法读取账号资料，请检查令牌的用户资料读取权限或平台的访问限制。")
        case 300...399: throw HTTPSFailure("账号核验接口返回重定向，已停止请求。")
        default: throw HTTPSFailure("平台暂时无法核验账号，请稍后重试。")
        }
        struct Owner: Decodable { let login: String?; let username: String? }
        guard let owner = try? JSONDecoder().decode(Owner.self, from: reply.body),
              let name = provider == .gitlab ? owner.username : owner.login,
              !name.isEmpty, name.utf8.allSatisfy({ (33...126).contains($0) }) else {
            throw HTTPSFailure("无法从平台响应确认令牌所属账号。")
        }
        guard name.lowercased() == ref.username.lowercased() else {
            throw HTTPSFailure("令牌所属账号与填写的 HTTPS 用户名不一致，请核对账号和令牌。")
        }
        return name
    }

    // Delegate callbacks run on a private serial queue. Read the fields only
    // after the completion signal. Never include response data or URL errors in logs.
    private final class Reply: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        private let done = DispatchSemaphore(value: 0)
        private(set) var response: HTTPURLResponse?
        private(set) var body = Data()
        private var failed = false

        func fetch(_ request: URLRequest) throws -> Reply {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.httpShouldSetCookies = false
            config.urlCache = nil
            config.urlCredentialStorage = nil
            config.timeoutIntervalForResource = 9
            #if GITPICK_VAULT_TESTS
            config.protocolClasses = [IdentityFixture.self]
            #endif
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            defer { session.invalidateAndCancel() }
            session.dataTask(with: request).resume()
            guard done.wait(timeout: .now() + 10) == .success, !failed else {
                throw HTTPSFailure("无法连接账号核验接口，请检查网络和平台访问权限。")
            }
            return self
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                        completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
            let tls = challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust
            completionHandler(tls ? .performDefaultHandling : .cancelAuthenticationChallenge, nil)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            guard data.count <= 512 * 1024 - body.count else {
                failed = true
                dataTask.cancel()
                return
            }
            body.append(data)
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            response = task.response as? HTTPURLResponse
            if error != nil { failed = true }
            done.signal()
        }
    }
}
