import Foundation

/// The only persisted data here are non-secret references. Git invokes the helper after the UI exits.
enum ManagedHTTPS {
    typealias Issue = GitEngine.Issue
    static var executable: URL {
        let binary = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
        let directory = binary.resolvingSymlinksInPath().deletingLastPathComponent()
        let helpers = directory.lastPathComponent == "MacOS" ?
            directory.deletingLastPathComponent().appendingPathComponent("Helpers") : directory
        return helpers.appendingPathComponent("git-credential-gitpick")
    }

    private static let supportsStrictAuth: Bool = {
        let config = (try? GitEngine.git(URL(fileURLWithPath: "/"), ["help", "--config"]))?.lowercased() ?? ""
        return config.contains("http.proactiveauth") && config.contains("credential.interactive")
    }()

    struct Installed: Codable, Equatable {
        let binding: HTTPSBinding
        let executablePath: String
        let originalInteractive: String?

        var marker: String {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return (try? encoder.encode(self))?.base64EncodedString() ?? ""
        }
        var valid: Bool {
            let ref = binding.credential
            let origin = "https://" + ref.host
            guard executablePath.hasPrefix("/"), executablePath.hasSuffix("/git-credential-gitpick"),
                  executablePath.rangeOfCharacter(from: .controlCharacters) == nil,
                  !ref.host.isEmpty, ref.host == ref.host.lowercased(),
                  !ref.host.contains(where: { "/@?#%\\*".contains($0) || $0.isWhitespace }),
                  let url = URLComponents(string: origin), url.host?.isEmpty == false,
                  url.password == nil, url.user == nil, url.path.isEmpty,
                  (1...65535).contains(url.port ?? 443), !ref.username.isEmpty,
                  !Profile.sensitiveUsername(ref.username),
                  ref.username.rangeOfCharacter(from: .controlCharacters.union(.whitespacesAndNewlines)) == nil,
                  originalInteractive.map(ManagedHTTPS.safeInteractive) ?? true,
                  binding.targetID.count == 64, !binding.path.isEmpty,
                  binding.path.rangeOfCharacter(from: .controlCharacters) == nil else { return false }
            return true
        }
        var helper: String { ManagedHTTPS.command(path: executablePath, id: binding.credential.id) }
        var entries: [(String, String)] {
            let host = binding.credential.host
            let cred = "credential.https://\(host)/."
            // Git reads credential.interactive at repository level, not via the URL match.
            // Proactive Basic asks the helper before libcurl can consult a different .netrc entry.
            return [("gitpick.https", marker), (cred + "usehttppath", "true"), ("credential.interactive", "false"),
                    (cred + "helper", ""), (cred + "helper", helper),
                    ("http.https://\(host)/.followredirects", "false"),
                    ("http.https://\(host)/.proactiveauth", "basic")]
        }
    }

    private static func safeInteractive(_ value: String) -> Bool {
        ["true", "false", "always", "auto", "never", "yes", "no", "on", "off", "0", "1"].contains(value.lowercased())
    }

    static func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    static func command(path: String, id: UUID, directory: URL? = nil) -> String {
        // A missing/moved binary or a crash must not turn into an IDE password prompt.
        let enter = directory.map { "cd " + quote($0.path) + " && " } ?? ""
        return "!f() { " + enter + quote(path) + " access " + id.uuidString +
            " \"$1\" || printf 'quit=true\\n'; }; f"
    }

    static func create(_ ref: HTTPSCredential, state: RepositoryState) throws -> HTTPSBinding {
        guard state.transport == .https, ref.host == state.remoteHost,
              let path = state.remotePath.removingPercentEncoding, !path.isEmpty,
              !path.hasPrefix("/"), !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw Issue("托管认证要求明确的 HTTPS 仓库地址和路径。")
        }
        if let issue = state.httpsConflict { throw Issue(issue) }
        return HTTPSBinding(credential: ref, targetID: state.targetID, path: path)
    }

    static func install(_ binding: HTTPSBinding, for state: RepositoryState, path: String? = nil) throws -> Installed {
        let value = Installed(binding: binding, executablePath: path ?? executable.path, originalInteractive: state.originalInteractive)
        guard value.valid, binding == (try create(binding.credential, state: state)) else {
            throw Issue("托管凭据不属于当前推送目标，请重新选择。")
        }
        return value
    }

    private struct Setting {
        let scope: String
        let key: String
        let value: String
    }

    private static func settings(_ root: URL) throws -> [Setting] {
        let regex = #"^(gitpick\.https|credential(\..*)?\.(helper|usehttppath|interactive)|http(\..*)?\.(extraheader|cookiefile|followredirects|sslverify|proactiveauth|emptyauth))$"#
        let out = try GitEngine.git(root, ["config", "--includes", "--null", "--show-scope", "--get-regexp", regex], allowMissing: true)
        let lines = out.split(separator: "\0", omittingEmptySubsequences: false)
        guard lines.count % 2 == 1 else { throw Issue("无法确认 HTTPS 认证配置。") }
        return stride(from: 0, to: lines.count - 1, by: 2).map { index in
            let pair = lines[index + 1].split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            return Setting(scope: String(lines[index]), key: String(pair[0]), value: pair.count > 1 ? String(pair[1]) : "")
        }
    }

    private static func relevant(_ option: String, host: String) -> Bool {
        let parts = option.split(separator: ".", maxSplits: 1)
        guard parts.count == 2, let end = parts[1].lastIndex(of: ".") else { return true }
        let scope = String(parts[1][..<end]).lowercased()
        if scope.contains("*") { return true }
        guard let url = URLComponents(string: scope), let domain = url.host else { return true }
        let target = URLComponents(string: "https://" + host)
        return url.scheme == "https" && domain.lowercased() == target?.host?.lowercased() && (url.port ?? 443) == (target?.port ?? 443)
    }

    static func inspect(_ state: inout RepositoryState) throws {
        let rows = try settings(state.root)
        let markers = rows.filter { $0.key == "gitpick.https" }
        var installed: Installed?
        if let first = markers.first {
            guard markers.count == 1, first.scope == "local", first.value.count < 65536,
                  let data = Data(base64Encoded: first.value), let record = try? JSONDecoder().decode(Installed.self, from: data),
                  record.valid, record.marker == first.value else {
                throw Issue("仓库中的 GitPick 托管标记异常，已停止操作。请核对本地 Git 配置。")
            }
            let local = rows.filter { $0.scope == "local" }
            for key in Set(record.entries.map(\.0)) {
                guard local.filter({ $0.key == key }).map(\.value) == record.entries.filter({ $0.0 == key }).map(\.1) else {
                    throw Issue("托管认证配置被外部修改，请检查仓库中的 GitPick 凭据助手设置。")
                }
            }
            installed = record
            state.originalInteractive = record.originalInteractive
            state.httpsBinding = record.binding
            state.httpsExecutable = record.executablePath
            if record.binding.targetID != state.targetID || record.binding.credential.host != state.remoteHost {
                state.httpsIssue = "推送目标已变更，请重新应用账号。原托管凭据不会发送给新目标。"
            } else if record.binding.credential.username != state.effectiveHTTPS {
                state.httpsIssue = "HTTPS 登录名被覆盖，托管助手会拒绝提供凭据。"
            } else if record.executablePath != executable.path || !FileManager.default.isExecutableFile(atPath: record.executablePath) {
                state.httpsIssue = "GitPick 应用已移动或助手缺失，请从当前位置重新应用账号。"
            }
        }
        guard state.transport == .https else { return }
        if !supportsStrictAuth {
            state.httpsConflict = "系统 Git 缺少 http.proactiveAuth 或 credential.interactive 支持，请升级后再启用托管。"
        }
        if installed == nil {
            let interactive = rows.filter { $0.scope == "local" && $0.key == "credential.interactive" }
            if !interactive.isEmpty {
                let local = try GitEngine.git(state.root, ["config", "--local", "--no-includes", "--get-all", "credential.interactive"], allowMissing: true)
                if interactive.count == 1 && local == interactive.first?.value && safeInteractive(local) {
                    state.originalInteractive = local
                } else {
                    state.httpsConflict = "存在多条或非标准仓库交互认证设置，无法安全恢复。请先检查 credential.interactive。"
                }
            }
        }
        let host = state.remoteHost
        let scope = "https://" + host + "/"
        var seen = false
        var owned = Set<String>()
        if let installed, installed.binding.credential.host == host { owned = Set(installed.entries.map(\.0)) }
        var fingerprint = ""
        for row in rows where row.key != "gitpick.https" && relevant(row.key, host: host) {
            let key = row.key.lowercased()
            if row.scope == "local", owned.contains(row.key) {
                if row.value == installed?.helper { seen = true }
                continue
            }
            fingerprint += row.scope + "\0" + key + "\0" + row.value + "\0"
            if key.hasSuffix(".extraheader") {
                let header = row.value.split(separator: ":", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces).lowercased() ?? ""
                if ["authorization", "cookie", "private-token", "proxy-authorization"].contains(header) {
                    state.httpsConflict = "存在额外 HTTP 认证头，可能绕开托管助手。请先移除冲突设置。"
                }
            } else if key.hasSuffix(".cookiefile") && !row.value.isEmpty {
                state.httpsConflict = "存在 HTTP Cookie 登录设置，无法确保托管身份。"
            } else if key.hasSuffix(".emptyauth") && ["true", "1", "on", "yes", ""].contains(row.value.lowercased()) {
                state.httpsConflict = "http.emptyAuth 可能绕过托管认证，请先关闭。"
            } else if key.hasSuffix(".sslverify") && ["false", "0", "off", "no"].contains(row.value.lowercased()) {
                state.httpsConflict = "HTTPS 证书校验已关闭，不能使用托管凭据。"
            } else if row.scope == "local" && (key.hasPrefix("credential." + scope + ".") || key == "http." + scope + ".followredirects" || key == "http." + scope + ".proactiveauth") {
                state.httpsConflict = "当前主机已有同名仓库级认证设置。为保留原配置，暂不接管。"
            } else if (seen || row.scope == "worktree" || row.scope == "command") && key.hasSuffix(".helper") {
                state.httpsConflict = "有其他凭据助手排在 GitPick 之后。请检查仓库、工作树或命令行配置。"
            }
        }
        state.httpsFingerprint = GitEngine.digest(fingerprint)
        if seen, state.httpsConflict == nil {
            let url = "https://\(host)/" + state.remotePath
            let interactive = try GitEngine.git(state.root, ["config", "--get", "credential.interactive"], allowMissing: true)
            if interactive != "false" { state.httpsConflict = "存在覆盖 Git 交互登录的设置。" }
            for (key, expected) in [("credential.useHttpPath", "true"), ("http.proactiveAuth", "basic"), ("http.followRedirects", "false")] {
                let actual = try GitEngine.git(state.root, ["config", "--get-urlmatch", key, url], allowMissing: true)
                if actual.lowercased() != expected { state.httpsConflict = "存在更具体的 \(key) 设置，无法确保托管认证。" }
            }
        }
    }

    static func edit(_ staged: URL, state: RepositoryState, binding: HTTPSBinding?, path: String? = nil) throws {
        func config(_ args: [String]) throws {
            _ = try GitEngine.git(state.root, ["config", "--file", staged.path] + args, failure: "无法更新仓库的托管凭据配置。")
        }
        if let active = state.httpsBinding, let oldPath = state.httpsExecutable {
            let old = Installed(binding: active, executablePath: oldPath, originalInteractive: state.originalInteractive)
            for key in Set(old.entries.map(\.0)) where key != "credential.interactive" {
                try config(["--unset-all", key])
            }
        }
        if let binding {
            let new: Installed
            if let path {
                // This is an immediate rollback to the already inspected config, never a history import.
                new = Installed(binding: binding, executablePath: path, originalInteractive: state.originalInteractive)
                guard new.valid else { throw Issue("原有托管设置无法安全还原。") }
            } else {
                new = try install(binding, for: state)
            }
            for (key, value) in new.entries {
                try config([key == "credential.interactive" ? "--replace-all" : "--add", key, value])
            }
        } else if let prior = state.originalInteractive {
            try config(["--replace-all", "credential.interactive", prior])
        } else {
            try config(["--unset-all", "credential.interactive"])
        }
    }
}
