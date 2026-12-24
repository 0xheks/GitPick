import Foundation

/// Browser destinations depend only on the resolved host. Never pass a login,
/// remote URL, or credential to the browser.
struct TokenGuide {
    let page: URL
    let permissions: String
    let shortcuts: [(title: String, url: URL)]

    init?(host: String) {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Profile.validHost(host), host.rangeOfCharacter(from: .controlCharacters) == nil,
              let origin = URL(string: "https://\(host)/") else { return nil }

        switch HTTPSIdentity.Provider(rawValue: host) {
        case .github:
            page = URL(string: "https://github.com/settings/personal-access-tokens/new?name=GitPick&contents=write")!
            permissions = "选择仓库所属的个人或组织，只授权目标仓库。将 Contents 设为 Read and write。"
        case .gitee:
            page = URL(string: "https://gitee.com/profile/personal_access_tokens/new")!
            permissions = "建议勾选 projects（仓库读写）和 user_info（核对账号）。"
        case .gitlab:
            page = URL(string: "https://gitlab.com/-/user_settings/personal_access_tokens?name=GitPick&scopes=write_repository,read_user")!
            permissions = "选择 Legacy token，勾选 write_repository（仓库读写）和 read_user（核对账号）。"
        case nil:
            // A custom domain may serve any Git platform. Offer same-origin
            // shortcuts without trying to identify it with a network request.
            page = origin
            permissions = "在个人设置中创建允许通过 HTTPS 读写目标仓库的令牌。"
            shortcuts = [
                ("GitLab · write_repository", origin.appending(path: "-/user_settings/personal_access_tokens")),
                ("Gitea · write:repository", origin.appending(path: "user/settings/applications"))
            ]
            return
        }
        shortcuts = []
    }
}
