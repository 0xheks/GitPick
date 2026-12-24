import Foundation

extension Library {
    func account(_ id: UUID?) -> Profile? { accounts.first { $0.id == id } }
    func project(_ id: UUID?) -> Project? { projects.first { $0.id == id } }
    func matches(_ state: RepositoryState) -> [Profile] { accounts.filter(state.matches) }

    func status(_ project: Project, _ state: RepositoryState) -> IdentityStatus {
        let matches = matches(state)
        let match = matches.count == 1 ? matches.first : nil
        let previous = project.lastApplied
        if let issue = state.setupIssue { return .init("配置冲突", issue, .warning, match) }
        if let issue = state.httpsIssue { return .init("托管异常", issue, .warning, nil) }
        if let binding = state.httpsBinding {
            if let problem = state.httpsConflict { return .init("认证冲突", problem, .warning, nil) }
            if binding != previous?.httpsBinding || match?.id != binding.credential.accountID {
                return .init("托管已暂停", "当前资料与仓库托管记录不一致。请重新应用账号，或从历史恢复原始设置。", .warning, nil)
            }
        }
        if state.identityOverridden {
            return .init("署名被覆盖", "请检查 author 或 committer 的配置来源。", .warning, nil)
        }
        if let key = state.activeKey, let reason = Profile.keyProblem(key) {
            return .init("密钥异常", reason, .warning, match)
        }
        if let previous, previous.targetID != state.targetID {
            return .init("目标已变更", "上次应用后推送目标发生变化，请核对远程名和仓库地址。", .warning, match)
        }
        if let previous, previous != GitSnapshot(state) {
            var fields = [String]()
            if previous.name != state.localName { fields.append("姓名") }
            if previous.email != state.localEmail { fields.append("邮箱") }
            if previous.httpsUser != state.localHTTPS { fields.append("登录名") }
            if previous.key != state.managedKey || previous.user != state.managedUser ||
                previous.host != state.managedHost || previous.connection != state.managedConnection {
                if state.transport == .ssh { fields.append("SSH 配置") }
            }
            let detail = fields.isEmpty ? "Git 配置" : fields.joined(separator: "、")
            return .init("外部修改", detail + "与上次应用时不同。请核对当前值和切换历史。", .warning, match)
        }
        if state.usesLegacySSH {
            return .init("旧版 SSH", "当前密钥适用于仓库的所有 SSH 远程。重新应用账号即可限定到当前主机和端口。", .warning, match)
        }
        if matches.count > 1 { return .init("多条匹配", "有多个匹配的账号，请手动确认。", .warning, nil) }
        if let match, let reason = state.issue(for: match) {
            return .init("账号异常", reason, .warning, match)
        }
        if let id = project.temporaryID, id == match?.id, project.preferredID != id {
            return .init("临时使用", "已切换当前账号，未修改常用账号。", .temporary, match)
        }
        if let id = project.preferredID {
            guard let account = account(id) else { return .init("常用已移除", "请选择新的常用账号。", .warning, match) }
            if id != match?.id {
                return .init("与常用不同", state.issue(for: account) ?? "当前配置与常用账号「\(account.label)」不同。", .warning, match)
            }
        }
        if match == nil {
            return .init("待配置", "尚无完整匹配的本地账号。", .neutral, nil)
        }
        return .init("配置匹配", "本地 Git 配置与账号资料一致。", .ready, match)
    }

    func choices(_ state: RepositoryState, project: Project) -> [Profile] {
        func rank(_ account: Profile) -> Int {
            if account.id == project.preferredID { return 0 }
            if project.pinnedIDs.contains(account.id) { return 1 }
            if account.favorite { return 2 }
            return 3
        }
        return accounts.filter { $0.resolved(for: state) != nil }.sorted { rank($0) < rank($1) }
    }
}

struct IdentityStatus {
    enum Kind { case ready, temporary, neutral, warning }
    let title: String
    let message: String
    let kind: Kind
    let match: Profile?
    var requiresAttention: Bool { kind == .warning || kind == .neutral }
    init(_ title: String, _ message: String, _ kind: Kind, _ match: Profile?) {
        self.title = title
        self.message = message
        self.kind = kind
        self.match = match
    }
}

extension RepositoryState {
    var target: String {
        let path = [remoteHost, remotePath].filter { !$0.isEmpty }.joined(separator: "/")
        return [remoteName, path, transport.title].filter { !$0.isEmpty }.joined(separator: " · ")
    }
    var sharedWarning: String? {
        worktreeCount > 1 ? "这个仓库有 \(worktreeCount) 个工作树，共享本地 Git 配置。切换会同时影响其他工作树。" : nil
    }
}

enum Discovery {
    struct Scan: Sendable {
        var urls: [URL] = []
        var inaccessible = 0
        var truncated = false
    }
    static func folders(in directory: URL, limit: Int = 300) -> Scan {
        let fm = FileManager.default
        var scan = Scan()
        let skip: Set<String> = ["node_modules", "DerivedData", "dist", "target", "Pods", "__pycache__"]
        func record(_ url: URL) {
            if fm.fileExists(atPath: url.appendingPathComponent(".git").path) { scan.urls.append(url) }
        }
        record(directory)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey]
        guard let items = fm.enumerator(at: directory, includingPropertiesForKeys: Array(keys),
                                        options: [.skipsHiddenFiles, .skipsPackageDescendants], errorHandler: { _, _ in
            scan.inaccessible += 1
            return true
        }) else { scan.inaccessible += 1; return scan }
        for case let url as URL in items {
            if Task.isCancelled { break }
            if scan.urls.count >= limit { scan.truncated = true; break }
            let attrs = try? url.resourceValues(forKeys: keys)
            if attrs?.isSymbolicLink == true || skip.contains(url.lastPathComponent) { items.skipDescendants(); continue }
            if attrs?.isDirectory == true { record(url) }
        }
        return scan
    }

    struct Result: Sendable {
        let url: URL
        let state: RepositoryState?
        let issue: String?
    }
    static func inspect(_ urls: [URL], progress: @escaping @Sendable (Int) async -> Void) async -> [Result] {
        await withTaskGroup(of: Result.self) { group in
            var results: [Result] = []
            var pending = urls.makeIterator()
            func enqueue(_ url: URL) {
                group.addTask {
                    do { return Result(url: url, state: try GitEngine.inspect(url), issue: nil) }
                    catch { return Result(url: url, state: nil, issue: error.localizedDescription) }
                }
            }
            for _ in 0..<4 { if let url = pending.next() { enqueue(url) } }
            while let next = await group.next() {
                if Task.isCancelled { group.cancelAll(); break }
                results.append(next)
                await progress(results.count)
                if let url = pending.next() { enqueue(url) }
            }
            return results.sorted { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
        }
    }
}

struct BatchRow: Identifiable {
    let project: Project
    let state: RepositoryState?
    let account: Profile?
    let reason: String?
    var id: UUID { project.id }

    init(library: Library, project: Project, state: RepositoryState?, failure: String?, selection: UUID?) {
        self.project = project
        self.state = state
        guard let state else {
            account = nil
            reason = failure ?? "仓库尚未读取"
            return
        }
        let choice = selection == nil ? library.recommendation(for: state) : library.account(selection)
        account = choice
        if let problem = state.setupIssue {
            reason = problem
        } else if state.identityOverridden {
            reason = "提交署名被覆盖，请单独处理"
        } else if let last = project.lastApplied, last != GitSnapshot(state) {
            reason = "推送目标或配置已变化，请单独核对"
        } else if let choice {
            if let problem = state.issue(for: choice) { reason = problem }
            else if project.preferredID == choice.id && state.matches(choice) { reason = "已是常用账号，无需变更" }
            else if selection == nil && project.temporaryID != nil { reason = "当前临时换号中，按推荐应用会跳过" }
            else { reason = nil }
        } else {
            reason = "没有兼容的推荐账号，请检查主机、协议或规则"
        }
    }
}
