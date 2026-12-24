import Foundation

@main
enum GitEngineTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw Failure(message) }
    }

    static func expectError<T>(_ message: String, _ operation: () throws -> T) throws {
        do { _ = try operation() } catch { return }
        throw Failure(message)
    }

    @discardableResult
    static func git(_ directory: URL, _ arguments: String..., input: String = "") throws -> String {
        try runProcess("/usr/bin/git", arguments, in: directory, input: input)
    }

    static func runProcess(_ executable: String, _ arguments: [String], in directory: URL, input: String = "") throws -> String {
        let process = Process()
        let pipe = Pipe()
        let stdin = Pipe()
        process.executableURL = URL(fileURLWithPath: executable)
        process.currentDirectoryURL = directory
        process.arguments = arguments
        process.standardInput = stdin
        process.standardOutput = pipe
        process.standardError = pipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        try process.run()
        stdin.fileHandleForWriting.write(Data(input.utf8))
        stdin.fileHandleForWriting.closeFile()
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        done.wait()
        try check(process.terminationStatus == 0, "\(executable) \(arguments) 失败：\(output)")
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func checkHelper(_ repo: URL, _ account: Profile) throws {
        // 将 Git 传给本地测试助手的用户名原样返回，整个测试无需访问钥匙串或网络。
        let helper = #"!f() { while read -r line; do case $line in username=*) echo "password=$line";; esac; done; }; f"#
        let scheme = account.transport == .http ? "http" : "https"
        let result = try git(repo, "-c", "credential.helper=", "-c", "credential.helper=\(helper)",
                             "credential", "fill", input: "url=\(scheme)://\(account.host)/org/repo.git\n\n")
        try check(result.split(separator: "\n").contains("password=username=\(account.httpsUser)"), "Git 未向助手传递正确的 \(scheme) 用户名")
    }

    static func checkSSH(_ state: RepositoryState, key: URL, available: Bool = true) throws {
        // 只运行工具为测试目录生成的命令。-G 让 OpenSSH 只输出配置，不建立连接。
        guard let command = state.managedKey == key.path ? state.localSSH : nil,
              command.hasPrefix("GITPICK_SSH=2 /bin/sh ") else {
            throw Failure("预期为临时密钥生成的 SSH 命令")
        }
        var arguments = ["-c", "\(command) -G -o SendEnv=GIT_PROTOCOL \"$@\"", "ssh"]
        if let port = URLComponents(string: "ssh://\(state.remoteHost)")?.port { arguments += ["-p", String(port)] }
        arguments.append("git@" + GitEngine.SSHConnection.hostName(state.remoteHost).uppercased())
        let output = try runProcess("/bin/sh", arguments, in: state.root)
        let lines = output.split(separator: "\n")
        try check(lines.contains("identitiesonly yes"), "SSH 应只使用指定的身份")
        let login = state.managedUser ?? "git"
        try check(lines.contains("user \(login)"), "SSH 用户应随账号切换")
        if let port = URLComponents(string: "ssh://\(state.remoteHost)")?.port {
            try check(lines.contains("port \(port)"), "SSH 应使用推送地址中的端口")
        }
        let files = lines.filter { $0.hasPrefix("identityfile ") && $0 != "identityfile none" }.map(String.init)
        try check(files == (available ? ["identityfile \(key.path)"] : []), "SSH 不应回退到默认密钥")
        try checkOtherTargets(state, key: key, command: command)
    }

    static func checkOtherTargets(_ state: RepositoryState, key: URL, command: String) throws {
        let name = GitEngine.SSHConnection.hostName(state.remoteHost)
        let wrongPort = URLComponents(string: "ssh://\(state.remoteHost)")?.port == nil ? ["-p", "2222"] : []
        for target in [["other@different.invalid"], wrongPort + ["other@" + name]] {
            let args = ["-c", "\(command) -G -T -F /dev/null -o SendEnv=GIT_PROTOCOL \"$@\"", "ssh"] + target
            let output = try runProcess("/bin/sh", args, in: state.root)
            try check(!output.contains(key.path) && output.contains("user other") && !output.contains("hostname code.invalid"),
                      "不同目标或显式端口不能使用当前账号的密钥、SSH 连接参数或登录名")
        }
    }

    static func main() {
        do {
            try run()
            print("GitEngine 集成测试通过")
        } catch {
            FileHandle.standardError.write(Data("GitEngine 集成测试失败：\(error)\n".utf8))
            exit(1)
        }
    }

    static func run() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp/GitPick-tests-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: home) }
        let config = home.appendingPathComponent(".gitconfig")
        let defaults = "[user]\n  name = Personal\n  email = me@example.com\n"
        try defaults.write(to: config, atomically: true, encoding: .utf8)
        for key in ProcessInfo.processInfo.environment.keys where key.hasPrefix("GIT_") {
            unsetenv(key)
        }
        setenv("HOME", home.path, 1)
        setenv("XDG_CONFIG_HOME", home.path, 1)
        setenv("GIT_CONFIG_GLOBAL", config.path, 1)
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        setenv("GIT_TERMINAL_PROMPT", "0", 1)

        let repo = home.appendingPathComponent("公司 仓库", isDirectory: true)
        let nested = repo.appendingPathComponent("src", isDirectory: true)
        let other = home.appendingPathComponent("other", isDirectory: true)
        let work = Profile(label: "工作", name: "李 明", email: "work@example.com", sshKey: "")
        try expectError("非仓库应被拒绝") { try GitEngine.inspect(home) }
        try fm.createDirectory(at: nested, withIntermediateDirectories: true)
        try fm.createDirectory(at: other, withIntermediateDirectories: false)
        for directory in [repo, other] { try git(directory, "init", "-q", "-b", "main") }
        let original = try GitEngine.inspect(nested)
        try check(original.root.path == repo.path && original.transport == .none, "应找到顶层目录")
        try check(original.name == "Personal" && original.email == "me@example.com", "应读取临时全局配置")
        try check(original.localName == nil && original.localEmail == nil, "新仓库不应有本地署名")
        try check(original.issue(for: work) == nil, "无远程地址的本地仓库应支持仅署名")

        try testIdentity(repo, work, original, other: other, config: config)
        try testHTTPS(repo, work)
        try testSSH(repo, work, home: home)
        try testCustomServers(home)
        try testTargetAndHistory(home)
        try testSSHCompatibility(home)
        try check(try String(contentsOf: config, encoding: .utf8) == defaults, "不应改写全局配置")
    }

    static func testIdentity(_ repo: URL, _ work: Profile, _ original: RepositoryState, other: URL, config: URL) throws {
        let changed = try GitEngine.apply(work, to: original)
        try check(changed.localName == work.name && changed.localEmail == work.email, "本地署名写入失败")
        try git(repo, "commit", "--allow-empty", "-qm", "test")
        let identity = try git(repo, "log", "-1", "--format=%an|%ae|%cn|%ce")
        try check(identity == "李 明|work@example.com|李 明|work@example.com", "实际提交署名错误")
        try check(try GitEngine.inspect(other).name == "Personal", "不应修改其他仓库")
        try check(try GitEngine.restore(original, ifCurrent: changed) == original, "撤销应恢复继承全局配置")

        let lock = original.gitDirectory.appendingPathComponent("config.lock")
        try Data("busy".utf8).write(to: lock)
        try expectError("Git 持锁时应拒绝写入") { try GitEngine.apply(work, to: original) }
        try check(try Data(contentsOf: lock) == Data("busy".utf8), "不应删除或覆盖别人的锁")
        try FileManager.default.removeItem(at: lock)
        try check(try GitEngine.inspect(repo) == original, "加锁失败时应保留原有配置")

        for setting in ["author.name", "committer.email"] {
            try git(repo, "config", "--local", setting, "override@example.com")
            let overridden = try GitEngine.inspect(repo)
            try check(overridden.identityOverridden && overridden.identitySource.contains(setting) &&
                      overridden.identitySource.contains("override@example.com"), "应指出覆盖署名的来源和实际值")
            let file = original.gitDirectory.appendingPathComponent("config")
            let saved = try Data(contentsOf: file)
            try expectError("\(setting) 覆盖真实署名时应拒绝切换") {
                try GitEngine.apply(work, to: GitEngine.inspect(repo))
            }
            try check(try Data(contentsOf: file) == saved, "拒绝切换时应保留 \(setting) 及原有配置")
            try git(repo, "config", "--local", "--unset", setting)
        }

        // 后置 include 覆盖署名，触发写入后的有效值校验，确保回滚整个文件。
        try git(other, "config", "--local", "user.name", "Local")
        try git(other, "config", "--local", "include.path", config.path)
        let overridden = try GitEngine.inspect(other)
        let localFile = overridden.gitDirectory.appendingPathComponent("config")
        let before = try Data(contentsOf: localFile)
        try expectError("被 include 覆盖时应拒绝继续") { try GitEngine.apply(work, to: overridden) }
        try check(try Data(contentsOf: localFile) == before, "回滚应完整恢复原配置")

        try git(repo, "config", "--local", "user.name", "Manual")
        try expectError("过期快照不应覆盖新值") { try GitEngine.apply(work, to: original) }
        let manual = try GitEngine.inspect(repo)
        try check(manual.localName == "Manual" && manual.localEmail == nil, "应保留外部修改")
        let updated = try GitEngine.apply(work, to: manual)
        try git(repo, "config", "--local", "user.email", "external@example.com")
        try expectError("撤销不应覆盖外部修改") { try GitEngine.restore(manual, ifCurrent: updated) }
        try check(try GitEngine.inspect(repo).email == "external@example.com", "拒绝撤销后应保留外部修改")
    }

    static func testHTTPS(_ repo: URL, _ work: Profile) throws {
        let personal = Profile(label: "个人", name: "Personal", email: "me@example.com", sshKey: "",
                               httpsUser: "personal-user", host: "github.com")
        var company = work
        company.httpsUser = "work-user"
        company.host = "github.com"
        try git(repo, "remote", "add", "origin", "https://test:secret@github.com/org/repo.git")
        let embedded = try GitEngine.inspect(repo)
        try check(embedded.remoteHost == "github.com" && embedded.transport == .https, "应只显示远端主机名")
        try expectError("地址含凭据时应拒绝 HTTPS 账号切换") { try GitEngine.apply(company, to: embedded) }
        try check(try GitEngine.inspect(repo) == embedded, "拒绝切换时不应修改配置")

        try git(repo, "remote", "set-url", "origin", "https://github.com/org/repo.git")
        try git(repo, "config", "--local", "credential.https://github.com.username", "ghp_example")
        try expectError("不应读取疑似令牌的登录名到恢复记录中") { try GitEngine.inspect(repo) }
        try git(repo, "config", "--local", "--unset", "credential.https://github.com.username")
        let https = try GitEngine.inspect(repo)
        let base = try git(repo, "rev-parse", "HEAD")
        let accountA = try GitEngine.apply(personal, to: https)
        try check(accountA.localHTTPS == personal.httpsUser, "应写入本地 HTTPS 用户名")
        try checkHelper(repo, personal)
        try git(repo, "commit", "--allow-empty", "-qm", "personal")
        let accountB = try GitEngine.apply(company, to: accountA)
        try check(accountB.matches(company) && !accountB.matches(personal), "应切换到工作账号")
        try checkHelper(repo, company)
        try git(repo, "commit", "--allow-empty", "-qm", "company")
        try check(try GitEngine.apply(work, to: accountB) == accountB, "仅换署名时应保留 HTTPS 用户名")
        try check(try GitEngine.restore(accountA, ifCurrent: accountB) == accountA, "应撤销到个人账号")
        try checkHelper(repo, personal)
        try check(try GitEngine.restore(https, ifCurrent: accountA) == https, "应移除临时 HTTPS 用户名")
        let commits = try git(repo, "log", "--reverse", "--format=%s|%an|%ae|%cn|%ce", "\(base)..HEAD")
        try check(commits == """
            personal|Personal|me@example.com|Personal|me@example.com
            company|李 明|work@example.com|李 明|work@example.com
            """, "两次提交的作者与提交者应分别匹配所选账号")
        try check(try git(repo, "rev-parse", "HEAD~2") == base, "切换账号和撤销不应改写已有提交")

        try git(repo, "remote", "add", "office", "https://code.example.com:8443/org/repo.git")
        try git(repo, "config", "remote.pushDefault", "office")
        let office = try GitEngine.inspect(repo)
        try check(office.remoteHost == "code.example.com:8443", "默认推送目标应包含端口")
        try expectError("不同主机的账号应被拒绝") { try GitEngine.apply(company, to: office) }
        company.host = office.remoteHost
        let active = try GitEngine.apply(company, to: office)
        try checkHelper(repo, company)
        try check(try GitEngine.restore(office, ifCurrent: active) == office, "应还原带端口地址的配置")
        try git(repo, "remote", "set-url", "--add", "--push", "office", "https://code.example.com:8443/org/repo.git")
        try git(repo, "remote", "set-url", "--add", "--push", "office", "https://backup.example.com/org/repo.git")
        let multiple = try GitEngine.inspect(repo)
        try expectError("多个推送地址不应切换账号") { try GitEngine.apply(company, to: multiple) }
        try git(repo, "config", "branch.main.pushRemote", "origin")
        try check(try GitEngine.inspect(repo) == https, "应优先读取当前分支的推送目标")
    }

    static func testSSH(_ repo: URL, _ work: Profile, home: URL) throws {
        let https = try GitEngine.inspect(repo)
        let key = home.appendingPathComponent("test's id key")
        try Data("test fixture".utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        var ssh = work
        ssh.sshKey = key.path
        try expectError("HTTPS 远端应拒绝 SSH 密钥") { try GitEngine.apply(ssh, to: https) }
        try check(try GitEngine.inspect(repo) == https, "校验失败不应改写任何配置")

        try git(repo, "remote", "set-url", "--push", "origin", "git@gitee.com:org/repo.git")
        let beforeSSH = try GitEngine.inspect(repo)
        try check(beforeSSH.remoteHost == "gitee.com" && beforeSSH.transport == .ssh, "应优先读取推送地址")
        ssh.host = "gitee.com"
        let withKey = try GitEngine.apply(ssh, to: beforeSSH)
        try check(withKey.matches(ssh) && withKey.localSSH != nil, "SSH 密钥路径应可还原")
        try checkSSH(withKey, key: key)
        let secondKey = home.appendingPathComponent("personal_key")
        try FileManager.default.copyItem(at: key, to: secondKey)
        let personal = Profile(label: "个人", name: "Personal", email: "me@example.com", sshKey: secondKey.path, host: "gitee.com")
        let switched = try GitEngine.apply(personal, to: withKey)
        try check(switched.matches(personal) && !switched.matches(ssh), "应切换同一主机的 SSH 账号")
        try checkSSH(switched, key: secondKey)
        try FileManager.default.moveItem(at: secondKey, to: home.appendingPathComponent("moved_key"))
        try checkSSH(switched, key: secondKey, available: false)
        try check(try GitEngine.restore(withKey, ifCurrent: switched) == withKey, "应还原上一个 SSH 账号")
        let withoutKey = try GitEngine.apply(work, to: withKey)
        try check(withoutKey.localSSH == nil && withoutKey.managedKey == nil, "应移除工具设置的 SSH 命令")
        try check(try GitEngine.restore(withKey, ifCurrent: withoutKey) == withKey, "撤销应恢复托管的密钥")
        try check(try GitEngine.restore(beforeSSH, ifCurrent: withKey) == beforeSSH, "应还原之前的本地署名与 SSH 配置")

        try git(repo, "config", "--local", "core.sshCommand", "ssh -v")
        let custom = try GitEngine.inspect(repo)
        try expectError("应保护自定义 SSH 命令") { try GitEngine.apply(ssh, to: custom) }
        try check(try GitEngine.inspect(repo) == custom, "拒绝覆盖时应保留自定义命令与署名")
        try check(try GitEngine.apply(work, to: custom).localSSH == "ssh -v", "仅改署名时应保留自定义命令")
        try git(repo, "config", "--local", "--add", "user.name", "Second")
        try expectError("应拒绝有多个本地用户名的配置") { try GitEngine.inspect(repo) }
    }

    static func testCustomServers(_ home: URL) throws {
        let addresses: [(String, String, Transport)] = [
            ("http://[2001:db8::1]:8080/org/r.git", "[2001:db8::1]:8080", .http),
            ("git@[2001:db8::1]:org/r.git", "[2001:db8::1]", .ssh),
            ("ssh://git@CODE.example.com:2222/org/r.git", "code.example.com:2222", .ssh),
            ("../repo:backup.git", "", .local),
            ("helper::example", "", .other)
        ]
        for (url, host, transport) in addresses {
            let address = GitEngine.address(url)
            try check(address.host == host && address.transport == transport, "地址解析错误：\(url)")
        }

        let repo = home.appendingPathComponent("custom", isDirectory: true)
        try git(home, "init", "-q", "-b", "main", repo.path)
        let fetchURL = "https://gitlab.com/org/repo.git"
        try git(repo, "remote", "add", "origin", fetchURL)
        let lab = Profile(label: "GitLab", name: "Lab", email: "lab@example.com", sshKey: "",
                          httpsUser: "lab-user", host: "gitlab.com", method: .https)
        let gitlab = try GitEngine.apply(lab, to: GitEngine.inspect(repo))
        try check(gitlab.matches(lab), "GitLab HTTPS 账号未生效")
        try checkHelper(repo, lab)

        // 拉取与推送各用一个主机，同一 IP 和端口的 HTTP 与 HTTPS 也应按协议隔离。
        let http = Profile(label: "内网", name: "Office", email: "office@example.com", sshKey: "",
                           httpsUser: "office-user", host: "10.0.1.2:8080", method: .http)
        var tls = http
        tls.method = .https
        tls.httpsUser = "tls-user"
        try git(repo, "config", "credential.https://\(tls.host).username", tls.httpsUser)
        let pushURL = "http://\(http.host)/org/repo.git"
        try git(repo, "config", "remote.origin.pushurl", pushURL)
        let initial = try GitEngine.inspect(repo)
        try check(initial.transport == .http && initial.remoteHost == http.host && initial.issue(for: http) == nil,
                  "应识别 HTTP 私有 IP、端口及独立推送地址")
        try expectError("不能将 HTTPS 账号应用到 HTTP 远程") { try GitEngine.apply(tls, to: initial) }
        let office = try GitEngine.apply(http, to: initial)
        try check(office.matches(http) && !office.matches(tls), "应按协议匹配 HTTP 登录名")
        try checkHelper(repo, http)
        try checkHelper(repo, tls)
        try checkHelper(repo, lab)
        try check(try git(repo, "remote", "get-url", "--push", "origin") == pushURL, "不应改写独立推送地址")
        try check(try GitEngine.restore(initial, ifCurrent: office) == initial, "HTTP 账号撤销失败")
        try checkHelper(repo, tls)

        let key = home.appendingPathComponent("custom_key")
        try Data("test fixture".utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let ssh = Profile(label: "私有 SSH", name: "Office", email: "office@example.com",
                          sshKey: key.path, host: "code.example.com:2222", method: .ssh)
        try git(repo, "config", "remote.origin.pushurl", "ssh://git@\(ssh.host)/org/repo.git")
        let before = try GitEngine.inspect(repo)
        try check(before.issue(for: ssh) == nil, "应支持自建 SSH 服务的域名和端口")
        let active = try GitEngine.apply(ssh, to: before)
        try check(active.matches(ssh), "自建 SSH 账号未生效")
        try checkSSH(active, key: key)
        var alternate = ssh
        alternate.sshUser = "office-user"
        let custom = try GitEngine.apply(alternate, to: active)
        try check(custom.matches(alternate) && !custom.matches(ssh), "自建服务器 SSH 用户切换失败")
        try checkSSH(custom, key: key)
        alternate.sshUser = "user;test"
        try expectError("不应接受无效 SSH 用户") { try GitEngine.apply(alternate, to: custom) }
        try check(try GitEngine.restore(active, ifCurrent: custom) == active, "应还原 SSH 用户")
        try check(try GitEngine.restore(before, ifCurrent: active) == before, "自建 SSH 账号撤销失败")

        let legacy = "GITPICK_SSH=1 /usr/bin/ssh -F /dev/null -o IdentitiesOnly=yes -o IdentityFile=none -i '\(key.path)'"
        try git(repo, "config", "core.sshCommand", legacy)
        let previous = try GitEngine.inspect(repo)
        try check(previous.managedKey == key.path && previous.managedHost == nil, "应识别旧版 SSH 设置")
        let scoped = try GitEngine.apply(ssh, to: previous)
        try check(scoped.managedHost == ssh.host && scoped.localSSH != legacy, "重新应用时应限制旧命令的作用域")
        try check(try GitEngine.restore(GitSnapshot(previous), ifCurrent: scoped) == previous, "旧版设置应可完整恢复")

        try git(repo, "config", "core.sshCommand", "ssh -v")
        let targets: [(String, String, Transport)] = [
            ("git://code.example.com/org/repo.git", "code.example.com", .git),
            (home.appendingPathComponent("local.git").absoluteString, "", .local),
            ("custom://code.example.com/org/repo.git", "code.example.com", .other)
        ]
        for (address, host, transport) in targets {
            try git(repo, "config", "remote.origin.pushurl", address)
            let previous = try GitEngine.inspect(repo)
            let author = Profile(label: "仅署名", name: "Local", email: "local@example.com",
                                 sshKey: "", host: host, method: .other)
            try check(previous.transport == transport && previous.remoteHost == host && previous.issue(for: author) == nil,
                      "\(address) 应支持只切换署名")
            let changed = try GitEngine.apply(author, to: previous)
            try check(changed.matches(author) && changed.localSSH == "ssh -v", "仅署名时应保留 SSH 配置")
            try checkHelper(repo, lab)
            try check(try GitEngine.restore(previous, ifCurrent: changed) == previous, "仅署名撤销失败")
        }
        try check(try git(repo, "remote", "get-url", "origin") == fetchURL, "不应改写拉取地址")
    }

    static func testTargetAndHistory(_ home: URL) throws {
        let repo = home.appendingPathComponent("history", isDirectory: true)
        let linked = home.appendingPathComponent("linked", isDirectory: true)
        try git(home, "init", "-q", "-b", "main", repo.path)
        try git(repo, "commit", "--allow-empty", "-qm", "base")
        try git(repo, "worktree", "add", "-q", "-b", "linked", linked.path)
        try git(repo, "remote", "add", "origin", "https://code.invalid/a/app.git?token=hidden#private")
        let query = try GitEngine.inspect(repo)
        let worktree = try GitEngine.inspect(linked)
        try check(query.worktreeCount == 2 && worktree.worktreeCount == 2 &&
                  query.gitDirectory == worktree.gitDirectory, "应识别关联工作树共用的 Git 目录")
        try check(query.remoteName == "origin" && query.remotePath == "a/app.git" &&
                  query.targetID.count == 64 && !String(describing: query).contains("hidden"), "目标展示不应包含查询参数")
        try check(query.identitySource.contains("全局"), "应标明继承全局署名")
        let user = Profile(label: "研发", name: "Office", email: "office@example.com",
                           sshKey: "", httpsUser: "developer", host: "code.invalid")
        try expectError("没有应用的账号不能进行远端登录检测") { try GitEngine.checkRemote(query, profile: user) }
        try git(repo, "remote", "set-url", "origin", "https://code.invalid/a/app.git")
        let first = try GitEngine.inspect(repo)
        try git(repo, "remote", "set-url", "origin", "https://code.invalid/b/app.git")
        let second = try GitEngine.inspect(repo)
        try check(first.targetID != second.targetID && first.remoteHost == second.remoteHost, "同主机改路径应失效")
        try expectError("切换前路径已变化应拒绝写入") { try GitEngine.apply(user, to: first) }
        try expectError("恢复记录不能跨目标") { try GitEngine.restore(GitSnapshot(first), ifCurrent: second) }
        try git(repo, "remote", "rename", "origin", "upstream")
        let renamed = try GitEngine.inspect(repo)
        try check(renamed.remoteName == "upstream" && renamed.targetID != second.targetID, "改远程名应失效")
        try git(repo, "remote", "add", "backup", "https://other.invalid/b/app.git")
        let ambiguous = try GitEngine.inspect(repo)
        try check(ambiguous.remoteName.isEmpty && ambiguous.remoteIssue != nil, "有多个候选时不应猜测推送目标")
        try git(repo, "config", "remote.pushDefault", "upstream")
        try git(repo, "config", "user.name", "")
        try git(repo, "config", "core.sshCommand", "ssh -v")
        let original = try GitEngine.inspect(repo)
        let archived = try JSONEncoder().encode(GitSnapshot(original))
        try check(!String(decoding: archived, as: UTF8.self).contains("ssh -v"), "快照不能保存自定义命令")
        let snapshot = try JSONDecoder().decode(GitSnapshot.self, from: archived)
        let changed = try GitEngine.apply(user, to: original)
        try check(changed.identitySource.contains("仓库") && changed.localSSH == "ssh -v", "切换 HTTPS 时应保留 SSH")
        try check(try GitEngine.inspect(linked).matches(user), "另一个工作树也应采用共享配置")
        let restored = try GitEngine.restore(snapshot, ifCurrent: changed)
        try check(restored == original && restored.localName == "" && restored.localEmail == nil, "恢复应区分空字符串与未配置")
        try git(repo, "remote", "set-url", "upstream", linked.absoluteString)
        let author = Profile(label: "仅署名", name: "Local", email: "local@example.com", sshKey: "")
        let local = try GitEngine.apply(author, to: GitEngine.inspect(repo))
        let answer = try GitEngine.checkRemote(local, profile: author)
        try check(answer.contains("仓库可读") && answer.contains("写入权限未检测"), "只读检测不应误判写权限")
    }

    static func testSSHCompatibility(_ home: URL) throws {
        let repo = home.appendingPathComponent("ssh 仓库", isDirectory: true)
        let key = home.appendingPathComponent("owner's key")
        let custom = home.appendingPathComponent("ssh_config")
        try git(home, "init", "-q", "-b", "main", repo.path)
        try git(repo, "remote", "add", "origin", "git@team:org/app.git")
        try Data("placeholder".utf8).write(to: key)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        let config = """
            Host team
              HostName code.invalid
              Port 2222
              User fallback
              HostKeyAlias trusted-key
              ProxyJump alice@jump.invalid:222
              IdentityFile /private/tmp/ignored
            """
        try config.write(to: custom, atomically: true, encoding: .utf8)
        let before = try GitEngine.inspect(repo)
        try check(before.remotePath == "org/app.git" && before.remoteUser == "git", "应识别 SCP 路径和用户")
        var profile = Profile(label: "兼容", name: "Staff", email: "staff@example.com", sshKey: key.path, host: "team")
        profile.useSSHConfig = true
        let active = try GitEngine.apply(profile, to: before, sshConfigFile: custom)
        guard let command = active.localSSH, command.hasPrefix("GITPICK_SSH=2 "), let encoded = active.managedConnection,
              let fields = GitEngine.SSHConnection.decode(encoded) else { throw Failure("应识别托管的兼容连接") }
        try check(active.matches(profile) && active.managedCompatibility, "应标明兼容模式")
        let effective = try runProcess("/bin/sh", ["-c", "\(command) -T -G git@team"], in: repo)
        let lines = effective.split(separator: "\n")
        try check(lines.contains("hostname code.invalid") && lines.contains("port 2222") &&
                  lines.contains("proxyjump alice@jump.invalid:222") && lines.contains("hostkeyalias trusted-key") &&
                  lines.contains("user git"), "OpenSSH 应沿用别名、端口、跳板及主机密钥标识")
        try check(lines.contains("identitiesonly yes") &&
                  lines.filter { $0.hasPrefix("identityfile ") && $0 != "identityfile none" }.map(String.init) == ["identityfile \(key.path)"],
                  "目标主机应仅使用当前选择的密钥")
        // Git 实际传入 -o SendEnv=GIT_PROTOCOL 和 user@host。强制 -G 将结果写到临时目录，
        // 不建立网络连接，也不需要有效密钥，Git 收不到远端引用会按预期失败。
        let capture = home.appendingPathComponent("git-ssh-settings")
        try expectError("仅输出 SSH 参数时不应返回远端引用") {
            try git(repo, "-c", "core.sshCommand=\(command) -G -T > '\(capture.path)'", "ls-remote", "origin", "HEAD")
        }
        let captured = try String(contentsOf: capture, encoding: .utf8)
        try check(captured.contains("hostname code.invalid") && captured.contains("identityfile \(key.path)"),
                  "命令必须可从 Git 的实际传输流程执行")
        var direct = profile
        direct.useSSHConfig = false
        let other = try GitEngine.apply(direct, to: active)
        try check(other.matches(direct) && !other.matches(profile), "不同连接模式应独立匹配")
        let snapshot = GitSnapshot(active)
        let restored = try GitEngine.restore(snapshot, ifCurrent: other)
        try check(restored == active, "重启后应能恢复兼容模式")
        try checkOtherTargets(active, key: key, command: command)
        var fake = active
        fake.managedConnection = encoded.replacingOccurrences(of: "code.invalid", with: "bad;false")
        try expectError("恢复记录不能注入 SSH 参数") { try GitEngine.restore(GitSnapshot(fake), ifCurrent: restored) }
        let generated = fields.file(in: active.gitDirectory)
        try "Host *\n  IdentityFile /private/tmp/ignored\n".write(to: generated, atomically: true, encoding: .utf8)
        let tampered = try GitEngine.inspect(repo)
        try check(tampered.managedKey == nil && !tampered.matches(profile), "配置被改动后不应标记为受管身份")
        try expectError("恢复不能覆盖外部修改后的 SSH 命令") { try GitEngine.restore(GitSnapshot(before), ifCurrent: tampered) }
        try check(try String(contentsOf: custom, encoding: .utf8) == config, "不得改写用户的 SSH 配置")
        let github = "Hi alice! You've successfully authenticated, but GitHub does not provide shell access."
        try check(GitEngine.platformUser(host: "github.com", output: github) == "alice", "应识别 GitHub 欢迎语")
        try check(GitEngine.platformUser(host: "gitlab.com", output: "Welcome to GitLab, @bob!") == "bob", "应识别 GitLab 欢迎语")
        try check(GitEngine.platformUser(host: "gitee.com", output: github.replacingOccurrences(of: "GitHub", with: "GITEE.COM")) == "alice", "应识别 Gitee 欢迎语")
        try check(GitEngine.platformUser(host: "example.invalid", output: github) == nil, "未知服务器不应凭欢迎语推断账号")
    }
}
