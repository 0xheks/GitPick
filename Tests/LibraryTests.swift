import Darwin
import Foundation

@main
enum LibraryTests {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ message: String) { description = message }
    }

    static func check(_ value: Bool, _ message: String) throws {
        guard value else { throw Failure(message) }
    }

    static func rejects<T>(_ message: String, _ operation: () throws -> T) throws {
        do { _ = try operation() } catch { return }
        throw Failure(message)
    }

    static func git(_ root: URL, _ args: String...) throws {
        _ = try GitEngine.git(root, args, failure: "测试 Git 命令失败 \(args)")
    }

    static func main() {
        do {
            try run()
            print("Library 迁移、登记、切换、恢复及并发写入测试通过")
        } catch {
            FileHandle.standardError.write(Data("Library 测试失败 \(error)\n".utf8))
            exit(1)
        }
    }

    static func run() throws {
        let fm = FileManager.default
        let home = URL(fileURLWithPath: "/private/tmp/GitPick-library-\(UUID())", isDirectory: true)
        try fm.createDirectory(at: home, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fm.removeItem(at: home) }
        for key in ProcessInfo.processInfo.environment.keys where key.hasPrefix("GIT_") {
            unsetenv(key)
        }
        setenv("HOME", home.path, 1)
        setenv("XDG_CONFIG_HOME", home.path, 1)
        setenv("GIT_CONFIG_GLOBAL", "/dev/null", 1)
        setenv("GIT_CONFIG_NOSYSTEM", "1", 1)
        setenv("GIT_TERMINAL_PROMPT", "0", 1)

        let server = "code.team.test:9443"
        let work = Profile(label: "公司", name: "公司用户", email: "work@example.test",
                           sshKey: "", httpsUser: "staff", host: server, method: .https)
        var personal = Profile(label: "个人", name: "个人用户", email: "me@example.test",
                               sshKey: "", httpsUser: "elsewhere", host: "another.test", method: .https)
        personal.otherLogins = [Login(host: server, method: .https, httpsUser: "person")]
        let folder = home.appendingPathComponent("team", isDirectory: true)
        let first = folder.appendingPathComponent("同名", isDirectory: true)
        let second = home.appendingPathComponent("team2/同名", isDirectory: true)
        let fullURL = "https://\(server)/org/project.git"
        for repo in [first, second] {
            try fm.createDirectory(at: repo, withIntermediateDirectories: true)
            try git(repo, "init", "-q", "-b", "main")
            try git(repo, "remote", "add", "origin", fullURL)
        }
        try git(first, "-c", "user.name=Fixture", "-c", "user.email=test@example.test",
                "commit", "--allow-empty", "-q", "-m", "fixture")
        let linked = home.appendingPathComponent("linked", isDirectory: true)
        try git(first, "worktree", "add", "--quiet", "--detach", linked.path)
        try git(first, "config", "user.name", "")
        try git(first, "config", "credential.helper", "!echo must-never-be-persisted")
        let original = try GitEngine.inspect(first)
        let another = try GitEngine.inspect(second)
        let worktree = try GitEngine.inspect(linked)
        let config = original.gitDirectory.appendingPathComponent("config")
        let originalBytes = try Data(contentsOf: config)

        let file = home.appendingPathComponent("data/accounts.json")
        let dir = file.deletingLastPathComponent()
        try check(try Library.load(from: file) == Library(), "没有资料库时应得到空列表")
        try fm.createDirectory(at: dir, withIntermediateDirectories: false)
        struct Legacy: Codable {
            var accounts: [Profile]
            var lastFolder: URL
        }
        let v1 = try JSONEncoder().encode(Legacy(accounts: [work], lastFolder: first))
        try v1.write(to: file)
        var library = try Library.load(from: file)
        try check(library.accounts == [work] && library.lastFolder == original.root, "迁移必须保留账号 UUID 和最近打开的目录")
        try check(library.projects.count == 1 && library.projects[0].preferredID == nil, "迁移不能自动绑定账号")
        try check(try Library.load(from: file) == library, "重复刷新旧资料库时仓库 ID 必须稳定")
        try check(try Data(contentsOf: file) == v1, "只读加载不能改写旧资料库")
        let a = library.projects[0].id
        library.accounts.append(personal)
        library.projects[0].group = "工作"
        library.projects[0].pinnedIDs = [personal.id]
        try check(library.register(worktree) == a && library.projects[0].root == worktree.root, "关联工作树应共用同一记录")
        try check(library.register(original) == a && library.projects[0].group == "工作", "重复添加不能丢失分组")
        let b = library.register(another)
        try check(a != b && library.projects.count == 2, "同名仓库必须按实际 Git 目录区分")
        try rejects("不能把仓库重新定位到另一个已登记仓库") { try library.relocate(a, to: another) }
        library.defaultID = personal.id
        library.rules = [DirectoryRule(folder: folder, accountID: work.id)]
        try check(library.recommendation(for: original)?.id == work.id, "目录规则应优先于默认账号")
        try check(library.recommendation(for: another)?.id == personal.id, "目录匹配应区分 team 和 team2")
        library.rules.append(DirectoryRule(folder: first, accountID: personal.id))
        try check(library.recommendation(for: original)?.id == personal.id, "应优先采用最具体的目录规则")
        library.rules.append(DirectoryRule(folder: first, accountID: work.id))
        try check(library.recommendation(for: original) == nil, "同目录冲突时应交给用户选择")
        library.rules.removeLast()
        try library.save(to: file)
        try check(try Data(contentsOf: config) == originalBytes, "迁移和登记不能写入 Git")
        try check(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int == 0o600, "资料库应仅允许用户读写")
        try check(try Library.load(from: file) == library, "首次迁移后资料应完整保存")

        var firstState = try library.perform(.bind(work.id), on: a, expected: original, file: file)
        let secondState = try library.perform(.bind(personal.id), on: b, expected: another, file: file)
        try check(firstState.matches(work) && secondState.matches(personal), "不同仓库应应用各自的署名和用户名")
        try check(secondState.localHTTPS == "person", "选择多个登录方式中与当前主机协议匹配的一项")
        try check(library.recommendation(for: firstState)?.id == work.id, "仓库常用账号应优先于目录规则")
        let protected = library.projects[1]
        let secondConfig = secondState.gitDirectory.appendingPathComponent("config")
        let protectedBytes = try Data(contentsOf: secondConfig)
        firstState = try library.perform(.use(personal.id), on: a, expected: firstState, file: file)
        library = try Library.load(from: file)
        let current = library.projects[0]
        try check(current.preferredID == work.id && current.temporaryID == personal.id, "临时账号和常用账号应独立持久化")
        try check(current.pinnedIDs == [personal.id] && current.history.count == 2, "重启后应保留仓库收藏和历史")
        try check(try GitEngine.inspect(first).matches(personal), "重启不能自动切回常用账号")
        try check(try GitEngine.inspect(linked).matches(personal), "共用 Git 目录的工作树应读取同一配置")
        try check(current.original == GitSnapshot(original), "首次接管前的配置不应被后续切换覆盖")
        try check(try !String(contentsOf: file, encoding: .utf8).contains("must-never-be-persisted"), "不能记录任意凭据助手命令")
        try rejects("不可用另一个仓库的状态预览切换") {
            try library.perform(.preferred, on: a, expected: secondState, file: file)
        }
        var stale = library
        library.accounts[0].name = "公司新署名"
        try library.save(to: file)
        try rejects("过期的资料库不能写入 Git") {
            try stale.perform(.preferred, on: a, expected: firstState, file: file)
        }
        try rejects("命令行和 GUI 不得相互覆盖资料") { try stale.save(to: file) }
        try check(try GitEngine.inspect(first) == firstState, "拒绝过期版本时 Git 配置应保持不变")
        firstState = try library.perform(.preferred, on: a, expected: firstState, file: file)
        try check(firstState.name == "公司新署名" && library.projects[0].temporaryID == nil, "恢复常用应读取最新资料")
        library = try Library.load(from: file)
        firstState = try library.perform(.undo, on: a, expected: firstState, file: file)
        try check(firstState.matches(personal) && library.projects[0].temporaryID == personal.id, "重启后撤销应同时恢复临时登记")
        firstState = try library.perform(.restore(current.history[0].id), on: a, expected: firstState, file: file)
        try check(firstState.matches(work), "历史恢复应使用当时的字段，不能套用最新账号")
        try git(first, "config", "user.email", "external@example.test")
        try rejects("预览后同一字段被修改应中止写入") {
            try library.perform(.use(personal.id), on: a, expected: firstState, file: file)
        }
        let external = try GitEngine.inspect(first)
        try rejects("刷新后也不可用历史配置覆盖外部修改") {
            try library.perform(.original, on: a, expected: external, file: file)
        }
        try check(try GitEngine.inspect(first) == external, "外部设置应保留")
        try git(first, "config", "user.email", work.email)
        try git(first, "config", "user.name", library.accounts[0].name)
        firstState = try GitEngine.inspect(first)
        let beforeAdopt = try Data(contentsOf: config)
        try rejects("同步记录应检查所选账号确实匹配") {
            try library.perform(.adopt(personal.id), on: a, expected: firstState, file: file)
        }
        _ = try library.perform(.adopt(work.id), on: a, expected: firstState, file: file)
        try check(try Data(contentsOf: config) == beforeAdopt, "同步外部变更应只更新登记")
        firstState = try library.perform(.original, on: a, expected: firstState, file: file)
        try check(firstState.localName == "" && firstState.localEmail == nil && firstState.localHTTPS == nil,
                  "原先不存在的配置与显式空值需分别恢复")
        try check(library.projects[0].preferredID == nil, "恢复接管前配置应解除绑定")
        try check(try Data(contentsOf: secondConfig) == protectedBytes && library.projects[1] == protected,
                  "切换和恢复操作不能改动其他仓库的文件或历史")

        try verifyWriteFailure(library, file: file, id: a, expected: firstState, account: work.id)
        try git(first, "remote", "set-url", "origin", "https://\(server)/org/something-else.git")
        let newRemote = try GitEngine.inspect(first)
        try rejects("不能跨推送目标应用历史记录") {
            try library.perform(.undo, on: a, expected: newRemote, file: file)
        }
        try git(first, "remote", "set-url", "origin", fullURL)
        let moved = home.appendingPathComponent("moved")
        try fm.moveItem(at: second, to: moved)
        let movedState = try GitEngine.inspect(moved)
        try library.relocate(b, to: movedState)
        try check(library.projects[1].id == b && library.projects[1].preferredID == personal.id &&
                  library.projects[1].root == movedState.root, "手动重新定位应保留仓库关联")
        library.removeAccount(personal.id)
        try library.save(to: file)
        try check(library.defaultID == nil && library.projects[1].preferredID == nil && library.projects[0].pinnedIDs.isEmpty &&
                  !library.rules.contains { $0.accountID == personal.id }, "删除账号应解除常用、收藏和目录关联")
        try check(try GitEngine.inspect(moved) == movedState, "删除账号不能改写现有 Git 配置")
        let broken = Data("{".utf8)
        try broken.write(to: file)
        try rejects("文件损坏不能退回空账号库") { try Library.load(from: file) }
        try rejects("不能覆盖损坏的资料库") { try library.save(to: file) }
        try check(try Data(contentsOf: file) == broken, "损坏的资料库必须原样保留")
        try verifySSH(home, profile: work)
    }

    static func verifySSH(_ home: URL, profile: Profile) throws {
        let file = home.appendingPathComponent("ssh/accounts.json")
        let root = home.appendingPathComponent("SSH")
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        try git(root, "init", "-q", "-b", "main")
        let host = "git.local.test:2199"
        try git(root, "remote", "add", "origin", "ssh://git@\(host)/repo.git")
        let firstKey = home.appendingPathComponent("工作 key")
        let secondKey = home.appendingPathComponent("个人 key")
        let marker = "not-a-key-fixture-opaque"
        for key in [firstKey, secondKey] {
            try check(fm.createFile(atPath: key.path, contents: Data(marker.utf8),
                                    attributes: [.posixPermissions: 0o600]), "无法创建临时密钥占位文件")
        }
        var work = profile
        work.otherLogins = [Login(host: host, method: .ssh, sshKey: firstKey.path)]
        let other = Profile(label: "个人", name: "Other", email: "other@example.test",
                            sshKey: secondKey.path, host: host, method: .ssh)
        var library = Library(accounts: [work, other])
        let original = try GitEngine.inspect(root)
        let id = library.register(original)
        let first = try library.perform(.bind(work.id), on: id, expected: original, file: file)
        let second = try library.perform(.use(other.id), on: id, expected: first, file: file)
        try check(first.matches(work) && second.matches(other), "同一自建 SSH 服务应支持多个账号")
        library = try Library.load(from: file)
        let json = try String(contentsOf: file, encoding: .utf8)
        try check(!json.contains(marker) && !json.contains("GITPICK_SSH"), "不可存储密钥内容或 SSH 命令")
        let restored = try library.perform(.undo, on: id, expected: second, file: file)
        try check(restored == first, "重启后应能用快照恢复 SSH 身份")
        try fm.removeItem(at: secondKey)
        try rejects("快照中密钥文件缺失时应停止恢复") {
            try library.perform(.undo, on: id, expected: restored, file: file)
        }
        try check(try GitEngine.inspect(root) == first, "恢复失败时必须保留当前 SSH 身份")
        let end = try library.perform(.original, on: id, expected: restored, file: file)
        try check(end == original, "恢复接管前配置应移除新增的 SSH 设置")
    }

    static func verifyWriteFailure(_ source: Library, file: URL, id: UUID,
                                   expected: RepositoryState, account: UUID) throws {
        var library = source
        let dir = file.deletingLastPathComponent()
        let bytes = try Data(contentsOf: file)
        let lock = open(file.path + ".lock", O_RDWR, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Failure("无法模拟另一进程持锁") }
        try rejects("并发写入时应拒绝保存") { try library.save(to: file) }
        close(lock)
        // The existing lock remains writable, but no new temporary JSON file can be created.
        guard chmod(dir.path, 0o500) == 0 else { throw Failure("无法创建只读测试目录") }
        defer { chmod(dir.path, 0o700) }
        do {
            _ = try library.perform(.bind(account), on: id, expected: expected, file: file)
            throw Failure("资料库不可写时不得报告成功")
        } catch {
            try check(error.localizedDescription.contains("已恢复原 Git 配置"), "未触发预期的存储回滚 \(error.localizedDescription)")
        }
        try check(library == source, "写入失败不能更新内存中的绑定")
        try check(try Data(contentsOf: file) == bytes, "写入失败必须保留原资料库")
        try check(try GitEngine.inspect(expected.root) == expected, "资料库写入失败时须恢复原 Git 配置")
    }
}
