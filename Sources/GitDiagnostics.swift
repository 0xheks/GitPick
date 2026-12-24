import Darwin
import Foundation

extension GitEngine {
    // Keep the resolved, non-executable connection fields separate from the selected identity.
    // OpenSSH adds IdentityFile directives together, so -i alone cannot isolate an account.
    struct SSHConnection: Codable, Equatable {
        let host: String
        let destination: String
        let user: String
        let port: Int
        let jump: String?
        let hostKeyAlias: String?

        static func hostName(_ address: String) -> String {
            URLComponents(string: "ssh://" + address)?.host?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) ?? ""
        }

        static func validName(_ value: String) -> Bool {
            !value.isEmpty && value.count <= 255 && !value.hasPrefix("-") &&
                value.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_.:-".contains($0)) }
        }

        private static func validJump(_ value: String) -> Bool {
            guard value.count <= 1024 else { return false }
            return value.split(separator: ",", omittingEmptySubsequences: false).allSatisfy { item in
                guard item.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_.:-@[]".contains($0)) }),
                      let parts = URLComponents(string: "ssh://" + item), let name = parts.host,
                      validName(name.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))),
                      parts.password == nil, parts.user.map(Profile.validSSHUser) ?? true,
                      !Profile.sensitiveUsername(parts.user ?? ""),
                      (1...65535).contains(parts.port ?? 22) else { return false }
                return !item.hasPrefix("-")
            }
        }

        private var valid: Bool {
            Self.validName(host) && Self.validName(destination) && Profile.validSSHUser(user) && !Profile.sensitiveUsername(user) &&
            (1...65535).contains(port) && (jump.map(Self.validJump) ?? true) &&
            (hostKeyAlias.map(Self.validName) ?? true)
        }

        static func resolve(_ state: RepositoryState, user: String?, file: URL?) throws -> SSHConnection {
            let host = hostName(state.remoteHost)
            let login = user ?? state.remoteUser
            guard validName(host), !Profile.sensitiveUsername(login), login.isEmpty || Profile.validSSHUser(login) else {
                throw Issue("请检查 SSH 主机别名和连接用户名。")
            }
            var args = ["-G", "-T", "-o", "CanonicalizeHostname=no"]
            if let file { args += ["-F", file.path] }
            if !login.isEmpty { args += ["-l", login] }
            if let port = URLComponents(string: "ssh://" + state.remoteHost)?.port { args += ["-p", String(port)] }
            let result = try diagnostic("/usr/bin/ssh", args + ["--", host], timeout: 5)
            var fields = [String: String]()
            for line in result.output.split(separator: "\n") {
                let pair = line.split(separator: " ", maxSplits: 1)
                if pair.count == 2 { fields[String(pair[0])] = String(pair[1]) }
            }
            guard result.status == 0, let destination = fields["hostname"], let user = fields["user"],
                  let port = fields["port"].flatMap(Int.init) else {
                throw Issue("无法解析 SSH 主机别名，请检查本机的 SSH 配置。")
            }
            guard fields["proxycommand"] == nil else {
                throw Issue("兼容模式仅支持 ProxyJump 跳板，无法使用自定义 ProxyCommand。")
            }
            let connection = SSHConnection(host: host, destination: destination, user: user, port: port,
                                           jump: fields["proxyjump"], hostKeyAlias: fields["hostkeyalias"])
            guard connection.valid else { throw Issue("SSH 主机名、端口或跳板参数不受支持。") }
            return connection
        }

        var encoded: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return (try? encoder.encode(self)).map { String(decoding: $0, as: UTF8.self) } ?? ""
        }

        static func decode(_ raw: String) -> SSHConnection? {
            guard raw.utf8.count < 8192, let value = try? JSONDecoder().decode(Self.self, from: Data(raw.utf8)),
                  value.valid, value.encoded == raw else { return nil }
            return value
        }

        private var contents: String {
            var lines = ["# GitPick " + encoded, "Host " + host, "    HostName " + destination,
                         "    Port \(port)", "    User " + user]
            if let jump {
                lines.append("    ProxyJump " + jump)
            }
            if let hostKeyAlias { lines.append("    HostKeyAlias " + hostKeyAlias) }
            // ssh -J passes -F to the jump process. Only non-targets may load the user's settings.
            if jump != nil { lines += ["Host * !" + host, "    Include ~/.ssh/config"] }
            return lines.joined(separator: "\n") + "\n"
        }

        var checksum: String { GitEngine.digest(contents) }
        func file(in common: URL) -> URL {
            common.appendingPathComponent("gitpick-ssh-\(checksum).conf")
        }

        static func read(from common: URL, checksum: String) -> SSHConnection? {
            guard checksum.count == 64, checksum.allSatisfy(\.isHexDigit) else { return nil }
            let file = common.appendingPathComponent("gitpick-ssh-\(checksum).conf")
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
                  attrs[.type] as? FileAttributeType == .typeRegular, (attrs[.size] as? Int ?? .max) < 16384,
                  let raw = try? String(contentsOf: file, encoding: .utf8),
                  let line = raw.split(separator: "\n").first, line.hasPrefix("# GitPick "),
                  let parsed = decode(String(line.dropFirst("# GitPick ".count))),
                  parsed.checksum == checksum, parsed.contents == raw else { return nil }
            return parsed
        }

        // Content-addressed and shared by worktrees. Publish without replacing any existing file.
        func install(in common: URL, scratch: URL) throws -> URL? {
            guard valid, !encoded.isEmpty else { throw Issue("无效的 SSH 连接参数。") }
            let file = file(in: common)
            if Self.read(from: common, checksum: checksum) == self { return nil }
            let staging = scratch.appendingPathComponent("ssh-config")
            guard FileManager.default.createFile(atPath: staging.path, contents: Data(contents.utf8),
                                                 attributes: [.posixPermissions: 0o600]),
                  link(staging.path, file.path) == 0 else {
                throw Issue("无法保存 SSH 连接设置，请检查仓库权限或是否有同名文件。")
            }
            return file
        }
    }

    // Only the reader queue writes to this buffer, and the caller reads it after the semaphore.
    private final class Capture: @unchecked Sendable {
        var bytes = Data()
    }

    private static func diagnostic(_ tool: String, _ arguments: [String], environment: [String: String] = [:],
                                   timeout: Int = 12) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        // Don't inherit repo helpers, URL rewrites, prompts, traces, or custom SSH commands.
        process.currentDirectoryURL = URL(fileURLWithPath: "/")
        var env = ProcessInfo.processInfo.environment.filter { ["HOME", "SSH_AUTH_SOCK", "TMPDIR"].contains($0.key) }
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["LC_ALL"] = "C"
        env["GIT_CONFIG_NOSYSTEM"] = "1"
        env["GIT_CONFIG_GLOBAL"] = "/dev/null"
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["SSH_ASKPASS_REQUIRE"] = "never"
        process.environment = env.merging(environment) { _, new in new }
        let pipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = pipe
        let finished = DispatchSemaphore(value: 0)
        let collected = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { throw Issue("无法运行系统 Git 或 SSH 命令。") }
        let capture = Capture()
        DispatchQueue.global(qos: .utility).async {
            defer { collected.signal() }
            while true {
                let chunk = pipe.fileHandleForReading.readData(ofLength: 16384)
                if chunk.isEmpty { break }
                capture.bytes.append(chunk.prefix(131072 - capture.bytes.count))
            }
        }
        let deadline = DispatchTime.now() + .seconds(timeout)
        guard finished.wait(timeout: deadline) == .success, collected.wait(timeout: deadline) == .success else {
            if process.isRunning {
                let pid = process.processIdentifier
                // Darwin normally launches Process in its own process group, including git's ssh child.
                kill(getpgid(pid) == pid ? -pid : pid, SIGKILL)
            }
            throw Issue("连接超时，请检查网络、主机名和端口。")
        }
        return (process.terminationStatus, String(decoding: capture.bytes, as: UTF8.self))
    }
}

extension GitEngine {
    private static let platformHosts = ["github.com", "ssh.github.com", "gitlab.com", "altssh.gitlab.com",
                                        "gitee.com", "ssh.gitee.com"]

    static func platformUser(host: String, output: String) -> String? {
        guard platformHosts.contains(host.lowercased()) else { return nil }
        let gitlab = host.lowercased().hasSuffix("gitlab.com")
        let prefix = gitlab ? "Welcome to GitLab, @" : "Hi "
        for line in output.split(whereSeparator: \.isNewline) where line.hasPrefix(prefix) {
            let tail = line.dropFirst(prefix.count)
            guard let end = tail.firstIndex(of: "!") else { continue }
            let name = String(tail[..<end])
            guard Profile.validSSHUser(name), !name.contains("@"), !Profile.sensitiveUsername(name) else { continue }
            if gitlab || tail[end...].hasPrefix("! You've successfully authenticated") { return name }
        }
        return nil
    }

    /// A server greeting and read access are independent observations. Never test push permission.
    static func checkRemote(_ state: RepositoryState, profile: Profile) throws -> String {
        guard let profile = profile.resolved(for: state), state.matches(profile), profile.validationError == nil else {
            throw Issue("请先确认当前账号的署名和登录配置，再检测远端。")
        }
        guard !state.remoteName.isEmpty, state.remoteIssue == nil else {
            throw Issue(state.remoteIssue ?? "仓库尚未设置推送地址。")
        }
        guard try inspect(state.root) == state else { throw Issue("仓库配置已变化，请刷新后再检测。") }
        let raw = try git(state.root, ["remote", "get-url", "--push", "--all", "--", state.remoteName])
        guard digest(state.remoteName + "\0" + raw) == state.targetID,
              raw.rangeOfCharacter(from: .controlCharacters) == nil, !raw.hasPrefix("-"),
              !raw.contains("?"), !raw.contains("#") else {
            throw Issue("推送地址已变化或包含额外参数，请检查后再检测。")
        }
        var target = raw
        var options = [String]()
        // Keep curl from consulting the user's ~/.netrc for an anonymous probe.
        var environment = ["GIT_ALLOW_PROTOCOL": state.transport.rawValue, "HOME": "/"]
        var identity = "远端账号未确认"
        var anonymous = false
        switch state.transport {
        case .ssh:
            environment.removeValue(forKey: "HOME")
            let host = SSHConnection.hostName(state.remoteHost)
            guard SSHConnection.validName(host), let key = state.managedKey, key == profile.sshKey else {
                throw Issue("只支持检测由 GitPick 管理的 SSH 连接。")
            }
            var config = "/dev/null"
            var destination = host
            if let encoded = state.managedConnection {
                guard let parsed = SSHConnection.decode(encoded), parsed.host == host,
                      SSHConnection.read(from: state.gitDirectory, checksum: parsed.checksum) == parsed else {
                    throw Issue("SSH 连接设置发生变化，请重新应用账号。")
                }
                config = parsed.file(in: state.gitDirectory).path
                destination = parsed.destination.lowercased()
            }
            var args = ["-F", config, "-o", "IdentitiesOnly=yes", "-o", "IdentityFile=none", "-i", key,
                        "-o", "BatchMode=yes", "-o", "ConnectTimeout=7", "-o", "StrictHostKeyChecking=yes",
                        "-o", "UpdateHostKeys=no", "-o", "ClearAllForwardings=yes"]
            if let user = state.managedUser { args += ["-l", user] }
            // Regenerate SSH arguments from the inspected fields. Do not run core.sshCommand verbatim.
            environment["GIT_SSH_COMMAND"] = (["/usr/bin/ssh"] + args)
                .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
            environment["GIT_SSH_VARIANT"] = "ssh"
            if platformHosts.contains(destination) {
                if let port = URLComponents(string: "ssh://" + state.remoteHost)?.port { args += ["-p", String(port)] }
                if state.managedUser == nil, !state.remoteUser.isEmpty { args += ["-l", state.remoteUser] }
                let greeting = try diagnostic("/usr/bin/ssh", args + ["-T", "--", host])
                if [0, 1].contains(greeting.status), let user = platformUser(host: destination, output: greeting.output) {
                    identity = "远端账号 @\(user)"
                    if let expected = profile.expectedUser, !expected.isEmpty {
                        let value = expected.hasPrefix("@") ? String(expected.dropFirst()) : expected
                        identity += user.caseInsensitiveCompare(value) == .orderedSame ? "，与预期一致" : "，与预期 @\(value) 不符"
                    }
                }
            }
        case .https where state.httpsBinding != nil:
            guard let binding = state.httpsBinding, binding.credential == profile.credential,
                  state.httpsIssue == nil, state.httpsConflict == nil else {
                throw Issue("托管记录不匹配，请重新应用账号。")
            }
            let ref = binding.credential
            try CredentialBridge.verify(ref)
            identity = HTTPSIdentity.supports(ref.host) ? "令牌已核验，远端账号 @\(ref.username)" : "自建主机，令牌所属账号未核验"
            let helper = ManagedHTTPS.command(path: ManagedHTTPS.executable.path, id: ref.id, directory: state.root)
            options = ["-c", "credential.helper=", "-c", "credential.helper=" + helper,
                       "-c", "credential.username=" + ref.username, "-c", "credential.useHttpPath=true",
                       "-c", "credential.interactive=false", "-c", "http.proactiveAuth=basic", "-c", "http.followRedirects=false"]
        case .https where state.usesKeychain:
            // Git may request erase/store during a failed or successful check. Forward only get.
            let helper = #"!f() { if test "$1" = get; then /usr/bin/git credential-osxkeychain get; fi; }; f"#
            options = ["-c", "credential.helper=", "-c", "credential.helper=" + helper,
                       "-c", "credential.username=" + state.effectiveHTTPS, "-c", "http.followRedirects=false"]
            let pathMode = try git(state.root, ["config", "--get-urlmatch", "credential.useHttpPath", raw], allowMissing: true)
            if ["yes", "true", "on", "1"].contains(pathMode.lowercased()) { options += ["-c", "credential.useHttpPath=true"] }
        case .https, .http, .git:
            guard URLComponents(string: raw)?.user == nil, URLComponents(string: raw)?.password == nil else {
                throw Issue("请移除地址中的登录信息后再检测。")
            }
            anonymous = true
            options = ["-c", "credential.helper=", "-c", "http.followRedirects=false"]
        case .local:
            let source = raw.hasPrefix("file://") ? URL(string: raw) : URL(fileURLWithPath: raw, relativeTo: state.root).absoluteURL
            guard let source, source.isFileURL, source.user == nil, source.password == nil, source.host?.isEmpty ?? true else {
                throw Issue("请使用本地仓库路径。")
            }
            environment["GIT_ALLOW_PROTOCOL"] = "file"
            target = source.absoluteString
            identity = "本地路径无需登录"
        default: throw Issue("当前协议暂不支持只读检测。")
        }
        let result = try diagnostic("/usr/bin/git", options + ["ls-remote", "--", target, "HEAD"], environment: environment)
        guard try inspect(state.root) == state else { throw Issue("检测期间仓库配置已变化，结果已丢弃。") }
        let scope = anonymous ? "（匿名检测）" : ""
        let access: String
        if result.status == 0 {
            access = "仓库可读" + scope
        } else if result.output.contains("Host key verification failed") {
            access = "无法验证主机密钥，请在终端核对主机指纹"
        } else if result.output.contains("Permission denied") {
            access = "SSH 登录失败，请检查密钥、连接用户及访问权限"
        } else {
            access = "未确认仓库可读" + scope + "，请检查网络、地址和权限"
        }
        return identity + "。\(access)。写入权限未检测。"
    }
}
