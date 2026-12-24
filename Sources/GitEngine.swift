import Darwin
import Foundation
import CryptoKit

enum GitEngine {
    struct Issue: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    static func digest(_ string: String) -> String {
        SHA256.hash(data: Data(string.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func inspect(_ directory: URL) throws -> RepositoryState {
        let paths = try git(directory, ["rev-parse", "--show-toplevel", "--path-format=absolute", "--git-common-dir"],
                            failure: "无法打开 Git 工作区，请选择受信任的本地仓库文件夹。")
            .split(separator: "\n")
        guard paths.count == 2 else { throw Issue("无法识别仓库路径。") }
        let root = URL(fileURLWithPath: String(paths[0]), isDirectory: true)
        let common = URL(fileURLWithPath: String(paths[1]), isDirectory: true)
        let local = try values(root, local: true).settings
        let (effective, origins) = try values(root, local: false)
        let worktrees = try git(root, ["worktree", "list", "--porcelain", "-z"])
            .split(separator: "\0").filter { $0.hasPrefix("worktree ") }.count
        let remote = try remote(root, settings: effective)
        var localHTTPS: String?
        var effectiveHTTPS = ""
        var usesKeychain = false
        if let match = remote.matchURL {
            let key = usernameKey(remote.transport, remote.host)
            let raw = try git(root, ["config", "--local", "--no-includes", "--null", "--get-all", key], allowMissing: true)
            if !raw.isEmpty {
                guard !raw.dropLast().contains("\0") else { throw Issue("当前推送地址有多个登录名，请先手动合并配置。") }
                localHTTPS = String(raw.dropLast())
            }
            effectiveHTTPS = try git(root, ["config", "--get-urlmatch", "credential.username", match], allowMissing: true)
            guard [localHTTPS ?? "", effectiveHTTPS].allSatisfy({
                !Profile.sensitiveUsername($0) && $0.rangeOfCharacter(from: .controlCharacters) == nil
            }) else {
                throw Issue("Git 登录名可能包含密码或令牌。请先检查 credential.username，GitPick 不会保存该值。")
            }
            usesKeychain = try git(root, ["config", "--get-urlmatch", "credential.helper", match],
                                   allowMissing: true) == "osxkeychain"
        }
        let overrides = ["author.name", "author.email", "committer.name", "committer.email"].filter { key in
            guard let value = effective[key] else { return false }
            return value != effective["user." + key.split(separator: ".")[1]]
        }
        let nameOrigin = origins["user.name"] ?? "未配置"
        let emailOrigin = origins["user.email"] ?? "未配置"
        var source = nameOrigin == emailOrigin ? nameOrigin : "姓名 \(nameOrigin) · 邮箱 \(emailOrigin)"
        if !overrides.isEmpty {
            let details = overrides.map { key in
                let value = (effective[key] ?? "").components(separatedBy: .controlCharacters).joined(separator: " ")
                return "\(key) = \(value)（\(origins[key] ?? "来源未知")）"
            }
            source += " · 已覆盖 " + details.joined(separator: "、")
        }
        let managed = local["core.sshcommand"].flatMap { managedIdentity($0, common: common) }
        var result = RepositoryState(
            root: root, gitDirectory: common,
            name: effective["user.name"] ?? "", email: effective["user.email"] ?? "",
            remoteHost: remote.host, transport: remote.transport,
            localName: local["user.name"], localEmail: local["user.email"],
            localSSH: local["core.sshcommand"], effectiveSSH: effective["core.sshcommand"] ?? "",
            managedKey: managed?.key, managedUser: managed?.user,
            localHTTPS: localHTTPS, effectiveHTTPS: effectiveHTTPS, remoteIssue: remote.issue,
            identityOverridden: !overrides.isEmpty, usesKeychain: usesKeychain,
            remoteName: remote.name, remotePath: remote.path, remoteUser: remote.user, targetID: remote.id,
            worktreeCount: max(1, worktrees), identitySource: source,
            managedCompatibility: managed?.connection != nil, managedConnection: managed?.connection,
            managedHost: managed?.host
        )
        try ManagedHTTPS.inspect(&result)
        return result
    }

    static func apply(_ profile: Profile, to previous: RepositoryState) throws -> RepositoryState {
        try apply(profile, to: previous, sshConfigFile: nil)
    }

    static func apply(_ profile: Profile, to previous: RepositoryState, sshConfigFile: URL?) throws -> RepositoryState {
        let invalid = CharacterSet.controlCharacters.union(CharacterSet(charactersIn: "<>"))
        guard !profile.name.isEmpty, !profile.email.isEmpty,
              (profile.name + profile.email).rangeOfCharacter(from: invalid) == nil else {
            throw Issue("请填写有效的提交姓名和邮箱。")
        }
        guard profile.host.isEmpty || profile.host.lowercased() == previous.remoteHost.lowercased() else {
            throw Issue("账号所属主机与当前仓库不一致。")
        }
        guard profile.sshKey.isEmpty || profile.httpsUser.isEmpty else { throw Issue("请选择一种登录方式。") }
        if let issue = previous.remoteIssue, !profile.sshKey.isEmpty || !profile.httpsUser.isEmpty {
            throw Issue(issue)
        }
        var https = previous.localHTTPS
        if !profile.httpsUser.isEmpty {
            guard [.https, .http].contains(previous.transport), profile.transport == previous.transport else {
                throw Issue("账号的登录协议与当前仓库的推送协议不一致。")
            }
            guard !Profile.sensitiveUsername(profile.httpsUser),
                  profile.httpsUser.rangeOfCharacter(from: .controlCharacters.union(.whitespaces)) == nil else {
                throw Issue("请填写登录用户名，不能包含空白、密码或令牌。")
            }
            https = profile.httpsUser
        }
        var binding: HTTPSBinding?
        if let ref = profile.credential {
            guard ref.accountID == profile.id, ref.username == https, profile.transport == .https else {
                throw Issue("HTTPS 凭据与当前账号不匹配。")
            }
            binding = try ManagedHTTPS.create(ref, state: previous)
            try CredentialBridge.check(ref)
        }
        var ssh = previous.localSSH
        var connection: SSHConnection?
        if !profile.sshKey.isEmpty {
            guard previous.transport == .ssh, profile.transport == .ssh else {
                throw Issue("账号的登录协议与当前仓库的推送协议不一致。")
            }
            guard (ssh == nil || previous.managedKey != nil), previous.effectiveSSH == (ssh ?? "") else {
                throw Issue("已有自定义 core.sshCommand。为保留原设置，暂时无法切换 SSH 账号。")
            }
            if profile.useSSHConfig {
                connection = try SSHConnection.resolve(previous, user: profile.sshUser, file: sshConfigFile)
            }
            ssh = try sshCommand(for: profile.sshKey, user: profile.sshUser, host: previous.remoteHost, connection: connection)
        } else if previous.transport == .ssh, previous.managedKey != nil {
            ssh = nil
        }
        return try update(previous, name: profile.name, email: profile.email, ssh: ssh, https: https, binding: binding, connection: connection) { state in
            guard state.name == profile.name, state.email == profile.email,
                  profile.httpsUser.isEmpty || state.effectiveHTTPS == https,
                  profile.sshKey.isEmpty || (state.effectiveSSH == ssh && state.managedKey == profile.sshKey &&
                                             state.managedHost == state.remoteHost && state.managedCompatibility == profile.useSSHConfig) else { return false }
            // author.* and committer.* take precedence over user.* for real commits.
            for variable in ["GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"] {
                let identity = try git(state.root, ["var", variable], failure: "Git 无法生成有效的提交署名。")
                guard identity.hasPrefix("\(profile.name) <\(profile.email)> ") else {
                    throw Issue("实际署名与账号不一致，请检查 author.*、committer.* 配置及姓名格式。")
                }
            }
            return true
        }
    }

    static func restore(_ previous: RepositoryState, ifCurrent current: RepositoryState) throws -> RepositoryState {
        guard previous.root == current.root, previous.gitDirectory == current.gitDirectory,
              previous.targetID == current.targetID, previous.transport == current.transport, previous.remoteHost == current.remoteHost else {
            throw Issue("仓库或推送地址已切换，无法撤销。")
        }
        if previous.localSSH != current.localSSH {
            guard current.transport == .ssh, current.effectiveSSH == (current.localSSH ?? ""),
                  current.localSSH.map({ managedIdentity($0, common: current.gitDirectory) != nil }) ?? true,
                  previous.localSSH.map({ managedIdentity($0, common: previous.gitDirectory) != nil }) ?? true else {
                throw Issue("SSH 配置不是由 GitPick 管理，无法撤销。")
            }
        }
        return try update(current, name: previous.localName, email: previous.localEmail,
                          ssh: previous.localSSH, https: previous.localHTTPS, binding: previous.httpsBinding, helperPath: previous.httpsExecutable) {
            $0 == previous
        }
    }

    /// History contains local fields only. Never deserialize an executable command.
    static func restore(_ snapshot: GitSnapshot, ifCurrent current: RepositoryState) throws -> RepositoryState {
        guard !snapshot.targetID.isEmpty, snapshot.targetID == current.targetID else {
            throw Issue("推送目标已变化，无法恢复这条记录。")
        }
        var ssh = current.localSSH
        var https = current.localHTTPS
        var connection: SSHConnection?
        switch current.transport {
        case .ssh:
            guard ssh == nil || current.managedKey != nil, current.effectiveSSH == (ssh ?? "") else {
                throw Issue("当前仓库有自定义 SSH 命令，不能用历史记录覆盖。")
            }
            if snapshot.key == current.managedKey, snapshot.user == current.managedUser, snapshot.host == current.managedHost,
               snapshot.connection == current.managedConnection, snapshot.useSSHConfig == current.managedCompatibility {
                break
            }
            if let issue = current.remoteIssue { throw Issue(issue) }
            if let key = snapshot.key {
                if snapshot.useSSHConfig {
                    guard let data = snapshot.connection, let parsed = SSHConnection.decode(data),
                          let host = snapshot.host, parsed.host == SSHConnection.hostName(host) else {
                        throw Issue("记录中的 SSH 连接设置无效，请重新应用账号。")
                    }
                    connection = parsed
                }
                ssh = try sshCommand(for: key, user: snapshot.user, host: snapshot.host, connection: connection)
            } else {
                ssh = nil
            }
        case .https, .http:
            if let issue = current.remoteIssue, current.localHTTPS != snapshot.httpsUser { throw Issue(issue) }
            if let user = snapshot.httpsUser, Profile.sensitiveUsername(user) || user.rangeOfCharacter(from: .controlCharacters) != nil {
                throw Issue("历史记录中的登录名无效，请重新应用账号。")
            }
            https = snapshot.httpsUser
        default: break
        }
        if let binding = snapshot.httpsBinding {
            guard binding.credential.username == https else { throw Issue("历史记录中的托管账号与用户名不一致。") }
            try CredentialBridge.check(binding.credential)
        }
        return try update(current, name: snapshot.name, email: snapshot.email, ssh: ssh, https: https,
                          binding: snapshot.httpsBinding, connection: connection) { actual in
            guard GitSnapshot(actual) == snapshot else { return false }
            if snapshot.name != current.localName, let name = snapshot.name, actual.name != name { return false }
            if snapshot.email != current.localEmail, let email = snapshot.email, actual.email != email { return false }
            if https != current.localHTTPS, let https, actual.effectiveHTTPS != https { return false }
            if ssh != current.localSSH, let ssh, actual.effectiveSSH != ssh { return false }
            return true
        }
    }

    // core.sshCommand applies to the entire repository. Route only Git's selected SSH
    // host and explicit port through the managed identity. Other remotes keep system SSH.
    // All dynamic arguments are passed as data. Neither eval nor a user script is used.
    private static let router = #"""
    expected=$1
    port=$2
    config=$3
    login=$4
    key=$5
    shift 5
    matches() {
        actual=0
        while getopts "46GTo:p:F:" flag; do
            case "$flag" in
                p) actual=$OPTARG ;;
                \?) exit 1 ;;
            esac
        done
        shift $((OPTIND - 1))
        name=$(printf "%s" "${1##*@}" | /usr/bin/tr "[:upper:]" "[:lower:]")
        [ "$name" = "$expected" ] && [ "$actual" = "$port" ]
    }
    if ! matches "$@"; then exec /usr/bin/ssh "$@"; fi
    if [ "$config" != "-" ]; then
        common=$(/usr/bin/git rev-parse --path-format=absolute --git-common-dir) || exit 1
        config="$common/gitpick-ssh-$config.conf"
    else
        config=/dev/null
    fi
    if [ "$login" != "-" ]; then set -- -l "$login" "$@"; fi
    exec /usr/bin/ssh -F "$config" -o IdentitiesOnly=yes -o IdentityFile=none -i "$key" "$@"
    """#
    private static let scopedPrefix = "GITPICK_SSH=2 /bin/sh -c '\(router)' gitpick "
    private static let legacyPrefix = "GITPICK_SSH=1 /usr/bin/ssh -F /dev/null -o IdentitiesOnly=yes -o IdentityFile=none "

    private static func quotedCommand(_ key: String, user: String?, host: String?, connection: SSHConnection?) -> String? {
        let quoted = "'" + key.replacingOccurrences(of: "'", with: "'\\''") + "'"
        guard let host else {
            guard connection == nil else { return nil }
            return legacyPrefix + (user.map { "-l \($0) " } ?? "") + "-i " + quoted
        }
        let name = SSHConnection.hostName(host)
        let port = URLComponents(string: "ssh://" + host)?.port
        let canonical = (name.contains(":") ? "[\(name)]" : name) + (port.map { ":\($0)" } ?? "")
        guard SSHConnection.validName(name), canonical == host, (1...65535).contains(port ?? 22),
              connection == nil || connection?.host == name else { return nil }
        return scopedPrefix + "\(name) \(port ?? 0) \(connection?.checksum ?? "-") \(user ?? "-") " + quoted
    }

    private struct ManagedIdentity {
        let key: String
        let user: String?
        let host: String?
        let connection: String?
    }

    // Recognize only exact generated commands. Old installations keep their original
    // scope until the user chooses an account again.
    private static func managedIdentity(_ value: String, common: URL) -> ManagedIdentity? {
        guard value.hasSuffix("'") else { return nil }
        var connection: SSHConnection?
        var host: String?
        var user: String?
        var suffix: Substring
        if value.hasPrefix(scopedPrefix) {
            let fields = value.dropFirst(scopedPrefix.count).split(separator: " ", maxSplits: 4)
            guard fields.count == 5 else { return nil }
            let name = fields[0].contains(":") ? "[\(fields[0])]" : String(fields[0])
            host = name + (fields[1] == "0" ? "" : ":\(fields[1])")
            if fields[2] != "-" {
                guard let parsed = SSHConnection.read(from: common, checksum: String(fields[2])) else { return nil }
                connection = parsed
            }
            if fields[3] != "-" { user = String(fields[3]) }
            suffix = fields[4]
        } else if value.hasPrefix(legacyPrefix) {
            suffix = value.dropFirst(legacyPrefix.count)
            if suffix.hasPrefix("-l ") {
                let token = String(suffix.dropFirst(3).prefix { $0 != " " })
                user = token
                suffix = suffix.dropFirst(token.count + 4)
            }
            guard suffix.hasPrefix("-i '") else { return nil }
            suffix = suffix.dropFirst(3)
        } else { return nil }
        if let user, !Profile.validSSHUser(user) || Profile.sensitiveUsername(user) { return nil }
        guard suffix.hasPrefix("'") else { return nil }
        let key = suffix.dropFirst().dropLast().replacingOccurrences(of: "'\\''", with: "'")
        guard key.hasPrefix("/"), !key.contains("%"), key.rangeOfCharacter(from: .controlCharacters) == nil,
              quotedCommand(key, user: user, host: host, connection: connection) == value else { return nil }
        return ManagedIdentity(key: key, user: user, host: host, connection: connection?.encoded)
    }

    private static func sshCommand(for key: String, user: String?, host: String?, connection: SSHConnection?) throws -> String {
        if let user, !Profile.validSSHUser(user) || Profile.sensitiveUsername(user) { throw Issue("请填写有效的 SSH 用户名。") }
        guard key.hasPrefix("/"), !key.lowercased().hasSuffix(".pub"), !key.contains("%"),
              key.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Issue("请选择 SSH 私钥文件，路径须为绝对路径且不能含 % 或控制字符。")
        }
        if let reason = Profile.keyProblem(key) { throw Issue(reason) }
        guard let command = quotedCommand(key, user: user, host: host, connection: connection) else {
            throw Issue("无法确认 SSH 连接主机或端口。")
        }
        return command
    }

    private static func values(_ root: URL, local: Bool) throws -> (settings: [String: String], origins: [String: String]) {
        let scope = local ? ["--local", "--no-includes"] : ["--includes"]
        let keys = local ? #"^(user\.(name|email)|core\.sshcommand)$"#
            : #"^((user|author|committer)\.(name|email)|core\.sshcommand|remote\.pushdefault|branch\..*\.(remote|pushremote))$"#
        let output = try git(root, ["config"] + scope + ["--null", "--show-scope", "--show-origin", "--get-regexp", keys], allowMissing: true)
        let entries = output.split(separator: "\0")
        guard entries.count % 3 == 0 else { throw Issue("无法确认 Git 配置来源。") }
        var result: [String: String] = [:]
        var origins: [String: String] = [:]
        let scopes = ["system": "系统", "global": "全局", "local": "仓库", "worktree": "工作树", "command": "命令行"]
        for index in stride(from: 0, to: entries.count, by: 3) {
            let entry = entries[index + 2]
            let pair = entry.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            if local, result[key] != nil { throw Issue("仓库中有多条 \(key)，请先手动合并配置。") }
            result[key] = pair.count == 2 ? String(pair[1]) : ""
            let scopeName = scopes[String(entries[index])] ?? "其他"
            let file = entries[index + 1]
            let basename = file.hasPrefix("file:") ? (String(file.dropFirst(5)) as NSString).lastPathComponent : ""
            origins[key] = basename.isEmpty ? scopeName : "\(scopeName) · \(basename)"
        }
        return (result, origins)
    }

    private struct Remote {
        var host = ""
        var transport: Transport = .other
        var matchURL: String?
        var issue: String?
        var name = ""
        var path = ""
        var user = ""
        var id = GitEngine.digest("no-remote")
    }

    private static func usernameKey(_ transport: Transport, _ host: String) -> String {
        "credential.\(transport.rawValue)://\(host).username"
    }

    private static func remote(_ root: URL, settings: [String: String]) throws -> Remote {
        let names = try git(root, ["remote"]).split(separator: "\n")
        guard let first = names.first else { return Remote(transport: .none) }
        let ref = try git(root, ["symbolic-ref", "--quiet", "HEAD"], allowMissing: true)
        let branch = ref.dropFirst("refs/heads/".count)
        let configured = settings["branch.\(branch).pushremote"] ?? settings["remote.pushdefault"]
            ?? settings["branch.\(branch).remote"]
        guard configured != nil || names.contains("origin") || names.count == 1 else {
            return Remote(issue: "有多个远程且没有默认推送目标，请先设置 remote.pushDefault。",
                          id: digest("ambiguous\0" + names.joined(separator: "\0")))
        }
        let name = configured ?? (names.contains("origin") ? "origin" : String(first))
        guard names.contains(Substring(name)) else {
            return Remote(issue: "找不到当前分支配置的推送目标，请先检查 Git 远程。", id: digest(name + "\0"))
        }
        let raw = try git(root, ["remote", "get-url", "--push", "--all", "--", name])
        let urls = raw.split(separator: "\n", omittingEmptySubsequences: false)
        var result = parseRemote(String(urls.first ?? ""))
        result.name = name
        result.id = digest(name + "\0" + raw)
        if urls.count != 1 { result.issue = "当前远程有多个推送地址，请先保留一个推送目标。" }
        return result
    }

    static func address(_ raw: String) -> (host: String, transport: Transport) {
        let remote = parseRemote(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        return (remote.host, remote.transport)
    }

    private static func parseRemote(_ raw: String) -> Remote {
        guard !raw.isEmpty, raw.rangeOfCharacter(from: .controlCharacters) == nil else { return Remote() }
        if raw.contains("://") {
            guard let parts = URLComponents(string: raw), let scheme = parts.scheme?.lowercased() else { return Remote() }
            if scheme == "file" { return Remote(transport: .local) }
            guard let domain = parts.host, !domain.isEmpty,
                  !domain.contains(where: { $0.isWhitespace || "/@?#".contains($0) }),
                  domain.rangeOfCharacter(from: .controlCharacters) == nil else { return Remote() }
            let host = domain.lowercased() + (parts.port.map { ":\($0)" } ?? "")
            let path = String(parts.percentEncodedPath.drop(while: { $0 == "/" }))
            switch scheme {
            case "ssh", "git+ssh", "ssh+git":
                let user = parts.user ?? ""
                guard parts.password == nil, !Profile.sensitiveUsername(user), user.isEmpty || Profile.validSSHUser(user) else {
                    return Remote(host: host, transport: .ssh, issue: "请先移除 SSH 地址中的密码或检查连接用户名。")
                }
                return Remote(host: host, transport: .ssh, path: path, user: user)
            case "git": return Remote(host: host, transport: .git, path: path)
            case "https", "http":
                let transport: Transport = scheme == "https" ? .https : .http
                guard parts.user == nil, parts.password == nil else {
                    return Remote(host: host, transport: transport, issue: "推送地址已包含登录信息，请先移除地址中的账号或令牌。")
                }
                if parts.query != nil || parts.fragment != nil {
                    return Remote(host: host, transport: transport, issue: "请移除推送地址中的查询参数和片段。", path: path)
                }
                return Remote(host: host, transport: transport, matchURL: "\(scheme)://\(host)\(parts.percentEncodedPath)", path: path)
            default: return Remote(host: host, path: path)
            }
        }
        // A slash before the first colon makes this a local path. Host::path uses a remote helper.
        guard let first = raw.firstIndex(of: ":"), !raw[..<first].contains("/") else { return Remote(transport: .local) }
        guard !raw[first...].hasPrefix("::") || raw[..<first].contains("[") else { return Remote() }
        // scp-style URLs can include a bracketed IPv6 host, e.g. git@[2001:db8::1]:org/repo.git.
        let colon = raw[..<first].contains("[") ? raw.range(of: "]:").map { raw.index(after: $0.lowerBound) } : first
        guard let colon else { return Remote() }
        let login = raw[..<colon]
        let host = login.lastIndex(of: "@").map { String(login[login.index(after: $0)...]) } ?? String(login)
        let user = login.lastIndex(of: "@").map { String(login[..<$0]) } ?? ""
        guard !host.isEmpty, user.isEmpty || Profile.validSSHUser(user), !Profile.sensitiveUsername(user) else {
            return Remote(issue: "请检查 SSH 主机和连接用户名。")
        }
        let path = raw[raw.index(after: colon)...].drop(while: { $0 == "/" }).prefix { $0 != "?" && $0 != "#" }
        return Remote(host: host.lowercased(), transport: .ssh, path: String(path), user: user)
    }

    /// Keep Git's config lock across the stale-state check, atomic replacement and verification.
    /// Let Git edit a private copy so a failed second edit never leaves a mixed name/email pair.
    private static func update(_ expected: RepositoryState, name: String?, email: String?, ssh: String?, https: String?,
                               binding: HTTPSBinding?, helperPath: String? = nil, connection: SSHConnection? = nil,
                               verify: (RepositoryState) throws -> Bool) throws -> RepositoryState {
        let manager = FileManager.default
        let config = expected.gitDirectory.appendingPathComponent("config")
        let lock = config.appendingPathExtension("lock")
        let fd = open(lock.path, O_WRONLY | O_EXCL | O_CREAT, 0o600)
        guard fd >= 0 else { throw Issue("无法锁定仓库配置，请检查写入权限或等待其他 Git 操作完成。") }
        close(fd)
        defer { try? manager.removeItem(at: lock) }
        guard try inspect(expected.root) == expected else { throw Issue("仓库配置已发生变化，请刷新后重试。") }
        var changes: [(String, String?, String?)] = [
            ("user.name", expected.localName, name), ("user.email", expected.localEmail, email),
            ("core.sshCommand", expected.localSSH, ssh)
        ]
        if expected.transport == .https || expected.transport == .http {
            changes.append((usernameKey(expected.transport, expected.remoteHost), expected.localHTTPS, https))
        }
        let edits = changes.filter { $0.1 != $0.2 }
        let reconfigure = binding != expected.httpsBinding ||
            (binding != nil && (helperPath ?? ManagedHTTPS.executable.path) != expected.httpsExecutable)
        guard !edits.isEmpty || reconfigure else {
            if let issue = expected.httpsIssue ?? expected.httpsConflict, binding != nil { throw Issue(issue) }
            guard try verify(expected) else { throw Issue("其他 Git 配置正在覆盖仓库设置。") }
            return expected
        }
        let attributes = try config.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false else {
            throw Issue("仓库配置不是普通文件，请手动处理。")
        }
        let scratch = expected.gitDirectory.appendingPathComponent(".gitpick-\(UUID().uuidString)")
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var preserveBackup = false
        defer { if !preserveBackup { try? manager.removeItem(at: scratch) } }
        let original = scratch.appendingPathComponent("original")
        let staged = scratch.appendingPathComponent("config")
        try manager.copyItem(at: config, to: original)
        try manager.copyItem(at: original, to: staged)
        for (key, _, value) in edits {
            let edit = value.map { ["--replace-all", key, $0] } ?? ["--unset-all", key]
            _ = try git(expected.root, ["config", "--file", staged.path] + edit, failure: "无法更新 \(key)。")
        }
        if reconfigure { try ManagedHTTPS.edit(staged, state: expected, binding: binding, path: helperPath) }
        let created = try connection?.install(in: expected.gitDirectory, scratch: scratch)
        var keepConnection = false
        defer { if !keepConnection, let created { try? manager.removeItem(at: created) } }
        guard rename(staged.path, config.path) == 0 else { throw Issue("无法写入仓库配置。") }
        do {
            let actual = try inspect(expected.root)
            if binding != nil, helperPath == nil, let issue = actual.httpsIssue ?? actual.httpsConflict { throw Issue(issue) }
            guard actual.httpsBinding == binding, actual.targetID == expected.targetID, actual.localName == name, actual.localEmail == email, actual.localSSH == ssh,
                  actual.localHTTPS == https, try verify(actual) else {
                throw Issue("其他 Git 配置覆盖了本次设置，已恢复原配置。")
            }
            keepConnection = true
            return actual
        } catch {
            guard rename(original.path, config.path) == 0 else {
                preserveBackup = true
                keepConnection = true
                throw Issue("自动恢复失败，原配置保存在 \(original.path)。")
            }
            throw error
        }
    }

    static func git(_ directory: URL, _ args: [String], allowMissing: Bool = false,
                    failure: String = "读取 Git 配置失败，请检查仓库与访问权限。") throws -> String {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        process.arguments = ["-C", directory.path] + args
        process.environment = ProcessInfo.processInfo.environment.filter { key, _ in
            !key.hasPrefix("GIT_") || ["GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM"].contains(key)
        }
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        // Avoid waitUntilExit's run loop polling for each short-lived Git invocation.
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { throw Issue("无法启动 /usr/bin/git，请安装 Xcode 命令行工具。") }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        finished.wait()
        if allowMissing, process.terminationStatus == 1 { return "" }
        guard process.terminationStatus == 0 else { throw Issue(failure) }
        guard var text = String(data: data, encoding: .utf8) else { throw Issue("请使用 UTF-8 编码的 Git 配置。") }
        if text.hasSuffix("\n") { text.removeLast() }
        return text
    }
}
