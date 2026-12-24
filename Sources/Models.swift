import Foundation

/// Non-secret identity. Token bytes only travel over a pipe to the bundled helper.
struct HTTPSCredential: Codable, Equatable, Sendable {
    let id: UUID
    let accountID: UUID
    let host: String
    let username: String

    static func validToken(_ token: String) -> Bool {
        !token.isEmpty && token.utf8.count <= 4096 &&
            token.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil
    }
}

struct HTTPSBinding: Codable, Equatable, Sendable {
    let credential: HTTPSCredential
    let targetID: String
    let path: String
}

struct Login: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var host = ""
    var method: Transport = .https
    var httpsUser = ""
    var sshKey = ""
    var sshUser: String?
    var useSSHConfig = false
    var expectedUser: String?
    var keyPage: String?
    var credential: HTTPSCredential?

    var destination: String { method.rawValue + "://" + host.lowercased() }
}

struct Profile: Codable, Identifiable, Equatable, Sendable {
    var id: UUID = UUID()
    var label: String
    var name: String
    var email: String
    var sshKey: String
    var httpsUser: String = ""
    var host: String = ""
    var method: Transport?
    var sshUser: String?

    // The first login retains the v1 fields, so a v1 library can load without a rewrite.
    var otherLogins: [Login]?
    var category: String?
    var starred: Bool?
    var compatibility: Bool?
    var expectedUser: String?
    var keyPage: String?
    var credential: HTTPSCredential?

    var group: String {
        get { category ?? "" }
        set { category = newValue.isEmpty ? nil : newValue }
    }
    var favorite: Bool {
        get { starred == true }
        set { starred = newValue }
    }
    var useSSHConfig: Bool {
        get { compatibility == true }
        set { compatibility = newValue }
    }
    var logins: [Login] {
        get {
            [Login(id: id, host: host, method: transport, httpsUser: httpsUser, sshKey: sshKey,
                   sshUser: sshUser, useSSHConfig: useSSHConfig, expectedUser: expectedUser, keyPage: keyPage, credential: credential)]
                + (otherLogins ?? [])
        }
        set {
            guard let first = newValue.first else { return }
            host = first.host
            method = first.method
            httpsUser = first.httpsUser
            sshKey = first.sshKey
            sshUser = first.sshUser
            useSSHConfig = first.useSSHConfig
            expectedUser = first.expectedUser
            keyPage = first.keyPage
            credential = first.credential
            otherLogins = newValue.count > 1 ? Array(newValue.dropFirst()) : nil
        }
    }

    func resolved(for state: RepositoryState) -> Profile? {
        let candidates = logins.filter {
            $0.method == state.transport.accountMethod && $0.host.lowercased() == state.remoteHost.lowercased()
        }
        guard candidates.count == 1 else { return nil }
        var copy = self
        copy.logins = candidates
        return copy
    }

    static func sensitiveUsername(_ text: String) -> Bool {
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return value.contains(":") || ["ghp_", "github_pat_", "gho_", "ghu_", "ghs_", "ghr_",
                                       "glpat-", "gldt-", "gloas-", "gitea_"].contains(where: value.hasPrefix)
    }

    static func validSSHUser(_ user: String) -> Bool {
        !user.isEmpty && !user.hasPrefix("-") && user.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || "_.@-".contains($0))
        }
    }
}

enum Transport: String, Codable, Sendable {
    case ssh, https, http, git, local, other, none

    var supportsLogin: Bool { self == .ssh || self == .https || self == .http }
    var accountMethod: Transport { supportsLogin ? self : .other }
}

struct RepositoryState: Equatable, Sendable {
    let root: URL
    let gitDirectory: URL
    let name: String
    let email: String
    let remoteHost: String
    let transport: Transport
    let localName: String?
    let localEmail: String?
    let localSSH: String?
    let effectiveSSH: String
    let managedKey: String?
    let managedUser: String?
    var localHTTPS: String? = nil
    var effectiveHTTPS: String = ""
    let remoteIssue: String?
    let identityOverridden: Bool
    let usesKeychain: Bool
    var remoteName: String = ""
    var remotePath: String = ""
    var remoteUser: String = ""
    var targetID: String = ""
    var worktreeCount: Int = 1
    var identitySource: String = ""
    var managedCompatibility: Bool = false
    var managedConnection: String? = nil
    var managedHost: String? = nil
    var httpsBinding: HTTPSBinding? = nil
    var httpsIssue: String? = nil
    var httpsConflict: String? = nil
    var httpsFingerprint: String? = nil
    var httpsExecutable: String? = nil
    var originalInteractive: String? = nil
}

struct GitSnapshot: Codable, Equatable, Sendable {
    let targetID: String
    let name: String?
    let email: String?
    let httpsUser: String?
    let key: String?
    let user: String?
    let useSSHConfig: Bool
    let connection: String?
    let host: String?
    let httpsBinding: HTTPSBinding?

    init(_ state: RepositoryState) {
        targetID = state.targetID
        httpsBinding = state.httpsBinding
        name = state.localName
        email = state.localEmail
        httpsUser = state.localHTTPS
        key = state.transport == .ssh ? state.managedKey : nil
        user = state.transport == .ssh ? state.managedUser : nil
        useSSHConfig = state.transport == .ssh && state.managedCompatibility
        host = state.transport == .ssh ? state.managedHost : nil
        connection = state.transport == .ssh ? state.managedConnection : nil
    }
}

extension Profile {
    var platform: String {
        switch host {
        case "github.com": return "GitHub"
        case "gitee.com": return "Gitee"
        case "gitlab.com": return "GitLab"
        case "": return "本地"
        default: return host
        }
    }

    var transport: Transport {
        method ?? (!sshKey.isEmpty ? .ssh : !httpsUser.isEmpty ? .https : .other)
    }
    var methodTitle: String { credential != nil ? "HTTPS 托管" : (transport.supportsLogin ? transport.title : "仅署名") }
    var loginDescription: String {
        if let credential { return "托管 · @" + credential.username }
        if !transport.supportsLogin { return "仅切换署名" }
        return sshKey.isEmpty ? "@" + httpsUser : (sshUser.map { $0 + " · " } ?? "") + (sshKey as NSString).lastPathComponent
    }

    func normalized() -> Profile {
        let trim: (String) -> String = { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        let optional: (String?) -> String? = { $0.map(trim).flatMap { $0.isEmpty ? nil : $0 } }
        var copy = self
        copy.name = trim(name)
        copy.email = trim(email)
        copy.label = trim(label)
        copy.group = trim(group)
        copy.logins = logins.map { login in
            var value = login
            value.host = trim(login.host).lowercased()
            value.sshKey = (trim(login.sshKey) as NSString).expandingTildeInPath
            value.httpsUser = trim(login.httpsUser)
            value.sshUser = optional(login.sshUser)
            value.keyPage = optional(login.keyPage)
            value.expectedUser = optional(login.expectedUser)
            return value
        }
        return copy
    }

    var validationError: String? {
        var destinations = Set<String>()
        for login in logins {
            guard destinations.insert(login.destination).inserted else {
                return "同一账号下的主机和协议不能重复。"
            }
            var copy = self
            copy.logins = [login]
            if let issue = copy.loginError { return issue }
        }
        return nil
    }

    private var loginError: String? {
        if let ref = credential {
            guard transport == .https, ref.host == host, ref.username == httpsUser, ref.accountID == id else {
                return "托管凭据与当前账号、主机或用户名不匹配，请重新绑定。"
            }
        }
        if Self.sensitiveUsername(expectedUser ?? "") || Self.sensitiveUsername(sshUser ?? "") {
            return "登录用户名不能包含密码或令牌。"
        }
        if let page = keyPage, !page.isEmpty {
            guard let parts = URLComponents(string: page), parts.scheme?.lowercased() == "https",
                  parts.host != nil, parts.user == nil, parts.password == nil,
                  parts.query == nil, parts.fragment == nil else {
                return "密钥设置页需使用 HTTPS 地址，不能包含登录信息或查询参数。"
            }
        }
        if [label, name, email, host, httpsUser, sshKey, group, expectedUser ?? ""].contains(where: { $0.rangeOfCharacter(from: .controlCharacters) != nil }) {
            return "账号信息中不能包含换行符或控制字符。"
        }
        if label.isEmpty { return "请填写账号备注，方便区分公司和个人账号。" }
        if name.isEmpty || name.contains(where: { "<>".contains($0) }) { return "请填写有效的提交姓名。" }
        let parts = email.split(separator: "@", omittingEmptySubsequences: false)
        if parts.count != 2 || parts.contains(where: \.isEmpty) || email.contains(where: { $0.isWhitespace || "<>".contains($0) }) {
            return "请填写该账号绑定的提交邮箱。"
        }
        if host.isEmpty && transport.supportsLogin || !host.isEmpty && !Self.validHost(host) {
            return "请填写域名或 IP，可带端口，例如 git.example.com:8443。"
        }
        if !transport.supportsLogin {
            return sshKey.isEmpty && httpsUser.isEmpty ? nil : "仅署名模式不需要登录信息。"
        }
        if transport == .ssh {
            if let sshUser, !Self.validSSHUser(sshUser) { return "请填写有效的 SSH 用户名，或留空沿用仓库设置。" }
            if sshKey.contains("%") { return "SSH 私钥路径不能包含 % 字符。" }
            if !httpsUser.isEmpty || !sshKey.hasPrefix("/") || sshKey.lowercased().hasSuffix(".pub") ||
                !FileManager.default.isReadableFile(atPath: sshKey) ||
                (try? URL(fileURLWithPath: sshKey).resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) != true {
                return "请选择可读取的 SSH 私钥文件，不能使用 .pub 公钥。"
            }
            if let reason = Profile.keyProblem(sshKey) { return reason }
        } else if !sshKey.isEmpty || httpsUser.isEmpty || httpsUser.hasPrefix("@") ||
                    httpsUser.contains(where: { $0.isWhitespace || "/:?#".contains($0) }) ||
                    Self.sensitiveUsername(httpsUser) {
            return "请填写平台的登录用户名，不能填写密码或令牌。"
        }
        return nil
    }

    static func validHost(_ text: String) -> Bool {
        guard !text.contains(where: { $0.isWhitespace || "/@?#%\\".contains($0) }),
              !text.hasSuffix(":"), let parts = URLComponents(string: "https://" + text),
              let host = parts.host, !host.isEmpty, parts.path.isEmpty else { return false }
        if let port = parts.port { return (1...65535).contains(port) }
        return !text.contains(":") || (text.hasPrefix("[") && text.hasSuffix("]"))
    }
}

extension Transport {
    var title: String {
        switch self {
        case .ssh: return "SSH"
        case .https: return "HTTPS"
        case .http: return "HTTP"
        case .git: return "git://"
        case .local: return "本地路径"
        case .other: return "其他协议"
        case .none: return "无远程"
        }
    }
}

extension RepositoryState {
    var usesLegacySSH: Bool { transport == .ssh && managedKey != nil && managedHost == nil }
    var activeKey: String? {
        guard transport == .ssh, managedHost == nil || managedHost == remoteHost else { return nil }
        return managedKey
    }
    var setupIssue: String? {
        if let remoteIssue { return remoteIssue }
        if transport == .ssh && managedKey == nil && (!effectiveSSH.isEmpty || localSSH != nil) {
            return "已有自定义 core.sshCommand。为保留原设置，暂时无法切换 SSH 账号。"
        }
        return transport.supportsLogin && remoteHost.isEmpty ? "无法识别推送主机。" : nil
    }

    func issue(for account: Profile) -> String? {
        if let setupIssue { return setupIssue }
        if account.resolved(for: self) == nil {
            if !transport.supportsLogin { return "当前推送方式无法指定登录账号。请添加此仓库的「仅署名」账号，或单独配置 SSH 或 HTTPS 推送地址。" }
            return "此账号用于 \(account.platform) · \(account.methodTitle)。请选择 \(remoteHost) · \(transport.title) 的账号。"
        }
        guard let login = account.resolved(for: self) else { return "找不到兼容的登录方式。" }
        if login.credential != nil, let httpsConflict { return httpsConflict }
        return login.validationError
    }

    func matches(_ account: Profile) -> Bool {
        guard let account = account.resolved(for: self), setupIssue == nil, !identityOverridden,
              account.transport == transport.accountMethod, account.name == name, account.email == email else { return false }
        switch transport {
        case .https, .http:
            guard httpsIssue == nil, !account.httpsUser.isEmpty, account.httpsUser == effectiveHTTPS else { return false }
            if let bound = httpsBinding {
                return bound.credential == account.credential && bound.targetID == targetID && httpsConflict == nil
            }
            return account.credential == nil
        case .ssh: return (managedHost == nil || managedHost == remoteHost) && account.sshKey == managedKey && account.sshUser == managedUser && account.useSSHConfig == managedCompatibility && effectiveSSH == localSSH
        default: return true
        }
    }

    var loginDescription: String {
        switch transport {
        case .https, .http:
            if let binding = httpsBinding { return "GitPick 托管 · @" + binding.credential.username }
            return effectiveHTTPS.isEmpty ? "由凭据助手选择" : "系统凭据 · @" + effectiveHTTPS
        case .ssh:
            let login = managedUser.map { $0 + " · " } ?? ""
            return activeKey.map { login + ($0 as NSString).lastPathComponent } ?? "沿用 SSH 配置"
        default: return "仅切换署名"
        }
    }
}

extension Profile {
    static func keyProblem(_ path: String) -> String? {
        let file = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              attrs[.type] as? FileAttributeType == .typeRegular, FileManager.default.isReadableFile(atPath: file.path) else {
            return "找不到可读取的 SSH 私钥，请编辑账号并重新选择。"
        }
        if let permissions = attrs[.posixPermissions] as? NSNumber, permissions.intValue & 0o077 != 0 {
            return "私钥权限过宽，其他用户可能有权访问。请检查文件权限后再使用。"
        }
        return nil
    }
}

