import Foundation

#if !GITPICK_TESTING
#error("ManagedSessionTests requires a test-only helper")
#endif

@main
struct ManagedSessionTests {
    static func require(_ value: Bool, _ message: String) throws {
        guard value else { throw GitEngine.Issue(message) }
    }

    @MainActor static func idle(_ session: Session) async throws {
        for _ in 0..<1000 {
            if !session.busy {
                if let error = session.error { throw GitEngine.Issue(error) }
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw GitEngine.Issue("后台操作超时")
    }

    static func fill(_ repo: URL, path: String, user: String? = nil, expect: String? = nil) throws {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        proc.arguments = ["credential", "fill"]
        proc.currentDirectoryURL = repo
        var env = ProcessInfo.processInfo.environment
        env["GIT_TERMINAL_PROMPT"] = "0"
        env["GIT_ASKPASS"] = "/usr/bin/false"
        proc.environment = env
        let input = Pipe()
        let output = Pipe()
        proc.standardInput = input
        proc.standardOutput = output
        proc.standardError = FileHandle.nullDevice
        try proc.run()
        let fields = "protocol=https\nhost=code.invalid:8443\npath=" + path + "\n" + (user.map { "username=\($0)\n" } ?? "") + "\n"
        try input.fileHandleForWriting.write(contentsOf: Data(fields.utf8))
        try input.fileHandleForWriting.close()
        let response = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        proc.waitUntilExit()
        if let expect {
            try require(proc.terminationStatus == 0 && response.split(separator: "\n").contains(Substring("password=" + expect)), "托管助手没有返回所选测试账号")
        } else {
            try require(proc.terminationStatus != 0 && !response.contains("password="), "助手应拒绝错误上下文")
        }
    }

    @MainActor static func main() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["GITPICK_LIBRARY"], path.hasPrefix("/private/tmp/gitpick-session-"),
              env["GIT_CONFIG_GLOBAL"] == "/dev/null" else { throw GitEngine.Issue("测试环境未隔离") }
        let file = URL(fileURLWithPath: path)
        let host = "code.invalid:8443"
        let repo = file.deletingLastPathComponent().appendingPathComponent("same project")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: false)
        func git(_ args: String...) throws {
            _ = try GitEngine.git(repo, args)
        }
        try git("init", "-q")
        try git("remote", "add", "origin", "https://" + host + "/team/app.git")
        try git("config", "credential.interactive", "true")
        try git("config", "credential.helper", "cache --timeout=1")
        try git("config", "credential.https://" + host + ".username", "original")
        let original = try GitEngine.inspect(repo)
        let s = Session(file: file)
        func make(_ user: String) -> Profile {
            var profile = Profile(label: user, name: user, email: user + "@example.invalid", sshKey: "", httpsUser: user, host: host, method: .https)
            profile.credential = HTTPSCredential(id: UUID(), accountID: profile.id, host: host, username: user)
            return profile
        }
        let work = make("work")
        var other = make("other")
        let first = UUID().uuidString
        let second = UUID().uuidString
        try await s.saveManaged(work, tokens: [work.credential!.id: first])
        try await s.saveManaged(other, tokens: [other.credential!.id: second])
        s.open([repo])
        try await idle(s)
        s.perform(.bind(work.id))
        try await idle(s)
        try require(s.current == work, "未识别托管账号")
        try fill(repo, path: "team/app.git", expect: first)
        try fill(repo, path: "team/other.git")
        try fill(repo, path: "team/app.git", user: "other")
        s.apply(other)
        try await idle(s)
        try fill(repo, path: "team/app.git", expect: second)
        let data = try String(contentsOf: file, encoding: .utf8) + String(contentsOf: repo.appendingPathComponent(".git/config"), encoding: .utf8)
        try require(!data.contains(first) && !data.contains(second), "明文凭据进入配置或历史")
        let restart = Session(file: file)
        restart.start()
        try await idle(restart)
        try require(restart.current == other && restart.project?.preferredID == work.id, "托管选择没有跨重启保留")
        restart.undo()
        try await idle(restart)
        try fill(repo, path: "team/app.git", expect: first)
        let old = other.credential!
        other.credential = HTTPSCredential(id: UUID(), accountID: other.id, host: host, username: other.httpsUser)
        let replacement = UUID().uuidString
        try await restart.saveManaged(other, tokens: [other.credential!.id: replacement])
        try require((try? HTTPSVault.get(old)) == nil, "旧凭据未清理")
        restart.apply(other)
        try await idle(restart)
        try fill(repo, path: "team/app.git", expect: replacement)
        restart.perform(.original)
        try await idle(restart)
        try require(try GitEngine.inspect(repo) == original, "接管前配置未恢复")
        try require(try GitEngine.git(repo, ["config", "--local", "--get", "credential.interactive"]) == "true", "应恢复仓库交互认证设置")
        try git("config", "http.extraHeader", "Authorization: fake")
        let conflict = try GitEngine.inspect(repo)
        try require(conflict.issue(for: other) != nil, "未检测额外认证头")
        try git("config", "--unset", "http.extraHeader")
        restart.refresh()
        try await idle(restart)
        restart.apply(work)
        try await idle(restart)
        try fill(repo, path: "team/app.git", expect: first)
        var system = work
        system.credential = nil
        try await restart.saveManaged(system, tokens: [:])
        try require(restart.current == nil && restart.status?.kind == .warning, "解绑后不应继续展示为托管匹配")
        try fill(repo, path: "team/app.git")
        restart.apply(system)
        try await idle(restart)
        try require(restart.repo?.httpsBinding == nil && restart.current == system, "切换系统模式失败")
        try require(try GitEngine.git(repo, ["config", "--local", "--get-all", "credential.helper"]) == "cache --timeout=1", "已有助手应保留")
        // A stale in-memory library cannot replace the on-disk state. Newly created credentials roll back too.
        let fresh = make("fresh")
        do {
            try await s.saveManaged(fresh, tokens: [fresh.credential!.id: UUID().uuidString])
            throw GitEngine.Issue("未阻止过期写入")
        } catch let error as GitEngine.Issue where error.message == "未阻止过期写入" { throw error }
        catch { }
        try require((try? HTTPSVault.get(fresh.credential!)) == nil, "资料保存失败后未删除临时凭据")
        print("HTTPS 托管会话、助手、路径隔离、恢复与清理测试通过")
    }
}
