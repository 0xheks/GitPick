import Darwin
import Foundation

struct DirectoryRule: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var folder: URL
    var accountID: UUID
    var group: String? = nil
    var destination: String? = nil

    var title: String {
        if let group { return "仓库分组 · " + group }
        if let destination { return "推送目标 · " + destination }
        return folder.path
    }
}

struct Project: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var root: URL
    var gitDirectory: URL
    var group = ""
    var preferredID: UUID?
    var temporaryID: UUID?
    var pinnedIDs: [UUID] = []
    var lastUsed = Date()
    var history: [HistoryEntry] = []
    var original: GitSnapshot?
    var lastApplied: GitSnapshot?
}

struct HistoryEntry: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var date = Date()
    var label: String
    var before: GitSnapshot
    var after: GitSnapshot
    var previousPreferredID: UUID?
    var previousTemporaryID: UUID?
}

enum ProjectAction: Sendable {
    case bind(UUID), use(UUID), preferred, adopt(UUID)
    case restore(UUID), original, undo
}

private struct LibraryError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
    init(_ message: String) { self.message = message }
}

struct Library: Codable, Equatable, Sendable {
    var accounts: [Profile]
    var lastFolder: URL?
    var projects: [Project]
    var rules: [DirectoryRule]
    var defaultID: UUID?

    // Compare the actual bytes loaded, including edits made outside GitPick.
    private var revision: Data?
    private var needsMigration = false
    // v1 had a single recent folder. Keep its in-memory ID stable across refreshes until the first save.
    private static let legacyProject = (id: UUID(), date: Date())
    private enum CodingKeys: String, CodingKey {
        case accounts, lastFolder, projects, rules, defaultID
    }

    init(accounts: [Profile] = [], lastFolder: URL? = nil, projects: [Project] = [],
         rules: [DirectoryRule] = [], defaultID: UUID? = nil) {
        self.accounts = accounts
        self.lastFolder = lastFolder
        self.projects = projects
        self.rules = rules
        self.defaultID = defaultID
    }

    init(from decoder: Decoder) throws {
        let data = try decoder.container(keyedBy: CodingKeys.self)
        accounts = try data.decode([Profile].self, forKey: .accounts)
        lastFolder = try data.decodeIfPresent(URL.self, forKey: .lastFolder)
        projects = try data.decodeIfPresent([Project].self, forKey: .projects) ?? []
        rules = try data.decodeIfPresent([DirectoryRule].self, forKey: .rules) ?? []
        defaultID = try data.decodeIfPresent(UUID.self, forKey: .defaultID)
        guard Set(accounts.map(\.id)).count == accounts.count,
              Set(projects.map(\.id)).count == projects.count,
              Set(rules.map(\.id)).count == rules.count else {
            throw LibraryError("资料库含重复记录，请检查账号文件。")
        }
        needsMigration = !data.contains(.projects)
    }

    private static func path(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private func projectIndex(for state: RepositoryState) -> Int? {
        // For normal refreshes and batch recommendations, avoid touching every other project on disk.
        if let index = projects.firstIndex(where: { $0.gitDirectory == state.gitDirectory }) { return index }
        let common = Self.path(state.gitDirectory)
        return projects.firstIndex { Self.path($0.gitDirectory) == common }
    }

    @discardableResult
    mutating func register(_ state: RepositoryState) -> UUID {
        if let index = projectIndex(for: state) {
            // A linked worktree changes the active path, not the shared binding.
            projects[index].root = state.root
            projects[index].gitDirectory = state.gitDirectory
            projects[index].lastUsed = Date()
            lastFolder = state.root
            return projects[index].id
        }
        let project = Project(root: state.root, gitDirectory: state.gitDirectory)
        projects.append(project)
        lastFolder = state.root
        return project.id
    }

    mutating func relocate(_ id: UUID, to state: RepositoryState) throws {
        guard let index = projects.firstIndex(where: { $0.id == id }) else {
            throw LibraryError("仓库已从列表移除。")
        }
        let common = Self.path(state.gitDirectory)
        guard !projects.contains(where: { $0.id != id && Self.path($0.gitDirectory) == common }) else {
            throw LibraryError("目标仓库已在列表中，请选择其他目录。")
        }
        if let previous = projects[index].lastApplied, previous.targetID != state.targetID {
            throw LibraryError("推送目标和上次应用时不同，请核对路径或作为新仓库添加。")
        }
        projects[index].root = state.root
        projects[index].gitDirectory = state.gitDirectory
        projects[index].lastUsed = Date()
        lastFolder = state.root
    }

    func recommendation(for state: RepositoryState) -> Profile? {
        func compatible(_ id: UUID?) -> Profile? {
            guard let profile = accounts.first(where: { $0.id == id }), state.issue(for: profile) == nil else { return nil }
            return profile
        }
        let project = projectIndex(for: state).map { projects[$0] }
        if let preferred = project?.preferredID { return compatible(preferred) }
        // The nearest directory wins among directories. Independent rules must agree.
        let destination = state.transport.accountMethod.rawValue + "://" + state.remoteHost.lowercased()
        var explicit = Set<UUID>()
        let root = Self.path(state.root)
        var best = 0
        var candidates = Set<UUID>()
        for rule in rules {
            if let group = rule.group {
                if !group.isEmpty && group == project?.group { explicit.insert(rule.accountID) }
                continue
            }
            if let target = rule.destination {
                if target == destination { explicit.insert(rule.accountID) }
                continue
            }
            let path = Self.path(rule.folder)
            guard root == path || root.hasPrefix(path == "/" ? "/" : path + "/"), path.count >= best else { continue }
            if path.count > best { best = path.count; candidates.removeAll() }
            candidates.insert(rule.accountID)
        }
        candidates.formUnion(explicit)
        if candidates.isEmpty { return compatible(defaultID) }
        return candidates.count == 1 ? compatible(candidates.first) : nil
    }

    mutating func removeAccount(_ id: UUID) {
        accounts.removeAll { $0.id == id }
        rules.removeAll { $0.accountID == id }
        if defaultID == id { defaultID = nil }
        for index in projects.indices {
            if projects[index].preferredID == id { projects[index].preferredID = nil }
            if projects[index].temporaryID == id { projects[index].temporaryID = nil }
            projects[index].pinnedIDs.removeAll { $0 == id }
        }
    }
}

// MARK: - Switching and recovery

extension Library {
    mutating func perform(_ action: ProjectAction, on id: UUID, expected: RepositoryState,
                          file: URL) throws -> RepositoryState {
        guard let index = projects.firstIndex(where: { $0.id == id }),
              Self.path(projects[index].gitDirectory) == Self.path(expected.gitDirectory),
              Self.path(projects[index].root) == Self.path(expected.root) else {
            throw LibraryError("当前仓库与预览不一致，请重新打开仓库。")
        }
        return try Self.withLock(file) {
            try checkRevision(file)
            var next = self
            let result = try next.execute(action, index: index, expected: expected)
            do {
                try next.writeLocked(file)
            } catch {
                guard expected != result else { throw error }
                do {
                    _ = try GitEngine.restore(expected, ifCurrent: result)
                } catch {
                    throw LibraryError("资料库保存失败，Git 配置也未能回滚。请刷新并核对当前仓库的署名和登录方式。")
                }
                throw LibraryError("资料库保存失败，已恢复原 Git 配置。\(error.localizedDescription)")
            }
            self = next
            return result
        }
    }

    private mutating func execute(_ action: ProjectAction, index: Int,
                                  expected: RepositoryState) throws -> RepositoryState {
        var project = projects[index]
        let before = GitSnapshot(expected)
        let result: RepositoryState
        let label: String?
        switch action {
        case .adopt(let id):
            let state = try GitEngine.inspect(expected.root)
            guard state == expected else { throw LibraryError("Git 配置已变化，请刷新后重新确认。") }
            let matches = accounts.filter(state.matches)
            guard matches.count == 1, matches.first?.id == id else {
                throw LibraryError("未能唯一匹配当前账号，请手动选择常用账号。")
            }
            project.preferredID = id
            project.temporaryID = nil
            result = state
            label = nil  // Registration alone is not a Git change.
        case .bind, .use, .preferred:
            let id: UUID
            switch action {
            case .bind(let selected), .use(let selected): id = selected
            default:
                guard let preferred = project.preferredID else { throw LibraryError("这个仓库还没有常用账号。") }
                id = preferred
            }
            guard let account = accounts.first(where: { $0.id == id }) else {
                throw LibraryError("账号已移除，请选择其他账号。")
            }
            if let issue = expected.issue(for: account) { throw LibraryError(issue) }
            guard let login = account.resolved(for: expected) else { throw LibraryError("账号与当前推送目标不匹配。") }
            result = try GitEngine.apply(login, to: expected)
            switch action {
            case .bind:
                project.preferredID = id
                label = "设为常用 · " + account.label
            case .use: label = "切换当前账号 · " + account.label
            default: label = "恢复常用 · " + account.label
            }
            project.temporaryID = id == project.preferredID ? nil : id
        case .restore, .undo, .original:
            guard project.lastApplied == before else {
                throw LibraryError("推送目标或受管配置已在外部变更。为避免覆盖，请先核对当前状态。")
            }
            let snapshot: GitSnapshot
            if case .original = action {
                guard let original = project.original else { throw LibraryError("还没有接管前的配置记录。") }
                snapshot = original
                project.preferredID = nil
                project.temporaryID = nil
                label = "恢复接管前配置"
            } else {
                let entry: HistoryEntry?
                if case .restore(let id) = action {
                    entry = project.history.first { $0.id == id }
                    label = "恢复历史配置"
                } else {
                    entry = project.history.first
                    guard entry?.after == before else { throw LibraryError("当前配置与上次切换的记录不同，无法撤销。") }
                    label = "撤销上次切换"
                }
                guard let entry else { throw LibraryError("找不到指定的历史记录。") }
                snapshot = entry.before
                project.preferredID = accounts.first { $0.id == entry.previousPreferredID }?.id
                project.temporaryID = accounts.first { $0.id == entry.previousTemporaryID }?.id
            }
            guard snapshot.targetID == expected.targetID else {
                throw LibraryError("历史记录对应的推送目标已变化，无法跨目标恢复配置。")
            }
            if let ref = snapshot.httpsBinding?.credential {
                guard let account = accounts.first(where: { $0.id == ref.accountID })?.resolved(for: expected),
                      account.credential == ref, account.name == snapshot.name, account.email == snapshot.email else {
                    throw LibraryError("历史中的托管凭据已变更或账号已移除，请重新应用可用账号。")
                }
            }
            result = try GitEngine.restore(snapshot, ifCurrent: expected)
        }
        let after = GitSnapshot(result)
        if let label {
            if project.original?.targetID != before.targetID { project.original = before }
            let entry = HistoryEntry(label: label, before: before, after: after,
                                     previousPreferredID: projects[index].preferredID,
                                     previousTemporaryID: projects[index].temporaryID)
            project.history.insert(entry, at: 0)
            project.history = Array(project.history.prefix(30))
        }
        project.lastApplied = after
        project.lastUsed = Date()
        projects[index] = project
        lastFolder = result.root
        return result
    }
}

// MARK: - Durable storage shared by the menu, window and CLI

extension Library {
    static var file: URL {
        URL.applicationSupportDirectory.appending(path: "GitPick/accounts.json")
    }

    static func load(from file: URL) throws -> Library {
        guard let data = try read(file) else { return Library() }
        var library = try JSONDecoder().decode(Library.self, from: data)
        library.revision = data
        if library.needsMigration, let folder = library.lastFolder, folder.isFileURL,
           let state = try? GitEngine.inspect(folder), path(folder) == path(state.root) {
            library.projects.append(Project(id: legacyProject.id, root: state.root, gitDirectory: state.gitDirectory,
                                            lastUsed: legacyProject.date))
        }
        library.needsMigration = false
        return library
    }

    mutating func save(to file: URL) throws {
        try Self.withLock(file) { try writeLocked(file) }
    }

    private static func read(_ file: URL) throws -> Data? {
        do { return try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private static func withLock<T>(_ file: URL, _ operation: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(),
                                                withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Keep a stable lock file: replacing the JSON must not change the locked inode.
        let fd = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw LibraryError("无法锁定资料库，请检查目录权限。") }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw LibraryError("另一个 GitPick 窗口或命令正在保存，请稍后重试。") }
        return try operation()
    }

    private func checkRevision(_ file: URL) throws {
        guard try Self.read(file) == revision else {
            throw LibraryError("资料库已在其他窗口或命令行中更改，请刷新后重试。")
        }
    }

    private mutating func writeLocked(_ file: URL) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        let temp = file.deletingLastPathComponent().appendingPathComponent(".gitpick-\(UUID().uuidString)")
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw LibraryError("无法创建资料库临时文件，请检查目录权限。") }
        defer { unlink(temp.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try handle.write(contentsOf: data)
        try handle.synchronize()
        try handle.close()
        try checkRevision(file)
        guard rename(temp.path, file.path) == 0 else { throw LibraryError("无法替换资料库文件，请检查目录权限。") }
        revision = data
    }
}
