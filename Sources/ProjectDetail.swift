import SwiftUI

struct ProjectDetail: View {
    @ObservedObject var session: Session

    var body: some View {
        VStack(spacing: 15) {
            HStack {
                Button { session.page = .projects } label: {
                    Label("全部仓库", systemImage: "chevron.left")
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                Spacer()
                if let p = session.project {
                    Button { session.refresh() } label: { Image(systemName: "arrow.clockwise") }.help("刷新  ⌘R")
                    Button { session.panel = .history(p.id) } label: { Label("切换历史", systemImage: "clock.arrow.circlepath") }
                    Menu { ProjectMenu(session: session, p: p) } label: { Image(systemName: "ellipsis") }
                        .menuIndicator(.hidden).fixedSize()
                }
            }
            if let p = session.project {
                HStack(spacing: 10) {
                    Image(systemName: "folder.fill").font(.title).foregroundStyle(indigo)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(p.root.lastPathComponent).font(.system(size: 22, weight: .bold))
                            if !p.group.isEmpty { StatusTag(p.group, indigo) }
                        }
                        Text(p.root.path).truncationMode(.head).foregroundStyle(.secondary).textSelection(.enabled)
                    }.lineLimit(1)
                    Spacer()
                    if let status = session.status { StatusTag(status) }
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let repo = session.repo, let status = session.status {
                            if let text = repo.sharedWarning { warning(text) }
                            if status.kind == .warning { warning(status.message) }
                            if repo.httpsBinding != nil || session.selected?.resolved(for: repo)?.credential != nil {
                                IDENotice { session.page = .ides }
                            }
                            currentCard(p, repo, status)
                            switchCard(p, repo)
                            diagnostics(repo)
                        } else if let issue = session.failures[p.id] {
                            warning(issue)
                            HStack {
                                Button("重新定位…") { session.relocate(p) }.buttonStyle(PrimaryButton())
                                Button("移除登记…") { session.panel = .removeProject(p.id) }
                            }
                        } else if !session.busy {
                            Button("读取仓库配置") { session.refresh([p]) }
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.bottom, 22)
                }
            }
        }.padding(.top, 38).padding(.horizontal, 26)
    }

    private func warning(_ text: String) -> some View {
        Label(text, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading).padding(10)
            .background(.orange.opacity(0.09), in: RoundedRectangle(cornerRadius: 8))
    }

    private func currentCard(_ p: Project, _ repo: RepositoryState, _ status: IdentityStatus) -> some View {
        let preferred = session.library.account(p.preferredID)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 18) {
                accountName("常用账号", name: preferred?.label ?? "未指定", icon: "pin.fill")
                Divider().frame(height: 37)
                accountName("当前账号", name: status.match?.label ?? "未匹配", icon: "person.crop.circle.fill")
                Spacer(minLength: 0)
                if preferred != nil && (status.match?.id != preferred?.id || status.requiresAttention) {
                    let releases = repo.httpsBinding != nil && preferred?.resolved(for: repo)?.credential == nil
                    Button(releases ? "恢复常用并退出托管" : "恢复常用") { session.perform(.preferred) }
                        .disabled(preferred.map { repo.issue(for: $0) != nil } ?? true)
                }
                if let last = p.history.first, last.after == GitSnapshot(repo), p.lastApplied == last.after {
                    Button(repo.httpsBinding != nil && last.before.httpsBinding == nil ? "撤销并退出托管" : "撤销") { session.undo() }.help("撤销上次切换")
                }
            }
            Divider()
            field("推送目标", repo.target)
            field("提交署名", [repo.name, repo.email].filter { !$0.isEmpty }.joined(separator: "  ·  ").nonEmpty ?? "尚未配置")
            field("配置来源", repo.identitySource)
            field("登录配置", repo.activeKey.map { (repo.managedUser ?? repo.remoteUser) + "  " + $0 } ?? repo.loginDescription)
            if repo.activeKey != nil, let raw = repo.managedConnection, let c = GitEngine.SSHConnection.decode(raw) {
                field("连接参数", "\(c.user)@\(c.destination):\(c.port)" + (c.jump.map { "  经由 " + $0 } ?? ""))
            }
        }.card()
    }

    private func accountName(_ heading: String, name: String, icon: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.title3).foregroundStyle(indigo).frame(width: 34, height: 34)
                .background(indigo.opacity(0.09), in: Circle())
            VStack(alignment: .leading, spacing: 3) {
                Text(heading).foregroundStyle(.secondary).font(.caption)
                Text(name).font(.system(size: 15, weight: .semibold)).lineLimit(1).help(name)
            }
        }.frame(minWidth: 119, alignment: .leading)
    }

    private func field(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(label).foregroundStyle(.secondary).frame(width: 62, alignment: .leading)
            Text(value).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
    }

    private func switchCard(_ p: Project, _ repo: RepositoryState) -> some View {
        let options = session.choices
        let selected = options.first { $0.id == session.selectedID }
        let suggested = session.library.recommendation(for: repo)
        return VStack(alignment: .leading, spacing: 13) {
            HStack {
                Text("切换账号").font(.system(size: 16, weight: .semibold))
                Spacer()
                if let suggested, p.preferredID == nil, suggested.id != selected?.id {
                    Button("选用推荐 · " + suggested.label) { session.selectedID = suggested.id }.buttonStyle(.link)
                }
                Button { session.newAccount() } label: { Label("添加账号", systemImage: "plus") }
            }
            if options.isEmpty {
                Text("还没有匹配此推送目标的账号。可添加账号，或在已有账号中新增对应主机和协议。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Button("管理已有账号") { session.page = .accounts; session.selectedID = session.accounts.first?.id }
                    .disabled(session.accounts.isEmpty)
            } else {
                HStack {
                    Picker("选择账号", selection: $session.selectedID) {
                        if selected == nil { Text("请选择账号").tag(nil as UUID?) }
                        ForEach(options) { a in
                            Text(optionName(a, p, repo)).tag(Optional(a.id))
                        }
                    }.labelsHidden().controlSize(.large)
                    if let selected {
                        let pinned = p.pinnedIDs.contains(selected.id)
                        Button { session.pin(selected, in: p) } label: { Image(systemName: pinned ? "star.fill" : "star") }
                            .help(pinned ? "取消此仓库收藏" : "收藏到此仓库")
                        Button("编辑") { session.editor = selected }
                    }
                }
                if selected == nil && options.count > 1 {
                    Text("有多个可选账号，请手动选择要使用的身份。").foregroundStyle(.secondary)
                }
                if let selected, let account = selected.resolved(for: repo) {
                    let issue = repo.issue(for: selected)
                    let same = session.current?.id == selected.id && session.status?.kind != .warning
                    let isPreferred = p.preferredID == selected.id
                    let canRefreshSSH = account.transport == .ssh && account.useSSHConfig
                    field("应用后", "\(account.name)  ·  \(account.email)  ·  \(account.methodTitle)  \(account.credential.map { "@" + $0.username } ?? account.sshKey.nonEmpty ?? account.loginDescription)")
                    if let issue { warning(issue) }
                    if repo.httpsBinding != nil && account.credential == nil {
                        warning("应用此账号将退出 GitPick 托管，改由系统或 IDE 提供凭据。")
                    } else if account.credential != nil {
                        Text("仅向当前路径提供令牌。同主机其他路径会被拒绝，仓库内其他 HTTP 远程也将停用交互式登录。").font(.callout).foregroundStyle(.secondary)
                    }
                    HStack(spacing: 10) {
                        Button(same && isPreferred && canRefreshSSH ? "重新应用连接设置" : "设为常用并应用") { session.perform(.bind(selected.id)) }
                            .buttonStyle(PrimaryButton()).disabled(issue != nil || (same && isPreferred && !canRefreshSSH))
                        Button("仅切换当前账号") { session.apply(selected) }
                            .controlSize(.large).disabled(issue != nil || same)
                        Spacer()
                        if session.current?.id == selected.id && (!isPreferred || !same) && issue == nil {
                            Button("仅登记为常用") { session.perform(.adopt(selected.id)) }
                                .help("保留 Git 配置，仅更新 GitPick 的常用账号记录")
                        }
                    }
                    Text("仅切换会保留常用账号，直到手动恢复或再次切换。").font(.callout).foregroundStyle(.secondary)
                }
            }
        }.card()
    }

    private func optionName(_ a: Profile, _ p: Project, _ repo: RepositoryState) -> String {
        let star = p.pinnedIDs.contains(a.id) || a.favorite ? "★  " : ""
        let note = p.preferredID == a.id ? "  ·  常用" : ""
        return star + a.label + "  ·  " + (a.resolved(for: repo)?.loginDescription ?? a.email) + note
    }

    private func diagnostics(_ repo: RepositoryState) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("远端核验").font(.system(size: 16, weight: .semibold))
                Spacer()
                if let check = session.verification {
                    Text(check.date.formatted(date: .abbreviated, time: .standard)).foregroundStyle(.secondary)
                }
                Button("检测连接") { session.verify() }
                    .disabled((session.current.map { repo.issue(for: $0) != nil } ?? true) || repo.remoteName.isEmpty || repo.transport == .other)
            }
            if let check = session.verification {
                if check.text.contains("不符") { warning(check.text) }
                else { Text(check.text).textSelection(.enabled) }
            } else {
                Text("未检测。账号和写权限尚未确认，检测仅尝试读取远端。")
            }
            if let ref = repo.httpsBinding?.credential {
                Text("GitPick 托管 · @\(ref.username)  ·  仅限当前 HTTPS 推送路径。认证失败时停止，不回退到系统或 IDE 登录。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("JetBrains IDE 使用 Git 凭据助手，VS Code 使用内置 Git。独立插件或其他认证头可能绕开托管。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else if repo.transport == .https || repo.transport == .http {
                Text(repo.transport == .http ? "HTTP 不加密。建议使用 HTTPS 或 SSH。检测仅尝试匿名读取。" :
                    repo.usesKeychain ? "推送由系统钥匙串提供凭据。公开仓库可匿名读取，请核对实际登录账号。" :
                    "凭据助手或 IDE 可能覆盖用户名。检测仅尝试匿名读取，需要严格区分账号时建议使用独立的 SSH 密钥。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }.card()
    }
}
