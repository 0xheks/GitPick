import Foundation

@main
enum GitPickCredentialHelper {
    private static func send(_ result: String) {
        FileHandle.standardOutput.write(Data(result.utf8))
    }

    static func main() {
        let args = Array(CommandLine.arguments.dropFirst())
        if args.first == "access" {
            // Git may offer tokens to store/erase. Never accept them or alter a vault entry on a Git callback.
            guard args.count == 3, args[2] == "get" else {
                _ = FileHandle.standardInput.readDataToEndOfFile()
                if args.last == "erase" {
                    FileHandle.standardError.write(Data("GitPick 的托管认证被拒绝，请检查仓库权限或在账号管理中更换令牌。\n".utf8))
                }
                return
            }
            do {
                guard let id = UUID(uuidString: args[1]) else { throw GitEngine.Issue("凭据标识无效") }
                let request = try fields()
                let ref = try authorize(id, request)
                let secret = try HTTPSVault.get(ref)
                guard HTTPSCredential.validToken(secret), try authorize(id, request) == ref else {
                    throw GitEngine.Issue("凭据不可用，或认证期间账号已变化")
                }
                send("username=\(ref.username)\npassword=\(secret)\n\n")
            } catch {
                FileHandle.standardError.write(Data("GitPick 已停止 HTTPS 认证。请检查仓库、所选账号和托管令牌，必要时重新应用账号。\n".utf8))
                send("quit=true\n\n")
            }
            return
        }

        // Internal app operations have no secret-returning command. Only sanitized status is returned.
        guard args.count == 1,
              let request = try? JSONDecoder().decode(CredentialBridge.Request.self, from: FileHandle.standardInput.readDataToEndOfFile())
        else { exit(1) }
        let ref = request.ref
        do {
            switch args[0] {
            case "register":
                guard let value = request.token, HTTPSCredential.validToken(value) else { throw GitEngine.Issue("令牌格式无效。") }
                _ = try HTTPSIdentity.verify(value, for: ref)
                try HTTPSVault.put(value, for: ref)
            case "check", "verify":
                let value = try HTTPSVault.get(ref)
                guard HTTPSCredential.validToken(value) else { throw GitEngine.Issue("凭据不可用，请重新绑定。") }
                if args[0] == "verify" { _ = try HTTPSIdentity.verify(value, for: ref) }
            case "remove": try HTTPSVault.remove(ref)
            default: exit(1)
            }
        } catch {
            send(error.localizedDescription)
            exit(1)
        }
    }

    private static func fields() throws -> [String: String] {
        var fields = [String: String]()
        var total = 0
        while let line = readLine(), !line.isEmpty {
            total += line.utf8.count
            guard total <= 65536, let split = line.firstIndex(of: "="),
                  line.rangeOfCharacter(from: .controlCharacters) == nil else { throw GitEngine.Issue("凭据请求无效") }
            let key = String(line[..<split])
            if ["protocol", "host", "path", "username", "password", "credential", "url"].contains(key) {
                guard fields[key] == nil else { throw GitEngine.Issue("凭据请求存在歧义") }
                fields[key] = String(line[line.index(after: split)...])
            }
        }
        return fields
    }

    private static func authorize(_ id: UUID, _ fields: [String: String]) throws -> HTTPSCredential {
        let invalid = GitEngine.Issue("当前仓库、账号或推送目标与绑定不一致")
        guard ProcessInfo.processInfo.environment["GIT_SSL_NO_VERIFY"] == nil,
              fields["protocol"] == "https", fields["password"] == nil, fields["credential"] == nil, fields["url"] == nil else { throw invalid }
        #if GITPICK_TESTING
        guard let path = ProcessInfo.processInfo.environment["GITPICK_LIBRARY"], path.hasPrefix("/") else { throw invalid }
        let file = URL(fileURLWithPath: path)
        #else
        let file = Library.file
        #endif
        let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        let state = try GitEngine.inspect(root)
        guard let active = state.httpsBinding, active.credential.id == id, state.httpsIssue == nil,
              state.httpsConflict == nil, state.transport == .https, state.setupIssue == nil,
              state.targetID == active.targetID, fields["host"]?.lowercased() == active.credential.host,
              fields["username"] == active.credential.username,
              fields["path"]?.utf8.elementsEqual(active.path.utf8) == true else { throw invalid }
        let library = try Library.load(from: file)
        guard let project = library.projects.first(where: { $0.gitDirectory == state.gitDirectory }),
              project.lastApplied?.httpsBinding == active,
              let account = library.account(active.credential.accountID),
              state.matches(account), account.resolved(for: state)?.credential == active.credential else { throw invalid }
        return active.credential
    }
}
