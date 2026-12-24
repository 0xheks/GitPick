import Foundation

@main
struct SessionTests {
    struct Failure: Error { let text: String }
    static func check(_ value: Bool, _ text: String) throws {
        if !value { throw Failure(text: text) }
    }
    @MainActor static func waitForIdle(_ session: Session) async throws {
        for _ in 0..<1000 {
            if !session.busy {
                if let message = session.error { throw Failure(text: message) }
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw Failure(text: "后台任务超时")
    }
    @MainActor static func main() async throws {
        let fm = FileManager.default
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let file = root.appendingPathComponent("accounts.json")
        let work = root.appendingPathComponent("公司/app", isDirectory: true)
        let home = root.appendingPathComponent("个人/app", isDirectory: true)
        let endpoint = "code.example.org:8443"
        let key = root.appendingPathComponent("fake-key")
        try Data("test fixture".utf8).write(to: key)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: key.path)
        for folder in [work, home, root.appendingPathComponent("node_modules/ignored")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try GitEngine.git(folder, ["init", "-q"])
            _ = try GitEngine.git(folder, ["remote", "add", "origin", "https://\(endpoint)/team/app.git"])
        }
        try fm.createSymbolicLink(at: root.appendingPathComponent("shortcut"), withDestinationURL: home)
        let scan = Discovery.folders(in: root)
        try check(Set(scan.urls.map(\.path)) == Set([work.path, home.path]), "去重和排除依赖目录 结果 " + scan.urls.description + " 预期 " + [work, home].description)
        try check(Discovery.folders(in: root, limit: 1).truncated, "扫描上限")
        var company = Profile(label: "公司", name: "Work", email: "work@example.org", sshKey: "", httpsUser: "work", host: endpoint)
        let personal = Profile(label: "个人", name: "Home", email: "home@example.org", sshKey: "", httpsUser: "home", host: endpoint)
        company.logins += [Login(host: "ssh.example.org:2222", method: .ssh, sshKey: key.path)]
        let s = Session(file: file)
        try await s.saveManaged(company, tokens: [:])
        try await s.saveManaged(personal, tokens: [:])
        var invalid = company
        invalid.httpsUser = "glpat-test"
        try check(invalid.validationError != nil, "拒绝把令牌填入用户名")
        try check(s.accounts.count == 2 && s.error == nil, "多账号")
        s.open(scan.urls)
        try await waitForIdle(s)
        try check(s.candidates.count == 2 && s.projects.isEmpty, "导入预览不会直接登记")
        s.importSelection(s.candidates)
        let one = s.projects.first { $0.root.path == work.path }!
        let two = s.projects.first { $0.root.path == home.path }!
        let first = s.states[one.id]!
        let second = s.states[two.id]!
        try check(first.localEmail == nil && second.localEmail == nil, "登记不改配置")
        s.setGroup("研发", ids: [one.id])
        s.pin(company, in: one)
        s.update {
            $0.defaultID = personal.id
            $0.rules = [DirectoryRule(folder: work.deletingLastPathComponent(), accountID: company.id)]
        }
        var rules = s.library
        rules.rules.append(DirectoryRule(folder: root, accountID: personal.id, group: "研发"))
        try check(rules.recommendation(for: first) == nil, "目录与分组冲突不猜账号")
        rules.rules.removeFirst()
        try check(rules.recommendation(for: first) == personal, "仓库分组优先于默认推荐")
        rules.rules.append(DirectoryRule(folder: root, accountID: company.id, destination: company.logins[0].destination))
        try check(rules.recommendation(for: first) == nil && rules.recommendation(for: second) == company, "推送协议和主机推荐")
        let preview = BatchRow(library: s.library, project: one, state: first, failure: nil, selection: nil)
        try check(preview.account == company && preview.reason == nil, "目录优先推荐")
        try check(try GitEngine.inspect(work) == first, "批量预览只读")
        _ = try GitEngine.git(home, ["remote", "set-url", "origin", "https://\(endpoint)/elsewhere/app.git"])
        s.batch([(one.id, company, first), (two.id, personal, second)])
        try await waitForIdle(s)
        try check(s.results.count == 2 && s.results[0].hasPrefix("成功") && s.results[1].hasPrefix("失败"), "批量失败隔离")
        try check(try GitEngine.inspect(home).localEmail == nil, "目标改变未触碰配置")
        s.panel = nil
        s.focus(one.id)
        try await waitForIdle(s)
        s.apply(personal)
        try await waitForIdle(s)
        let restarted = Session(file: file)
        restarted.start()
        try await waitForIdle(restarted)
        try check(restarted.project?.preferredID == company.id && restarted.status?.kind == .temporary &&
                  restarted.current?.id == personal.id && restarted.project?.group == "研发", "重启保留绑定与临时选择")
        try check(BatchRow(library: restarted.library, project: restarted.project!, state: restarted.repo, failure: nil, selection: nil).reason != nil, "推荐跳过临时换号")
        restarted.perform(.preferred)
        try await waitForIdle(restarted)
        try check(restarted.status?.kind == .ready && restarted.current?.id == company.id, "恢复常用")
        restarted.undo()
        try await waitForIdle(restarted)
        try check(restarted.current?.id == personal.id, "撤销恢复")
        _ = try GitEngine.git(work, ["remote", "set-url", "origin", "ssh://git@ssh.example.org:2222/team/app.git"])
        restarted.refresh()
        try await waitForIdle(restarted)
        try check(restarted.status?.kind == .warning && restarted.choices.map(\.id) == [company.id], "同账号多协议")
        restarted.perform(.bind(company.id))
        try await waitForIdle(restarted)
        try check(restarted.repo?.managedKey == key.path && restarted.current?.id == company.id, "采用第二种登录方式")
        try fm.removeItem(at: key)
        try check(restarted.status?.kind == .warning, "密钥丢失")
        _ = try GitEngine.git(work, ["remote", "set-url", "origin", "ssh://git@ssh.example.org:2223/team/app.git"])
        restarted.refresh()
        try await waitForIdle(restarted)
        try check(restarted.choices.isEmpty, "不同端口不匹配")
        print("SessionTests 通过，覆盖扫描、批量冲突、跨重启临时账号和多协议切换")
    }
}
