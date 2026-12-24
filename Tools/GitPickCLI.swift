import Foundation

@main
enum GitPickCLI {
    private static let usage = """
    在目标仓库或其子目录运行 gitpick
      status                    显示本地配置、当前账号和常用账号
      list                      列出账号备注和 UUID
      history                   显示当前仓库的切换记录
      use <备注或 UUID>         切换当前账号，保留常用账号
      bind <备注或 UUID>        设为常用并应用
      preferred                 重新应用常用账号的最新资料
      undo                      撤销上次切换

    多个工作树共享同一 Git 配置时，请确认影响范围后在写入命令末尾加 --allow-shared。
    """

    private struct Issue: LocalizedError {
        let message: String
        var errorDescription: String? { message }
        init(_ message: String) { self.message = message }
    }

    // Repository config and paths may contain terminal control sequences.
    private static func line(_ value: String) {
        print(value.components(separatedBy: .controlCharacters).joined(separator: " "))
    }

    static func main() {
        do { try run(Array(CommandLine.arguments.dropFirst())) }
        catch {
            FileHandle.standardError.write(Data("gitpick  \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    private static func run(_ arguments: [String]) throws {
        let command = arguments.first ?? "status"
        var args = arguments.dropFirst()
        let allowShared = args.last == "--allow-shared"
        if allowShared { args = args.dropLast() }
        switch command {
        case "help", "-h", "--help": print(usage); return
        case "status", "list", "history":
            guard args.isEmpty, !allowShared else { throw Issue(usage) }
        case "use", "bind":
            guard args.count == 1 else { throw Issue(usage) }
        case "preferred", "undo":
            guard args.isEmpty else { throw Issue(usage) }
        default: throw Issue(usage)
        }

        let file: URL
        if let path = ProcessInfo.processInfo.environment["GITPICK_LIBRARY"] {
            guard path.hasPrefix("/") else { throw Issue("GITPICK_LIBRARY 必须是资料库文件的绝对路径。") }
            file = URL(fileURLWithPath: path)
        } else {
            file = Library.file
        }
        var library = try Library.load(from: file)
        if command == "list" {
            if library.accounts.isEmpty { print("暂无账号，请先在 GitPick 中添加。") }
            for account in library.accounts {
                let destinations = account.logins.map { $0.host.isEmpty ? "本地" : $0.destination + ($0.credential == nil ? "" : " (GitPick 托管)") }.joined(separator: ", ")
                line("\(account.id.uuidString)  \(account.label)  \(account.email)  \(destinations)")
            }
            return
        }

        // Always resolve the caller's working directory, even when the GUI has another repository selected.
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let state = try GitEngine.inspect(cwd)
        let id = library.register(state) // Only perform() persists the registration.
        guard let project = library.project(id) else { throw Issue("无法登记当前仓库。") }
        if command == "status" {
            show(state, project: project, library: library)
            return
        }
        if command == "history" {
            if project.history.isEmpty { print("当前仓库暂无切换记录。") }
            for entry in project.history {
                line("\(entry.date.formatted(date: .numeric, time: .standard))  \(entry.label)")
            }
            return
        }

        if let warning = state.sharedWarning, !allowShared {
            throw Issue("\(warning) 如已确认，请在命令末尾加 --allow-shared。")
        }
        let action: ProjectAction
        switch command {
        case "use", "bind":
            guard let key = args.first else { throw Issue(usage) }
            let selected: Profile
            if let uuid = UUID(uuidString: key), let profile = library.account(uuid) {
                selected = profile
            } else {
                let found = library.accounts.filter { $0.label == key }
                guard let first = found.first else { throw Issue("未找到该账号，请用 gitpick list 查看账号。") }
                guard found.count == 1 else { throw Issue("备注对应多个账号，请用 gitpick list 查看 UUID 后指定。") }
                selected = first
            }
            action = command == "use" ? .use(selected.id) : .bind(selected.id)
        case "preferred": action = .preferred
        case "undo": action = .undo
        default: throw Issue(usage)
        }
        let updated = try library.perform(action, on: id, expected: state, file: file)
        if let saved = library.project(id) { show(updated, project: saved, library: library) }
    }

    private static func show(_ state: RepositoryState, project: Project, library: Library) {
        let status = library.status(project, state)
        line("仓库  \(state.root.path)")
        line("目标  \(state.target)")
        line("常用  \(library.account(project.preferredID)?.label ?? "未指定")")
        line("当前  \(status.match?.label ?? "未匹配")")
        line("署名  \(state.name) <\(state.email)>")
        line("登录  \(state.loginDescription)")
        line("本地  \(status.title) · \(status.message)")
        if state.httpsBinding != nil { print("托管仅限当前 HTTPS 目标，已停用该仓库的交互式凭据提示。") }
        if let warning = state.sharedWarning { print(warning) }
    }
}
