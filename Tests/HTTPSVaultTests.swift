import Foundation
import Security

#if !GITPICK_VAULT_TESTS
#error("Compile with -D GITPICK_VAULT_TESTS to use in-memory fixtures only.")
#endif

enum VaultFixture {
    private static var items: [String: Data] = [:]

    private static func key(_ query: [String: Any]) -> String {
        precondition(query[kSecClass as String] as? String == kSecClassGenericPassword as String)
        precondition(query[kSecAttrService as String] as? String == "dev.gitpick.mac.https.v1")
        let account = query[kSecAttrAccount as String] as! String
        precondition(account.count == 64)
        return account
    }

    static func add(_ query: [String: Any]) -> OSStatus {
        let account = key(query)
        if items[account] != nil { return errSecDuplicateItem }
        items[account] = query[kSecValueData as String] as? Data
        return errSecSuccess
    }

    static func copy(_ query: [String: Any]) -> (OSStatus, Any?) {
        precondition(query[kSecMatchLimit as String] as? String == kSecMatchLimitOne as String)
        precondition(query[kSecReturnData as String] as? Bool == true)
        let value = items[key(query)]
        return (value != nil ? errSecSuccess : errSecItemNotFound, value)
    }

    static func delete(_ query: [String: Any]) -> OSStatus {
        items.removeValue(forKey: key(query)) == nil ? errSecItemNotFound : errSecSuccess
    }
}

// URLSession uses this protocol for every task in the test build. No outbound connection.
final class IdentityFixture: URLProtocol {
    static var status = 200
    static var body = #"{"login":"Personal","username":"Company"}"#
    static var requests = 0

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        Self.requests += 1
        precondition(request.httpMethod == "GET" && url.query == nil && url.user == nil && url.password == nil)
        precondition(request.httpBody == nil && !request.httpShouldHandleCookies)
        precondition(request.value(forHTTPHeaderField: "Cookie") == nil)
        switch url.absoluteString {
        case "https://api.github.com/user":
            precondition(request.value(forHTTPHeaderField: "Authorization") == "Bearer fake-personal")
        case "https://gitlab.com/api/v4/user":
            precondition(request.value(forHTTPHeaderField: "PRIVATE-TOKEN") == "fake-company")
        case "https://gitee.com/api/v5/user":
            precondition(request.value(forHTTPHeaderField: "Authorization") == "token fake-personal")
        default: preconditionFailure("请求目标不是已登记的 API 地址")
        }
        let headers = ["Content-Type": "application/json"]
        let response = HTTPURLResponse(url: url, statusCode: Self.status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(Self.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@main
enum HTTPSVaultTests {
    static func main() throws {
        checkTokenGuides()
        let id = UUID(), account = UUID()
        func item(_ host: String = "github.com", _ user: String = "personal") -> HTTPSCredential {
            HTTPSCredential(id: id, accountID: account, host: host, username: user)
        }
        let ref = item()
        let variants = [
            item("github.com:443"), item("gitlab.com"), item("github.com", "company"),
            HTTPSCredential(id: UUID(), accountID: account, host: ref.host, username: ref.username),
            HTTPSCredential(id: id, accountID: UUID(), host: ref.host, username: ref.username)
        ]
        for bad in ["", "a\nb", "a b", String(repeating: "a", count: 4097)] {
            rejected { try HTTPSVault.put(bad, for: ref) }
            rejected { _ = try HTTPSIdentity.verify(bad, for: ref) }
        }
        try HTTPSVault.put("fake-personal", for: ref)
        rejected { try HTTPSVault.put("fake-company", for: ref) }
        for other in variants {
            rejected { _ = try HTTPSVault.get(other) }
            try HTTPSVault.put("fake-company", for: other)
            let actual = try HTTPSVault.get(other)
            precondition(actual == "fake-company")
            try HTTPSVault.remove(other)
            try HTTPSVault.remove(other)
        }
        let actual = try HTTPSVault.get(ref)
        precondition(actual == "fake-personal")
        try HTTPSVault.remove(ref)
        rejected { _ = try HTTPSVault.get(ref) }

        for host in ["github.com:443", "api.github.com", "github.com.test", "gitlab.com@localhost", "gitee.com/", "127.0.0.1"] {
            precondition(!HTTPSIdentity.supports(host))
            let result = try HTTPSIdentity.verify("fake-personal", for: item(host))
            precondition(result == nil)
        }
        precondition(IdentityFixture.requests == 0)
        for host in ["github.com", "gitlab.com", "gitee.com"] {
            precondition(HTTPSIdentity.supports(host))
            let name = host == "gitlab.com" ? "company" : "personal"
            let token = "fake-" + name
            let verified = try HTTPSIdentity.verify(token, for: item(host, name))
            precondition(verified?.lowercased() == name)
            rejected { _ = try HTTPSIdentity.verify(token, for: item(host, "wrong")) }
        }
        IdentityFixture.body = #"{"login":"personal","message":"fake-personal"}"#
        for status in [301, 302, 307, 400, 401, 403, 404, 500] {
            IdentityFixture.status = status
            rejected { _ = try HTTPSIdentity.verify("fake-personal", for: ref) }
        }
        IdentityFixture.status = 200
        for body in ["{}", "fake-personal", #"{"login":"personal\n"}"#, String(repeating: "x", count: 530000)] {
            IdentityFixture.body = body
            rejected { _ = try HTTPSIdentity.verify("fake-personal", for: ref) }
        }
        print("HTTPSVault 内存钥匙串隔离与三平台模拟身份核验测试通过")
    }

    private static func checkTokenGuides() {
        let hosted = [
            ("github.com", "/settings/personal-access-tokens/new?name=GitPick&contents=write", ["Contents", "Read and write"]),
            ("gitee.com", "/profile/personal_access_tokens/new", ["projects", "user_info"]),
            ("gitlab.com", "/-/user_settings/personal_access_tokens?name=GitPick&scopes=write_repository,read_user",
             ["write_repository", "read_user"])
        ]
        for (host, path, scopes) in hosted {
            let guide = TokenGuide(host: "  " + host.uppercased() + " ")!
            precondition(guide.page.absoluteString == "https://" + host + path)
            precondition(guide.shortcuts.isEmpty && scopes.allSatisfy { guide.permissions.contains($0) })
        }
        for host in ["gitlab.corp:8443", "github.com.test", "gitee.com:443", "localhost", "127.0.0.1:3000", "[::1]:8443"] {
            let guide = TokenGuide(host: host)!
            let origin = "https://" + host + "/"
            precondition(guide.page.absoluteString == origin)
            precondition(guide.shortcuts.map { $0.url.absoluteString } == [
                origin + "-/user_settings/personal_access_tokens", origin + "user/settings/applications"
            ])
        }
        for host in ["", " ", "git lab.com", "git\nlab.com", "gitlab.com:0", "gitlab.com:65536", "host:bad",
                     "http://gitlab.com", "user:secret@host", "github.com@host", "gitlab.com/repo.git",
                     "gitee.com?key=value", "host#fragment", "example.org%2Fpath", "gitlab.com\\path"] {
            precondition(TokenGuide(host: host) == nil, "Invalid host got a token URL")
        }
        print("令牌入口、权限提示、自建主机与非法地址测试通过")
    }

    private static func rejected(_ operation: () throws -> Void) {
        do { try operation(); preconditionFailure("应拒绝本次操作") }
        catch {
            precondition(!error.localizedDescription.contains("fake-personal") && !error.localizedDescription.contains("fake-company"))
        }
    }
}
