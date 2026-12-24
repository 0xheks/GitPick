import AppKit
import SwiftUI

// Command Line Tools can ship the State wrapper without the new State macro plugin.
typealias ViewState<Value> = SwiftUI.State<Value>

enum Page { case projects, detail, accounts, rules, ides }
enum Panel: Identifiable {
    case scan, batch([UUID], UUID?), group([UUID]), history(UUID), deleteAccount(UUID), removeProject(UUID), results
    var id: String { String(describing: self) }
}

struct Probe {
    let state: RepositoryState
    let date = Date()
    let text: String
    let keyStamp: Date?
    static func stamp(_ state: RepositoryState) -> Date? {
        guard let key = state.managedKey else { return nil }
        return (try? FileManager.default.attributesOfItem(atPath: key)[.modificationDate]) as? Date
    }
}

@MainActor
final class Session: ObservableObject {
    @Published private(set) var library = Library()
    @Published private(set) var states: [UUID: RepositoryState] = [:]
    @Published private(set) var failures: [UUID: String] = [:]
    @Published private(set) var probes: [UUID: Probe] = [:]
    @Published private(set) var progress: String?
    @Published var page: Page = .projects
    @Published var projectID: UUID?
    @Published var selectedID: UUID?
    @Published var checked: Set<UUID> = []
    @Published var panel: Panel?
    @Published var editor: Profile?
    @Published var error: String?
    @Published var notice: String?
    @Published var showHelp = false
    @Published var candidates: [RepositoryState] = []
    @Published var scanNote = ""
    @Published var results: [String] = []
    private var task: Task<Void, Never>?
    @Published private(set) var cancellable = false
    private var loaded = false
    private var canSave = true
    let file: URL

    init(file: URL = Library.file) {
        self.file = file
        _ = reload()
    }

    var busy: Bool { progress != nil }
    var accounts: [Profile] { library.accounts }
    var projects: [Project] { library.projects.sorted { $0.lastUsed > $1.lastUsed } }
    var project: Project? { library.project(projectID) }
    var repo: RepositoryState? { projectID.flatMap { states[$0] } }
    var selected: Profile? { library.account(selectedID) }
    var status: IdentityStatus? { guard let project, let repo else { return nil }; return library.status(project, repo) }
    var current: Profile? { status?.match }
    var choices: [Profile] {
        guard let project, let repo else { return [] }
        return library.choices(repo, project: project)
    }
    var verification: Probe? {
        guard let projectID, let repo, let result = probes[projectID],
              repo == result.state, Probe.stamp(repo) == result.keyStamp else { return nil }
        return result
    }

    @discardableResult private func reload() -> Bool {
        do {
            let fresh = try Library.load(from: file)
            let changed = fresh != library
            if changed {
                states = states.filter { fresh.project($0.key)?.root == $0.value.root }
                checked.formIntersection(fresh.projects.map(\.id))
                probes.removeAll()
                library = fresh
            }
            canSave = true
            if project == nil {
                projectID = projects.first { $0.root == library.lastFolder }?.id ?? projects.first?.id
                if project == nil && page == .detail { page = .projects }
            }
            if selected == nil { selectedID = accounts.first?.id }
            return changed
        } catch {
            canSave = false
            self.error = "无法读取账号资料，已保留原文件。\n\(file.path)\n" + error.localizedDescription
            return false
        }
    }

    @discardableResult func update(_ edit: (inout Library) -> Void) -> Bool {
        guard canSave, !busy else { return false }
        var next = library
        edit(&next)
        do {
            try next.save(to: file)
            library = next
            return true
        } catch {
            self.error = "无法保存变更。\n" + error.localizedDescription
            reload()
            return false
        }
    }

    func start() {
        guard !loaded else { return }
        loaded = true
        refresh()
    }

    func activated() {
        guard loaded, !busy, panel == nil, editor == nil, !showHelp, error == nil else { return }
        let changed = reload()
        if changed || page == .projects || page == .accounts { refresh() }
        else if let project { refresh([project]) }
    }

    private func run(_ title: String, canCancel: Bool = false, operation: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        progress = title
        cancellable = canCancel
        notice = nil
        task = Task {
            defer { progress = nil; cancellable = false; task = nil }
            do { try await operation() }
            catch is CancellationError { notice = "已停止" }
            catch { self.error = error.localizedDescription }
        }
    }
    func stop() { if cancellable { task?.cancel() } }

    func refresh(_ items: [Project]? = nil) {
        guard !busy else { return }
        if items == nil { reload() }
        let targets = items ?? projects
        guard !targets.isEmpty else { return }
        run("正在读取仓库", canCancel: targets.count > 1) { [self] in
            let result = await inspect(targets.map(\.root))
            try Task.checkCancellation()
            for item in result {
                guard let project = targets.first(where: { $0.root == item.url }) else { continue }
                accept(item, for: project)
            }
            if selected == nil || (page == .detail && selected?.resolvedIfPossible(repo) == nil) { selectSuggestion() }
        }
    }

    private func inspect(_ urls: [URL]) async -> [Discovery.Result] {
        await Discovery.inspect(urls) { [weak self] count in
            await self?.indicate(count, urls.count)
        }
    }
    private func indicate(_ count: Int, _ total: Int) { progress = "正在读取仓库  \(count) / \(total)" }

    private func accept(_ result: Discovery.Result, for p: Project) {
        guard let state = result.state, state.gitDirectory == p.gitDirectory, state.root == p.root else {
            states[p.id] = nil
            failures[p.id] = result.issue ?? "目录已指向其他仓库，请重新定位。"
            probes[p.id] = nil
            return
        }
        if states[p.id] != state { probes[p.id] = nil }
        failures[p.id] = nil
        states[p.id] = state
    }

    private func selectSuggestion() {
        guard let repo else { selectedID = nil; return }
        let options = choices
        let preferred = options.first { $0.id == project?.preferredID }
        selectedID = current?.id ?? preferred?.id ?? library.recommendation(for: repo)?.id
            ?? (options.count == 1 ? options.first?.id : nil)
    }

    func focus(_ id: UUID, detail: Bool = true, accountID: UUID? = nil) {
        guard !busy, let p = library.project(id) else { return }
        projectID = id
        if detail { page = .detail }
        selectSuggestion()
        if let accountID { selectedID = accountID }
        _ = update { store in
            if let i = store.projects.firstIndex(where: { $0.id == id }) { store.projects[i].lastUsed = Date() }
            store.lastFolder = p.root
        }
        refresh([p])
    }

    private func pick(_ title: String, multiple: Bool = false) -> [URL] {
        let picker = NSOpenPanel()
        picker.title = title
        picker.prompt = "选择"
        picker.canChooseDirectories = true
        picker.canChooseFiles = false
        picker.allowsMultipleSelection = multiple
        return picker.runModal() == .OK ? picker.urls : []
    }
    func chooseFolder() { if !busy { open(pick("添加 Git 仓库", multiple: true)) } }
    func chooseParent() {
        guard !busy, let folder = pick("扫描此目录中的 Git 仓库").first else { return }
        run("正在查找仓库", canCancel: true) { [self] in
            let scanTask = Task.detached { Discovery.folders(in: folder) }
            let scan = await withTaskCancellationHandler(operation: { await scanTask.value }, onCancel: { scanTask.cancel() })
            try Task.checkCancellation()
            guard !scan.urls.isEmpty else { notice = "此目录中没有发现 Git 仓库"; return }
            await preview(scan.urls, extra: (scan.truncated ? "最多列出前 300 个仓库。 " : "") +
                          (scan.inaccessible > 0 ? "有 \(scan.inaccessible) 个目录无权读取。 " : ""))
        }
    }
    func open(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        run("正在识别 Git 仓库", canCancel: urls.count > 1) { [self] in
            if urls.count > 1 { await preview(urls); return }
            let state = try await Task.detached { try GitEngine.inspect(urls[0]) }.value
            try register([state])
        }
    }
    private func preview(_ urls: [URL], extra: String = "") async {
        let items = await inspect(urls)
        guard !Task.isCancelled else { return }
        var seen = Set(projects.map { $0.gitDirectory.resolvingSymlinksInPath().path })
        let valid = items.compactMap(\.state)
        candidates = valid.filter { seen.insert($0.gitDirectory.resolvingSymlinksInPath().path).inserted }
        scanNote = extra + "已跳过 \(valid.count - candidates.count) 个已登记或共享配置的目录，\(items.count - valid.count) 个无法识别。"
        panel = .scan
    }
    func importSelection(_ chosen: [RepositoryState]) {
        panel = nil
        do { try register(chosen) } catch { self.error = error.localizedDescription }
    }
    private func register(_ chosen: [RepositoryState]) throws {
        guard canSave, !chosen.isEmpty else { return }
        var copy = library
        var entries: [UUID:RepositoryState] = [:]
        var last: UUID?
        for state in chosen.reversed() {
            let id = copy.register(state)
            entries[id] = state
            last = id
        }
        try copy.save(to: file)
        library = copy
        for (id,state) in entries { states[id] = state; failures[id] = nil; probes[id] = nil }
        projectID = last
        selectSuggestion()
        page = chosen.count == 1 ? .detail : .projects
        notice = "已登记 \(entries.count) 个仓库，Git 配置保持不变"
        candidates = []
    }
    func relocate(_ p: Project) {
        guard let url = pick("重新定位「\(p.root.lastPathComponent)」").first else { return }
        run("正在核对目录") { [self] in
            let state = try await Task.detached { try GitEngine.inspect(url) }.value
            var copy = library
            try copy.relocate(p.id, to: state)
            try copy.save(to: file)
            library = copy
            failures[p.id] = nil; states[p.id] = state; probes[p.id] = nil
            notice = "已更新仓库路径"
        }
    }
    func remove(_ p: Project) {
        guard update({ store in
            store.projects.removeAll { $0.id == p.id }
            if store.lastFolder == p.root { store.lastFolder = nil }
        }) else { return }
        checked.remove(p.id)
        states[p.id] = nil; failures[p.id] = nil; probes[p.id] = nil
        if projectID == p.id { projectID = projects.first?.id }
        page = .projects
        notice = "已移除登记，仓库文件和 Git 配置保持不变"
    }
    func setGroup(_ group: String, ids: [UUID]) {
        let selection = Set(ids)
        if update({ store in
            for i in store.projects.indices where selection.contains(store.projects[i].id) {
                store.projects[i].group = group.trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }) { checked.removeAll() }
    }
    func pin(_ account: Profile, in project: Project) {
        update { store in
            guard let index = store.projects.firstIndex(where: { $0.id == project.id }) else { return }
            if project.pinnedIDs.contains(account.id) { store.projects[index].pinnedIDs.removeAll { $0 == account.id } }
            else { store.projects[index].pinnedIDs.append(account.id) }
        }
    }
    func newAccount() {
        guard !busy else { return }
        let first = accounts.isEmpty
        editor = Profile(label: "", name: first ? repo?.name ?? "" : "", email: first ? repo?.email ?? "" : "",
                         sshKey: first && repo?.transport == .ssh ? repo?.activeKey ?? "" : "",
                         httpsUser: first ? repo?.effectiveHTTPS ?? "" : "",
                         host: repo?.remoteHost ?? "github.com", method: repo?.transport.accountMethod ?? .https,
                         sshUser: first && repo?.transport == .ssh ? repo?.managedUser : nil)
        editor?.useSSHConfig = first && repo?.activeKey != nil && repo?.managedCompatibility == true
    }
    func referencedCount(_ account: Profile) -> Int {
        projects.filter { $0.preferredID == account.id || $0.temporaryID == account.id || states[$0.id]?.matches(account) == true }.count
    }
    func validationIssue(_ profile: Profile) -> String? {
        if let issue = profile.validationError { return issue }
        for other in accounts where other.id != profile.id {
            for a in profile.logins {
                guard let b = other.logins.first(where: { $0.destination == a.destination }) else { continue }
                if profile.label == other.label { return "同一平台和协议下已有这个备注，请换一个。" }
                if !a.method.supportsLogin {
                    if profile.name == other.name && profile.email == other.email { return "此提交署名已存在。" }
                } else if a.sshKey == b.sshKey && a.sshUser == b.sshUser && a.httpsUser == b.httpsUser {
                    return "此登录身份已关联「\(other.label)」，请直接编辑该账号。"
                }
            }
        }
        return nil
    }
    // Save the new credentials first. A failed library write must leave all prior tokens usable.
    func saveManaged(_ profile: Profile, tokens: [UUID: String]) async throws {
        guard canSave && !busy else { throw GitEngine.Issue("暂时无法保存资料，请刷新后重试。") }
        if let issue = validationIssue(profile) { throw GitEngine.Issue(issue) }
        let old = library.account(profile.id)?.logins.compactMap(\.credential) ?? []
        let current = profile.logins.compactMap(\.credential)
        let additions = current.filter { !old.contains($0) }
        let removals = old.filter { !current.contains($0) }
        guard Set(additions.map(\.id)) == Set(tokens.keys),
              Set(current.map(\.id)).count == current.count else {
            throw GitEngine.Issue("请重新输入变更后的托管凭据。")
        }
        progress = additions.isEmpty ? "正在保存账号" : "正在核验并保存托管凭据"
        defer { progress = nil }
        let snapshot = library
        let target = file
        let (saved, noticeText) = try await Task.detached {
            var updated = snapshot
            var created = [HTTPSCredential]()
            do {
                for ref in additions {
                    guard let token = tokens[ref.id] else { throw GitEngine.Issue("缺少令牌。") }
                    do { try CredentialBridge.put(token, for: ref) }
                    catch { throw GitEngine.Issue("\(ref.host) · @\(ref.username)  \(error.localizedDescription)") }
                    created.append(ref)
                }
                if let index = updated.accounts.firstIndex(where: { $0.id == profile.id }) { updated.accounts[index] = profile }
                else { updated.accounts.append(profile) }
                try updated.save(to: target)
            } catch {
                if let problem = Self.cleanup(created) { throw GitEngine.Issue(error.localizedDescription + "\n" + problem) }
                throw error
            }
            return (updated, Self.cleanup(removals))
        }.value
        library = saved
        editor = nil
        selectedID = profile.id
        probes.removeAll()
        if page != .detail { page = .accounts }
        notice = current.isEmpty && removals.isEmpty ? "账号已保存，仓库配置保持不变" : "已保存账号。请在目标仓库应用账号后再推送。"
        if let noticeText { error = noticeText }
    }

    private nonisolated static func cleanup(_ refs: [HTTPSCredential]) -> String? {
        var failed = [String]()
        for ref in refs {
            do { try CredentialBridge.remove(ref) }
            catch { failed.append("GitPick HTTPS · " + String(ref.id.uuidString.prefix(8))) }
        }
        return failed.isEmpty ? nil : "部分已停用的令牌未能从钥匙串移除，请检查「钥匙串访问」中的 " + failed.joined(separator: "、")
    }

    func delete(_ profile: Profile) {
        if update({ $0.removeAccount(profile.id) }) {
            selectedID = accounts.first?.id
            probes.removeAll()
            let refs = profile.logins.compactMap(\.credential)
            if refs.isEmpty {
                notice = "已移除账号，现有 Git 配置与密钥保持不变"
            } else {
                run("正在移除 GitPick 专用凭据") { [self] in
                    if let issue = await Task.detached(operation: { Self.cleanup(refs) }).value { error = issue }
                    notice = "已移除账号。原先托管的仓库需重新选择账号或恢复接管前配置。"
                }
            }
        }
    }
    func apply(_ profile: Profile) { perform(.use(profile.id)) }
    func undo() { perform(.undo) }
    func perform(_ action: ProjectAction, on id: UUID? = nil) {
        guard canSave, let pid = id ?? projectID, let expected = states[pid] else { return }
        run("正在核对并应用") { [self] in
            do {
                try await execute(action, pid, expected)
                if pid == projectID { selectSuggestion() }
                notice = "已更新「\(expected.root.lastPathComponent)」的账号设置"
            } catch {
                await recover(pid, expected)
                throw error
            }
        }
    }
    private func execute(_ action: ProjectAction, _ pid: UUID, _ expected: RepositoryState) async throws {
        let store = library
        let file = file
        let (updated, state) = try await Task.detached {
            var copy = store
            let result = try copy.perform(action, on: pid, expected: expected, file: file)
            return (copy, result)
        }.value
        library = updated
        states[pid] = state
        probes[pid] = nil
        failures[pid] = nil
    }
    private func recover(_ id: UUID, _ state: RepositoryState) async {
        reload()
        if let item = library.project(id), let result = await Discovery.inspect([state.root], progress: { _ in }).first {
            accept(result, for: item)
        }
    }
    func batch(_ jobs: [(UUID, Profile, RepositoryState)], skipped: [String] = []) {
        guard canSave, !jobs.isEmpty else { return }
        panel = nil
        run("正在设置常用账号", canCancel: true) { [self] in
            results = skipped
            for (index, job) in jobs.enumerated() {
                if Task.isCancelled { results.append("已停止，剩余 \(jobs.count - index) 项未应用。"); break }
                let (id, account, state) = job
                progress = "应用常用账号  \(index + 1) / \(jobs.count)"
                do {
                    guard library.account(account.id) == account else { throw BatchIssue() }
                    try await execute(.bind(account.id), id, state)
                    results.append("成功  \(state.root.path)  →  \(account.label)")
                } catch {
                    results.append("失败  \(state.root.path)  ·  \(error.localizedDescription)")
                    await recover(id, state)
                }
            }
            checked.removeAll()
            panel = .results
        }
    }
    func verify() {
        guard let projectID, let state = repo, let login = current?.resolved(for: state), state.issue(for: login) == nil else { return }
        probes[projectID] = nil
        run("正在检查远端，未执行推送") { [self] in
            let stamp = Probe.stamp(state)
            let message = try await Task.detached {
                try GitEngine.checkRemote(state, profile: login)
            }.value
            let refreshed = try await Task.detached { try GitEngine.inspect(state.root) }.value
            states[projectID] = refreshed
            guard refreshed == state, stamp == Probe.stamp(refreshed) else {
                probes[projectID] = nil
                error = "检测期间目标或密钥已变化，请重新检查。"
                return
            }
            probes[projectID] = Probe(state: state, text: message, keyStamp: stamp)
        }
    }

    private struct BatchIssue: LocalizedError { var errorDescription: String? { "预览后账号资料发生变化，请重新选择。" } }
}

private extension Profile {
    func resolvedIfPossible(_ state: RepositoryState?) -> Profile? { state.flatMap { resolved(for: $0) } }
}
